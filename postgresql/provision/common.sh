#!/usr/bin/env bash
# Iki node: /etc/hosts, saat dilimi, veri diski, SELinux, PGDG + PostgreSQL paketleri, guest agent, firewalld
set -euo pipefail

: "${HOSTS:?}" "${ALLOW_FROM:?}" "${PG_VERSION:?}" "${PG_PORT:?}"

# /etc/hosts: Proxmox cloud-init'i manage_etc_hosts: true ile gelir ve her acilista /etc/hosts'u
# sablondan yeniden yazar (hostname -> 127.0.0.1). Bu yuzden sablonu da ayni icerikle degistiriyoruz.
hosts_body() {
  echo "127.0.0.1   localhost localhost.localdomain localhost4 localhost4.localdomain4"
  echo "::1         localhost localhost.localdomain localhost6 localhost6.localdomain6"
  IFS=',' read -ra ENTRIES <<< "$HOSTS"
  for e in "${ENTRIES[@]}"; do
    printf '%-15s %s\n' "${e##*=}" "${e%%=*}"
  done
}
hosts_body > /etc/hosts
if [ -d /etc/cloud/templates ]; then
  { echo '## template:jinja'; echo '# pg-lab (lab.py) tarafindan yonetilir'; hosts_body; } \
    > /etc/cloud/templates/hosts.redhat.tmpl
fi

if [ -n "${TIMEZONE:-}" ]; then
  timedatectl set-timezone "${TIMEZONE}" || true
fi

# Veri diski (Proxmox scsi1): bos disk XFS ile formatlanir ve /var/lib/pgsql/<surum>'e baglanir.
# PGDATA bunun altindaki data/ dizini olur. Uzerinde dosya sistemi olan disk formatlanmaz;
# dizinde zaten veri varsa ustune baglanmaz.
MNT="/var/lib/pgsql/${PG_VERSION}"
if [ -n "${DATA_DISK:-}" ]; then
  for _ in $(seq 1 30); do [ -e "${DATA_DISK}" ] && break; sleep 1; done
  [ -e "${DATA_DISK}" ] || { echo "veri diski bulunamadi: ${DATA_DISK}" >&2; exit 1; }
  dev="$(readlink -f "${DATA_DISK}")"
  if ! blkid "${dev}" >/dev/null 2>&1; then
    echo "veri diski formatlaniyor: ${dev} (xfs)"
    mkfs.xfs -q -L pgdata "${dev}"
  fi
  uuid="$(blkid -s UUID -o value "${dev}")"
  install -d -m 0700 "${MNT}"
  if ! grep -q "UUID=${uuid}" /etc/fstab; then
    echo "UUID=${uuid} ${MNT} xfs defaults,noatime 0 0" >> /etc/fstab
    systemctl daemon-reload
  fi
  if ! mountpoint -q "${MNT}"; then
    if [ -n "$(ls -A "${MNT}" 2>/dev/null)" ]; then
      echo "${MNT} bos degil, veri diski ustune baglanmadi. Elle tasiyin ya da data_disk'i kaldirin." >&2
      exit 1
    fi
    mount "${MNT}"
    echo "veri diski ${MNT} altina baglandi (${dev})"
  fi
fi

# SELinux permissive (lab shortcut)
setenforce 0 || true
sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config

# PGDG repo + PostgreSQL packages
if ! rpm -q pgdg-redhat-repo >/dev/null 2>&1; then
  dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm"
fi
dnf -qy module disable postgresql || true
dnf install -y "postgresql${PG_VERSION}-server" "postgresql${PG_VERSION}" "postgresql${PG_VERSION}-contrib"

# Paket kurulumundan once baglanan veri diskinin sahibi postgres olsun
if mountpoint -q "${MNT}"; then
  chown postgres:postgres "${MNT}"
  chmod 0700 "${MNT}"
  install -d -o postgres -g postgres -m 0700 "${MNT}/data" "${MNT}/backups"
fi

# system_stats extension (files only; CREATE EXTENSION is done manually per database)
if [ "${SYSTEM_STATS:-false}" = "true" ]; then
  dnf install -y "system_stats_${PG_VERSION}"
  rpm -ql "system_stats_${PG_VERSION}" | grep -q 'system_stats\.control' \
    || { echo "system_stats_${PG_VERSION}: control file not found in package" >&2; exit 1; }
fi

# PGDG does not put its bin dir on PATH
cat > /etc/profile.d/pgsql.sh <<EOF
export PATH=/usr/pgsql-${PG_VERSION}/bin:\$PATH
EOF

# Proxmox'ta duzgun shutdown ve IP gorunumu icin (VM'de agent=1 acik)
dnf install -y firewalld qemu-guest-agent
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || echo "uyari: qemu-guest-agent baslatilamadi"

# Firewall: PostgreSQL port only from allow_from sources
systemctl enable --now firewalld
IFS=',' read -ra SOURCES <<< "${ALLOW_FROM}"
for src in "${SOURCES[@]}"; do
  rule="rule family=ipv4 source address=${src} port port=${PG_PORT} protocol=tcp accept"
  firewall-cmd --permanent --query-rich-rule="${rule}" >/dev/null 2>&1 \
    || firewall-cmd --permanent --add-rich-rule="${rule}" >/dev/null
done
firewall-cmd --reload >/dev/null

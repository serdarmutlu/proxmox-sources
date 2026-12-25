#!/usr/bin/env bash
# Tum node'lar: /etc/hosts, saat dilimi, veri diski, SELinux, guest agent, firewalld
set -euo pipefail

: "${HOSTS:?}"

# /etc/hosts: Proxmox cloud-init'i manage_etc_hosts: true ile gelir ve her acilista /etc/hosts'u
# sablondan yeniden yazar. Bu yuzden sablonu da ayni icerikle degistiriyoruz.
hosts_body() {
  echo "127.0.0.1   localhost localhost.localdomain localhost4 localhost4.localdomain4"
  echo "::1         localhost localhost.localdomain localhost6 localhost6.localdomain6"
  while IFS= read -r e; do
    printf '%-15s %s\n' "${e##*=}" "${e%%=*}"
  done < <(csv_lines "${HOSTS}")
}
hosts_body > /etc/hosts
if [ -d /etc/cloud/templates ]; then
  { echo '## template:jinja'; echo '# pg-patroni-lab (lab.py) tarafindan yonetilir'; hosts_body; } \
    > /etc/cloud/templates/hosts.redhat.tmpl
fi

if [ -n "${TIMEZONE:-}" ]; then
  timedatectl set-timezone "${TIMEZONE}" || true
fi

# Veri diski (Proxmox scsi1): bos disk XFS ile formatlanir ve DATA_MOUNT'a baglanir
# (patroni rolu: /var/lib/pgsql/<surum>, sadece etcd: /var/lib/etcd). Sahipligi rol adimi ayarlar.
# Uzerinde dosya sistemi olan disk formatlanmaz; dizinde zaten veri varsa ustune baglanmaz.
if [ -n "${DATA_DISK:-}" ] && [ -n "${DATA_MOUNT:-}" ]; then
  for _ in $(seq 1 30); do [ -e "${DATA_DISK}" ] && break; sleep 1; done
  [ -e "${DATA_DISK}" ] || { echo "veri diski bulunamadi: ${DATA_DISK}" >&2; exit 1; }
  dev="$(readlink -f "${DATA_DISK}")"
  if ! blkid "${dev}" >/dev/null 2>&1; then
    echo "veri diski formatlaniyor: ${dev} (xfs)"
    mkfs.xfs -q -L labdata "${dev}"
  fi
  uuid="$(blkid -s UUID -o value "${dev}")"
  install -d -m 0700 "${DATA_MOUNT}"
  if ! grep -q "UUID=${uuid}" /etc/fstab; then
    echo "UUID=${uuid} ${DATA_MOUNT} xfs defaults,noatime 0 0" >> /etc/fstab
    systemctl daemon-reload
  fi
  if ! mountpoint -q "${DATA_MOUNT}"; then
    if [ -n "$(ls -A "${DATA_MOUNT}" 2>/dev/null)" ]; then
      echo "${DATA_MOUNT} bos degil, veri diski ustune baglanmadi. Elle tasiyin ya da data_disk'i kaldirin." >&2
      exit 1
    fi
    mount "${DATA_MOUNT}"
    echo "veri diski ${DATA_MOUNT} altina baglandi (${dev})"
  fi
fi

# SELinux permissive (lab kisayolu)
setenforce 0 || true
sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config

dnf install -y firewalld qemu-guest-agent tar jq
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || echo "uyari: qemu-guest-agent baslatilamadi"
systemctl enable --now firewalld

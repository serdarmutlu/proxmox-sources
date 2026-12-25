#!/usr/bin/env bash
# Patroni node'u: PGDG PostgreSQL paketleri, Patroni (venv), patroni.yml, systemd servisi, firewall.
# Ilk calisan node cluster'i bootstrap eder (initdb), digerleri liderden pg_basebackup ile replika olur.
set -euo pipefail

: "${PG_VERSION:?}" "${PG_PORT:?}" "${NODE_NAME:?}" "${NODE_IP:?}" "${SUBNET:?}" "${ALLOW_FROM:?}"
: "${LAB_PATRONI_VERSION:?}" "${LAB_PATRONI_YML:?}" "${REST_PORT:?}" "${SCOPE:?}"

PGBIN="/usr/pgsql-${PG_VERSION}/bin"
MNT="/var/lib/pgsql/${PG_VERSION}"
PGDATA="${MNT}/data"
VENV=/opt/patroni

# --- PostgreSQL paketleri (servisi Patroni yonetir, paketin kendi servisi kapali kalir)
pgdg_repo
dnf install -y "postgresql${PG_VERSION}-server" "postgresql${PG_VERSION}" "postgresql${PG_VERSION}-contrib" \
  python3.12 python3.12-pip
systemctl disable --now "postgresql-${PG_VERSION}" >/dev/null 2>&1 || true

if [ "${SYSTEM_STATS:-false}" = "true" ]; then
  dnf install -y "system_stats_${PG_VERSION}"
fi

cat > /etc/profile.d/pgsql.sh <<EOF
export PATH=${PGBIN}:\$PATH
EOF

# Veri dizini: bos ya da hic yok olmali (Patroni initdb ya da basebackup ile doldurur)
if mountpoint -q "${MNT}"; then
  chown postgres:postgres "${MNT}"; chmod 0700 "${MNT}"
fi
install -d -o postgres -g postgres -m 0700 "${PGDATA}"

# --- Patroni: PyPI'dan surumu sabit venv
if ! grep -qx "patroni ${LAB_PATRONI_VERSION}" <<< "$("${VENV}/bin/patroni" --version 2>/dev/null || true)"; then
  echo "Patroni ${LAB_PATRONI_VERSION} kuruluyor (${VENV})"
  [ -x "${VENV}/bin/python" ] || python3.12 -m venv "${VENV}"
  "${VENV}/bin/pip" install -q --upgrade pip
  "${VENV}/bin/pip" install -q "patroni[etcd3,psycopg3]==${LAB_PATRONI_VERSION}"
  upgraded=1
fi
ln -sf "${VENV}/bin/patroni" /usr/local/bin/patroni
ln -sf "${VENV}/bin/patronictl" /usr/local/bin/patronictl

# --- patroni.yml (lab.py config.yaml'dan uretir; sifre icerdigi icin 0600 postgres)
install -d -o postgres -g postgres -m 0750 /etc/patroni
cfg_changed=0
printf '%s\n' "${LAB_PATRONI_YML}" | write_if_changed /etc/patroni/patroni.yml 0600 postgres:postgres \
  && cfg_changed=1 || true

# postgres kullanicisinin kabugunda patronictl ayar dosyasini bulsun (PGDG .bash_profile bunu okur)
cat > /var/lib/pgsql/.pgsql_profile <<EOF
export PATRONICTL_CONFIG_FILE=/etc/patroni/patroni.yml
export PATH=${PGBIN}:/usr/local/bin:\$PATH
EOF
chown postgres:postgres /var/lib/pgsql/.pgsql_profile

# Etkilesimli psql (VIP/HAProxy uzerinden) icin .pgpass. Patroni kendi pgpass dosyasini ayri tutar.
{
  echo "*:*:*:postgres:${PG_PASSWORD}"
  [ -n "${APP_USER:-}" ] && echo "*:*:*:${APP_USER}:${APP_PASSWORD}"
} > /var/lib/pgsql/.pgpass
chown postgres:postgres /var/lib/pgsql/.pgpass
chmod 600 /var/lib/pgsql/.pgpass

unit_changed=0
write_if_changed /etc/systemd/system/patroni.service 0644 root:root <<EOF && unit_changed=1 || true
[Unit]
Description=Patroni - PostgreSQL HA (${SCOPE})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=postgres
Group=postgres
Environment=PATH=${PGBIN}:/usr/local/bin:/usr/bin:/bin
ExecStart=${VENV}/bin/patroni /etc/patroni/patroni.yml
ExecReload=/bin/kill -s HUP \$MAINPID
# Patroni durdurulurken PostgreSQL'i kendisi kapatir; systemd alt surecleri oldurmesin
KillMode=process
TimeoutSec=30
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# --- Firewall: PostgreSQL ve Patroni REST lab agindan (replikasyon, pg_rewind, HAProxy health check)
# ve allow_from kaynaklarindan
fw_allow "${PG_PORT}/tcp" "${SUBNET},${ALLOW_FROM}"
fw_allow "${REST_PORT}/tcp" "${SUBNET},${ALLOW_FROM}"
firewall-cmd --reload >/dev/null

# --- Servis
systemctl daemon-reload
systemctl enable patroni >/dev/null 2>&1
if ! systemctl is-active --quiet patroni; then
  # --validate-config portlarin bos oldugunu da kontrol eder; bu yuzden sadece servis kapaliyken
  sudo -u postgres "${VENV}/bin/patroni" --validate-config /etc/patroni/patroni.yml \
    || echo "uyari: patroni --validate-config sorun bildirdi (yukarida), yine de baslatiliyor"
  systemctl start patroni
  echo "patroni baslatildi"
elif [ "${unit_changed}" = "1" ] || [ "${upgraded:-0}" = "1" ]; then
  systemctl restart patroni
  echo "patroni yeniden baslatildi (unit/surum degisti)"
elif [ "${cfg_changed}" = "1" ]; then
  systemctl reload patroni
  echo "patroni.yml degisti, reload edildi"
fi

# --- Bu node'da PostgreSQL calisir hale gelene kadar bekle (replika icin basebackup suresi dahil)
code=""
for i in $(seq 1 120); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${REST_PORT}/health" || true)"
  [ "${code}" = "200" ] && break
  [ $((i % 6)) -eq 0 ] && echo "bekleniyor... ($(curl -s "http://127.0.0.1:${REST_PORT}/patroni" \
      | jq -r '"\(.role // "?") / \(.state // "?")"' 2>/dev/null || echo 'REST cevap vermiyor'))"
  sleep 5
done
if [ "${code}" != "200" ]; then
  echo "PostgreSQL 10 dakikada ayaga kalkmadi. Kontrol: journalctl -u patroni" >&2
  exit 1
fi
info="$(curl -s "http://127.0.0.1:${REST_PORT}/patroni")"
echo "patroni hazir: ${NODE_NAME} rol=$(jq -r .role <<<"${info}") durum=$(jq -r .state <<<"${info}") timeline=$(jq -r '.timeline // "-"' <<<"${info}")"

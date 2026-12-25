#!/usr/bin/env bash
# etcd uyesi (Patroni'nin DCS'i). Binary GitHub release'inden, sha256 dogrulamali.
set -euo pipefail

: "${ETCD_VERSION:?}" "${NODE_NAME:?}" "${NODE_IP:?}" "${ETCD_INITIAL_CLUSTER:?}" "${ETCD_STATE:?}"
: "${ETCD_TOKEN:?}" "${ETCD_CLIENT_PORT:?}" "${ETCD_PEER_PORT:?}" "${ETCD_ENDPOINTS:?}" "${SUBNET:?}"

VER="${ETCD_VERSION#v}"
DATA=/var/lib/etcd
case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) echo "desteklenmeyen mimari $(uname -m)" >&2; exit 1 ;;
esac

# Binary: sadece surum farkliysa indir
if ! grep -q "^etcd Version: ${VER}$" <<< "$(/usr/local/bin/etcd --version 2>/dev/null || true)"; then
  TARBALL="etcd-v${VER}-linux-${ARCH}.tar.gz"
  BASE="https://github.com/etcd-io/etcd/releases/download/v${VER}"
  TMP="$(mktemp -d)"
  curl -fsSL -o "${TMP}/${TARBALL}" "${BASE}/${TARBALL}"
  curl -fsSL -o "${TMP}/SHA256SUMS" "${BASE}/SHA256SUMS"
  (cd "${TMP}" && grep " ${TARBALL}\$" SHA256SUMS | sha256sum -c -)
  tar -xzf "${TMP}/${TARBALL}" -C "${TMP}"
  for b in etcd etcdctl etcdutl; do
    install -m 0755 "${TMP}/etcd-v${VER}-linux-${ARCH}/${b}" "/usr/local/bin/${b}"
  done
  rm -rf "${TMP}"
  if systemctl is-active --quiet etcd; then
    echo "etcd ${VER} kuruldu, servis yeniden baslatilacak"
    touch /run/etcd-restart-needed
  fi
fi

id etcd >/dev/null 2>&1 || useradd --system --home-dir "${DATA}" --no-create-home --shell /sbin/nologin etcd
install -d -o etcd -g etcd -m 0700 "${DATA}"
chown etcd:etcd "${DATA}"; chmod 0700 "${DATA}"
install -d -m 0755 /etc/etcd

# initial-cluster* ayarlari sadece bos data-dir'de etkilidir. Uye zaten varsa yok sayilir; o durumda
# dosyadaki eski state korunur (degisip gereksiz restart'a yol acmasin).
if [ -d "${DATA}/member" ] && [ -f /etc/etcd/etcd.conf.yml ]; then
  old_state="$(awk '/^initial-cluster-state:/ {print $2}' /etc/etcd/etcd.conf.yml)"
  ETCD_STATE="${old_state:-${ETCD_STATE}}"
fi
changed=0
write_if_changed /etc/etcd/etcd.conf.yml 0644 root:root <<EOF && changed=1 || true
# pg-patroni-lab (lab.py) tarafindan yonetilir
name: ${NODE_NAME}
data-dir: ${DATA}
listen-peer-urls: http://${NODE_IP}:${ETCD_PEER_PORT}
listen-client-urls: http://${NODE_IP}:${ETCD_CLIENT_PORT},http://127.0.0.1:${ETCD_CLIENT_PORT}
initial-advertise-peer-urls: http://${NODE_IP}:${ETCD_PEER_PORT}
advertise-client-urls: http://${NODE_IP}:${ETCD_CLIENT_PORT}
initial-cluster: ${ETCD_INITIAL_CLUSTER}
initial-cluster-token: ${ETCD_TOKEN}
initial-cluster-state: ${ETCD_STATE}
auto-compaction-mode: periodic
auto-compaction-retention: "1h"
EOF

write_if_changed /etc/systemd/system/etcd.service 0644 root:root <<'EOF' && changed=1 || true
[Unit]
Description=etcd (Patroni DCS)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=etcd
Group=etcd
ExecStart=/usr/local/bin/etcd --config-file /etc/etcd/etcd.conf.yml
Restart=on-failure
RestartSec=5
# Yeni cluster'da ilk uye, quorum olusana (diger uyeler baslayana) kadar "activating" bekler
TimeoutStartSec=0
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/profile.d/etcd.sh <<EOF
export ETCDCTL_ENDPOINTS=${ETCD_ENDPOINTS}
EOF

# Firewall: istemci ve peer portlari sadece lab agindan (etcd'de kimlik dogrulama yok)
fw_allow "${ETCD_CLIENT_PORT}/tcp" "${SUBNET}"
fw_allow "${ETCD_PEER_PORT}/tcp" "${SUBNET}"
firewall-cmd --reload >/dev/null

systemctl daemon-reload
systemctl enable etcd >/dev/null 2>&1
# --no-block: yeni cluster'da quorum icin diger uyeleri beklerken provision takilmasin.
# Saglik kontrolunu lab.py tum uyeler baslatildiktan sonra yapar.
if ! systemctl is-active --quiet etcd; then
  systemctl start --no-block etcd
  echo "etcd baslatildi (${ETCD_STATE}); quorum lab.py tarafindan kontrol edilecek"
elif [ "${changed}" = "1" ] || [ -e /run/etcd-restart-needed ]; then
  rm -f /run/etcd-restart-needed
  systemctl restart --no-block etcd
  echo "etcd yeniden baslatildi (ayar/surum degisti)"
else
  echo "etcd zaten calisiyor, degisiklik yok"
fi

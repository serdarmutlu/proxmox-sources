#!/usr/bin/env bash
# HAProxy (lider/replika yonlendirme, Patroni REST health check) + istege bagli keepalived VIP
set -euo pipefail

: "${PATRONI_HOSTS:?}" "${PG_PORT:?}" "${REST_PORT:?}" "${NODE_NAME:?}" "${NODE_IP:?}"
: "${HAPROXY_RW_PORT:?}" "${HAPROXY_RO_PORT:?}" "${HAPROXY_STATS_PORT:?}" "${SUBNET:?}" "${ALLOW_FROM:?}"

dnf install -y haproxy

servers() {
  while IFS= read -r e; do
    printf '    server %-10s %s:%s maxconn 100 check port %s\n' "${e%%=*}" "${e##*=}" "${PG_PORT}" "${REST_PORT}"
  done < <(csv_lines "${PATRONI_HOSTS}")
}

haproxy_changed=0
write_if_changed /etc/haproxy/haproxy.cfg 0644 root:root <<EOF && haproxy_changed=1 || true
# pg-patroni-lab (lab.py) tarafindan yonetilir
global
    log /dev/log local0
    maxconn 2000
    user haproxy
    group haproxy
    daemon

defaults
    mode tcp
    log global
    option tcplog
    retries 2
    timeout connect 4s
    timeout client 30m
    timeout server 30m
    timeout check 3s

listen stats
    mode http
    bind *:${HAPROXY_STATS_PORT}
    stats enable
    stats uri /
    stats refresh 5s

# Okuma/yazma: sadece Patroni lideri GET /primary -> 200 doner
listen primary
    bind *:${HAPROXY_RW_PORT}
    option httpchk OPTIONS /primary
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
$(servers)

# Salt okuma: calisan replikalar GET /replica -> 200 (noloadbalance etiketli olanlar haric)
listen replicas
    bind *:${HAPROXY_RO_PORT}
    balance roundrobin
    option httpchk OPTIONS /replica
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
$(servers)
EOF

haproxy -c -q -f /etc/haproxy/haproxy.cfg
systemctl enable haproxy >/dev/null 2>&1
if ! systemctl is-active --quiet haproxy; then
  systemctl start haproxy
elif [ "${haproxy_changed}" = "1" ]; then
  systemctl reload haproxy
  echo "haproxy.cfg degisti, reload edildi"
fi

fw_allow "${HAPROXY_RW_PORT}/tcp" "${SUBNET},${ALLOW_FROM}"
fw_allow "${HAPROXY_RO_PORT}/tcp" "${SUBNET},${ALLOW_FROM}"
fw_allow "${HAPROXY_STATS_PORT}/tcp" "${SUBNET},${ALLOW_FROM}"

# --- keepalived (VIP)
if [ -n "${VIP:-}" ]; then
  : "${VIP_PREFIX:?}" "${VRRP_ROUTER_ID:?}" "${VRRP_PASSWORD:?}" "${VRRP_PRIORITY:?}"
  dnf install -y keepalived
  IFACE="$(ip -o -4 addr show | awk -v ip="${NODE_IP}" '{split($4, a, "/")} a[1] == ip {print $2; exit}')"
  [ -n "${IFACE}" ] || { echo "${NODE_IP} adresini tasiyan arayuz bulunamadi" >&2; exit 1; }

  peers() {
    while IFS= read -r p; do
      [ "${p}" = "${NODE_IP}" ] || printf '        %s\n' "${p}"
    done < <(csv_lines "${HAPROXY_IPS:-}")
  }

  ka_changed=0
  write_if_changed /etc/keepalived/keepalived.conf 0600 root:root <<EOF && ka_changed=1 || true
# pg-patroni-lab (lab.py) tarafindan yonetilir
global_defs {
    router_id ${NODE_NAME}
    enable_script_security
    script_user root
}

# haproxy calismiyorsa bu node FAULT durumuna gecer ve VIP'i birakir
vrrp_script chk_haproxy {
    script "/usr/bin/systemctl is-active --quiet haproxy"
    interval 2
    fall 2
    rise 2
}

vrrp_instance VI_PG {
    state BACKUP
    interface ${IFACE}
    virtual_router_id ${VRRP_ROUTER_ID}
    priority ${VRRP_PRIORITY}
    advert_int 1
    unicast_src_ip ${NODE_IP}
    unicast_peer {
$(peers)
    }
    authentication {
        auth_type PASS
        auth_pass ${VRRP_PASSWORD}
    }
    virtual_ipaddress {
        ${VIP}/${VIP_PREFIX} dev ${IFACE}
    }
    track_script {
        chk_haproxy
    }
}
EOF

  # VRRP (IP protokol 112) sadece lab agindan
  rule="rule family=ipv4 source address=${SUBNET} protocol value=vrrp accept"
  firewall-cmd --permanent --query-rich-rule="${rule}" >/dev/null 2>&1 \
    || firewall-cmd --permanent --add-rich-rule="${rule}" >/dev/null

  systemctl enable keepalived >/dev/null 2>&1
  if ! systemctl is-active --quiet keepalived; then
    systemctl start keepalived
  elif [ "${ka_changed}" = "1" ]; then
    systemctl restart keepalived
    echo "keepalived.conf degisti, yeniden baslatildi"
  fi
else
  if systemctl is-enabled --quiet keepalived 2>/dev/null; then
    systemctl disable --now keepalived
    echo "VIP tanimli degil: keepalived kapatildi"
  fi
fi
firewall-cmd --reload >/dev/null

for _ in $(seq 1 15); do
  if curl -fs -o /dev/null "http://127.0.0.1:${HAPROXY_STATS_PORT}/"; then
    if [ -n "${VIP:-}" ]; then
      sleep 3
      if grep -q " ${VIP}/" <<< "$(ip -o -4 addr show)"; then
        echo "haproxy hazir: ${NODE_NAME} (VIP ${VIP} bu node'da, MASTER)"
      else
        echo "haproxy hazir: ${NODE_NAME} (VIP ${VIP} baska node'da, BACKUP)"
      fi
    else
      echo "haproxy hazir: ${NODE_NAME}"
    fi
    exit 0
  fi
  sleep 1
done
echo "haproxy cevap vermiyor: journalctl -u haproxy" >&2
exit 1

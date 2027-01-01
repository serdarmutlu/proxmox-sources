#!/usr/bin/env bash
# =============================================================================
# SQL Server Always On availability group lab on Proxmox VE, fully unattended.
#
#   dc    : Active Directory, DNS, file share witness
#   node1 : SQL Server 2025, initial primary      } Windows failover cluster (no
#   node2 : SQL Server 2025, readable secondary   } shared disks), sync + auto failover
#
# Windows is installed once into a template; the VMs are clones of it. Everything inside
# the guests runs through the QEMU guest agent, so no SSH/WinRM and no software on this
# host are needed. Steps are idempotent: after an error, run "provision" again.
#
# Run on the Proxmox host as root. LAB_ENV selects the environment file
# (minipc -> lab.env.minipc, cloud -> lab.env.cloud, or a path):
#   LAB_ENV=cloud ./proxmox-sqlag.sh prep [--apply-network]   media, passwords, checks
#   LAB_ENV=cloud ./proxmox-sqlag.sh template                 Windows template (once)
#   LAB_ENV=cloud ./proxmox-sqlag.sh create                   the three VMs
#   LAB_ENV=cloud ./proxmox-sqlag.sh provision                AD -> SQL -> cluster -> AG
#   LAB_ENV=cloud ./proxmox-sqlag.sh up [--apply-network]     all of the above
#   LAB_ENV=cloud ./proxmox-sqlag.sh status
#   LAB_ENV=cloud ./proxmox-sqlag.sh failover                 planned, to the secondary
#   LAB_ENV=cloud ./proxmox-sqlag.sh link down|up node1|node2 unplug / plug the network
#   LAB_ENV=cloud ./proxmox-sqlag.sh start | stop             in the right order
#   LAB_ENV=cloud ./proxmox-sqlag.sh destroy [--all]          --all: template too
# =============================================================================
set -eo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
usage() { sed -n '/^# Run on/,/^# ====/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in
  prep|template|create|provision|up|status|failover|link|start|stop|destroy) ;;
  *) usage; exit 1 ;;
esac

# --- Environment file: LAB_ENV=minipc | cloud | <path> -------------------------
if [ -z "${LAB_ENV:-}" ]; then
  echo "HATA: LAB_ENV verilmedi. Örnek: LAB_ENV=cloud $0 status" >&2
  echo "Mevcut ortamlar: $(cd "$SCRIPT_DIR" && printf '%s\n' lab.env.* | sed 's/^lab\.env\.//' | tr '\n' ' ')" >&2
  exit 1
fi
case $LAB_ENV in
  */*) LAB_ENV_FILE=$LAB_ENV ;;
  *)   LAB_ENV_FILE=$SCRIPT_DIR/lab.env.$LAB_ENV ;;
esac
[ -f "$LAB_ENV_FILE" ] || { echo "HATA: ortam dosyası yok: $LAB_ENV_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LAB_ENV_FILE"

ROLES=(dc node1 node2)
TAG=sqlag-lab                     # marks the VMs this script owns

log()  { echo "[$(date '+%F %T')] $*"; }
warn() { echo "[$(date '+%F %T')] UYARI: $*" >&2; }
die()  { echo "[$(date '+%F %T')] HATA: $*" >&2; exit 1; }

role_id()   { case $1 in dc) echo "$DC_ID";; node1) echo "$NODE1_ID";; node2) echo "$NODE2_ID";; *) die "bilinmeyen rol: $1";; esac; }
role_host() { case $1 in dc) echo "$DC_HOSTNAME";; node1) echo "$NODE1_HOSTNAME";; node2) echo "$NODE2_HOSTNAME";; esac; }
role_ip()   { case $1 in dc) echo "$DC_IP";; node1) echo "$NODE1_IP";; node2) echo "$NODE2_IP";; esac; }

vm_exists()  { qm status "$1" >/dev/null 2>&1; }
vm_running() { qm status "$1" 2>/dev/null | grep running >/dev/null; }
vm_ours()    { qm config "$1" 2>/dev/null | grep -E "^tags:.*\b${TAG}\b" >/dev/null; }
# A VMID from the env file may belong to something else on this host: never touch it.
check_owner() { ! vm_exists "$1" || vm_ours "$1" || die "VMID $1 bu lab'a ait değil ($(qm config "$1" | sed -n 's/^name: //p')). $(basename "$LAB_ENV_FILE") içinde boş bir VMID seçin."; }

require_host() {
  [ "$(id -u)" = 0 ] || die "root olarak çalıştırın."
  command -v qm >/dev/null || die "qm bulunamadı; bu script Proxmox host'u üzerinde çalışır."
}
# The gateway in the env file must live on this host (wrong LAB_ENV protection).
check_env_matches_host() {
  ip -4 -o addr show dev "$PUBLIC_BRIDGE" 2>/dev/null | grep "inet ${PUBLIC_GW}/" >/dev/null \
    || die "$(basename "$LAB_ENV_FILE") bu host'a ait görünmüyor: $PUBLIC_BRIDGE üzerinde $PUBLIC_GW yok."
}
load_secrets() {
  [ -f "$SECRETS_FILE" ] || die "$SECRETS_FILE yok; önce 'prep' çalıştırın."
  # shellcheck disable=SC1090
  . "$SECRETS_FILE"
  local v
  for v in ADMIN_PASSWORD SVC_PASSWORD SA_PASSWORD MONITOR_PASSWORD; do
    # These go through XML, PowerShell, T-SQL and setup.exe; keep to characters safe in all.
    [[ ${!v} =~ ^[A-Za-z0-9_.+=-]{12,}$ ]] || die "$SECRETS_FILE: $v en az 12 karakter olmalı; yalnızca harf, rakam ve _ . + = - kullanın."
  done
  [[ $MONITOR_SID =~ ^0x[0-9A-Fa-f]{32}$ ]] || die "$SECRETS_FILE: MONITOR_SID geçersiz."
}

# (No 'grep -q' behind pipes in this file: with pipefail it can fail at random.)

# --- Guest agent ---------------------------------------------------------------
# gps VMID TIMEOUT 'powershell code' : prints stdout, returns the exit code (125: no agent).
gps() {
  local id=$1 t=$2 code b64 out; shift 2
  code="\$ProgressPreference='SilentlyContinue'; $1"; shift
  b64=$(printf '%s' "$code" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
  out=$(qm guest exec "$id" --timeout "$t" "$@" -- \
        powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$b64" 2>/dev/null) || return 125
  perl -MJSON -0777 -ne '
    my $j = eval { decode_json($_) } or exit 125;
    binmode STDOUT, ":utf8";
    (my $o = $j->{"out-data"} // "") =~ s/\r//g; print $o;
    exit 124 unless $j->{exited};
    exit($j->{exitcode} > 255 ? 1 : $j->{exitcode});' <<<"$out"
}
gput() {   # VMID 'C:\path' < content
  gps "$1" 60 "\$t=[Console]::In.ReadToEnd(); New-Item -ItemType Directory -Force (Split-Path '$2') | Out-Null; [IO.File]::WriteAllText('$2', \$t)" \
      --pass-stdin 1 || die "VM $1: $2 yazılamadı."
}
wait_for() {   # minutes, message, command...
  local end=$(( SECONDS + $1 * 60 )) what=$2; shift 2
  until "$@"; do [ $SECONDS -lt $end ] || die "$what (zaman aşımı)"; sleep 5; done
}
boot_time()  { gps "$1" 20 '(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.Ticks'; }
setup_done() {   # first boot after sysprep is over
  [ "$(gps "$1" 20 '(Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State).ImageState + (Get-ItemProperty HKLM:\SYSTEM\Setup).OOBEInProgress')" = IMAGE_STATE_COMPLETE0 ]
}
rebooted()   { local n; n=$(boot_time "$1") && [ -n "$n" ] && [ "$n" != "$2" ]; }
reboot_vm() {
  local id=$1 old
  old=$(boot_time "$id") || die "VM $id: guest agent cevap vermiyor."
  gps "$id" 30 'shutdown /r /t 3 /f' >/dev/null || true
  wait_for 20 "VM $id yeniden açılmadı" rebooted "$id" "$old"
}

# --- prep ------------------------------------------------------------------------
iso_path() { pvesm path "$ISO_STORAGE:iso/$1"; }
fetch_iso() {
  local p; p=$(iso_path "$1")
  if [ -f "$p" ]; then log "ISO hazır: $1"; return; fi
  [ -n "$2" ] || die "$p yok ve indirme adresi tanımlı değil."
  mkdir -p "$(dirname "$p")"
  log "İndiriliyor: $1"
  curl -fL --retry 3 -C - --progress-bar -o "$p.part" "$2" || die "$1 indirilemedi (tekrar çalıştırınca kaldığı yerden devam eder)."
  # Every ISO 9660/UDF image has a volume descriptor here; an HTML error page does not.
  [ "$(dd if="$p.part" bs=1 skip=32769 count=5 status=none | tr -d '\0')" = CD001 ] \
    || [ "$(dd if="$p.part" bs=1 skip=32769 count=5 status=none | tr -d '\0')" = BEA01 ] \
    || die "$p.part geçerli bir ISO değil; silip tekrar deneyin."
  mv "$p.part" "$p"
}
new_password() { echo "$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 4096 /dev/urandom) | head -c 20)-aA7"; }

cmd_prep() {
  local f n
  for f in "$DC_HOSTNAME" "$NODE1_HOSTNAME" "$NODE2_HOSTNAME" "$CLUSTER_NAME" "$LISTENER_NAME"; do
    [[ $f =~ ^[A-Za-z0-9-]{1,15}$ ]] || die "geçersiz ad (en fazla 15 karakter, harf/rakam/tire): $f"
  done
  if ! ip link show "$PUBLIC_BRIDGE" >/dev/null 2>&1; then
    [ -n "$PUBLIC_NAT_UPLINK" ] || die "$PUBLIC_BRIDGE yok ve PUBLIC_NAT_UPLINK tanımlı değil."
    local stanza
    stanza=$(cat <<EOS

# Lab network (NAT behind ${PUBLIC_NAT_UPLINK})
auto ${PUBLIC_BRIDGE}
iface ${PUBLIC_BRIDGE} inet static
	address ${PUBLIC_GW}/${PUBLIC_PREFIX}
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	post-up   echo 1 > /proc/sys/net/ipv4/ip_forward
	post-up   iptables -t nat -A POSTROUTING -s ${LAB_SUBNET}/${PUBLIC_PREFIX} -o ${PUBLIC_NAT_UPLINK} -j MASQUERADE
	post-down iptables -t nat -D POSTROUTING -s ${LAB_SUBNET}/${PUBLIC_PREFIX} -o ${PUBLIC_NAT_UPLINK} -j MASQUERADE
EOS
)
    if [ "${1:-}" != --apply-network ]; then
      echo "$PUBLIC_BRIDGE yok. /etc/network/interfaces dosyasına şunu ekleyip 'ifup $PUBLIC_BRIDGE' çalıştırın:"
      echo "$stanza"; echo
      echo "ya da: LAB_ENV=$LAB_ENV $0 prep --apply-network"
      exit 1
    fi
    grep -q "^iface ${PUBLIC_BRIDGE} " /etc/network/interfaces || printf '%s\n' "$stanza" >> /etc/network/interfaces
    ifup "$PUBLIC_BRIDGE"         # only this bridge; existing ones are untouched
    log "$PUBLIC_BRIDGE oluşturuldu (NAT -> $PUBLIC_NAT_UPLINK)."
  fi
  check_env_matches_host
  for f in "$STORAGE" "$ISO_STORAGE"; do pvesm status --storage "$f" >/dev/null 2>&1 || die "storage yok: $f"; done
  for f in "$TEMPLATE_ID" "$DC_ID" "$NODE1_ID" "$NODE2_ID"; do check_owner "$f"; done
  command -v genisoimage >/dev/null || apt-get install -y genisoimage

  if [ ! -f "$SECRETS_FILE" ]; then
    mkdir -p "$(dirname "$SECRETS_FILE")"; chmod 700 "$(dirname "$SECRETS_FILE")"
    ( umask 077; cat > "$SECRETS_FILE" <<EOS
# SQL Server Always On lab ($LAB_ENV). Change before "template"; later changes do not reach the VMs.
ADMIN_PASSWORD='$(new_password)'      # ${DOMAIN_NETBIOS}\\Administrator
SVC_PASSWORD='$(new_password)'        # ${DOMAIN_NETBIOS}\\${SQL_SERVICE_USER}
SA_PASSWORD='$(new_password)'         # SQL login sa
MONITOR_PASSWORD='$(new_password)'    # SQL login ${MONITOR_LOGIN}
MONITOR_SID=0x$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
EOS
    )
    log "Parolalar üretildi: $SECRETS_FILE"
  fi
  load_secrets

  fetch_iso "$WIN_ISO" "$WIN_ISO_URL"
  fetch_iso "$VIRTIO_ISO" "$VIRTIO_ISO_URL"
  fetch_iso "$SQL_ISO" "$SQL_ISO_URL"

  n=$(( (DC_MEM + 2 * NODE_MEM) / 1024 )); f=$(awk '/MemAvailable/ {printf "%d", $2/1048576}' /proc/meminfo)
  vm_running "$NODE1_ID" || [ "$f" -ge "$n" ] || warn "VM'ler ~${n} GB RAM ister, kullanılabilir: ${f} GB."
  log "prep tamam."
}

# --- template --------------------------------------------------------------------
disk_fmt() {   # qcow2 on file storages (snapshots), native format elsewhere
  case $(pvesm status --storage "$STORAGE" | awk 'NR==2{print $2}') in
    dir|nfs|cifs|btrfs) echo ",format=qcow2" ;;
  esac
}
render() {   # fills @VAR@ in an unattend template; values are checked or XML-safe
  local key=""; [ -z "$WIN_PRODUCT_KEY" ] || key="<ProductKey><Key>${WIN_PRODUCT_KEY}</Key></ProductKey>"
  sed -e "s|@ADMIN_PASSWORD@|$ADMIN_PASSWORD|g" -e "s|@TIMEZONE@|$WIN_TIMEZONE|g" \
      -e "s|@INPUT_LOCALE@|$WIN_INPUT_LOCALE|g" -e "s|@IMAGE_INDEX@|$WIN_IMAGE_INDEX|g" \
      -e "s|@VIRTIO_OS@|$VIRTIO_OS_DIR|g" -e "s|@PRODUCT_KEY@|$key|g" "$SCRIPT_DIR/unattend/$1"
}
vm_stopped() { qm status "$1" | grep stopped >/dev/null; }

cmd_template() {
  load_secrets; check_owner "$TEMPLATE_ID"
  if vm_exists "$TEMPLATE_ID"; then
    if qm config "$TEMPLATE_ID" | grep '^template: 1' >/dev/null; then log "Template $TEMPLATE_ID zaten var."; return; fi
    die "VM $TEMPLATE_ID yarım kalmış bir template. Konsoluna bakın, sonra silin: qm stop $TEMPLATE_ID; qm destroy $TEMPLATE_ID"
  fi
  local answer="sqlag-answer-$TEMPLATE_ID.iso" iso
  iso=$(iso_path "$answer")
  STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"; rm -f "$ANSWER_ISO"' EXIT; ANSWER_ISO=$iso
  render autounattend.xml > "$STAGE/autounattend.xml"
  render clone-unattend.xml > "$STAGE/clone-unattend.xml"
  cp "$SCRIPT_DIR/unattend/template-build.ps1" "$STAGE/"
  ( umask 077; genisoimage -quiet -J -r -V SQLAG -o "$iso" "$STAGE" )

  # BIOS boot on purpose: with an empty disk the Windows ISO starts without the UEFI
  # "press any key" prompt, and later boots find the disk first.
  qm create "$TEMPLATE_ID" --name ws-sqlag-template --tags "$TAG" --ostype win11 --machine q35 --bios seabios \
    --cpu "$CPU_TYPE" --cores 4 --memory 8192 --balloon 0 --localtime 0 --onboot 0 --agent enabled=1 \
    --scsihw virtio-scsi-single --scsi0 "$STORAGE:${WIN_DISK_GB}$(disk_fmt),discard=on,iothread=1,ssd=1" \
    --net0 "virtio,bridge=$PUBLIC_BRIDGE" --vga std \
    --ide2 "$ISO_STORAGE:iso/$WIN_ISO,media=cdrom" --sata0 "$ISO_STORAGE:iso/$VIRTIO_ISO,media=cdrom" \
    --sata1 "$ISO_STORAGE:iso/$answer,media=cdrom" --boot 'order=scsi0;ide2' >/dev/null
  qm start "$TEMPLATE_ID"
  log "Windows kuruluyor (VM $TEMPLATE_ID). Ekranı Proxmox konsolundan izleyebilirsiniz; VM kendini kapatınca devam edilecek."
  local end=$(( SECONDS + 5400 ))
  until vm_stopped "$TEMPLATE_ID"; do
    [ $SECONDS -lt $end ] || die "Template 90 dakikada bitmedi; VM $TEMPLATE_ID konsoluna bakın."
    # rc is written only when the build failed or sysprep returned an error.
    case "$(gps "$TEMPLATE_ID" 15 'Get-Content C:\sqlag\template-build.rc -ErrorAction SilentlyContinue' 2>/dev/null || true)" in
      ''|0) ;;
      *) gps "$TEMPLATE_ID" 30 'Get-Content C:\sqlag\template-build.log -Tail 30' || true
         die "Template hazırlığı başarısız; VM $TEMPLATE_ID açık bırakıldı." ;;
    esac
    sleep 15
  done
  qm set "$TEMPLATE_ID" --delete ide2,sata0,sata1 --boot order=scsi0 >/dev/null
  qm template "$TEMPLATE_ID" >/dev/null
  log "Template $TEMPLATE_ID hazır."
}

# --- create ----------------------------------------------------------------------
# ARP decides, because Windows drops ping by default. Old entries (destroyed VMs) go first.
ip_free() {
  ip neigh flush to "$1" dev "$PUBLIC_BRIDGE" 2>/dev/null || true
  if ping -c1 -W1 "$1" >/dev/null 2>&1; then return 1; fi
  [[ $(ip neigh show "$1" dev "$PUBLIC_BRIDGE") != *lladdr* ]]
}

cmd_create() {
  vm_exists "$TEMPLATE_ID" && qm config "$TEMPLATE_ID" | grep '^template: 1' >/dev/null || die "Template yok; önce 'template' çalıştırın."
  local r id a
  for r in "${ROLES[@]}"; do check_owner "$(role_id "$r")"; done
  if ! vm_exists "$DC_ID" && ! vm_exists "$NODE1_ID" && ! vm_exists "$NODE2_ID"; then
    for a in "$DC_IP" "$NODE1_IP" "$NODE2_IP" "$CLUSTER_IP" "$LISTENER_IP"; do
      ip_free "$a" || die "$a kullanımda; $(basename "$LAB_ENV_FILE") içinde boş bir blok seçin."
    done
  fi
  for r in "${ROLES[@]}"; do
    id=$(role_id "$r")
    if vm_exists "$id"; then log "$r ($id) zaten var, atlanıyor."; continue; fi
    log "$r ($id) oluşturuluyor: $(role_host "$r") $(role_ip "$r")"
    qm clone "$TEMPLATE_ID" "$id" --name "$(role_host "$r")" --full 1 --storage "$STORAGE" >/dev/null
    if [ "$r" = dc ]; then
      qm set "$id" --memory "$DC_MEM" --cores "$DC_CORES" --tags "$TAG" --startup order=1,up=90 >/dev/null
    else
      qm set "$id" --memory "$NODE_MEM" --cores "$NODE_CORES" --tags "$TAG" --startup order=2 \
        --scsi1 "$STORAGE:${DATA_DISK_GB}$(disk_fmt),discard=on,iothread=1,ssd=1" \
        --ide2 "$ISO_STORAGE:iso/$SQL_ISO,media=cdrom" >/dev/null
    fi
  done
  log "VM'ler oluşturuldu (kapalı)."
}

# --- provision -------------------------------------------------------------------
guest_config() {   # values are validated, so single quotes are enough
  local r=$1 fw; fw=$(printf "'%s'," $DNS_FORWARDERS)
  cat <<EOS
\$Cfg = @{
  Role='$r'; Hostname='$(role_host "$r")'; Ip='$(role_ip "$r")'; Prefix=$PUBLIC_PREFIX; Netmask='$PUBLIC_NETMASK'
  Gateway='$PUBLIC_GW'; Forwarders=@(${fw%,}); DcIp='$DC_IP'; DcHost='$DC_HOSTNAME'
  Domain='$DOMAIN_NAME'; Netbios='$DOMAIN_NETBIOS'; Node1='$NODE1_HOSTNAME'; Node2='$NODE2_HOSTNAME'
  Cluster='$CLUSTER_NAME'; ClusterIp='$CLUSTER_IP'; Listener='$LISTENER_NAME'; ListenerIp='$LISTENER_IP'
  Ag='$AG_NAME'; Database='$AG_DATABASE'; SqlFeatures='$SQL_FEATURES'; SqlMaxMemory=$SQL_MAX_MEMORY_MB
  SvcUser='$SQL_SERVICE_USER'; MonLogin='$MONITOR_LOGIN'; MonSid='$MONITOR_SID'
  AdminPassword='$ADMIN_PASSWORD'; SvcPassword='$SVC_PASSWORD'; SaPassword='$SA_PASSWORD'; MonPassword='$MONITOR_PASSWORD'
}
EOS
}

boot_role() {   # start, wait for Windows, send the scripts
  local r=$1 id f; id=$(role_id "$r")
  vm_exists "$id" || die "VM $id ($r) yok; önce 'create' çalıştırın."
  if ! vm_running "$id"; then log "$r ($id) başlatılıyor"; qm start "$id" >/dev/null; fi
  wait_for 30 "$r: Windows ilk açılışı tamamlanmadı" setup_done "$id"
  # C:\sqlag holds the lab passwords while provisioning: administrators and SYSTEM only.
  gps "$id" 30 'New-Item -ItemType Directory -Force C:\sqlag\steps | Out-Null; icacls C:\sqlag /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" | Out-Null; exit $LASTEXITCODE' \
    || die "$r: C:\\sqlag hazırlanamadı."
  for f in common.ps1 Run-Step.ps1 Start-Step.ps1; do gput "$id" "C:\\sqlag\\$f" < "$SCRIPT_DIR/guest/$f"; done
  for f in "$SCRIPT_DIR"/guest/steps/*.ps1; do gput "$id" "C:\\sqlag\\steps\\$(basename "$f")" < "$f"; done
  guest_config "$r" | gput "$id" 'C:\sqlag\config.ps1'
}

step() {   # role step [admin]
  local r=$1 s=$2 sw="" id out rc="" n=0 end lost=0 idle=0
  id=$(role_id "$r"); [ "${3:-}" = admin ] && sw=-DomainAdmin
  if [ "$(gps "$id" 30 "Test-Path C:\\sqlag\\state\\$s.done" || true)" = True ]; then log "$r/$s zaten tamam."; return; fi
  log "$r/$s başlıyor"
  # After a DC promotion or join the first logons can fail for a short while.
  wait_for 10 "$r/$s başlatılamadı" start_step "$id" "$s" "$sw"
  end=$(( SECONDS + 7200 ))
  while [ -z "$rc" ]; do
    [ $SECONDS -lt $end ] || die "$r/$s 2 saatte bitmedi."
    sleep 5
    # rc is read before the log: once it exists the log is complete.
    if ! out=$(gps "$id" 30 "\$s='C:\\sqlag\\state\\$s'; \$rc=Get-Content \"\$s.rc\" -ErrorAction SilentlyContinue; \$st=(Get-ScheduledTask 'sqlag-$s' -ErrorAction SilentlyContinue).State; \"#\$rc#\$st\"; Get-Content \"\$s.log\" -ErrorAction SilentlyContinue | Select-Object -Skip $n; exit 0"); then
      lost=$((lost + 1)); [ $lost -lt 60 ] || die "$r/$s: guest agent cevap vermiyor."; continue
    fi
    lost=0
    rc=$(sed -n '1s/^#\([^#]*\)#.*/\1/p' <<<"$out")
    # Ready without a result = the task died (VM reset, or the logon was refused).
    if [ -z "$rc" ] && [[ $out == '##Ready'* ]]; then
      idle=$(( idle + 1 )); [ $idle -lt 6 ] || die "$r/$s: görev sonuç bırakmadan durdu; 'provision' tekrar çalıştırılabilir."
    else idle=0; fi
    out=$(sed 1d <<<"$out")
    if [ -n "$out" ]; then n=$((n + $(wc -l <<<"$out"))); sed "s|^|    $r/$s: |" <<<"$out"; fi
  done
  case $rc in
    0) ;;
    3010) log "$r/$s: yeniden başlatılıyor"; reboot_vm "$id" ;;
    *) die "$r/$s başarısız (kod $rc). Düzeltip 'provision' komutunu tekrar çalıştırın." ;;
  esac
  gps "$id" 30 "Unregister-ScheduledTask 'sqlag-$s' -Confirm:\$false; Set-Content C:\\sqlag\\state\\$s.done ok" || die "$r/$s işaretlenemedi."
  log "$r/$s tamam"
}
start_step() { gps "$1" 60 "C:\\sqlag\\Start-Step.ps1 -Step $2 $3" 2>/dev/null | grep -E '^(started|already running)$' >/dev/null; }

parallel() {   # function, runs it for node1 and node2 and fails if either fails
  local p1 p2 rc=0
  "$1" node1 & p1=$!
  "$1" node2 & p2=$!
  wait $p1 || rc=1
  wait $p2 || rc=1
  [ $rc = 0 ] || die "node1/node2 adımlarından biri başarısız (yukarıdaki ilk HATA satırına bakın)."
}
node_install() {
  boot_role "$1"; step "$1" base; step "$1" node-join; step "$1" node-sql admin
  qm set "$(role_id "$1")" --ide2 none,media=cdrom >/dev/null    # ISO no longer needed
}
node_hadr() { step "$1" node-hadr admin; }

cmd_provision() {
  load_secrets
  boot_role dc; step dc base; step dc dc-forest; step dc dc-config
  parallel node_install
  step node1 cluster admin
  step dc dc-witness
  step node1 quorum admin
  parallel node_hadr
  step node1 ag admin
  local r
  for r in "${ROLES[@]}"; do gps "$(role_id "$r")" 30 'Remove-Item C:\sqlag\config.ps1' || warn "$r: C:\\sqlag\\config.ps1 silinemedi (parola içerir)."; done
  log "Kurulum tamam. Parolalar: $SECRETS_FILE"
  cmd_status
}

# --- operations --------------------------------------------------------------------
ag_query() {   # first node that answers: one line per replica
  local r id
  for r in node1 node2; do
    id=$(role_id "$r"); vm_running "$id" || continue
    gps "$id" 40 "$1" 2>/dev/null && return 0
  done
  return 1
}
# Runs as SYSTEM, which node-hadr granted VIEW SERVER STATE and ALTER ANY AVAILABILITY GROUP.
PS_STATUS=$(cat <<'EOS'
. C:\sqlag\common.ps1
$rows = @(Invoke-Sql "SELECT r.replica_server_name AS replica, rs.role_desc AS role, rs.connected_state_desc AS connected,
  rs.synchronization_health_desc AS health, d.synchronization_state_desc AS db_state, d.is_suspended AS susp,
  d.log_send_queue_size AS send_kb, d.redo_queue_size AS redo_kb
  FROM sys.availability_replicas r
  JOIN sys.dm_hadr_availability_replica_states rs ON rs.replica_id = r.replica_id
  LEFT JOIN sys.dm_hadr_database_replica_states d ON d.replica_id = r.replica_id ORDER BY 1")
if (-not ($rows | Where-Object role -eq 'PRIMARY') -and -not $env:SQLAG_ANY) { exit 3 }
$rows | Format-Table replica, role, connected, health, db_state, susp, send_kb, redo_kb -AutoSize | Out-String -Width 160
Get-Service ClusSvc | ForEach-Object { "cluster service: $($_.Status)" }
Import-Module FailoverClusters
Get-ClusterNode | ForEach-Object { "cluster node $($_.Name): $($_.State)" }
Get-ClusterResource | ForEach-Object { "resource $($_.Name): $($_.State) on $($_.OwnerNode)" }
exit 0
EOS
)

cmd_status() {
  local r id st
  printf '%-7s %-6s %-15s %-16s %s\n' ROL VMID HOSTNAME IP DURUM
  for r in "${ROLES[@]}"; do
    id=$(role_id "$r"); st=$(qm status "$id" 2>/dev/null | awk '{print $2}') || true
    if [ "$st" = running ] && qm config "$id" | grep '^net0:.*link_down=1' >/dev/null; then st="running, ağ kesik"; fi
    printf '%-7s %-6s %-15s %-16s %s\n' "$r" "$id" "$(role_host "$r")" "$(role_ip "$r")" "${st:-yok}"
  done
  # The primary sees all replicas; a secondary only sees itself.
  ag_query "$PS_STATUS" || ag_query "\$env:SQLAG_ANY=1; $PS_STATUS" || echo "Availability group bilgisi alınamadı (kurulmamış ya da SQL Server kapalı)."
  echo "Listener: $LISTENER_NAME.$DOMAIN_NAME / $LISTENER_IP,1433"
}

cmd_failover() {
  local r out
  for r in node1 node2; do
    vm_running "$(role_id "$r")" || die "$r çalışmıyor; planlı failover iki node da açıkken yapılır."
  done
  for r in node1 node2; do
    out=$(gps "$(role_id "$r")" 120 ". C:\\sqlag\\common.ps1
\$s = Invoke-Sql \"SELECT role_desc AS r, synchronization_health_desc AS h FROM sys.dm_hadr_availability_replica_states WHERE is_local = 1\"
if (\$s.r -ne 'SECONDARY') { 'skip'; return }
try { Invoke-Sql 'ALTER AVAILABILITY GROUP [$AG_NAME] FAILOVER'; 'done' } catch { \"error: \$_\" }") || die "$r: sorgu çalışmadı."
    case $out in
      *skip*) continue ;;
      *done*) log "Yeni primary: $(role_host "$r")"; sleep 10; cmd_status; return ;;
      *) die "$r: $out" ;;
    esac
  done
  die "Secondary bulunamadı."
}

cmd_link() {
  local id cur
  case ${1:-} in up|down) ;; *) usage; exit 1 ;; esac
  case ${2:-} in node1|node2) ;; *) usage; exit 1 ;; esac
  id=$(role_id "$2"); check_owner "$id"
  cur=$(qm config "$id" | sed -n 's/^net0: //p' | sed 's/,link_down=[01]//')
  [ -n "$cur" ] || die "VM $id yok."
  [ "$1" = up ] || cur="$cur,link_down=1"
  qm set "$id" --net0 "$cur" >/dev/null
  log "$2 ağ bağlantısı: $1"
}

cmd_start() {
  local r id
  for r in "${ROLES[@]}"; do id=$(role_id "$r"); check_owner "$id"; vm_running "$id" || qm start "$id" >/dev/null
    log "$r başlatıldı"
    # The nodes need the domain controller for logon and DNS.
    [ "$r" != dc ] || wait_for 15 "dc açılmadı" dc_ready
  done
}
dc_ready() { gps "$DC_ID" 30 'try { Get-ADDomain -Server localhost | Out-Null; exit 0 } catch { exit 1 }' >/dev/null 2>&1; }
cmd_stop() {
  local r id
  for r in node2 node1 dc; do id=$(role_id "$r"); check_owner "$id"
    if vm_running "$id"; then log "$r kapatılıyor"; qm shutdown "$id" --timeout 300 >/dev/null || die "$r kapanmadı."; fi
  done
}

cmd_destroy() {
  local ids=("$NODE2_ID" "$NODE1_ID" "$DC_ID") id ans
  [ "${1:-}" != --all ] || ids+=("$TEMPLATE_ID")
  for id in "${ids[@]}"; do check_owner "$id"; done
  echo "Diskleriyle birlikte silinecek VM'ler:"
  for id in "${ids[@]}"; do ! vm_exists "$id" || echo "  $id $(qm config "$id" | sed -n 's/^name: //p')"; done
  read -r -p "Devam etmek için 'yes' yazın: " ans; [ "$ans" = yes ] || die "iptal edildi."
  for id in "${ids[@]}"; do
    vm_exists "$id" || continue
    if vm_running "$id"; then qm stop "$id" >/dev/null; fi
    qm destroy "$id" --purge 1 >/dev/null
    log "VM $id silindi."
  done
  log "ISO'lar ve $SECRETS_FILE duruyor."
}

# -----------------------------------------------------------------------------
cmd=$1; shift
require_host
log "Ortam: $(basename "$LAB_ENV_FILE") (host: $(hostname -s))"
[ "$cmd" = prep ] || [ "$cmd" = up ] || check_env_matches_host
case $cmd in
  template|create|provision|up)
    mkdir -p "$LOG_DIR"
    exec > >(tee -a "$LOG_DIR/$cmd.log") 2>&1 ;;
esac
if [ "$cmd" = up ]; then cmd_prep "$@"; cmd_template; cmd_create; cmd_provision
else "cmd_$cmd" "$@"; fi

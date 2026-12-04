#!/usr/bin/env bash
# =============================================================================
# ol9_19 RAC + Data Guard lab directly on Proxmox VE (no Vagrant, no nesting).
#
# The VMs replace the Vagrant boxes, and the original provisioning scripts under
# ../dns ../node1 ../node2 ../standby ../shared_scripts run UNCHANGED. The script
# rebuilds the environment the Vagrant boxes gave them:
#   /vagrant_config, /vagrant_scripts, /vagrant, /vagrant_software, a "vagrant"
#   user, root password login, a /u01 disk and five shared ASM disks.
# The only edits are applied to a copy at push time: install.env public IP plan
# and NIC detection, dnsmasq interface name, and overrides/ (disks found by
# serial number instead of sdX order; HugePages sizing). Details in README.tr.md.
#
# Run on the Proxmox host as root. LAB_ENV selects the environment file
# (minipc -> lab.env.minipc, cloud -> lab.env.cloud, or a path):
#   LAB_ENV=minipc ./proxmox-rac.sh prep [--apply-network]
#   LAB_ENV=minipc ./proxmox-rac.sh template
#   LAB_ENV=minipc ./proxmox-rac.sh create
#   LAB_ENV=minipc ./proxmox-rac.sh provision [all|dns|node2|node1|standby]
#   LAB_ENV=minipc ./proxmox-rac.sh hugepages      (also run by "provision all")
#   LAB_ENV=minipc ./proxmox-rac.sh status
#   LAB_ENV=minipc ./proxmox-rac.sh destroy [--all]
# =============================================================================
set -eo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(dirname "$SCRIPT_DIR")

# --- Environment file: LAB_ENV=minipc | cloud | <file name> | <path> ----------
if [ -z "${LAB_ENV:-}" ]; then
  echo "HATA: LAB_ENV verilmedi. Örnek: LAB_ENV=minipc $0 status" >&2
  echo "Mevcut ortamlar: $(cd "$SCRIPT_DIR" && ls lab.env.* 2>/dev/null | sed 's/^lab\.env\.//' | tr '\n' ' ')" >&2
  exit 1
fi
case $LAB_ENV in
  /*) LAB_ENV_FILE=$LAB_ENV ;;
  */*) LAB_ENV_FILE=$(cd "$(dirname "$LAB_ENV")" && pwd)/$(basename "$LAB_ENV") ;;
  *) if [ -f "$SCRIPT_DIR/$LAB_ENV" ]; then LAB_ENV_FILE=$SCRIPT_DIR/$LAB_ENV
     else LAB_ENV_FILE=$SCRIPT_DIR/lab.env.$LAB_ENV; fi ;;
esac
[ -f "$LAB_ENV_FILE" ] || { echo "HATA: ortam dosyası yok: $LAB_ENV_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LAB_ENV_FILE"
# Hostnames, private IPs, passwords and software file names. (Its NET_DEVICE
# lines also run here; harmless on the host, but their grep may return 1, so
# source it with errexit/pipefail off.)
set +eo pipefail
. "$REPO_DIR/config/install.env"
set -eo pipefail

SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=60 -o ServerAliveCountMax=10)

ASM_SLOTS=(2 3 4 5 6)
ASM_SERIALS=(ASMCRS1 ASMCRS2 ASMCRS3 ASMDATA1 ASMRECO1)
ROLES_ORDER=(dns node2 node1 standby)       # same order as the Vagrant README

log()  { echo "[$(date '+%F %T')] $*"; }
warn() { echo "[$(date '+%F %T')] UYARI: $*" >&2; }
die()  { echo "[$(date '+%F %T')] HATA: $*" >&2; exit 1; }

asm_size() { case $1 in ASMCRS*) echo "$ASM_CRS_GB";; ASMDATA*) echo "$ASM_DATA_GB";; ASMRECO*) echo "$ASM_RECO_GB";; esac; }

role_id()   { case $1 in dns) echo "$DNS_ID";; node1) echo "$RAC1_ID";; node2) echo "$RAC2_ID";; standby) echo "$SB_ID";; *) die "bilinmeyen rol: $1";; esac; }
role_host() { case $1 in dns) echo "ol9-19-dns";; node1) echo "$NODE1_HOSTNAME";; node2) echo "$NODE2_HOSTNAME";; standby) echo "$STANDBY_HOSTNAME";; esac; }
role_ip()   { case $1 in dns) echo "$LAB_DNS_IP";; node1) echo "$LAB_NODE1_IP";; node2) echo "$LAB_NODE2_IP";; standby) echo "$LAB_STANDBY_IP";; esac; }
role_priv() { case $1 in node1) echo "$NODE1_PRIV_IP";; node2) echo "$NODE2_PRIV_IP";; esac; }
role_mem()  { case $1 in dns) echo "$DNS_MEM";; node1|node2) echo "$RAC_MEM";; standby) echo "$SB_MEM";; esac; }
role_cores(){ case $1 in dns) echo "$DNS_CORES";; node1|node2) echo "$RAC_CORES";; standby) echo "$SB_CORES";; esac; }
role_u01()  { case $1 in node1|node2) echo "$RAC_U01_GB";; standby) echo "$SB_U01_GB";; *) echo "";; esac; }
# Software each role unzips from /vagrant_software (used in copy mode).
role_soft() { case $1 in node1) echo "$GRID_SOFTWARE $DB_SOFTWARE $OPATCH_FILE $PATCH_FILE";;
                         node2) echo "$PATCH_FILE";;
                         standby) echo "$DB_SOFTWARE $OPATCH_FILE $PATCH_FILE";; *) echo "";; esac; }
is_rac()    { [ "$1" = node1 ] || [ "$1" = node2 ]; }

vm_exists() { qm status "$1" >/dev/null 2>&1; }
rssh()      { local ip=$1; shift; ssh "${SSH_OPTS[@]}" "vagrant@$ip" "$@"; }

# Shared disks must be raw: two writers on a qcow2 would corrupt its metadata.
raw_opt() {
  local t; t=$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR==2{print $2}')
  case $t in dir|nfs|cifs|glusterfs|cephfs|btrfs) echo ",format=raw";; *) echo "";; esac
}

require_host() {
  [ "$(id -u)" = 0 ] || die "root olarak çalıştırın."
  command -v qm >/dev/null || die "qm bulunamadı; bu script Proxmox host'u üzerinde çalışır."
  log "Ortam: $(basename "$LAB_ENV_FILE") (host: $(hostname -s))"
}

# Guard against running one environment's file on the other host (e.g. a
# "destroy" meant for the minipc fired on the cloud server): the gateway in the
# env file must be an address of PUBLIC_BRIDGE on this host.
check_env_matches_host() {
  ip -4 -o addr show dev "$PUBLIC_BRIDGE" 2>/dev/null | grep -q "inet ${PUBLIC_GW}/" \
    || die "$(basename "$LAB_ENV_FILE") bu host'a ait görünmüyor: $PUBLIC_BRIDGE üzerinde $PUBLIC_GW yok."
}

# -----------------------------------------------------------------------------
cmd_prep() {
  require_host
  local apply_net=0; [ "${1:-}" = "--apply-network" ] && apply_net=1

  # --- Public bridge (NAT behind PUBLIC_NAT_UPLINK) --------------------------
  if ! ip link show "$PUBLIC_BRIDGE" >/dev/null 2>&1; then
    [ -n "${PUBLIC_NAT_UPLINK:-}" ] || die "public bridge $PUBLIC_BRIDGE yok ve PUBLIC_NAT_UPLINK tanımlı değil."
    local pstanza
    pstanza=$(cat <<EOF

# ol9_19 lab public network (NAT behind ${PUBLIC_NAT_UPLINK})
auto ${PUBLIC_BRIDGE}
iface ${PUBLIC_BRIDGE} inet static
	address ${PUBLIC_GW}/${PUBLIC_PREFIX}
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	post-up   echo 1 > /proc/sys/net/ipv4/ip_forward
	post-up   iptables -t nat -A POSTROUTING -s ${LAB_PUBLIC_SUBNET}/${PUBLIC_PREFIX} -o ${PUBLIC_NAT_UPLINK} -j MASQUERADE
	post-down iptables -t nat -D POSTROUTING -s ${LAB_PUBLIC_SUBNET}/${PUBLIC_PREFIX} -o ${PUBLIC_NAT_UPLINK} -j MASQUERADE
EOF
)
    if [ $apply_net = 1 ]; then
      grep -q "iface ${PUBLIC_BRIDGE} " /etc/network/interfaces || printf '%s\n' "$pstanza" >> /etc/network/interfaces
      ifup "$PUBLIC_BRIDGE"
      log "$PUBLIC_BRIDGE oluşturuldu (NAT -> $PUBLIC_NAT_UPLINK)."
    else
      echo "Public bridge ($PUBLIC_BRIDGE) yok. /etc/network/interfaces dosyasına şunu ekleyin:"
      echo "$pstanza"
      echo
      echo "ve 'ifup $PUBLIC_BRIDGE' çalıştırın, ya da: LAB_ENV=$LAB_ENV $0 prep --apply-network"
      exit 1
    fi
  fi
  check_env_matches_host
  pvesm status --storage "$STORAGE" >/dev/null 2>&1 || die "storage $STORAGE yok."

  # --- Private interconnect bridge -------------------------------------------
  local stanza
  stanza=$(cat <<EOF

# ol9_19 RAC private interconnect (no physical port; host-internal only)
auto ${PRIVATE_BRIDGE}
iface ${PRIVATE_BRIDGE} inet manual
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	bridge-mcsnoop 0
	mtu ${PRIVATE_MTU}
EOF
)
  if ! ip link show "$PRIVATE_BRIDGE" >/dev/null 2>&1; then
    if [ $apply_net = 1 ]; then
      grep -q "iface ${PRIVATE_BRIDGE} " /etc/network/interfaces || printf '%s\n' "$stanza" >> /etc/network/interfaces
      ifup "$PRIVATE_BRIDGE"        # brings up only this bridge; vmbr0/vmbr1 are untouched
      log "$PRIVATE_BRIDGE oluşturuldu."
    else
      echo "Interconnect bridge'i ($PRIVATE_BRIDGE) yok. /etc/network/interfaces dosyasına şunu ekleyin:"
      echo "$stanza"
      echo
      echo "ve 'ifup $PRIVATE_BRIDGE' çalıştırın, ya da: LAB_ENV=$LAB_ENV $0 prep --apply-network"
      exit 1
    fi
  fi
  # HAIP/CSS use multicast; bridge multicast snooping drops it intermittently.
  echo 0 > "/sys/class/net/${PRIVATE_BRIDGE}/bridge/multicast_snooping"
  grep -A8 "iface ${PRIVATE_BRIDGE} " /etc/network/interfaces | grep -q 'bridge-mcsnoop 0' \
    || warn "$PRIVATE_BRIDGE tanımına 'bridge-mcsnoop 0' ekleyin; şu an yalnızca çalışma anında kapatıldı."

  # --- SSH key used to reach the VMs (cloud-init user "vagrant") -------------
  if [ ! -f "$SSH_KEY" ]; then
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "ol9_19_lab" >/dev/null
    log "SSH anahtarı üretildi: $SSH_KEY"
  fi

  # --- OL9 cloud image --------------------------------------------------------
  if [ ! -f "$OL9_IMAGE" ]; then
    log "OL9 KVM imajı indiriliyor: $OL9_IMAGE_URL"
    mkdir -p "$(dirname "$OL9_IMAGE")"
    wget -q --show-progress -O "$OL9_IMAGE.part" "$OL9_IMAGE_URL" && mv "$OL9_IMAGE.part" "$OL9_IMAGE"
  fi

  # --- Installation media -----------------------------------------------------
  mkdir -p "$SOFTWARE_HOST_DIR"
  local f missing=0
  for f in "$GRID_SOFTWARE" "$DB_SOFTWARE" "$OPATCH_FILE" "$PATCH_FILE"; do
    [ -f "$SOFTWARE_HOST_DIR/$f" ] || { warn "eksik: $SOFTWARE_HOST_DIR/$f"; missing=1; continue; }
    # The guests unzip as oracle (uid 54321) over NFS, so root-only files
    # (e.g. 0600 after an scp) fail with "Permission denied".
    if [ -z "$(find "$SOFTWARE_HOST_DIR/$f" -perm -o=r)" ]; then
      chmod a+r "$SOFTWARE_HOST_DIR/$f"; log "okuma izni verildi: $f"
    fi
  done
  chmod a+rx "$SOFTWARE_HOST_DIR"
  if [ $missing = 0 ]; then log "Kurulum dosyaları tamam ($SOFTWARE_HOST_DIR)."
  else warn "Eksik dosyalar tamamlanmadan node1/node2/standby için 'provision' başlamaz. Farklı bir RU kullanıyorsanız config/install.env içindeki blok ona göre seçilmeli."; fi

  if [ "$SOFTWARE_MODE" = nfs ]; then
    dpkg -s nfs-kernel-server >/dev/null 2>&1 || apt-get install -y nfs-kernel-server
    mkdir -p /etc/exports.d
    echo "${SOFTWARE_HOST_DIR} ${LAB_PUBLIC_SUBNET}/${PUBLIC_PREFIX}(ro,no_subtree_check,no_root_squash)" \
      > /etc/exports.d/ol9_19.exports
    exportfs -ra
    log "NFS export: ${SOFTWARE_HOST_DIR} -> ${LAB_PUBLIC_SUBNET}/${PUBLIC_PREFIX} (ro)"
  fi

  mkdir -p "$LOG_DIR"

  # --- Memory sanity check ----------------------------------------------------
  local need avail
  need=$(( (DNS_MEM + 2*RAC_MEM + SB_MEM) / 1024 ))
  avail=$(awk '/MemAvailable/ {printf "%d", $2/1024/1024}' /proc/meminfo)
  [ "$avail" -ge "$need" ] || warn "Dört VM için ~${need} GB RAM gerekiyor, şu an kullanılabilir: ${avail} GB."
  log "prep tamam."
}

# -----------------------------------------------------------------------------
cmd_template() {
  require_host; check_env_matches_host
  if vm_exists "$TEMPLATE_ID"; then log "Template $TEMPLATE_ID zaten var."; return; fi
  [ -f "$OL9_IMAGE" ] || die "$OL9_IMAGE yok; önce 'prep' çalıştırın."

  qm create "$TEMPLATE_ID" --name ol9-cloud-template --ostype l26 --memory 2048 --cores 2 \
    --cpu host --scsihw virtio-scsi-pci --net0 "virtio,bridge=$PUBLIC_BRIDGE" \
    --serial0 socket --vga serial0 --agent enabled=1
  qm disk import "$TEMPLATE_ID" "$OL9_IMAGE" "$STORAGE" >/dev/null 2>&1 \
    || qm importdisk "$TEMPLATE_ID" "$OL9_IMAGE" "$STORAGE" >/dev/null
  local vol; vol=$(qm config "$TEMPLATE_ID" | awk '/^unused0:/ {print $2}')
  [ -n "$vol" ] || die "imaj import edilemedi."
  qm set "$TEMPLATE_ID" --scsi0 "$vol,discard=on" --boot order=scsi0 --ide2 "$STORAGE:cloudinit"
  qm template "$TEMPLATE_ID"
  log "Template $TEMPLATE_ID hazır."
}

# -----------------------------------------------------------------------------
create_shared_disks() {
  if vm_exists "$SHARED_OWNER_ID"; then log "Paylaşımlı disk sahibi VM $SHARED_OWNER_ID zaten var."; return; fi
  local i raw; raw=$(raw_opt)
  qm create "$SHARED_OWNER_ID" --name ol9-19-asm-shared --scsihw virtio-scsi-pci --memory 128 --onboot 0 \
    --description "ol9_19 RAC paylaşımlı ASM diskleri. ASLA BAŞLATMAYIN. ${RAC1_ID}/${RAC2_ID} varken silmeyin."
  for i in "${!ASM_SLOTS[@]}"; do
    qm set "$SHARED_OWNER_ID" --scsi"${ASM_SLOTS[$i]}" \
      "${STORAGE}:$(asm_size "${ASM_SERIALS[$i]}")${raw},cache=none,aio=native,serial=${ASM_SERIALS[$i]},backup=0"
  done
  qm set "$SHARED_OWNER_ID" --protection 1     # blocks accidental "qm destroy" of the owner
  log "ASM diskleri oluşturuldu (sahip VM $SHARED_OWNER_ID)."
}

# VMs created by the first version had no serial on the /u01 disk; add it.
ensure_u01_serial() {
  local id=$1 cur
  cur=$(qm config "$id" | sed -n 's/^scsi1: //p')
  [ -n "$cur" ] || return 0
  case $cur in *serial=*) return 0 ;; esac
  qm status "$id" | grep -q running && die "VM $id çalışıyor; u01 diskine seri numarası eklemek için önce kapatın: qm stop $id"
  qm set "$id" --scsi1 "${cur},serial=U01" >/dev/null
  log "VM $id: u01 diskine serial=U01 eklendi."
}

shared_vol() {   # volume id of shared slot N on the owner VM
  qm config "$SHARED_OWNER_ID" | sed -n "s/^scsi$1: \([^,]*\),.*/\1/p"
}

create_vm() {
  local r=$1 id name ip mem cores u01 priv
  id=$(role_id "$r"); name=$(role_host "$r"); ip=$(role_ip "$r")
  mem=$(role_mem "$r"); cores=$(role_cores "$r"); u01=$(role_u01 "$r"); priv=$(role_priv "$r")

  if vm_exists "$id"; then
    log "$name ($id) zaten var, atlanıyor."
    if [ -n "$u01" ]; then ensure_u01_serial "$id"; fi
    return 0
  fi
  log "$name ($id) oluşturuluyor: $ip"
  qm clone "$TEMPLATE_ID" "$id" --name "$name" --full 1 --storage "$STORAGE" >/dev/null
  qm set "$id" --memory "$mem" --balloon 0 --cores "$cores" --cpu host --onboot 0 \
    --ciuser vagrant --sshkeys "${SSH_KEY}.pub" \
    --searchdomain "$DOMAIN_NAME" --nameserver "$BOOT_NAMESERVER" \
    --ipconfig0 "ip=${ip}/${PUBLIC_PREFIX},gw=${PUBLIC_GW}" >/dev/null
  qm set "$id" --ciupgrade 0 >/dev/null 2>&1 || true      # PVE >= 8.1

  # /u01 disk. The guest finds it by serial (overrides/shared_scripts), not as sdb.
  [ -n "$u01" ] && qm set "$id" --scsi1 "${STORAGE}:${u01},discard=on,serial=U01" >/dev/null

  if is_rac "$r"; then
    qm set "$id" --net1 "virtio,bridge=${PRIVATE_BRIDGE},mtu=${PRIVATE_MTU}" \
                 --ipconfig1 "ip=${priv}/24" >/dev/null
    # Shared ASM disks. sdX names are NOT stable (async SCSI probing), so every
    # disk carries a fixed serial and the guest scripts resolve them by serial.
    local i slot vol spec
    for i in "${!ASM_SLOTS[@]}"; do
      slot=${ASM_SLOTS[$i]}; vol=$(shared_vol "$slot")
      [ -n "$vol" ] || die "paylaşımlı disk scsi$slot bulunamadı (VM $SHARED_OWNER_ID)."
      spec="${vol},cache=none,aio=native,serial=${ASM_SERIALS[$i]},backup=0"
      qm set "$id" --scsi"$slot" "$spec" >/dev/null 2>&1 \
        || echo "scsi${slot}: ${spec}" >> "/etc/pve/qemu-server/${id}.conf"
    done
  fi
}

cmd_create() {
  require_host; check_env_matches_host
  vm_exists "$TEMPLATE_ID" || die "Template yok; önce 'template' çalıştırın."
  [ -f "${SSH_KEY}.pub" ] || die "SSH anahtarı yok; önce 'prep' çalıştırın."
  create_shared_disks
  local r; for r in "${ROLES_ORDER[@]}"; do create_vm "$r"; done
  log "VM'ler oluşturuldu (kapalı). Sırada: LAB_ENV=$LAB_ENV $0 provision"
}

# -----------------------------------------------------------------------------
build_stage() {   # copy of the repo with the Proxmox-specific overrides applied
  STAGE=$(mktemp -d /tmp/ol9_19-stage.XXXX)
  chmod 755 "$STAGE"
  tar -C "$REPO_DIR" --exclude=./software --exclude=./proxmox --exclude='*.vdi' --exclude=./.vagrant -cf - . \
    | tar -C "$STAGE" -xf -

  cat >> "$STAGE/config/install.env" <<EOF

# ---- Proxmox overrides (added by proxmox/proxmox-rac.sh) ----------------------
# Public network moved from the VirtualBox host-only 192.168.56.0/24 to ${PUBLIC_BRIDGE}.
export PUBLIC_SUBNET=${LAB_PUBLIC_SUBNET}
export DNS_PUBLIC_IP=${LAB_DNS_IP}
export NODE1_PUBLIC_IP=${LAB_NODE1_IP}
export NODE2_PUBLIC_IP=${LAB_NODE2_IP}
export NODE1_VIP_IP=${LAB_NODE1_VIP}
export NODE2_VIP_IP=${LAB_NODE2_VIP}
export SCAN_IP_1=${LAB_SCAN_IP_1}
export SCAN_IP_2=${LAB_SCAN_IP_2}
export SCAN_IP_3=${LAB_SCAN_IP_3}
export STANDBY_PUBLIC_IP=${LAB_STANDBY_IP}

# Under Vagrant, interface 3 = eth1 (public) and 4 = eth2 (private), behind the NAT
# NIC. The Proxmox VMs have no NAT NIC, so find each interface by its subnet.
_ol9_dev_for_subnet() { ip -4 route show 2>/dev/null | awk -v s="\$1" '\$1==s {for(i=1;i<NF;i++) if(\$i=="dev"){print \$(i+1); exit}}'; }
export NET_DEVICE1=\$(_ol9_dev_for_subnet ${LAB_PUBLIC_SUBNET}/${PUBLIC_PREFIX})
export NET_DEVICE2=\$(_ol9_dev_for_subnet \${PRIVATE_SUBNET}/24)
EOF

  # Serial-based disk handling (prepare_u01_disk.sh, configure_shared_disks.sh).
  cp -a "$SCRIPT_DIR/overrides/." "$STAGE/"

  # dnsmasq listens on a hard-coded eth1; use the detected public interface.
  sed -i 's/interface=eth1|g/interface=${NET_DEVICE1}|g/' "$STAGE/dns/scripts/dnsmasq_setup.sh"
  grep -q 'interface=${NET_DEVICE1}' "$STAGE/dns/scripts/dnsmasq_setup.sh" \
    || die "dnsmasq_setup.sh beklenen satırı içermiyor; override uygulanamadı."
}

bootstrap_script() {   # runs as root inside the VM, before the Vagrant-era scripts
  local r=$1
  cat <<EOF
set -e
# The Vagrant box allowed root/password SSH; node1 and the standby rely on it
# (sshpass + ssh-copy-id). 00-* wins over the cloud image's 50-cloud-init.conf.
cat > /etc/ssh/sshd_config.d/00-ol9-19-lab.conf <<'EOS'
PermitRootLogin yes
PasswordAuthentication yes
EOS
systemctl reload sshd

# The cloud-init RHEL template maps the hostname to 127.0.0.1, which breaks
# Clusterware, and manage_etc_hosts would rewrite /etc/hosts on every boot.
# The network config it wrote stays in NetworkManager.
cat > /etc/hosts <<'EOS'
127.0.0.1   localhost localhost.localdomain localhost4 localhost4.localdomain4
::1         localhost localhost.localdomain localhost6 localhost6.localdomain6
EOS
touch /etc/cloud/cloud-init.disabled

# Vagrant synced folders -> /opt/ol9_19 (pushed by the orchestrator)
mkdir -p /opt/ol9_19 /var/lib/ol9_19
ln -sfn /opt/ol9_19/config         /vagrant_config
ln -sfn /opt/ol9_19/shared_scripts /vagrant_scripts
ln -sfn /opt/ol9_19/${r}           /vagrant
mkdir -p /vagrant_software
EOF
  if [ "$r" != dns ]; then
    cat <<'EOF'
# Packages the oraclebase Vagrant box ships but the OL9 cloud image lacks:
# - libxcrypt-compat: libcrypt.so.1 for the perl inside the 19c home
# - perl (full core modules): the OJVM patch's javavm_refresh make target runs
#   javavm/install/update_javavm_binaries.pl with /usr/bin/perl and needs
#   File::Copy, which the minimal perl-interpreter pulled in by
#   oracle-database-preinstall-19c does not include.
rpm -q libxcrypt-compat perl >/dev/null || dnf install -y -q libxcrypt-compat perl
EOF
  fi
  if [ "$r" != dns ] && [ "$SOFTWARE_MODE" = nfs ]; then
    cat <<EOF
rpm -q nfs-utils >/dev/null || dnf install -y -q nfs-utils
grep -q ' /vagrant_software ' /etc/fstab || \
  echo "${NFS_SERVER_IP}:${SOFTWARE_HOST_DIR} /vagrant_software nfs ro,_netdev,nofail 0 0" >> /etc/fstab
mountpoint -q /vagrant_software || mount /vagrant_software
EOF
  fi
}

verify_disks() {   # every expected serial present exactly once; /u01 disk still empty
  local r=$1 ip=$2 serials="U01"
  is_rac "$r" && serials="$serials ${ASM_SERIALS[*]}"
  rssh "$ip" "bash -s" <<EOF
set -e
. /vagrant_scripts/disk_by_serial.sh
for s in $serials; do
  d=\$(disk_by_serial \$s)
  echo "  \$s -> \$d"
done
u=\$(disk_by_serial U01)
[ "\$(lsblk -no NAME \$u | wc -l)" = 1 ] || { echo "\$u (u01) boş değil (bölüm var)"; exit 1; }
EOF
}

push_software() {   # copy mode only
  local r=$1 ip=$2 f
  rssh "$ip" "sudo chown vagrant /vagrant_software"
  for f in $(role_soft "$r"); do
    [ -f "$SOFTWARE_HOST_DIR/$f" ] || die "eksik: $SOFTWARE_HOST_DIR/$f"
    if rssh "$ip" "[ \"\$(stat -c %s /vagrant_software/$f 2>/dev/null)\" = \"$(stat -c %s "$SOFTWARE_HOST_DIR/$f")\" ]"; then
      continue
    fi
    log "  $f -> $r"
    scp "${SSH_OPTS[@]}" "$SOFTWARE_HOST_DIR/$f" "vagrant@$ip:/vagrant_software/"
  done
  rssh "$ip" "sudo chmod -R a+rX /vagrant_software"
}

remote_marker() { rssh "$1" "test -f /var/lib/ol9_19/$2" 2>/dev/null; }

# The Vagrant-era scripts carry on after a failed step and always print
# "Setup End", so a role only counts as done when its result can be seen.
check_software_on_host() {
  local r=$1 f miss="" unreadable=""
  for f in $(role_soft "$r"); do
    if [ ! -f "$SOFTWARE_HOST_DIR/$f" ]; then miss="$miss $f"
    elif [ -z "$(find "$SOFTWARE_HOST_DIR/$f" -perm -o=r)" ]; then unreadable="$unreadable $f"; fi
  done
  [ -z "$miss" ] || die "$r için kurulum dosyaları eksik ($SOFTWARE_HOST_DIR):$miss"
  [ -z "$unreadable" ] || die "$r: oracle kullanıcısı bu dosyaları okuyamaz (chmod a+r ya da 'prep'):$unreadable"
}

postcheck_role() {
  local r=$1 ip=$2 out=""
  case $r in
    dns)
      rssh "$ip" "systemctl is-active -q dnsmasq" ;;
    node2)
      rssh "$ip" "mountpoint -q /u01 && [ \$(ls /dev/oracleasm/ 2>/dev/null | wc -l) -eq 5 ]" ;;
    node1)
      out=$(rssh "$ip" "sudo su - oracle -c '. ~/scripts/setEnv.sh; srvctl status database -d ${ORACLE_UNQNAME}'" 2>&1) || true
      echo "$out"
      [ "$(grep -c "is running" <<<"$out")" = 2 ] ;;
    standby)
      out=$(rssh "$ip" "sudo su - oracle -c '. ~/scripts/setEnv.sh; echo \"select database_role from v\\\$database;\" | sqlplus -S / as sysdba'" 2>&1) || true
      echo "$out"
      grep -q "PHYSICAL STANDBY" <<<"$out" ;;
  esac
}

provision_role() {
  local r=$1 id ip logf
  id=$(role_id "$r"); ip=$(role_ip "$r"); logf="$LOG_DIR/$r.log"
  vm_exists "$id" || die "VM $id ($r) yok; önce 'create' çalıştırın."

  case $r in
    node1)
      for dep in dns node2; do
        remote_marker "$(role_ip $dep)" setup-done || die "$dep tamamlanmamış; node1 ondan sonra kurulur."
      done
      [ "$(cat /sys/class/net/${PRIVATE_BRIDGE}/bridge/multicast_snooping)" = 0 ] \
        || die "$PRIVATE_BRIDGE üzerinde multicast snooping açık; 'prep' çalıştırın." ;;
    node2)   remote_marker "$LAB_DNS_IP" setup-done || die "Önce dns kurulmalı." ;;
    standby) remote_marker "$LAB_NODE1_IP" setup-done || die "Önce node1 (RAC) kurulmalı." ;;
  esac

  [ "$r" != dns ] && check_software_on_host "$r"

  # Like "vagrant up": boot each VM only when it is its turn. node1 must boot
  # after node2 has partitioned the shared disks, otherwise node1's kernel does not
  # see sdc1..sdg1 and configure_shared_disks.sh would run fdisk a second time.
  if ! qm status "$id" | grep -q running; then log "$r ($id) başlatılıyor"; qm start "$id"; fi

  log "$r: SSH bekleniyor ($ip)"
  local n=0; until rssh "$ip" true 2>/dev/null; do
    n=$((n+1)); [ $n -gt 120 ] && die "$r: SSH 10 dakikada açılmadı."; sleep 5; done

  if remote_marker "$ip" setup-started; then
    if remote_marker "$ip" setup-done; then log "$r zaten kurulu, atlanıyor."; return; fi
    die "$r üzerinde yarım kalmış bir kurulum var. Vagrant script'leri idempotent değil; VM'i silip ('destroy') yeniden oluşturun."
  fi

  log "$r: cloud-init bekleniyor"
  rssh "$ip" "sudo cloud-init status --wait >/dev/null 2>&1 || true"

  log "$r: bootstrap"
  bootstrap_script "$r" | rssh "$ip" "sudo bash -s"

  log "$r: script'ler kopyalanıyor"
  tar -C "$STAGE" -cf - . | rssh "$ip" "sudo tar -C /opt/ol9_19 -xf - && sudo chmod -R a+rX /opt/ol9_19"
  [ "$SOFTWARE_MODE" = copy ] && [ "$r" != dns ] && push_software "$r" "$ip"

  if [ "$r" != dns ]; then
    log "$r: disk düzeni kontrol ediliyor"
    verify_disks "$r" "$ip" \
      || die "$r: diskler seri numarasıyla bulunamadı; kurulum başlatılmadı. İlk sürümle oluşturulan VM'lerde: qm stop $id; LAB_ENV=$LAB_ENV $0 create"
  fi

  log "$r: Vagrant provisioning başlıyor (log: $logf)"
  rssh "$ip" "sudo touch /var/lib/ol9_19/setup-started"
  rssh "$ip" "sh /vagrant/scripts/setup.sh" 2>&1 | tee "$logf" || true
  log "$r: sonuç kontrol ediliyor"
  if grep -q "Setup End" "$logf" && postcheck_role "$r" "$ip"; then
    rssh "$ip" "sudo touch /var/lib/ol9_19/setup-done"
    log "$r tamamlandı."
  else
    die "$r: kurulum tamamlanmadı (sonuç kontrolü başarısız); $logf dosyasında ilk hatayı arayın."
  fi
}

cmd_provision() {
  require_host; check_env_matches_host
  mkdir -p "$LOG_DIR"
  build_stage; trap 'rm -rf "$STAGE"' EXIT
  local target=${1:-all} r
  if [ "$target" = all ]; then
    for r in "${ROLES_ORDER[@]}"; do provision_role "$r"; done
    if [ "${HUGEPAGES:-yes}" = yes ]; then hugepages_run; fi
    cmd_status
  else
    provision_role "$target"
  fi
}

# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# HugePages: size vm.nr_hugepages from the SGAs of the running instances, set
# use_large_pages=ONLY, then reboot node by node so the pool is allocated at
# boot (no fragmentation) and CRS / oracle-standby.service bring everything
# back on huge pages. RAC stays available: node2 first, node1 only after both
# instances are running again.
boot_id() { rssh "$1" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null; }

reboot_vm() {   # returns only once the VM is back with a NEW boot id
  local r=$1 ip old new n=0; ip=$(role_ip "$r")
  old=$(boot_id "$ip"); [ -n "$old" ] || die "$r: SSH yok, yeniden başlatılamadı."
  log "$r yeniden başlatılıyor"
  rssh "$ip" "sudo sh -c 'nohup sh -c \"sleep 2; systemctl reboot\" >/dev/null 2>&1 &'" || true
  while :; do
    sleep 5; n=$((n+1)); [ $n -gt 120 ] && die "$r: 10 dakikada yeniden açılmadı."
    new=$(boot_id "$ip") || true
    [ -n "$new" ] && [ "$new" != "$old" ] && break
  done
}

wait_postcheck() {   # role, timeout in minutes
  local r=$1 mins=$2 ip n=0; ip=$(role_ip "$r")
  log "$r: servislerin açılması bekleniyor (en fazla $mins dk)"
  until postcheck_role "$r" "$ip" >/dev/null 2>&1; do
    n=$((n+1)); [ $n -gt $((mins*2)) ] && { postcheck_role "$r" "$ip" || true; die "$r: $mins dakikada açılmadı."; }
    sleep 30
  done
  postcheck_role "$r" "$ip"
}

hp_report() {   # prints HugePages state and the instance's use_large_pages
  local r=$1 ip sid; ip=$(role_ip "$r")
  case $r in node1) sid=$NODE1_ORACLE_SID;; node2) sid=$NODE2_ORACLE_SID;; standby) sid=$STANDBY_ORACLE_SID;; esac
  rssh "$ip" "sudo bash -s" <<EOF
awk '/^HugePages_(Total|Free|Rsvd):/ {v[\$1]=\$2} END {printf "  HugePages: total=%d free=%d rsvd=%d -> kullanımda=%d\n", v["HugePages_Total:"], v["HugePages_Free:"], v["HugePages_Rsvd:"], v["HugePages_Total:"]-v["HugePages_Free:"]+v["HugePages_Rsvd:"]}' /proc/meminfo
echo "  THP: \$(cat /sys/kernel/mm/transparent_hugepage/enabled)"
su - oracle -c "export ORACLE_SID=${sid}; echo show parameter use_large_pages | sqlplus -S / as sysdba" | awk '\$1 == "use_large_pages" {print "  use_large_pages=" \$NF}'
EOF
}

hugepages_run() {
  remote_marker "$LAB_NODE1_IP" setup-done || die "RAC kurulu değil; önce provision."
  local r ip
  for r in node2 node1 standby; do
    ip=$(role_ip "$r")
    [ "$r" = standby ] && ! remote_marker "$ip" setup-done && { warn "standby kurulu değil, atlanıyor."; continue; }
    # Scripts on the VM may predate this feature: push the current stage.
    tar -C "$STAGE" -cf - . | rssh "$ip" "sudo tar -C /opt/ol9_19 -xf - && sudo chmod -R a+rX /opt/ol9_19"
  done

  log "HugePages: RAC node'larında boyutlandırma"
  rssh "$LAB_NODE2_IP" "sudo sh /vagrant_scripts/configure_hugepages.sh rac" 2>&1 | tee -a "$LOG_DIR/hugepages.log"
  rssh "$LAB_NODE1_IP" "sudo sh /vagrant_scripts/configure_hugepages.sh rac set-param" 2>&1 | tee -a "$LOG_DIR/hugepages.log"
  for r in node2 node1; do
    reboot_vm "$r"
    wait_postcheck node1 25
    hp_report "$r"
  done

  if remote_marker "$LAB_STANDBY_IP" setup-done; then
    log "HugePages: standby"
    rssh "$LAB_STANDBY_IP" "sudo sh /vagrant_scripts/configure_hugepages.sh standby set-param" 2>&1 | tee -a "$LOG_DIR/hugepages.log"
    reboot_vm standby
    wait_postcheck standby 15
    hp_report standby
  fi

  for r in node1 node2 standby; do
    ip=$(role_ip "$r"); remote_marker "$ip" setup-done && rssh "$ip" "sudo touch /var/lib/ol9_19/hugepages-done"
  done
  log "HugePages tamamlandı."
}

cmd_hugepages() {
  require_host; check_env_matches_host
  mkdir -p "$LOG_DIR"
  build_stage; trap 'rm -rf "$STAGE"' EXIT
  hugepages_run
}

cmd_status() {
  local r id ip st
  check_env_matches_host
  printf '%-8s %-6s %-14s %-16s %s\n' ROL VMID HOSTNAME IP DURUM
  for r in "${ROLES_ORDER[@]}"; do
    id=$(role_id "$r"); ip=$(role_ip "$r")
    st=$(qm status "$id" 2>/dev/null | awk '{print $2}'); st=${st:-yok}
    if [ "$st" = running ]; then
      if remote_marker "$ip" setup-done; then st="$st, kurulu"
        if remote_marker "$ip" hugepages-done; then st="$st, hugepages"; fi
      elif remote_marker "$ip" setup-started; then st="$st, kurulum yarım/sürüyor"; fi
    fi
    printf '%-8s %-6s %-14s %-16s %s\n' "$r" "$id" "$(role_host "$r")" "$ip" "$st"
  done
  if qm status "$RAC1_ID" 2>/dev/null | grep -q running && remote_marker "$LAB_NODE1_IP" setup-done; then
    echo
    rssh "$LAB_NODE1_IP" "sudo su - oracle -c 'srvctl status database -d ${ORACLE_UNQNAME}'" || true
  fi
}

cmd_destroy() {
  require_host; check_env_matches_host
  local all=0; [ "${1:-}" = "--all" ] && all=1
  echo "Silinecek VM'ler: ${SB_ID} ${RAC1_ID} ${RAC2_ID} ${DNS_ID}$([ $all = 1 ] && echo " + ASM diskleri ($SHARED_OWNER_ID)")"
  read -r -p "Devam etmek için 'yes' yazın: " ans; [ "$ans" = yes ] || die "iptal edildi."
  local id
  for id in "$SB_ID" "$RAC1_ID" "$RAC2_ID" "$DNS_ID"; do
    vm_exists "$id" || continue
    qm stop "$id" >/dev/null 2>&1 || true
    # Drop the references to the shared disks first, so this VM's destroy can
    # never touch volumes owned by the shared-disk VM.
    sed -i "/^scsi[0-9]*: [^,]*vm-${SHARED_OWNER_ID}-/d" "/etc/pve/qemu-server/${id}.conf"
    qm destroy "$id" --purge 1
    log "VM $id silindi."
  done
  if [ $all = 1 ] && vm_exists "$SHARED_OWNER_ID"; then
    qm set "$SHARED_OWNER_ID" --protection 0
    qm destroy "$SHARED_OWNER_ID" --purge 1
    log "ASM diskleri silindi."
  fi
}

# -----------------------------------------------------------------------------
case "${1:-}" in
  prep)      shift; cmd_prep "$@" ;;
  template)  cmd_template ;;
  create)    cmd_create ;;
  provision) shift; cmd_provision "$@" ;;
  hugepages) cmd_hugepages ;;
  status)    cmd_status ;;
  destroy)   shift; cmd_destroy "$@" ;;
  *) sed -n '2,24p' "$0"; exit 1 ;;
esac

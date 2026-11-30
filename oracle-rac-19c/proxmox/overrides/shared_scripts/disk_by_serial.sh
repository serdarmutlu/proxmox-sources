# Proxmox override (proxmox/overrides): resolve a disk by the serial number that
# proxmox-rac.sh gives it (serial=U01, ASMCRS1, ...). sdX names are NOT stable
# under Proxmox: the kernel probes SCSI disks asynchronously, so /dev/sdc can be
# any of the shared disks, and the order differs between nodes and boots.
disk_by_serial() {
  _dbs=$(lsblk -dno NAME,SERIAL 2>/dev/null | awk -v s="$1" '
    $2 == s || (length($2) > length(s) && substr($2, length($2) - length(s)) == "_" s) {print "/dev/" $1}')
  if [ -z "$_dbs" ] || [ "$(echo "$_dbs" | wc -l)" != 1 ]; then
    echo "disk_by_serial: '$1' seri numaralı disk bulunamadı ya da birden fazla: [$_dbs]" >&2
    return 1
  fi
  echo "$_dbs"
}

# Proxmox addition (proxmox/overrides): size HugePages from the SGAs of the
# running instances and, with "set-param", switch the database to
# use_large_pages=ONLY. Nothing changes for the running instances; it all takes
# effect at the next boot, which "proxmox-rac.sh hugepages" does node by node.
#
#   sh configure_hugepages.sh rac|standby [set-param]      (as root)
. /vagrant_config/install.env

MODE=$1
SET_PARAM=$2
case ${MODE} in
  rac)     SID=${NODE1_ORACLE_SID} ;;
  standby) SID=${STANDBY_ORACLE_SID} ;;
  *) echo "kullanım: $0 rac|standby [set-param]"; exit 1 ;;
esac

echo "******************************************************************************"
echo "Configure HugePages (${MODE}) on `hostname -s`." `date`
echo "******************************************************************************"
HPG_KB=`awk '/^Hugepagesize:/ {print $2}' /proc/meminfo`
if [ -z "${HPG_KB}" ]; then echo "Hugepagesize okunamadı."; exit 1; fi

# Same method as MOS 401749.1 (hugepages_settings.sh): one page per started
# Hugepagesize of every SysV shared memory segment of the running instances
# (ASM and DB, both owned by oracle here). Works whether the segments are
# currently backed by normal pages or already by huge pages.
NUM_PG=0
for SEG_BYTES in `ipcs -m | awk '$3 == "oracle" && $5 ~ /^[0-9]+$/ {print $5}'`; do
  MIN_PG=$(( SEG_BYTES / (HPG_KB * 1024) ))
  if [ ${MIN_PG} -gt 0 ]; then NUM_PG=$(( NUM_PG + MIN_PG + 1 )); fi
done
if [ ${NUM_PG} -eq 0 ]; then
  echo "oracle'a ait shared memory segmenti yok: ASM/DB instance'ları çalışmıyor. Durduruldu."
  exit 1
fi
NUM_PG=$(( NUM_PG + 8 ))          # small margin for granule rounding
NEED_KB=$(( NUM_PG * HPG_KB ))
echo "SGA segments need ${NUM_PG} x ${HPG_KB} kB = $(( NEED_KB / 1024 )) MB of HugePages."

echo "vm.nr_hugepages=${NUM_PG}" > /etc/sysctl.d/97-oracle-hugepages.conf
cat /etc/sysctl.d/97-oracle-hugepages.conf

# Oracle recommends Transparent HugePages off for databases.
if ! grep -q '\[never\]' /sys/kernel/mm/transparent_hugepage/enabled; then
  echo "Disabling Transparent HugePages (kernel argument, effective after reboot)."
  grubby --update-kernel=ALL --args="transparent_hugepage=never"
fi

# oracle must be allowed to lock the whole HugePages pool.
MEMLOCK=`su - oracle -c 'ulimit -l'`
if [ "${MEMLOCK}" != "unlimited" ] && [ "${MEMLOCK}" -lt "${NEED_KB}" ]; then
  echo "oracle memlock limiti (${MEMLOCK} kB) HugePages için yetersiz (${NEED_KB} kB). Durduruldu."
  exit 1
fi
echo "oracle memlock: ${MEMLOCK} kB"

if [ "${SET_PARAM}" = "set-param" ]; then
  echo "Setting use_large_pages=ONLY in the spfile of ${SID}."
  cat > /tmp/use_large_pages.sql <<EOF
alter system set use_large_pages=ONLY scope=spfile sid='*';
exit
EOF
  chmod 644 /tmp/use_large_pages.sql
  su - oracle -c "export ORACLE_SID=${SID}; sqlplus -S / as sysdba @/tmp/use_large_pages.sql"
  rm -f /tmp/use_large_pages.sql
fi

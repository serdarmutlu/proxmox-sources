# Proxmox override of shared_scripts/configure_shared_disks.sh: same result
# (/dev/oracleasm/asm-crs-disk1..3, asm-data-disk1, asm-reco-disk1 via udev
# rules keyed on scsi_id), but each disk is picked by its serial number instead
# of assuming sdc..sdg are CRS1, CRS2, CRS3, DATA1, RECO1 in that order.
. /vagrant_scripts/disk_by_serial.sh

MAP="ASMCRS1:asm-crs-disk1 ASMCRS2:asm-crs-disk2 ASMCRS3:asm-crs-disk3 ASMDATA1:asm-data-disk1 ASMRECO1:asm-reco-disk1"
RULES=/etc/udev/rules.d/99-oracle-asmdevices.rules

echo "******************************************************************************"
echo "Configure shared disks (by serial)." `date`
echo "******************************************************************************"
cat > /etc/scsi_id.config <<EOF
options=-g
EOF

TMP_RULES=$(mktemp)
DEVICES=""
IDS=""
for P in ${MAP}; do
  SERIAL=${P%%:*}
  LINK=${P##*:}
  DEV=$(disk_by_serial ${SERIAL}) || exit 1
  echo "${SERIAL} -> ${DEV} -> /dev/oracleasm/${LINK}"

  # node2 partitions the disks; node1 boots afterwards and already sees ${DEV}1.
  if [ ! -e ${DEV}1 ]; then
    echo -e "n\np\n1\n\n\nw" | fdisk ${DEV}
  fi

  ID=`/usr/lib/udev/scsi_id -g -u -d ${DEV}`
  [ -n "${ID}" ] || { echo "scsi_id ${DEV} için boş döndü"; exit 1; }
  case " ${IDS} " in *" ${ID} "*) echo "scsi_id tekrar ediyor: ${ID}"; exit 1;; esac
  IDS="${IDS} ${ID}"
  DEVICES="${DEVICES} ${DEV}"

  echo "KERNEL==\"sd?1\", SUBSYSTEM==\"block\", PROGRAM==\"/usr/lib/udev/scsi_id -g -u -d /dev/\$parent\", RESULT==\"${ID}\", SYMLINK+=\"oracleasm/${LINK}\", OWNER=\"oracle\", GROUP=\"dba\", MODE=\"0660\"" >> ${TMP_RULES}
done
mv ${TMP_RULES} ${RULES}
chmod 644 ${RULES}
cat ${RULES}

echo "******************************************************************************"
echo "Reload UDEV Rules." `date`
echo "******************************************************************************"
# Do partx and reload twice. Sometimes links don't all appear on first run.
for D in ${DEVICES}; do /sbin/partx -u ${D}1; done
/sbin/udevadm control --reload-rules
/sbin/udevadm trigger --subsystem-match=block --action=change
sleep 30
for D in ${DEVICES}; do /sbin/partx -u ${D}1; done
sleep 20
ls -al /dev/oracleasm/*

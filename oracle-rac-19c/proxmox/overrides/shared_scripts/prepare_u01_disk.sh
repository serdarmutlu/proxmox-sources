# Proxmox override of shared_scripts/prepare_u01_disk.sh: same steps, but the
# /u01 disk is found by its serial (U01) instead of assuming /dev/sdb.
. /vagrant_scripts/disk_by_serial.sh

function prepare_disk {
  MOUNT_POINT=$1
  DISK_DEVICE=$2

  echo "******************************************************************************"
  echo "Prepare ${MOUNT_POINT} disk (${DISK_DEVICE})." `date`
  echo "******************************************************************************"
  # New partition for the whole disk.
  echo -e "n\np\n1\n\n\nw" | fdisk ${DISK_DEVICE}

  # Add file system.
  mkfs.xfs -f ${DISK_DEVICE}1

  # Mount it.
  UUID=`blkid -o export ${DISK_DEVICE}1 | grep UUID | grep -v PARTUUID`
  mkdir ${MOUNT_POINT}
  echo "${UUID}  ${MOUNT_POINT}    xfs    defaults 1 2" >> /etc/fstab
  mount ${MOUNT_POINT}
}

U01_DEVICE=$(disk_by_serial U01) || exit 1
prepare_disk /u01 ${U01_DEVICE}

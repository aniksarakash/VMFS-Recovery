# Datastore damaged by power loss

These scripts copy VMs from a datastore that can still be read. They do not repair VMFS. If the host lost power and the datastore no longer mounts, or folders are missing, work in this order. If the data matters and there is no backup, consider a data recovery company before step 1.

**Never put the only source disk into an ESXi host.** [Hosts mount VMFS datastores by default](https://techdocs.broadcom.com/us/en/vmware-cis/vsphere/vsphere-sdks-tools/6-5/web-services-sdk-programming-guide/storage/managing-vmfs-volume-copies-resignaturing.html), and a mounted datastore can be written to. Use a clone.

The image and loop device steps below have not been tested with this project. The commands follow the [ddrescue manual](https://www.gnu.org/software/ddrescue/manual/ddrescue_manual.html), [losetup(8)](https://man7.org/linux/man-pages/man8/losetup.8.html) and the Broadcom pages linked here.

## 1. Image the disk

You need another drive with more free space than the whole source disk. Find the source in the `HOLDS` column, then attach it without mounting it:

```powershell
.\vmfs-attach.ps1 -DryRun
.\vmfs-attach.ps1 -BusId X-Y -Yes
```

In WSL, check the device name by size, and check that the image drive is really mounted:

```bash
lsblk -o NAME,SIZE,RO,FSTYPE,MODEL
findmnt /mnt/e
sudo ddrescue -n /dev/sdX /mnt/e/disk.img /mnt/e/disk.map
sudo ddrescue -d -r3 /dev/sdX /mnt/e/disk.img /mnt/e/disk.map
sudo ddrescuelog -D /mnt/e/disk.map && echo "everything was read"
```

The first pass takes the easy parts, the second retries the rest. For a disk with 4096-byte sectors, add `-b 4096` to both `ddrescue` commands and to `losetup` below. Then run `.\vmfs-attach.ps1 -Detach` and put the source away.

## 2. Read the image

`vmfs6-fuse` accepts an image file, but in a whole-disk image it only [looks for an MBR partition entry of type 0xfb](https://sources.debian.org/src/vmfs6-tools/0.2.1-1/libvmfs/vmfs_volume.c/). A GPT disk needs a read-only loop device with partitions:

```bash
loop=$(sudo losetup -r -P -f --show /mnt/e/disk.img)
lsblk -o NAME,SIZE,RO,FSTYPE "$loop"
sudo mkdir -p /mnt/vmfs
sudo vmfs6-fuse "${loop}pN" /mnt/vmfs       # N = the large VMFS partition
sudo ls -l /mnt/vmfs
```

If it mounts, compare the folders with an old inventory, because a mount that works does not prove that every folder is there. Then [copy as usual](walkthrough.md#4-copy). Afterwards run `sudo umount /mnt/vmfs` and `sudo losetup -d "$loop"`.

## 3. Check a clone on a host

If the image does not mount or folders are missing, write the image to a spare disk of at least the same size and connect that disk to an ESXi host. Writing it erases the spare disk. Keep the image as the master. List what the host sees:

```bash
esxcli storage vmfs extent list              # datastores the host knows
esxcli storage vmfs snapshot list            # copies it has not mounted
esxcli storage vmfs snapshot extent list     # their devices and partitions
```

The datastore must be unmounted on every host, with its VMs powered off. Then [check it with VOMA](https://knowledge.broadcom.com/external/article/318894), with the partition number at the end:

```bash
voma -m vmfs -f check -a -d /vmfs/devices/disks/DEVICE:N -s /tmp/voma.txt
```

## 4. Fix only the clone

`voma -f advfix` changes metadata and cannot be undone. Broadcom advises [trying it on a storage snapshot first](https://knowledge.broadcom.com/external/article/448891/stale-vmfs-heartbeat-locks-due-to-metada.html), and warns that a fix [may delete corrupted files](https://knowledge.broadcom.com/external/article/438261/corrupt-ondisk-detected-on-vmfs-volume.html). Its VOMA page says to contact support when the check finds corruption. So run a fix only on the clone, and write the clone again from the image if it makes things worse.

Stale locks are cleared the same way, on a host. `vmfs6-fuse` cannot clear them, because it does not write to VMFS6.

## 5. Missing disk descriptors

If `VM-flat.vmdk` is there but `VM.vmdk` is not, see [restoring on ESXi](restore-esxi.md#a-disk-descriptor-is-missing).

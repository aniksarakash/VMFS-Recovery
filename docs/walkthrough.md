# Walkthrough

From a VMFS6 disk in a USB enclosure to VM folders on an ordinary drive. If the disk clicks, drops off the bus or returns read errors, or if the datastore was damaged, start with [damaged-datastore.md](damaged-datastore.md) instead.

## 1. Set up once

In an administrator PowerShell:

```powershell
wsl --install -d Ubuntu-24.04
winget install --id dorssel.usbipd-win
winget install --id Microsoft.PowerShell
```

In Ubuntu:

```bash
sudo apt update
sudo apt install vmfs6-tools gddrescue rsync python3
```

`python3` is used by `-Test` and `-Inspect` of the attach script.

If PowerShell refuses to run the script, allow it for the current window only: `Set-ExecutionPolicy -Scope Process RemoteSigned`.

The destination drive needs room for the full size of every virtual disk, also for thin disks, because the copier plans with the size VMFS reports for each file.

## 2. Attach and mount

Connect the enclosure. Windows has no VMFS driver, so it shows partitions it cannot read and gives them no drive letter. Do not format, initialise or repair the disk.

```powershell
.\vmfs-attach.ps1 -DryRun     # show the plan, change nothing
.\vmfs-attach.ps1 -Mount
```

The script works in four steps:

1. It lists USB disks and marks likely ones with `*`. After you choose, it takes the disk offline in Windows and asks Windows to set it read-only.
2. It lists the USB devices. The `HOLDS` column shows which disk is behind each one. Attaching a device to WSL takes it away from Windows, so check that you are not picking the destination drive.
3. It waits for the disk in WSL, finds it by size or by its VMFS partition, and sets it read-only there.
4. It mounts the largest VMFS partition at `/mnt/vmfs` with `vmfs6-fuse`. It then checks that the destination is a mounted Windows drive.

If you would rather do it by hand, in an administrator PowerShell:

```powershell
Get-Disk                                   # find the disk by size and model
Set-Disk -Number N -IsOffline $true
Set-Disk -Number N -IsReadOnly $true
usbipd list
usbipd bind --busid X-Y
usbipd attach --wsl --busid X-Y
```

Then in WSL. Look at `lsblk` every time, because the letter changes between attaches:

```bash
lsblk -o NAME,SIZE,RO,FSTYPE,MODEL
sudo blockdev --setro /dev/sdX /dev/sdXN
sudo mkdir -p /mnt/vmfs
sudo vmfs6-fuse /dev/sdXN /mnt/vmfs
```

An ESXi boot disk can hold two VMFS partitions. The large one is the datastore.

## 3. Look before you copy

```powershell
.\vmfs-attach.ps1 -Test       # sample reads
.\vmfs-attach.ps1 -Inspect    # folders, sizes, VM settings
```

`-Test` reads the first 1 MB of each disk image and the first 4 KB of the small files, and says how much that was. It can show that a datastore is unreadable. It cannot show that a disk is good.

Compare the folder list with what you expect, for example an old inventory or backup job. Nothing here can tell you that a folder is missing.

## 4. Copy

In WSL, in the folder with the scripts:

```bash
sudo ./vmfs-copy.sh                              # menu
sudo ./vmfs-copy.sh --all --dry-run              # plan and space check only
sudo ./vmfs-copy.sh --vm "VM name" --yes         # one VM, no questions
sudo ./vmfs-copy.sh --all --yes --dest /mnt/d    # everything, no questions
```

Run it as root, because only root can read the mount.

![The copier listing five VM folders with their sizes and status, then copying a 90 GB disk image](img/copier-detect-and-copy.png)

*An earlier version of the copier, with VM names covered. The layout has changed since.*

For each VM folder:

- `.vmdk` files of 1 GB or more go through `ddrescue`, which works around unreadable sectors and records in a map what it has read.
- Everything else goes through `rsync`.
- Swap files (`*.vswp`), change tracking files (`*-ctk.vmdk`) and logs are left out. See [restore-esxi.md](restore-esxi.md#changed-block-tracking) for what that means for change tracking.
- Afterwards the copier adds up the map and compares the size of every file with the source. It does not compare contents.

Run the same command again to continue an interrupted copy. A small `.id` file beside each map records the datastore, the size and time of the source image, and the destination. If one of them does not match, the copier leaves that VM alone and says why.

The copier also records which datastore each VM folder came from. It does not write into a folder from another datastore. If it cannot tell, it asks, and with `--yes` it leaves the folder alone.

A `.vmx` that you edited in the destination is kept on the next run. Other files that `rsync` copies are replaced if they differ from the source, so edit descriptors on the ESXi host and not here.

## 5. Check the copy

```bash
sudo ./verify-staged.sh --dest /mnt/d
```

It only reads. It follows each `.vmx` and disk descriptor to the files they name, and checks sizes, maps, partition tables, snapshot links and some settings. [options.md](options.md#what-verify-stagedsh-checks) has the list.

If the source disk is healthy, you can also compare contents. This reads both files completely:

```bash
sudo sha256sum "/mnt/vmfs/VM/VM-flat.vmdk" "/mnt/d/VM/VM-flat.vmdk"
```

Never do this on a failing drive. Image the whole disk first and compare with the image.

## 6. Detach

```powershell
.\vmfs-attach.ps1 -Detach
```

This unmounts the datastore and gives the enclosure back to Windows, where the disk stays offline. It stops if a copy is running or the unmount fails. Keep the source disk unchanged until every VM has booted and its data has been checked.

Next: [restoring on ESXi](restore-esxi.md).

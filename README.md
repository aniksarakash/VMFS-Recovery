# VMFS Recovery

Three scripts that copy VMware virtual machines from a VMFS6 disk to an ordinary drive, using a Windows PC and WSL2. No ESXi host is needed to read the disk.

The case they were written for: the host is gone, its datastore disk is in a USB enclosure, and Windows cannot read VMFS.

**What it does not do.** It copies VMs from a datastore that can still be read. It does not repair a damaged one. If the host lost power and the datastore no longer mounts, start with [this guide](docs/damaged-datastore.md).

**How the source stays read-only**

- `vmfs6-fuse` does the reading. It [refuses to open VMFS5 or later for writing](https://sources.debian.org/src/vmfs6-tools/0.2.1-1/libvmfs/vmfs_volume.c/), so a VMFS6 disk is opened read-only.
- The attach script takes the disk offline in Windows and asks Windows to set it read-only. After a detach the disk stays offline.
- In WSL the disk and its partitions are set read-only with `blockdev` before they are mounted.

All three are software. If Windows or WSL does not confirm its setting, the script says so and goes on, and a root command could undo it. For evidence or irreplaceable data, use a hardware write blocker or work from an image.

**Limits**

- It does not compare the contents of a copy with the source. It checks what `ddrescue` read, and file sizes. [Comparing by hand](docs/walkthrough.md#5-check-the-copy) is possible on a healthy disk.
- The scripts mount VMFS6 on a single partition. VMFS5 and datastores that span several disks have to be mounted by hand.
- It depends on vmfs6-tools, which [describes itself](https://sources.debian.org/src/vmfs6-tools/0.2.1-1/README/) as work in progress and not meant for production use.

## How it works

```mermaid
flowchart LR
    A["VMFS6 disk in a<br/>USB enclosure"] -->|"vmfs-attach.ps1<br/>offline, read-only, usbipd"| B["WSL2<br/>vmfs6-fuse mount"]
    B -->|"vmfs-copy.sh<br/>ddrescue: large disks<br/>rsync: small files"| C["VM folders on<br/>an NTFS drive"]
    C -->|"verify-staged.sh<br/>reads only"| D["Copy to ESXi<br/>and register"]
```

- **[vmfs-attach.ps1](vmfs-attach.ps1)** (Windows) shows which disk is behind each USB device, so that you do not hand the destination drive to WSL by mistake.
- **[vmfs-copy.sh](vmfs-copy.sh)** (WSL) continues an interrupted copy, but only from a map that belongs to the same datastore and image. It does not write into a VM folder from another datastore. It also refuses a destination that is not a mounted drive, because the copy would fill the WSL disk on C:.
- **[verify-staged.sh](verify-staged.sh)** (WSL) follows each VM's settings to every disk and snapshot file it needs, and checks sizes and `ddrescue` maps.

![The attach script listing two USB disks, marking the 932 GB disk that Windows cannot read, and matching it to its enclosure](docs/img/attach-run.png)

*The attach script during a real recovery, in an earlier version. USB device 3-2 holds the VMFS disk. Device 3-4 holds D:, the copy destination.*

## Quick start

You need Windows with WSL2 and Ubuntu, [Git](https://git-scm.com/download/win), [usbipd-win](https://github.com/dorssel/usbipd-win), and a drive with room for the full size of the virtual disks. In Ubuntu:

```bash
sudo apt update && sudo apt install vmfs6-tools gddrescue rsync python3
```

1. In an administrator PowerShell, attach the disk and mount the datastore:

   ```powershell
   cd $HOME
   git clone https://github.com/aniksarakash/VMFS-Recovery.git
   cd VMFS-Recovery
   Set-ExecutionPolicy -Scope Process RemoteSigned    # for this window only
   .\vmfs-attach.ps1 -DryRun    # show the plan, change nothing
   .\vmfs-attach.ps1 -Mount
   ```

2. In WSL, in the same folder, copy the VMs and check the copies:

   ```bash
   cd /mnt/c/Users/YOUR-NAME/VMFS-Recovery
   sudo ./vmfs-copy.sh --dest /mnt/d
   sudo ./verify-staged.sh --dest /mnt/d
   ```

3. Back in PowerShell, detach the disk:

   ```powershell
   .\vmfs-attach.ps1 -Detach
   ```

Keep the source disk unchanged until every VM has booted and its data has been checked. If the disk is failing, [image it first](docs/damaged-datastore.md#1-image-the-disk).

## Exit codes

| Code | Copier and verifier |
|---|---|
| 0 | No failures. The verifier may still have printed warnings |
| 1 | Something failed or is not finished |
| 3 | Finished, but some disk areas could not be read, so data is missing |

The attach script returns 0 or 1. [All options and codes](docs/options.md#exit-codes)

## What was tested

**On real hardware, with earlier versions.** The screenshots are from different runs. They do not show which disk each copy came from.

| | |
|---|---|
| Attach screenshot: disk | 932 GB "Force MP 600" disk, GPT with 5 partitions, datastore partition of 804 GB at `/dev/sde8` |
| Attach screenshot: enclosure | USB `0bda:9210` in UAS mode, attached with usbipd-win 5.3.0 |
| Copier screenshot: destination | 298 GB Toshiba MQ01ABF032 disk on USB, formatted NTFS |
| Copier screenshot: copy | [One 90 GB VM listed as complete, a second at 44%](docs/img/copier-resume-throughput.png), no bad areas so far. The advice about bad areas in this old screenshot [no longer applies](docs/power-loss.md#the-destination-drive-lost-power) |

**The current version, with tests only.** The [tests](tests) use small fake files and stub commands. They cover results for unreadable and unfinished images, resuming, mount handling, snapshot chains, and decisions in the attach script.

**Not tested:** the current version on a real disk, the attach script as a whole, VMFS5, datastores on several disks, and copying from a disk image. The screenshots do not show a restored VM starting on ESXi.

## Documentation

- [Walkthrough](docs/walkthrough.md)
- [Options and exit codes](docs/options.md)
- [Restoring on ESXi](docs/restore-esxi.md), including snapshots and missing descriptors
- [Power loss during the copy](docs/power-loss.md)
- [Datastore damaged by power loss](docs/damaged-datastore.md)
- [Troubleshooting](docs/troubleshooting.md)

Written by Anik Sarker Akash. [MIT License](LICENSE).

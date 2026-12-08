# Options and exit codes

Each script opens a menu when you start it in a terminal without options. The copier also opens it with options, unless `--all` or `--yes` is one of them.

## vmfs-attach.ps1

Runs in an administrator PowerShell. `-DryRun`, and `-Test` or `-Inspect` on a datastore that is already mounted, also work without elevation.

| Option | Does |
|---|---|
| `-Mount` | Attach the disk and mount the datastore |
| `-Inspect` | Show folders, sizes and VM settings of a mounted datastore. `-SelectVm NAME` picks one VM |
| `-Test` | Read a small sample of the mounted datastore |
| `-Detach` | Unmount and detach. The disk stays offline in Windows. If several devices are attached, `-Yes` needs `-BusId` |
| `-Detach -Online` | Also bring the disk online, after a question that names it. With `-Yes` this needs `-DiskNumber`. A disk that Windows does not set read-only stays offline |
| `-Detach -Force` | Detach although a copy runs or the unmount failed. A running copy will get read errors |
| `-Cycle` | Unmount, detach, attach again, mount and test |
| `-BusId X-Y` | Choose the USB device |
| `-DiskNumber N` | Choose the Windows disk |
| `-Src PATH` | Mount point in WSL, default `/mnt/vmfs` |
| `-Dest PATH` | Destination to check after mounting, default `/mnt/d` |
| `-Distro NAME` | WSL distribution, default is yours |
| `-Yes` | Take the default answer to every question. It does not unmount an old datastore mount, except with `-Detach` or `-Cycle` |
| `-DryRun` | Show the plan, change nothing |
| `-TimeoutSec N` | How long to wait for the device, default 90 |
| `-Menu` | Open the menu |

`-Yes` without `-Mount` attaches the disk and does not mount it.

## vmfs-copy.sh

| Option | Does |
|---|---|
| `--src PATH` | Mounted datastore, default `/mnt/vmfs` |
| `--dest PATH` | Destination, default `/mnt/d` |
| `--vm NAME` | Only this VM. If no folder has that exact name, the copier lists those that contain it. If there is only one, it asks whether to use it, but not with `--yes` or `--restart` |
| `--all`, `-a` | Every folder, no picker |
| `--yes`, `-y` | Start without asking. It stops if space is short, never unmounts anything, and leaves a VM alone if its old map, or the datastore its folder came from, cannot be confirmed |
| `--dry-run`, `-n` | Plan and space check only. Old maps and folders are not checked. It may offer to mount the datastore, and with `--yes` it does. Add `--all` to skip the menu |
| `--restart` | Move the selected disk images and their maps to `.vmfs-recovery/set-aside` on the destination, then copy them again. Needs room for both copies. Only works with `ddrescue`. A VM folder that came from another datastore, or whose origin is unknown, is moved as a whole |
| `--adopt-map FILE` | Continue from a map you know is right. It cannot override a different datastore or a different size. Can be given more than once |
| `--refresh-vmx` | Replace `.vmx` files you have edited in the destination |
| `--mapdir PATH` | Where maps and logs are kept, default `.vmfs-recovery` on the destination |
| `--big-mb N` | `.vmdk` files of this size and up go through `ddrescue`, default 1024 |
| `--no-ddrescue` | Use `rsync` for everything. It does not work around bad sectors |
| `--keep-logs` | Also copy `*.log` files |
| `--allow-local-dest` | Accept a destination on the Linux root filesystem |
| `--no-sudo` | Do not use `sudo` |
| `--menu`, `-m` | Open the menu |

Only one copy can run per destination and per map folder.

## verify-staged.sh

| Option | Does |
|---|---|
| `--dest PATH` | Folder that holds the copied VMs, default `/mnt/d` |
| `--vm NAME` | Only this VM folder |
| `--mapdir PATH` | Needed if the copier used `--mapdir` |
| `--src PATH` | Mounted datastore, default `/mnt/vmfs`. Used to compare `.vmx` backups and the sizes of snapshot files, and for a size that no descriptor gives |
| `--ram MB` | Fail a VM whose `memSize` differs |
| `--vcpu N` | Fail a VM whose `numvcpus` differs |
| `--host-ram MB` | Memory of the new host for the total, default 32768 |
| `--menu`, `-m` | Open the menu |

### What verify-staged.sh checks

1. Each `-flat.vmdk` has the size its descriptor declares, and the `ddrescue` map has no unread or lost areas. An image without a map is reported as such.
2. Each flat image has a partition table. Only its first two sectors are read.
3. Every disk the `.vmx` and the descriptors name is there, and the `.vmx` names valid descriptors. Snapshot descriptors have their parent and data files, no data file is empty, and each `parentCID` matches. If the source can be read, snapshot files have the same size there.
4. The `.vmx` has no duplicate keys, no CR line endings and no malformed lines.
5. Settings left over from the old host, and a connected CD-ROM. Warnings only.
6. Memory and CPU settings, including whether `cpuid.coresPerSocket` divides into `numvcpus`.
7. A disk is named relative to the VM folder, and `uuid.bios` is present.
8. Backups of edited files. If the source can be read, a `.vmx` backup is compared with it.
9. Lock files, and saved memory (`*.vmss`, `*.vmem`). Keep saved memory until the VM has booted and its data has been checked.

It does not compare contents or start a VM. You can run it during a copy. The unfinished image is then a warning, but the exit code is still 1.

## Exit codes

| Code | vmfs-copy.sh | verify-staged.sh | vmfs-attach.ps1 |
|---|---|---|---|
| 0 | Every selected VM was copied, with no read errors and matching file sizes. Also a dry run with enough space, or a copy you cancelled | No failures. There may be warnings | The action finished, or `-DryRun` |
| 1 | At least one VM failed or is not complete, the copy did not start, or the datastore could not be listed completely | At least one failure or unfinished image | A step failed, or `-Test` or `-Inspect` failed or could not run |
| 2 | Unknown option | Unknown option | |
| 3 | Finished, but some disk areas could not be read | Images are whole except for unreadable areas | |
| 130 | Interrupted | | |

If one VM failed and another has unreadable areas, the code is 1. From a menu the code only describes the last action, so use options and not the menu in a script.

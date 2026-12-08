# Troubleshooting

## Attaching the disk

**The disk shows as 0B in `lsblk`, or not at all.** The enclosure may still be starting, or it dropped off the bus, often for lack of power. Wait 15 to 30 seconds. Then detach, power the enclosure off and on, and attach again. Use its own power supply or a powered hub.

**The enclosure is missing from `usbipd list`.** Unplug it and plug it in again.

**`Busid X holds disk A, not disk B`.** You chose the other enclosure. Answer `n` and take the one marked `<-` in the `HOLDS` column.

**The VMFS disk is not in the Windows disk list.** If it is already attached to WSL, Windows no longer sees it. The script notices this and goes on with the WSL side.

**`Windows does not report disk N as read-only`.** Windows may refuse that flag for removable media. The disk is offline, and the script also sets it read-only in WSL. If that step fails too, it says so and goes on. Stop there if the disk is irreplaceable, and use a hardware write blocker or [an image](damaged-datastore.md#1-image-the-disk).

**`Left disk N offline, because it would be writable`.** Windows did not set the disk read-only, so `-Online` stopped. The message shows the command that brings it online anyway.

**The disk stays offline after `-Detach`.** That is intended. `-Detach -Online` brings it online after a question. To make it writable once you no longer need its contents: `Set-Disk -Number N -IsReadOnly $false`.

## Mounting

**`Lun ID mismatch`.** Seen when the disk is read through another controller than the one it was formatted on. It is a warning. If the folders are listed, go on.

**`Unsupported version`, or a VMFS5 datastore.** The scripts always mount with `vmfs6-fuse`, which accepts only version 6. For VMFS5, install `vmfs-tools`, attach the disk with `.\vmfs-attach.ps1 -BusId X-Y -Yes`, and mount it yourself with `sudo vmfs-fuse /dev/sdXN /mnt/vmfs`. The copier uses a mount that is already there. This route has not been tested.

**The datastore spans several disks.** The scripts mount one partition. `vmfs6-fuse` [needs every extent](https://manpages.debian.org/bookworm/vmfs6-tools/vmfs6-fuse.8.en.html) on its command line, so mount it by hand. It does not refuse when one is missing, so check what you gave it. This has not been tested either.

**`Permission denied` under `/mnt/vmfs`.** Only root can read the mount. Use `sudo`.

**The attach script lists the VMs, but your WSL window shows an empty `/mnt/vmfs`.** The two can be in different mount namespaces. Run the copier in your window and let it mount the datastore there. Before `-Detach`, unmount it in that same window with `sudo umount /mnt/vmfs`.

**`is busy or slow, so it was left alone`.** `vmfs6-fuse` answers one request at a time and retries read errors, so a listing can take long during a copy or on a bad disk. Let the copy finish.

**`is mounted, but listing it fails`, or `lists nothing`.** The drive was probably unplugged or attached again, and the old mount points at a device that is gone. If no copy is running, the copier offers to unmount it and mount it again.

The attach script also asks, and leaves the mount alone with `-Yes`.

**It does not mount, or folders are missing.** See [damaged-datastore.md](damaged-datastore.md).

## Copying

**`is missing, unreadable, or not on a mounted drive`.** The destination is not a mounted drive. Without this check the copy would go into the WSL virtual disk and fill C:. Reconnect the drive, then run `sudo mkdir -p /mnt/d && sudo mount -t drvfs D: /mnt/d`. Use `--allow-local-dest` only if you want to copy to a Linux folder.

**`Another copy to '/mnt/d' is running`.** Use that window, or wait. A `ddrescue` left behind by a closed window counts too.

**`its map belongs to another copy`.** The destination already holds an image with this name from another datastore, or the source or the path has changed. Use another `--dest` and `--mapdir`, or `--restart` to move the old image aside.

**`holds a VM from another datastore`, or `it is not known that they came from this datastore`.** The destination already has a folder with this name. The second message also appears for copies made by earlier versions, or when the datastore UUID could not be read. Answer yes only if files in that folder may be replaced. Otherwise use another `--dest`, rename the folder, or use `--restart` to move it aside.

**`would share a map with another selected image`.** Map names have underscores instead of spaces, so two names can give the same map. Copy the second VM to another `--dest` and `--mapdir`.

**`Listing ... returned an error`.** Part of the datastore could not be read, so VM folders may be missing from the list. See [damaged-datastore.md](damaged-datastore.md).

**`Cannot confirm that ... came from this datastore`.** The map comes from an earlier version of the copier, or the datastore UUID could not be read. Continue only if you know that it is the same disk. Otherwise use `--restart`.

**`No VM folder is called`.** Give `--vm` the full folder name, as the copier lists it.

**`already exists, but has no map`.** The copier cannot know how much of that image is good. Let it move the image aside, or give it the right map with `--adopt-map`.

**`finished with N bytes that could not be read`, exit code 3.** Those areas are not valid data in the copy. Run the same command again to retry them, if the drive can stand it. If the number stays the same, restore the affected guest files from a backup.

**`is not finished: N bytes are still unread`.** Run the same command again.

**`rsync exited` with a code other than 0.** Often a read error in a small file. Look at `sudo dmesg | tail -30`. With `--big-mb 2`, `.vmdk` files over 1 MB also go through `ddrescue`. If `rsync` already copied one of them, the copier asks before it moves that file aside.

**WSL hangs, or the drive drops out during a copy.** Run one copy at a time and check the power supply. Then see [power-loss.md](power-loss.md).

**`'bash\r': No such file or directory`.** The script was saved with Windows line endings: `sed -i 's/\r$//' vmfs-copy.sh verify-staged.sh`.

## Verifying

**`is TRUNCATED` or `is unfinished`.** The copy did not finish. Run the copier again.

**`its map covers ...`.** The image is shorter than its map says, or the map belongs to another image. Copy that disk again with `--restart`.

**`which is not a valid disk descriptor`, or `is empty`.** A snapshot or disk file did not arrive whole. Do not start the VM from this copy. Compare the file with the source and copy it again.

**`no descriptor points at ...`.** A flat image has no descriptor. See [a disk descriptor is missing](restore-esxi.md#a-disk-descriptor-is-missing).

**`still contains ...` or other warnings about the `.vmx`.** Settings from the old host. They do not change the exit code.

## Detaching

**`Several devices are attached and none was chosen`.** Name the one to detach with `-BusId`. A Linux filesystem on another USB disk has to be unmounted before you detach that disk. The script does not check this.

**`The drive was not detached`.** A copy is running, or something holds the mount open, for example a shell inside `/mnt/vmfs`. Close it and try again. `-Detach -Force` detaches anyway, and a running copy will fail.

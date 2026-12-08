# Power loss or a crash during the copy

This page is about the copy being interrupted. If the datastore itself was damaged when the ESXi host lost power, see [damaged-datastore.md](damaged-datastore.md).

## What was interrupted?

| What stopped | Is the copy so far usable? |
|---|---|
| Only WSL or the source drive | Usually. Run the copier again and it continues from the map |
| The destination drive lost power or was unplugged, or Windows crashed or lost power | Not proven. See [below](#the-destination-drive-lost-power) |

## Continue the copy

1. In Windows, run `wsl --list --verbose`. If WSL hangs, run `wsl --shutdown` and wait a few seconds. This also drops the attached drive.
2. Reconnect the source: `.\vmfs-attach.ps1 -Mount`. If the enclosure is missing from `usbipd list`, unplug it and plug it in again.
3. Check that the folder list is complete.
4. Run the same copier command as before.

If `/mnt/d` is no longer a mounted drive, the copier tries to mount it again and stops if that fails. Otherwise the copy would go into the WSL virtual disk on C:.

## The destination drive lost power

Data can still be in a cache, in Windows or in the drive, when it already counts as written. After a power cut or a Windows crash it may be gone, although the map says it was copied.

**"bad areas: 0" and a matching file size do not prove this copy.** `ddrescue` does not read an area again once the map marks it as rescued. It would finish in a moment, report no bad areas, and leave the lost part as it is. `verify-staged.sh` has the same limit, because it reads the map and the sizes. `chkdsk` only checks the NTFS structures.

First check the filesystem in Windows with `chkdsk D:`, and repair it with `chkdsk D: /f` if it reports errors. Then choose one of these.

### Copy the disk again

This is the simple choice if the source drive is healthy.

```bash
sudo ./vmfs-copy.sh --vm "VM name" --restart --yes
```

`--restart` moves the old image, its map and its log into `.vmfs-recovery/set-aside` and copies that image from the start. If the copier does not know that the VM folder came from this datastore, it moves the whole folder. Nothing is deleted, so there has to be room for both copies. If this run is interrupted, continue without `--restart`, or it starts over again.

Otherwise it only covers images that went through `ddrescue`. Smaller files are skipped if their size and time still match. To copy a VM completely again, rename its folder in the destination and run the copier without `--restart`. It sets the old maps aside by itself.

If you do it by hand, move the image and its map away together. With only the map gone, the copier does not trust the image that is left, and asks before it does anything.

### Compare it with the source

This only makes sense for an image whose map shows that everything was read. Both files are read completely:

```bash
sudo sha256sum "/mnt/vmfs/VM/VM-flat.vmdk" "/mnt/d/VM/VM-flat.vmdk"
```

The two sums must be equal. Compare the smaller files the same way.

### If the source drive is failing

Do not hash it and do not copy from it again and again. Every full read can be its last. [Image the whole disk](damaged-datastore.md#1-image-the-disk) once to another drive, mount the image, and compare or copy from there.

## Avoiding it

- Give the enclosures their own power supply, or use a powered hub.
- Run one copy at a time.
- Do not let the PC sleep during a copy.

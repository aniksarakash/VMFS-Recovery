# Restoring on ESXi

These steps run on the new host. They follow Broadcom's documentation and have not been tested as part of this project's tests. [General support for ESXi 8 ends on 11 October 2027](https://knowledge.broadcom.com/external/article/459135/end-of-general-support-for-vsphere-80.html).

**After a security incident:** keep the source disk unchanged as evidence, start the VM on a port group with no uplink, and scan it before you reconnect it or reuse a password. A VM that boots is not proof that it is clean.

## Register and start

Enable SSH on the host, then copy the folder from WSL:

```bash
scp -r "/mnt/d/VM" root@HOST:/vmfs/volumes/DATASTORE/
```

On the host:

```bash
vim-cmd solo/registervm "/vmfs/volumes/DATASTORE/VM/VM.vmx"
vim-cmd vmsvc/getallvms
```

Before the first start:

- If the VM has snapshots, read [the next section](#snapshots).
- Connect the network adapter to an isolated port group. The old port group probably does not exist on this host.
- Check the memory and CPU settings against the new host.

When ESXi asks whether the VM was moved or copied, "moved" keeps its UUID and MAC address, and "copied" creates new ones. Broadcom warns that a new UUID and MAC address [can affect guest applications and backups](https://knowledge.broadcom.com/external/article/342208), so "moved" suits a VM whose original will never run again. Choose "copied" if the original may still run, or [if you do not know](https://knowledge.broadcom.com/external/article/320246).

If the copier reported unreadable areas, expect damage inside the guest. Check its filesystems and restore affected files from a backup. Keep an untouched copy of the image before you let `chkdsk` or `fsck` change anything.

## Snapshots

Keep every snapshot file. `VM-000001.vmdk` and its `-delta.vmdk` or `-sesparse.vmdk` hold everything written after the snapshot was taken. [All of them have to be present](https://knowledge.broadcom.com/external/article/315391/), together with the base disk.

`verify-staged.sh` fails if a file is missing or a `parentCID` does not match. On the host, check the chain from the newest descriptor, the one the `.vmx` names:

```bash
grep -i filename VM.vmx
vmkfstools -e VM-000001.vmdk
```

To merge the chain into a new disk, clone from that newest descriptor. Do this for each disk of the VM:

```bash
vmkfstools -i VM-000001.vmdk merged.vmdk
```

Then attach `merged.vmdk` to the VM in place of the old disk. Keep the old chain until the VM has booted and you have found recent data in it.

## Changed block tracking

The copier leaves out `*-ctk.vmdk`, the files that backup software uses to find changed blocks. A descriptor can still name one in its `changeTrackPath` line, and the `.vmx` can still say `ctkEnabled = "TRUE"`.

If the VM does not start and the error mentions a change tracking file, use [Broadcom's steps](https://knowledge.broadcom.com/external/article/322285/vm-poweron-fails-with-error-change-track.html), with the VM powered off:

1. Back up the `.vmx`, then set every `ctkEnabled` entry in it to `"FALSE"`.
2. Put a `#` in front of the `changeTrackPath` line in each `.vmdk` descriptor, including snapshots.
3. Run `vim-cmd vmsvc/reload VMID` and start the VM.

Turn tracking on again afterwards if your backup software needs it. Expect its next backup to be a full one.

## A disk descriptor is missing

`vmkfstools -i` cannot rebuild a missing descriptor, because it needs that descriptor to read the disk. [Broadcom's method](https://knowledge.broadcom.com/external/article?legacyId=1002511) makes a new one. In short, with a backup copy of the flat file and in the VM's folder on the host:

1. `ls -l VM-flat.vmdk` gives the exact size in bytes.
2. `vmkfstools -c SIZE -d thin temp.vmdk` creates a disk of that size.
3. `rm -i temp-flat.vmdk`, then `mv -i temp.vmdk VM.vmdk`.
4. In `VM.vmdk`, change the extent name to `VM-flat.vmdk`. Remove the `ddb.thinProvisioned` line if the original was not thin.
5. `vmkfstools -e VM.vmdk` should say that the disk chain is consistent.

Read the full page first. It covers the paravirtual SCSI controller, and the method does not work for encrypted disks. If the VM has snapshots, the content ID in the new descriptor must also match the `parentCID` of the first snapshot. A missing snapshot descriptor has [its own page](https://knowledge.broadcom.com/external/article/327862/recreating-a-missing-virtual-disk-vmdk-d.html).

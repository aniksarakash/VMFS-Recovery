#!/usr/bin/env bash
# When vmfs-copy.sh may unmount the source or the destination drive, and when it
# must not. Every mount tool is a stub and vmfs6-fuse is a harmless process.
# Usage: tests/copy-mount.sh [path to vmfs-copy.sh]
. "$(dirname "$0")/stubs.sh"

for t in umount fusermount; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/unmounts"\ntouch "%s/unmounted"\n' "$t" "$tmp" "$tmp" > "$bin/$t"
done
printf '#!/usr/bin/env bash\nrm -f "%s/unmounted"; touch "%s/remounted"\n' "$tmp" "$tmp" > "$bin/vmfs6-fuse"
printf '#!/usr/bin/env bash\necho "NAME=\\"sdz1\\" SIZE=\\"1000\\" FSTYPE=\\"VMFS_volume_member\\" TYPE=\\"part\\""\n' > "$bin/lsblk"
printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/mount"

sed -i '2i [[ $* == *PKNAME* ]] && { echo sdz; exit; }' "$bin/lsblk"
printf '#!/usr/bin/env bash\n[[ $1 == --setro ]] && echo "$2" >> "%s/setro"\necho "${RO:-1}"\n' "$tmp" > "$bin/blockdev"
real_readlink=$(command -v readlink)
printf '#!/usr/bin/env bash\n[[ $2 == /sys/* ]] && { echo "/sys/${BUS:-usb1}/sdz"; exit; }\nexec "%s" "$@"\n' "$real_readlink" > "$bin/readlink"
chmod +x "$bin/blockdev" "$bin/readlink"

fresh() { rm -f "$tmp"/unmount* "$tmp/remounted"; [[ -n $daemon ]] && kill "$daemon" 2>/dev/null; start_daemon; sleep 0.3; }
untouched() { [[ ! -e $tmp/unmounts ]] && kill -0 "$daemon" 2>/dev/null; }

fresh; LS=slow run slow
check "a slow listing is busy, and vmfs6-fuse keeps running" '(( rc == 1 )) && untouched && said "busy or slow"'
fresh; LS=slow answer slow2 y
check "a slow listing is never offered for unmounting" '(( rc == 1 )) && untouched && ! said "Unmount .*\?"'
fresh; LS=denied run denied
check "a root-only mount is not called stale" '(( rc == 1 )) && untouched && said "Run this script with sudo"'

for how in gone empty; do
  fresh; LS=$how run "yes-$how"
  check "$how: --yes does not unmount" '(( rc == 1 )) && untouched && said "was left as it is"'
done
fresh; LS=gone answer no n
check "answering no leaves the mount alone" '(( rc == 1 )) && untouched'
fresh; LS=gone PS_LIST="77 77 ddrescue ddrescue a b c" answer busy y
check "no question while ddrescue runs" '(( rc == 1 )) && untouched && said "ddrescue \(pid 77\)"'
fresh; LS=gone PS_LIST="78 78 vmfs-copy.sh bash ./vmfs-copy.sh" answer busy2 y
check "another copier counts as a copy" '(( rc == 1 )) && untouched && said "vmfs-copy.sh \(pid 78\)"'
fresh; LS=gone PS_LIST="78 78 vmfs-copy.sh bash /mnt/c/Users/First Last/vmfs-copy.sh --all" answer busy4 y
check "also when its path contains a space" '(( rc == 1 )) && untouched && said "vmfs-copy.sh \(pid 78\)"'
fresh; LS=gone PS_LIST=fail answer busy3 y
check "an unreadable process list counts as a copy" '(( rc == 1 )) && untouched'
for how in gone empty; do
  # A shell that started this copier is not another copy.
  fresh; LS=$how PS_LIST="82 82 bash bash -lc sudo ./vmfs-copy.sh --all" answer "agreed-$how" $'y\ny\ny'
  check "$how: after a yes it is unmounted, mounted again and copied" \
    '(( rc == 0 )) && [[ -s $tmp/unmounts ]] && ! kill -0 "$daemon" 2>/dev/null && said "vm copied"'
done
check "the disk and its partition are set read-only before the mount" '[[ $(sort -u "$tmp/setro" | xargs) == "/dev/sdz /dev/sdz1" ]]'
fresh; touch "$tmp/unmounted"; RO=0 run writable
check "a disk that stays writable is reported" '(( rc == 0 )) && said "/dev/sdz could not be set read-only"'
fresh; rm "$tmp/setro"; touch "$tmp/unmounted"; BUS=pci0 run internal
check "only the partition is set read-only when the disk is not USB" '[[ $(sort -u "$tmp/setro") == /dev/sdz1 ]]'

printf '#!/usr/bin/env bash\necho "$*" >> "%s/mounts"; exit 1\n' "$tmp" > "$bin/mount"
fresh; DEST_ON=/ PS_LIST="81 81 rsync rsync a b" run drive --dest /mnt/z/none
check "a missing drive is not mounted over a running copy" '(( rc == 1 )) && [[ ! -e $tmp/mounts ]]'
fresh; DEST_ON=/mnt/z run drive --dest /mnt/z/none
check "a missing folder does not unmount a working drive" '(( rc == 1 )) && untouched && said "is mounted at /mnt/z"'
fresh; DEST_ON=/mnt/z DF_RC=1 run drive --dest /mnt/z/none
check "--yes does not unmount a drive that returns errors" '(( rc == 1 )) && untouched'
fresh; DEST_ON=/mnt/z DF_RC=1 PS_LIST="79 79 rsync rsync a b" answer drive y --dest /mnt/z/none
check "nor does a yes while rsync runs" '(( rc == 1 )) && untouched && said "rsync \(pid 79\)"'

fresh; touch "$tmp/hold"
HOLD="$tmp/hold" run one > /dev/null & first=$!
for ((i = 0; i < 100; i++)); do [[ -e $tmp/hold.started ]] && break; sleep 0.3; done
run one
check "a second copy to the same destination does not start" '(( rc == 1 )) && said "Another copy to .* is running"'
run two
check "a copy to another destination does" '(( rc == 0 ))'
run three --mapdir "$tmp/one/.vmfs-recovery"
check "two copies do not use one map folder at the same time" '(( rc == 1 )) && said "Another copy to .* is running"'
rm "$tmp/hold"; wait "$first"
run one
check "the lock is free again afterwards" '(( rc == 0 ))'
PS_LIST="80 80 ddrescue ddrescue /x $tmp/four/vm/vm-flat.vmdk /y" run four --dest "$tmp/four/"
check "a ddrescue that writes there without a lock also counts" '(( rc == 1 )) && said "Another copy to .* is running"'
finish

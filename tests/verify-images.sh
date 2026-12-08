#!/usr/bin/env bash
# Runs verify-staged.sh on small fake VM folders in a temporary directory.
# Usage: tests/verify-images.sh [path to verify-staged.sh]
set -uo pipefail
script=${1:-$(dirname "$0")/../verify-staged.sh}
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
fails=0

disk() {  # $1 = folder, $2 = disk name; 1 MiB with an MBR signature
  head -c 1048576 /dev/zero > "$1/$2-flat.vmdk"
  printf '\x55\xaa' | dd of="$1/$2-flat.vmdk" bs=1 seek=510 conv=notrunc 2>/dev/null
  printf '# Disk DescriptorFile\nCID=aaaa0001\nparentCID=ffffffff\nRW 2048 VMFS "%s-flat.vmdk"\n' "$2" > "$1/$2.vmdk"
}
make_vm() {  # a folder named "box" whose files are named "sql", with two disks
  d="$tmp/$1/box"; m="$tmp/$1/.vmfs-recovery"; mkdir -p "$d" "$m"
  disk "$d" sql; disk "$d" sql_1
  printf '%s\n' 'memSize = "1024"' 'uuid.bios = "56"' 'sched.swap.derivedName = "x"' \
    'scsi0:0.fileName = "sql.vmdk"' 'scsi0:1.fileName = "sql_1.vmdk"' > "$d/sql.vmx"
}
map() { printf '0x0  +  1\n0x00000000  0x00080000  +\n0x00080000  0x00080000  %s\n# Finished\n' "$1" > "$m/box--sql-flat.vmdk.map"; }
run() { out=$(bash "$script" --dest "$tmp/$1" --src "$tmp/none" </dev/null 2>&1); rc=$?; }
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
said()  { grep -qE "$1" <<<"$out"; }

make_vm good; map +; run good
check "a good copy passes, whatever its folder is called" '(( rc == 0 )) && said "every byte was read"'
check "it does not claim more than it checked" '! said "100%|byte for byte" && said "do not compare"'
make_vm clean; sed -i /derivedName/d "$d/sql.vmx"; map +; run clean
check "a fresh copy without backups gives no warning" '(( rc == 0 )) && said "NO PROBLEMS FOUND"'
out=$(timeout 60 bash "$script" --menu --dest "$tmp/clean" --src "$tmp/none" </dev/null 2>&1); rc=$?
check "a menu without input ends" '(( rc == 1 ))'
make_vm short; truncate -s 4096 "$d/sql_1-flat.vmdk"; run short
check "a truncated second disk fails" '(( rc == 1 )) && said "sql_1-flat.vmdk is TRUNCATED"'
make_vm gone; rm "$d"/sql_1*; run gone
check "a disk the .vmx needs is missing" '(( rc == 1 )) && said "uses sql_1.vmdk"'
make_vm orphan; rm "$d/sql_1.vmdk"; run orphan
check "an image without a descriptor fails" '(( rc == 1 )) && said "no descriptor points at sql_1-flat"'
make_vm lost; map -; run lost
check "unreadable areas are reported apart" '(( rc == 3 )) && said "524288 bytes that could not be read"'
make_vm pending; map /; run pending
check "a full-size image that was never finished fails" '(( rc == 1 )) && said "524288 bytes were never read"'

bin="$tmp/bin"; mkdir "$bin"
printf '#!/usr/bin/env bash\necho "9 ddrescue -v /mnt/vmfs/$WRITING/x /mnt/d/$WRITING/x m"\n' > "$bin/pgrep"; chmod +x "$bin/pgrep"
make_vm busy; rm "$d"/sql_1*; WRITING=box PATH="$bin:$PATH" run busy
check "a disk still to be copied is a warning, but not exit code 0" '(( rc == 1 )) && said "warn.*sql_1.vmdk.*still running"'
make_vm other; rm "$d"/sql_1*; WRITING=box2 PATH="$bin:$PATH" run other
check "a copy of another VM does not excuse a missing disk" '(( rc == 1 )) && said "FAIL.*uses sql_1.vmdk"'
make_vm delta; head -c 70000 /dev/zero > "$d/sql-000001-delta.vmdk"
printf '0x0  +  1\n0x00000000  0x00080000  +\n' > "$m/box--sql-000001-delta.vmdk.map"; run delta
check "a snapshot file shorter than its map fails" '(( rc == 1 )) && said "sql-000001-delta.vmdk holds 70000 bytes"'
make_vm keys; printf '%s\n' '#!/usr/bin/vmware' 'guestinfo.my-key/a = "1"' >> "$d/sql.vmx"; run keys
check "comments and unusual keys in a .vmx are accepted" '(( rc == 0 )) && said "every line parses"'
make_vm maps; mkdir "$tmp/maps/maps"; map +; mv "$m"/* "$tmp/maps/maps/"
out=$(bash "$script" --dest "$tmp/maps" --src "$tmp/none" --mapdir "$tmp/maps/maps" </dev/null 2>&1); rc=$?
check "the map folder is not taken for a VM" '(( rc == 0 )) && said "every byte was read"'
make_vm backup; cp "$d/sql.vmx" "$d/sql.vmx.original"; mkdir -p "$tmp/live/box"; cp "$d/sql.vmx" "$tmp/live/box/"
out=$(bash "$script" --dest "$tmp/backup" --src "$tmp/live" </dev/null 2>&1); rc=$?
check "a .vmx backup is compared with the file it came from" 'said "sql.vmx.original is byte-identical"'
(( fails == 0 )) && echo "All passed." || { echo "$fails failed."; exit 1; }

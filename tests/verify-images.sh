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
(( fails == 0 )) && echo "All passed." || { echo "$fails failed."; exit 1; }

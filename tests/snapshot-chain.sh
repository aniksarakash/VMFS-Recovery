#!/usr/bin/env bash
# Runs verify-staged.sh against small fake VM folders in a temporary directory.
# Usage: tests/snapshot-chain.sh [path to verify-staged.sh]
set -uo pipefail
script=${1:-$(dirname "$0")/../verify-staged.sh}
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
fails=0

make_vm() {  # $1 = case name; a base disk and two snapshots
  local d="$tmp/$1/dest/vm"
  mkdir -p "$d" "$tmp/$1/src"
  head -c 1048576 /dev/zero > "$d/vm-flat.vmdk"
  printf '# Disk DescriptorFile\nCID=aaaa0001\nparentCID=ffffffff\nRW 2048 VMFS "vm-flat.vmdk"\n' > "$d/vm.vmdk"
  printf '# Disk DescriptorFile\nCID=aaaa0002\nparentCID=AAAA0001\nparentFileNameHint="/vmfs/volumes/ds/vm/vm.vmdk"\nRW 2048 SESPARSE "vm-000001-sesparse.vmdk"\n' > "$d/vm-000001.vmdk"
  printf '# Disk DescriptorFile\nCID=aaaa0003\nparentCID=aaaa0002\nparentFileNameHint="vm-000001.vmdk"\nRW 2048 SESPARSE "vm-000002-sesparse.vmdk"\n' > "$d/vm-000002.vmdk"
  echo data > "$d/vm-000001-sesparse.vmdk"
  echo data > "$d/vm-000002-sesparse.vmdk"
}
run() { out=$(bash "$script" --dest "$tmp/$1/dest" --src "$tmp/$1/src" --vm vm </dev/null 2>&1); }
has()   { grep -qE "$2" <<<"$out" && echo "ok    $1" || { echo "FAIL  $1"; fails=$((fails+1)); }; }
hasnt() { grep -qE "$2" <<<"$out" && { echo "FAIL  $1"; fails=$((fails+1)); } || echo "ok    $1"; }

make_vm intact; echo mem > "$tmp/intact/dest/vm/vm.vmem"; run intact
hasnt "snapshot files are never listed for removal" 'remove before.*-00000'
hasnt "saved memory is never listed for removal" 'remove before.*vmem'
has   "an intact chain is reported" '\[ ok \].*snapshot chain is linked \(2 '
has   "the user is told to keep the files" 'keep every snapshot file'

make_vm parent; rm "$tmp/parent/dest/vm/vm-000001.vmdk"; run parent
has "a missing parent fails" '\[FAIL\].*vm-000002.vmdk needs vm-000001.vmdk'

make_vm cid; sed -i 's/^CID=aaaa0002/CID=bbbb0002/' "$tmp/cid/dest/vm/vm-000001.vmdk"; run cid
has "a parent that does not match fails" '\[FAIL\].*expects parent CID aaaa0002.*bbbb0002'

make_vm delta; rm "$tmp/delta/dest/vm/vm-000002-sesparse.vmdk"; run delta
has "a missing snapshot data file fails" '\[FAIL\].*vm-000002.vmdk needs vm-000002-sesparse.vmdk'

make_vm empty; : > "$tmp/empty/dest/vm/vm-000002-sesparse.vmdk"; run empty
has   "an empty snapshot data file fails" '\[FAIL\].*vm-000002-sesparse.vmdk is empty'
hasnt "and the chain is not called linked" 'chain is linked'

make_vm cut; mkdir "$tmp/cut/src/vm"; echo "more data" > "$tmp/cut/src/vm/vm-000002-sesparse.vmdk"; run cut
has "a snapshot data file that differs in size from the source fails" '\[FAIL\].*has 5 bytes, the source has 10'

make_vm zeros; echo 'scsi0:0.fileName = "vm-000002.vmdk"' > "$tmp/zeros/dest/vm/vm.vmx"
head -c 400 /dev/zero > "$tmp/zeros/dest/vm/vm-000002.vmdk"; run zeros
has "a damaged descriptor that the .vmx names fails" '\[FAIL\].*uses vm-000002.vmdk, which is not a valid disk descriptor'

(( fails == 0 )) && echo "All passed." || { echo "$fails failed."; exit 1; }

#!/usr/bin/env bash
# Runs vmfs-copy.sh on small files in a temporary directory. ddrescue, rsync,
# findmnt and the mount tools are stubs, so no drive is read or mounted.
# Usage: tests/copy-results.sh [path to vmfs-copy.sh]
set -uo pipefail
script=$(realpath "${1:-$(dirname "$0")/../vmfs-copy.sh}")
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
fails=0
bin="$tmp/bin"; src="$tmp/src"; mkdir -p "$bin" "$src/vm"
real_awk=$(command -v awk)

# The source counts as mounted: only the lookup in /proc/mounts is replaced.
cat > "$bin/awk" <<STUB
#!/usr/bin/env bash
[[ \${!#} == /proc/mounts ]] && exit 0
exec "$real_awk" "\$@"
STUB
cat > "$bin/findmnt" <<'STUB'
#!/usr/bin/env bash
echo "$DEST_ON"
STUB
cat > "$bin/df" <<'STUB'
#!/usr/bin/env bash
echo Avail; echo "${FREE:-1000000000}"
STUB
# Copies the file in full and exits 0, as ddrescue does after bad sectors.
cat > "$bin/ddrescue" <<'STUB'
#!/usr/bin/env bash
a=("$@"); from=${a[-3]}; to=${a[-2]}; map=${a[-1]}
cp "$from" "$to"
{ echo "# Mapfile. Created by GNU ddrescue version 1.27"
  echo "0x00000000     +               1"
  echo "0x00000000  0x00180000  +"
  echo "0x00180000  0x00080000  $LAST_BLOCK"
  [[ $LAST_BLOCK == '*' ]] || echo "# Finished"; } > "$map"
echo "pct rescued:   75.00%, bad areas:        0"
STUB
cat > "$bin/rsync" <<'STUB'
#!/usr/bin/env bash
a=("$@"); from=${a[-2]}; to=${a[-1]}
for f in "$from"*; do
  skip=0
  for x in "$@"; do [[ $x == "--exclude=/$(basename "$f")" ]] && skip=1; done
  (( skip )) || [[ -n ${DROP:-} && $f == *"$DROP" ]] || cp "$f" "$to"
done
STUB
for t in sudo mount umount fusermount lsblk blkid vmfs6-fuse nsenter; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/unexpected"\nexit 1\n' "$t" "$tmp" > "$bin/$t"
done
chmod +x "$bin"/*

head -c 2097152 /dev/zero > "$src/vm/vm-flat.vmdk"
echo 'memSize = "1024"' > "$src/vm/vm.vmx"
echo nvram > "$src/vm/vm.nvram"

run() {  # $1 = case name, the rest are extra arguments
  local c=$1; shift; dest="$tmp/$c"; mkdir -p "$dest"
  out=$(PATH="$bin:$PATH" LAST_BLOCK=${LAST_BLOCK:-+} DEST_ON=${DEST_ON:-/mnt/d} \
    bash "$script" --src "$src" --dest "$dest" --all --yes --no-sudo --big-mb 2 "$@" </dev/null 2>&1); rc=$?
}
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
said()  { grep -qE "$1" <<<"$out"; }

run clean
check "a full copy passes" '(( rc == 0 )) && said "vm copied: no read errors"'

LAST_BLOCK=- run lost
check "unreadable sectors are not a clean copy" '(( rc == 3 )) && ! said "\[ ok \].*(successfully|vm copied)"'
check "the lost bytes are counted" 'said "finished with 524288 bytes that could not be read"'

LAST_BLOCK='*' run pending
check "a full-size image with blocks still to read fails" '(( rc == 1 )) && said "524288 bytes are still unread"'

DROP=vm.nvram run short
check "a missing small file fails" '(( rc == 1 )) && said "vm.nvram: source has 6 bytes, copy has missing"'

DEST_ON=/ run nodrive
check "a destination on the root filesystem is refused" '(( rc == 1 )) && [[ -z $(ls -A "$dest") ]]'

DEST_ON=/ run local --allow-local-dest
check "--allow-local-dest accepts it" '(( rc == 0 ))'

FREE=1000 run full
check "too little space stops an unattended copy" '(( rc != 0 )) && [[ ! -e $dest/vm ]]'

mkdir -p "$tmp/edited/vm"; echo 'memSize = "4096"' > "$tmp/edited/vm/vm.vmx"; echo '# mine' >> "$tmp/edited/vm/vm.vmx"
run edited
check "an edited .vmx survives a second run" '(( rc == 0 )) && grep -q mine "$dest/vm/vm.vmx"'
run edited --refresh-vmx
check "--refresh-vmx replaces it" '! grep -q mine "$dest/vm/vm.vmx"'

check "no mount tool was called" '[[ ! -e $tmp/unexpected ]]'
(( fails == 0 )) && echo "All passed." || { echo "$fails failed."; exit 1; }

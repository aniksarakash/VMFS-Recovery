# Sourced by the tests of vmfs-copy.sh. Sets up a temporary directory with a
# small fake VM and stub commands, so no drive is read, mounted or unmounted.
set -uo pipefail
script=$(realpath "${1:-$(dirname "$0")/../vmfs-copy.sh}")
tmp=$(mktemp -d) || exit 2
daemon=''
trap '[[ -n $daemon ]] && kill "$daemon" 2>/dev/null; grep -s "^/tmp/vmfs-copy-[0-9]*.lock$" "$tmp/locks" | sort -u | xargs -r rm -f; rm -rf "$tmp"' EXIT
fails=0
bin="$tmp/bin"; src="$tmp/src"; mkdir -p "$bin" "$src/vm"
real_awk=$(command -v awk); real_ls=$(command -v ls); real_mkdir=$(command -v mkdir)

# The source counts as mounted until a stub unmounts it: only the lookup in
# /proc/mounts is replaced.
cat > "$bin/awk" <<STUB
#!/usr/bin/env bash
[[ \${!#} == /proc/mounts ]] && { [[ ! -e "$tmp/unmounted" ]]; exit; }
exec "$real_awk" "\$@"
STUB
# LS says how a listing of the source ends: slow, gone, empty or denied.
cat > "$bin/ls" <<STUB
#!/usr/bin/env bash
if [[ \$1 == -1* && ! -e "$tmp/remounted" ]]; then
  case \${LS:-} in
    slow) exit 124 ;;
    gone) echo "ls: cannot access: Input/output error" >&2; exit 2 ;;
    empty) exit 0 ;;
    denied) echo "ls: cannot open directory: Permission denied" >&2; exit 2 ;;
  esac
fi
exec "$real_ls" "\$@"
STUB
cat > "$bin/mkdir" <<STUB
#!/usr/bin/env bash
[[ \${!#} == /mnt/* ]] && exit 1
exec "$real_mkdir" "\$@"
STUB
cat > "$bin/findmnt" <<'STUB'
#!/usr/bin/env bash
echo "$DEST_ON"
STUB
cat > "$bin/df" <<'STUB'
#!/usr/bin/env bash
echo Avail; echo "${FREE:-1000000000}"
exit "${DF_RC:-0}"
STUB
# PS_LIST holds extra lines of: pid, process group, name, command line.
cat > "$bin/ps" <<'STUB'
#!/usr/bin/env bash
[[ ${PS_LIST:-} == fail ]] && exit 1
echo "1 1 init /sbin/init"; echo "${PS_LIST:-}"
STUB
# UUID is the datastore id; "none" means that it cannot be read.
cat > "$bin/blkid" <<'STUB'
#!/usr/bin/env bash
[[ ${UUID:-} == none ]] && exit 2
echo "UUID_SUB=${UUID:-aaaa-1}"
STUB
# Git Bash has no flock, so perl takes the lock on the given descriptor.
cat > "$bin/flock" <<STUB
#!/usr/bin/env bash
readlink "/proc/\$\$/fd/\$2" >> "$tmp/locks"
exec perl -e 'open(F, "<&=", shift) or exit 2; exit !flock(F, 6)' "\$2"
STUB
# Copies the file in full and exits 0, as ddrescue does after bad sectors.
cat > "$bin/ddrescue" <<'STUB'
#!/usr/bin/env bash
a=("$@"); from=${a[-3]}; to=${a[-2]}; map=${a[-1]}
[[ -n ${HOLD:-} ]] && touch "$HOLD.started"
while [[ -n ${HOLD:-} && -e $HOLD ]]; do sleep 0.2; done
cp "$from" "$to"
[[ -n ${SHORT:-} ]] && truncate -s "$SHORT" "$to"
{ echo "# Mapfile. Created by GNU ddrescue version 1.27"
  echo "# Command line: ddrescue $*"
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
for t in sudo mount umount fusermount lsblk vmfs6-fuse nsenter; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/unexpected"\nexit 1\n' "$t" "$tmp" > "$bin/$t"
done
chmod +x "$bin"/*

head -c 2097152 /dev/zero > "$src/vm/vm-flat.vmdk"
echo 'memSize = "1024"' > "$src/vm/vm.vmx"
echo nvram > "$src/vm/vm.nvram"

start_daemon() {  # a harmless process that looks like vmfs6-fuse serving $src
  echo disk > "$tmp/disk.img"
  (exec -a vmfs6-fuse tail -F "$tmp/disk.img" "$src") >/dev/null 2>&1 &
  daemon=$!; disown
}
run() {  # $1 = case name, the rest are extra arguments
  local c=$1; shift; dest="$tmp/$c"; mkdir -p "$dest"
  out=$(PATH="$bin:$PATH" LAST_BLOCK=${LAST_BLOCK:-+} DEST_ON=${DEST_ON:-/mnt/d} \
    bash "$script" --src "$src" --dest "$dest" --all --yes --no-sudo --big-mb 2 "$@" </dev/null 2>&1); rc=$?
}
# Runs without --yes and with the terminal check switched off. $1 = case name,
# $2 = the answers, the rest are extra arguments.
answer() {
  local c=$1 a=$2; shift 2; dest="$tmp/$c"; mkdir -p "$dest"
  sed 's/\[\[ ! -t 0 \]\]/false/' "$script" > "$tmp/asking.sh"
  out=$(PATH="$bin:$PATH" LAST_BLOCK=${LAST_BLOCK:-+} DEST_ON=${DEST_ON:-/mnt/d} \
    bash "$tmp/asking.sh" --src "$src" --dest "$dest" --all --no-sudo --big-mb 2 "$@" <<<"$a" 2>&1); rc=$?
}
# Without --yes or --all, to $dest. Standard input comes from the caller.
menu() {
  out=$(PATH="$bin:$PATH" LAST_BLOCK=+ DEST_ON=/mnt/d timeout 60 \
    bash "$script" --src "$src" --dest "$dest" --no-sudo --big-mb 2 "$@" 2>&1); rc=$?
}
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
said()  { grep -qE "$1" <<<"$out"; }
finish() { (( fails == 0 )) && echo "All passed." || { echo "$fails failed."; exit 1; }; }

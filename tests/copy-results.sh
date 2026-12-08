#!/usr/bin/env bash
# Runs vmfs-copy.sh on small files in a temporary directory. ddrescue, rsync,
# findmnt and the mount tools are stubs, so no drive is read or mounted.
# Usage: tests/copy-results.sh [path to vmfs-copy.sh]
. "$(dirname "$0")/stubs.sh"
start_daemon

run clean
check "a full copy passes" '(( rc == 0 )) && said "vm copied: no read errors"'

LAST_BLOCK=- run lost
check "unreadable sectors are not a clean copy" '(( rc == 3 )) && ! said "\[ ok \].*(successfully|vm copied)"'
check "the lost bytes are counted" 'said "finished with 524288 bytes that could not be read"'

LAST_BLOCK=- SHORT=1572864 run tail
check "an unreadable end still gives an image of full size" '(( rc == 3 )) && (( $(stat -c %s "$dest/vm/vm-flat.vmdk") == 2097152 ))'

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

run edited; echo '# mine' >> "$dest/vm/vm.vmx"; run edited
check "an edited .vmx survives a second run" '(( rc == 0 )) && grep -q mine "$dest/vm/vm.vmx"'
run edited --refresh-vmx
check "--refresh-vmx replaces it" '! grep -q mine "$dest/vm/vm.vmx"'

run dry --dry-run
check "a dry run leaves the destination empty" '(( rc == 0 )) && [[ -z $(ls -A "$dest") ]]'
mkdir "$tmp/moved"; menu --menu <<<$'7\n6\n'"$tmp/moved"$'\nb\n1\ny'
check "a destination set in the menu gets its map folder" '[[ -s $tmp/moved/vm/vm-flat.vmdk && -s $tmp/moved/.vmfs-recovery/vm--vm-flat.vmdk.map ]]'
mkdir "$tmp/eof"; dest="$tmp/eof"; menu --menu </dev/null
check "a menu without input ends, and nothing is copied" '(( rc == 1 )) && [[ ! -e $dest/vm ]]'
menu --all </dev/null
check "a missing answer is not a yes" '(( rc == 1 )) && [[ ! -e $dest/vm ]] && said "No answer"'

mkdir "$src/A-vm"; echo a > "$src/A-vm/a.vmx"
run exact --vm vm
check "--vm takes the folder with that exact name" '(( rc == 0 )) && [[ -e $dest/vm && ! -e $dest/A-vm ]]'
run part --vm A-
check "a partial name is refused with --yes" '(( rc == 1 )) && said "A-vm" && [[ ! -e $dest/A-vm ]]'
answer part $'y\ny' --vm A-
check "and used after a yes" '(( rc == 0 )) && [[ -e $dest/A-vm && ! -e $dest/vm ]]'
answer many $'y\ny' --vm m
check "two folders that contain the name are refused" '(( rc == 1 )) && [[ ! -e $dest/vm ]]'
cat > "$bin/find" <<STUB
#!/usr/bin/env bash
"$(command -v find)" "\$@"; rc=\$?
[[ "\$*" == "$src -mindepth 1 -maxdepth 1 -type d -print0" ]] && { echo "find: 'SQL': Input/output error" >&2; exit 1; }
exit \$rc
STUB
chmod +x "$bin/find"; run listing; rm "$bin/find"
check "an error in the folder list ends with exit code 1" '(( rc == 1 )) && said "SQL.: Input/output error" && [[ -e $dest/vm ]]'

check "no mount tool was called" '[[ ! -e $tmp/unexpected ]]'
finish

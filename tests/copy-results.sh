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

mkdir -p "$tmp/edited/vm"; echo 'memSize = "4096"' > "$tmp/edited/vm/vm.vmx"; echo '# mine' >> "$tmp/edited/vm/vm.vmx"
run edited
check "an edited .vmx survives a second run" '(( rc == 0 )) && grep -q mine "$dest/vm/vm.vmx"'
run edited --refresh-vmx
check "--refresh-vmx replaces it" '! grep -q mine "$dest/vm/vm.vmx"'

check "no mount tool was called" '[[ ! -e $tmp/unexpected ]]'
finish

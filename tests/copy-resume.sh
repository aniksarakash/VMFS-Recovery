#!/usr/bin/env bash
# When vmfs-copy.sh resumes a disk image, when it refuses to, and that --restart
# only moves old files. ddrescue and the rest are stubs.
# Usage: tests/copy-resume.sh [path to vmfs-copy.sh]
. "$(dirname "$0")/stubs.sh"

old_copy() {  # an image and a map that says all of it was read
  dest="$tmp/$1"; map="$dest/.vmfs-recovery/vm--vm-flat.vmdk.map"; mkdir -p "$dest/vm" "$dest/.vmfs-recovery"
  head -c 2097152 /dev/zero | tr '\0' 'o' > "$dest/vm/vm-flat.vmdk"
  printf '# Command line: ddrescue /s/vm/vm-flat.vmdk /d/vm/vm-flat.vmdk m\n0x0  +  1\n0x00000000  0x00200000  +\n' > "$map"
}
kept()  { head -c 3 "$dest/vm/vm-flat.vmdk" | grep -q ooo; }
aside() { compgen -G "$dest/.vmfs-recovery/set-aside/*--vm--vm-flat.vmdk/$1" >/dev/null; }

old_copy restart; run restart --restart
check "--restart copies the disk again" '(( rc == 0 )) && ! kept'
check "the old image and its map are moved together" \
  'aside vm-flat.vmdk && aside "*.map" && grep -q ooo "$dest"/.vmfs-recovery/set-aside/*/vm-flat.vmdk'
run restart --restart
check "a second --restart keeps both old copies" '(( rc == 0 )) && (( $(ls -d "$dest"/.vmfs-recovery/set-aside/*/ | wc -l) == 2 ))'
old_copy space; FREE=1000 run space --restart
check "--restart needs room for a whole new copy" '(( rc == 1 )) && kept && ! aside "*"'
old_copy rsync; run rsync --restart --no-ddrescue
check "--restart without ddrescue is refused" '(( rc == 1 )) && kept'
old_copy stuck; printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/mv"; chmod +x "$bin/mv"; run stuck --restart; rm "$bin/mv"
check "nothing is copied when the old files cannot be moved" '(( rc == 1 )) && kept && [[ ! -e $dest/vm/vm.vmx ]]'
finish

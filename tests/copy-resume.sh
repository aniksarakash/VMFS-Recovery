#!/usr/bin/env bash
# When vmfs-copy.sh resumes a disk image, when it refuses to, and that --restart
# only moves old files. ddrescue and the rest are stubs.
# Usage: tests/copy-resume.sh [path to vmfs-copy.sh]
. "$(dirname "$0")/stubs.sh"
start_daemon

old_copy() {  # an image and a map that says all of it was read
  dest="$tmp/$1"; map="$dest/.vmfs-recovery/vm--vm-flat.vmdk.map"; mkdir -p "$dest/vm" "$dest/.vmfs-recovery"
  head -c 2097152 /dev/zero | tr '\0' 'o' > "$dest/vm/vm-flat.vmdk"
  printf '# Command line: ddrescue %s %s m\n0x0  +  1\n0x00000000  0x00200000  +\n' \
    {"$src","$dest"}/vm/vm-flat.vmdk > "$map"
}
known() { printf 'vmfs_uuid=aaaa-1\nfolder=vm\n' > "$dest/.vmfs-recovery/vm.folder.id"; }  # its origin is on record
kept()  { head -c 3 "$dest/vm/vm-flat.vmdk" | grep -q ooo; }
aside() { compgen -G "$dest/.vmfs-recovery/set-aside/*--vm--vm-flat.vmdk/$1" >/dev/null; }

old_copy restart; known; run restart --restart
check "--restart copies the disk again" '(( rc == 0 )) && ! kept'
check "the old image and its map are moved together" \
  'aside vm-flat.vmdk && aside "*.map" && grep -q ooo "$dest"/.vmfs-recovery/set-aside/*/vm-flat.vmdk'
check "a finished copy is not told to run again" '! said "Run the copier again"'
run restart --restart
check "a second --restart keeps both old copies" '(( rc == 0 )) && (( $(ls -d "$dest"/.vmfs-recovery/set-aside/*/ | wc -l) == 2 ))'
old_copy space; FREE=1000 run space --restart
check "--restart needs room for a whole new copy" '(( rc == 1 )) && kept && ! aside "*"'
old_copy rsync; run rsync --restart --no-ddrescue
check "--restart without ddrescue is refused" '(( rc == 1 )) && kept'
old_copy stuck; known; printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/mv"; chmod +x "$bin/mv"; run stuck --restart; rm "$bin/mv"
check "nothing is copied when the old files cannot be moved" '(( rc == 1 )) && kept && [[ ! -e $dest/vm/vm.vmx ]]'
old_copy again; known; LAST_BLOCK='*' run again --restart
check "an unfinished --restart is continued without --restart" '(( rc == 1 )) && said "again without --restart"'

# A copy made by this version, then its image is marked so a new copy shows.
own_copy() {
  run "$1"; map="$dest/.vmfs-recovery/vm--vm-flat.vmdk.map"
  printf ooo | dd of="$dest/vm/vm-flat.vmdk" conv=notrunc 2>/dev/null
  rm -f "$dest/vm/vm.nvram"
}
# The ddrescue stub always copies, so this one shows what a finished map does.
cat > "$bin/ddrescue" <<'STUB'
#!/usr/bin/env bash
a=("$@"); [[ -s ${a[-1]} ]] && { echo resumed; exit 0; }
cp "${a[-3]}" "${a[-2]}"; printf '0x0  +  1
0x00000000  0x00200000  +
' > "${a[-1]}"
STUB
untouched() { (( rc == 1 )) && kept && [[ -s $map && ! -e $dest/vm/vm.nvram ]] && ! aside "*"; }

own_copy same; run same
check "a copy of the same disk is continued" '(( rc == 0 )) && kept && [[ -s $dest/vm/vm.nvram ]]'
own_copy second; UUID=bbbb-2 run second
check "a second datastore does not touch the first copy" 'untouched && ! said "Run the copier again" && said "vmfs_uuid was aaaa-1 and is now bbbb-2"'
UUID=bbbb-2 run second --adopt-map "$map"
check "--adopt-map cannot override another datastore" 'untouched'
UUID=none run second
check "an unreadable UUID is not trusted with --yes" 'untouched && said "Cannot confirm"'
UUID=none run second --adopt-map "$map"
check "--adopt-map accepts it, and the known UUID is kept" '(( rc == 0 )) && kept && grep -qx vmfs_uuid=aaaa-1 "$map.id"'
own_copy fresh; rm -r "$dest/vm"; UUID=none run fresh
check "a new copy does not inherit the UUID of an old one" '(( rc == 0 )) && grep -qx vmfs_uuid= "$map.id" && grep -qx vmfs_uuid= "$dest/.vmfs-recovery/vm.folder.id"'
own_copy mtime; touch -d "2020-01-01" "$src/vm/vm-flat.vmdk"; run mtime
check "a changed source is refused" 'untouched && said "different: source_mtime"'
own_copy moved; mkdir "$tmp/moved2"; mv "$dest"/* "$dest/.vmfs-recovery" "$tmp/moved2"; dest="$tmp/moved2"; map="${map/moved/moved2}"; run moved2
check "a copy at another path is refused" 'untouched && said "different: destination"'
run moved2 --adopt-map "$map"
check "and continues with --adopt-map" '(( rc == 0 )) && kept && grep -q "^destination=.*moved2" "$map.id"'
own_copy rs; run rs --no-ddrescue
check "rsync does not replace an image made by ddrescue" 'untouched'

old_copy legacy; run legacy
check "a map without an identity is not used with --yes" 'untouched && said "adopt-map"'
answer legacy $'y
n'
check "nor after a no" 'untouched'
answer legacy $'y
y'
check "it is used after a yes" '(( rc == 0 )) && kept && [[ -s $map.id ]]'

old_copy nomap; mv "$map" "$tmp/outside.map"; HOME="$tmp" run nomap
check "a map in the home folder is ignored, and the image kept" '(( rc == 1 )) && kept && ! aside "*" && [[ ! -e $map ]]'
run nomap --adopt-map "$tmp/outside.map"
check "--adopt-map takes a map from outside" '(( rc == 0 )) && kept && [[ -s $map && -s $map.id && -s $tmp/outside.map ]]'
printf '# Command line: ddrescue a b c\n0x00000000  0x00200000  +\n' > "$tmp/stray.map"; run stray --adopt-map "$tmp/stray.map"
check "a map that fits no image is named" '(( rc == 0 )) && said "stray.map was not used"'
old_copy nomap2; known; rm "$map"; answer nomap2 $'y
y'
check "an image without a map is moved aside after a yes" '(( rc == 0 )) && ! kept && aside vm-flat.vmdk'
old_copy half; truncate -s 4096 "$dest/vm/vm-flat.vmdk"; run half --adopt-map "$map"
check "a map that claims more than the image holds is never used" 'untouched && said "cannot be used"'
old_copy gone; known; rm "$dest/vm/vm-flat.vmdk"; run gone
check "a map without its image is set aside and the disk copied" '(( rc == 0 )) && [[ -s $dest/vm/vm-flat.vmdk ]] && aside "*.map"'

# The folder around the images: rsync replaces files there without any map.
whole() { compgen -G "$dest/.vmfs-recovery/set-aside/*--vm/$1" >/dev/null; }
first() { run "$@"; echo one > "$dest/vm/small.vmdk"; }
echo two > "$src/vm/small.vmdk"
first rsync2 --no-ddrescue; UUID=bbbb-2 run rsync2 --no-ddrescue
check "rsync does not write over a VM from another datastore" '(( rc == 1 )) && grep -q one "$dest/vm/small.vmdk" && said "another datastore"'
run rsync2 --no-ddrescue
check "the same datastore can be copied again" '(( rc == 0 )) && grep -q two "$dest/vm/small.vmdk"'
first other; UUID=bbbb-2 run other --restart
check "--restart moves a VM from another datastore aside as a whole" \
  '(( rc == 0 )) && grep -q one "$dest"/.vmfs-recovery/set-aside/*--vm/vm/small.vmdk && whole "*.map" && grep -q two "$dest/vm/small.vmdk"'
mkdir -p "$tmp/unknown/vm"; echo one > "$tmp/unknown/vm/small.vmdk"; run unknown
check "a folder of unknown origin is left alone with --yes" '(( rc == 1 )) && grep -q one "$dest/vm/small.vmdk" && [[ ! -e $dest/vm/vm.vmx ]]'
answer unknown $'y
y'
check "and is used after a yes" '(( rc == 0 )) && grep -q two "$dest/vm/small.vmdk"'
rm "$src/vm/small.vmdk"

# Two VM names that give the same map name. Only the first may use it.
mv "$src/vm" "$tmp/vm.keep"; mkdir "$src/SQL Server" "$src/SQL_Server"
head -c 2097152 /dev/zero | tr '\0' '1' > "$src/SQL Server/SQL Server-flat.vmdk"
head -c 2097152 /dev/zero | tr '\0' '2' > "$src/SQL_Server/SQL_Server-flat.vmdk"
run share
check "two images never share a map" '(( rc == 1 )) && said "share a map" && [[ ! -e $dest/SQL_Server ]] && cmp -s {"$src","$dest"}/"SQL Server/SQL Server-flat.vmdk"'
run share --vm SQL_Server
check "nor in a second run" '(( rc == 1 )) && [[ ! -e $dest/SQL_Server ]]'
run share --vm SQL_Server --restart
check "--restart does not take the map of an image that is still there" '(( rc == 1 )) && [[ -s $dest/.vmfs-recovery/SQL_Server--SQL_Server-flat.vmdk.map ]]'
rm -r "$src"/SQL*; mv "$tmp/vm.keep" "$src/vm"

# The first disk takes long enough for something else to change the second .id.
cp "$src/vm/vm-flat.vmdk" "$src/vm/vm_1-flat.vmdk"
sed -i '2i for i in "${@: -1:1}"; do d=${i%/*}; for j in "$d"/*.map.id; do [[ $j == "$i.id" ]] || echo destination=/else > "$j"; done; done' "$bin/ddrescue"
run swapped
check "the map record is checked again before each disk" '(( rc == 1 )) && said "changed since this run started" && [[ $(ls "$dest"/vm/*-flat.vmdk | wc -l) == 1 ]]'
finish

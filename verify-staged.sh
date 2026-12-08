#!/usr/bin/env bash
#===============================================================================
# verify-staged.sh - checks the VM folders that vmfs-copy.sh made
#
# Read-only. Checks sizes, ddrescue maps, descriptors, snapshot links and VM
# settings. It does not compare contents or start a VM.
#
# Run inside WSL2, after vmfs-copy.sh. Safe to run while a copy is in progress -
# an unfinished image is then a warning, but the exit code is still 1.
#
# Every folder with .vmdk or .vmx files is checked. The expected size of an image
# comes from its own descriptor. --ram and --vcpu only apply when you pass them.
#
#   ./verify-staged.sh                       # menu
#   ./verify-staged.sh --dest /mnt/d         # destination drive
#   ./verify-staged.sh --vm NAME             # only this VM folder
#   ./verify-staged.sh --src  /mnt/vmfs      # source mount, to compare sizes and .vmx backups
#   ./verify-staged.sh --ram  8192           # require this memSize per VM
#   ./verify-staged.sh --vcpu 4              # require this numvcpus per VM
#   ./verify-staged.sh --host-ram 32768      # host RAM for the budget check
#   ./verify-staged.sh --menu                # open the menu
#   ./verify-staged.sh --mapdir DIR          # if the copier used --mapdir
#
# Exit code: 0 no failures, 1 failures, 3 images whole except unreadable areas
#===============================================================================

set -uo pipefail

DEST="/mnt/d"
SRC="/mnt/vmfs"
WANT_RAM=8192                     # only enforced when --ram is passed
WANT_VCPU=4                       # only enforced when --vcpu is passed
RAM_SET=0
VCPU_SET=0
HOST_RAM=32768                    # host RAM in MB, for budget check
HOST_RESERVE=6144                 # what ESXi itself needs of it
FORCE_MENU=0
SPECIFIC_VM=""
MAPDIR=""                         # ddrescue maps; default <DEST>/.vmfs-recovery

ORIG_ARGS=("$@")

while (($#)); do
  case $1 in
    --dest)     DEST=${2:?}; shift 2 ;;
    --src)      SRC=${2:?};  shift 2 ;;
    --mapdir)   MAPDIR=${2:?}; shift 2 ;;
    --ram)      WANT_RAM=${2:?};  RAM_SET=1;  shift 2 ;;
    --vcpu)     WANT_VCPU=${2:?}; VCPU_SET=1; shift 2 ;;
    --host-ram) HOST_RAM=${2:?}; shift 2 ;;
    --vm)       SPECIFIC_VM=${2:?}; shift 2 ;;
    --menu|-m)  FORCE_MENU=1; shift ;;
    -h|--help)  sed -n '3,24p' "$0" | sed 's/^#\{1,\} \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

MENU_LOOP=0
if [[ -t 0 && -t 1 ]] && (( ${#ORIG_ARGS[@]} == 0 )) || (( FORCE_MENU )); then
  MENU_LOOP=1
fi

#------------------------------------------------------------------------------
# Cosmetics & UI Styling
#------------------------------------------------------------------------------
if [[ -t 1 ]]; then
  B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
  CY=$'\033[38;5;39m'; GR=$'\033[38;5;41m'; YL=$'\033[38;5;214m'; RD=$'\033[38;5;203m'
  MG=$'\033[38;5;177m'; WH=$'\033[38;5;255m'
  BD=$'\033[38;5;244m'
else
  B=''; DIM=''; R=''; CY=''; GR=''; YL=''; RD=''; MG=''; WH=''; BD=''
fi

PASS=0; FAIL=0; WARN=0; INCOMPLETE=0; LOSSY=0
reset_counts() { PASS=0; FAIL=0; WARN=0; INCOMPLETE=0; LOSSY=0; }
ok()   { printf '  %s[ ok ]%s %s\n' "$GR" "$R" "$*"; PASS=$((PASS+1)); }
bad()  { printf '  %s[FAIL]%s %s\n' "$RD" "$R" "$*"; FAIL=$((FAIL+1)); }
warn() { printf '  %s[warn]%s %s\n' "$YL" "$R" "$*"; WARN=$((WARN+1)); }
not_yet() { warn "$* - copy still running"; INCOMPLETE=$((INCOMPLETE+1)); }
info() { printf '  %s\n' "$*"; }
hdr()  { printf '\n%s== %s%s\n' "$CY$B" "$*" "$R"; }
hr()   { printf '  %s\n' "${DIM}────────────────────────────────────────────────────────────────────────${R}"; }

# A FUSE mount stays listed in /proc/mounts after its daemon dies or its disk is
# re-enumerated, so being listed does not mean it can be read. No answer in time
# is not a fault: vmfs6-fuse is slow while a copy reads from it.
PROBE_TIMEOUT=8
probe() {
  if command -v timeout >/dev/null 2>&1; then timeout "$PROBE_TIMEOUT" "$@"; else "$@"; fi
}
src_is_mounted() {
  awk -v want="$1" '$2 == want { hit = 1 } END { exit !hit }' /proc/mounts 2>/dev/null
}
src_state() {   # LIVE, BUSY (no answer in time) or UNREADABLE
  probe ls -1 -- "$1" >/dev/null 2>&1
  case $? in 0) echo LIVE ;; 1|2) echo UNREADABLE ;; *) echo BUSY ;; esac
}

return_or_exit() {
  local code=${1:-0}
  if ((MENU_LOOP)); then
    printf '\n'
    hr
    local ans=""
    read -r -p "  Press [Enter] to return to Main Menu, or 'q' to exit: " ans || exit "$code"
    if [[ $ans =~ ^[qQ] ]]; then
      printf '\n  %sExited.%s\n\n' "$DIM" "$R"
      exit "$code"
    fi
    return 0
  else
    exit "$code"
  fi
}

gib() {
  awk -v b="${1:-0}" 'BEGIN{
    if (b >= 1073741824) printf "%.1f GiB", b/1073741824;
    else                 printf "%.1f MiB", b/1048576
  }'
}

#------------------------------------------------------------------------------
# VM Discovery Helpers
#------------------------------------------------------------------------------
vmx_for() {  # $1 = folder, $2 = basename; the .vmx need not share the folder's name
  local f
  [[ -f "$1/$2.vmx" ]] || for f in "$1"/*.vmx; do [[ -f $f ]] && { echo "$f"; return; }; done
  echo "$1/$2.vmx"
}

copy_in_flight() {   # $1 = folder basename; is a copier writing this VM now?
  command -v pgrep >/dev/null 2>&1 || return 1
  [[ $(pgrep -af '(^|/| )(ddrescue|rsync) ' 2>/dev/null) == *"/$1/"* ]]
}

# Adds up a mapfile: bytes read, bytes given up on, bytes not settled yet.
# ddrescue exits 0 even when it finishes with bad sectors, and its "bad areas"
# count leaves out blocks it has not trimmed or scraped, so only the map can say
# whether an image is whole.
map_tally() {   # $1 = mapfile  $2 = image size  -> "read lost pending"
  local pos size st good=0 lost=0 pending=0
  while read -r pos size st _; do
    [[ $pos == 0x* && $size == 0x* ]] || continue
    case $st in
      +) good=$((good + size)) ;;
      -) lost=$((lost + size)) ;;
      *) pending=$((pending + size)) ;;
    esac
  done < <(grep -a '^0x' -- "$1" 2>/dev/null)
  (( good + lost + pending < ${2:-0} )) && pending=$(( $2 - good - lost ))
  printf '%s %s %s\n' "$good" "$lost" "$pending"
}

# Extents a folder's descriptors name: descriptor, sectors, type, file (tabs).
extents_of() {  # $1 = folder
  local d
  for d in "$1"/*.vmdk; do
    is_descriptor "$d" || continue
    tr -d '\r' < "$d" | sed -nE "s|^(RW\|RDONLY)[[:space:]]+([0-9]+)[[:space:]]+([A-Z0-9]+)[[:space:]]+\"([^\"]+)\".*|$(basename "$d" | sed 's/[&|\\]/\\&/g')\t\2\t\3\t\4|p"
  done
}

expected_bytes() {  # $1 = folder basename, $2 = flat file
  local sec
  sec=$(extents_of "$DEST/$1" | awk -F'\t' -v f="$2" '$4 == f { print $2; exit }')
  if [[ -n $sec ]]; then echo $((sec * 512)); else stat -c %s "$SRC/$1/$2" 2>/dev/null || echo 0; fi
}

get_staged_vms() {
  local list=()
  if [[ -d $DEST ]]; then
    for d in "$DEST"/*/; do
      [[ -d $d ]] || continue
      d=${d%/}
      local n
      n=$(basename "$d")
      [[ $n == .* || $n == '$RECYCLE.BIN' || $n == 'System Volume Information' ]] && continue
      [[ -n $MAPDIR && $d -ef $MAPDIR ]] && continue
      compgen -G "${d//[/\\[}/*.vm[dx]*" >/dev/null && list+=("$n")
    done
  fi
  printf '%s\n' "${list[@]:-}"
}

#------------------------------------------------------------------------------
# Dashboard Header & Target Card
#------------------------------------------------------------------------------
show_header() {
  printf '\n'
  printf '  %s╔══════════════════════════════════════════════════════════════════════════╗%s\n' "$CY" "$R"
  printf '  %s║%s      %sCheck of copied VMs%s                                                 %s║%s\n' "$CY" "$R" "$B$WH" "$R" "$CY" "$R"
  printf '  %s║%s      %sSizes  •  ddrescue Maps  •  Descriptors  •  VM Settings       %s     %s║%s\n' "$CY" "$R" "$DIM" "$R" "$CY" "$R"
  printf '  %s╚══════════════════════════════════════════════════════════════════════════╝%s\n' "$CY" "$R"
}

show_target_card() {
  local vms=()
  while IFS= read -r l; do [[ -n $l ]] && vms+=("$l"); done < <(get_staged_vms)

  local src_st="${RD}UNMOUNTED / OFFLINE${R}"
  if src_is_mounted "$SRC"; then
    case $(src_state "$SRC") in
      LIVE) src_st="${GR}${B}LIVE FUSE MOUNT${R}" ;;
      BUSY) src_st="${YL}${B}MOUNTED, BUSY OR SLOW${R}" ;;
      *)    src_st="${RD}${B}MOUNTED, NOT READABLE${R}" ;;
    esac
  elif [[ -d $SRC ]] && [[ -n $(probe ls -A "$SRC" 2>/dev/null) ]]; then
    src_st="${YL}${B}READABLE DIRECTORY${R}"
  fi

  local total_bytes=0
  for n in "${vms[@]:-}"; do
    local f
    for f in "$DEST/$n"/*-flat.vmdk; do
      [[ -f $f ]] && total_bytes=$((total_bytes + $(stat -c %s "$f" 2>/dev/null || echo 0)))
    done
  done

  local budget=$(( HOST_RAM - HOST_RESERVE ))
  local req_str="Default (advisory)"
  if ((RAM_SET || VCPU_SET)); then
    req_str=""
    ((RAM_SET)) && req_str+="RAM: ${WANT_RAM}MB "
    ((VCPU_SET)) && req_str+="vCPU: ${WANT_VCPU}"
  fi

  printf '\n'
  printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
  printf '  %s│%s  %sVERIFICATION TARGET & HOST CONFIGURATION%s                                %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  printf '  %s│%s  Staged Destination:   %-50s %s│%s\n' "$BD" "$R" "$DEST" "$BD" "$R"
  printf '  %s│%s    Staged VMs Found:   %-50s %s│%s\n' "$BD" "$R" "${#vms[@]} VM folder(s)  ($(gib "$total_bytes") flat images)" "$BD" "$R"
  printf '  %s│%s  Source Datastore:     %-20s  %-28b %s│%s\n' "$BD" "$R" "$SRC" "$src_st" "$BD" "$R"
  printf '  %s│%s  Target Host RAM:      %-50s %s│%s\n' "$BD" "$R" "${HOST_RAM} MB  (ESXi Reserve: ${HOST_RESERVE} MB | Guest Budget: ${budget} MB)" "$BD" "$R"
  printf '  %s│%s  VM Constraints:       %-50s %s│%s\n' "$BD" "$R" "$req_str" "$BD" "$R"
  printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"
}

show_main_menu() {
  printf '\n'
  printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
  printf '  %s│%s  %sOPERATION SELECTOR%s                                                     %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  printf '  %s│%s  %s[1]%s  🔍 Run Complete 9-Point Verification Suite %s(All Staged VMs)%s         %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[2]%s  🎯 Verify Specific Staged VM Folder %s(interactive picker)%s            %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[3]%s  💾 Audit ESXi Host Resource Budget & Sizing Constraints%s           %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s│%s  %s[4]%s  📜 Check Image Sizes & ddrescue Maps%s                                   %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s│%s  %s[5]%s  🗂️ View VM Descriptors & Image Sizes%s                                %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s│%s  %s[6]%s  🧹 Scan for Lock Files & Saved Memory %s(*.lck, *.vmem, *.vmss)%s       %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[7]%s  ⚙️  Configure Verification Constraints %s(Host RAM, Limits)%s           %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[Q]%s  🚪 Exit%s                                                                %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"
}

#------------------------------------------------------------------------------
# Core Verification Checks
#------------------------------------------------------------------------------
declare -A COMPLETE

check_1_image_completeness() {
  local n f name s exp flats maps map good lost pending
  maps=${MAPDIR:-$DEST/.vmfs-recovery}
  hdr "1. Image completeness"
  for n in "$@"; do
    flats=0; COMPLETE[$n]=1
    for f in "$DEST/$n"/*.vmdk; do
      [[ -f $f && $f != *-ctk.vmdk ]] && ! is_descriptor "$f" || continue
      name=$(basename "$f"); s=$(stat -c %s "$f" 2>/dev/null || echo 0)
      if [[ $name == *-flat.vmdk ]]; then
        flats=$((flats+1)); exp=$(expected_bytes "$n" "$name")
        if (( exp == 0 )); then
          COMPLETE[$n]=0; warn "$n: $name holds $(gib "$s"), but no descriptor says how large it should be"
        elif (( s == exp )); then
          ok "$n: $name has the declared size, $s bytes ($(gib "$s"))"
        elif (( s > exp )); then
          COMPLETE[$n]=0; bad "$n: $name has $s bytes, larger than the $exp bytes declared"
        else
          # Short is only benign while a copier is actually writing the file.
          COMPLETE[$n]=0; INCOMPLETE=$((INCOMPLETE + 1))
          if copy_in_flight "$n"; then warn "$n: $name has $s of $exp bytes - copy still running"
          else bad "$n: $name is TRUNCATED - $s of $exp bytes, no copy process is running"; fi
        fi
      fi
      map="$maps/${n// /_}--${name// /_}.map"
      if [[ ! -f $map ]]; then
        info "       $name has no ddrescue map, so unreadable sectors cannot be ruled out here"
        continue
      fi
      read -r good lost pending < <(map_tally "$map" "$s")
      if (( pending > 0 )); then
        COMPLETE[$n]=0; INCOMPLETE=$((INCOMPLETE + 1))
        if copy_in_flight "$n"; then warn "$n: $name still has $pending bytes to read"
        else bad "$n: $name is unfinished - $pending bytes were never read"; fi
      elif (( good + lost > s )); then
        COMPLETE[$n]=0; bad "$n: $name holds $s bytes, but its map covers $((good + lost)) - the file was cut short, or the map is not its own"
      elif (( lost > 0 )); then
        LOSSY=$((LOSSY + 1)); warn "$n: $name finished with $lost bytes that could not be read"
      else
        ok "$n: $name - the map shows every byte was read"
      fi
    done
    (( flats )) || { COMPLETE[$n]=0; bad "$n: no flat image found under $DEST/$n"; }
  done
}

check_2_boot_structures() {
  local n f name sig gpt flats
  hdr "2. Partition tables (first two sectors only)"
  for n in "$@"; do
    flats=(); for f in "$DEST/$n"/*-flat.vmdk; do [[ -f $f ]] && flats+=("$f"); done
    for f in "${flats[@]}"; do
      name=$(basename "$f")
      sig=$(od -An -tx1 -j510 -N2 "$f" 2>/dev/null | tr -d ' \n')
      gpt=$(od -An -c -j512 -N8 "$f" 2>/dev/null | tr -d ' \n')
      if [[ $gpt == EFIPART && $sig == 55aa ]]; then ok "$n: $name has a GPT partition table"
      elif [[ $sig == 55aa ]]; then ok "$n: $name has an MBR boot signature"
      # A data disk can be used without partitions, so only a lone disk fails.
      elif (( ${#flats[@]} == 1 )) && [[ ${COMPLETE[$n]:-0} == 1 ]]; then bad "$n: $name has no partition table"
      else warn "$n: $name has no partition table (normal for some data disks, or the copy is unfinished)"
      fi
    done
  done
}

is_descriptor() {  # a descriptor is a small text file; delta and flat files are not
  [[ -f $1 ]] || return 1
  (( $(stat -c %s "$1" 2>/dev/null || echo 999999) <= 65536 )) || return 1
  grep -aqm1 '^# Disk DescriptorFile' "$1" 2>/dev/null
}

desc_value() {  # $1 = descriptor, $2 = key
  grep -am1 -i "^$2[[:space:]]*=" "$1" 2>/dev/null | sed -e 's/^[^=]*=[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/"//g'
}

# Writes made after a snapshot live only in the snapshot files, so the whole
# chain has to be there, and each link has to match the parent it was made from.
check_snapshot_chain() {  # $1 = folder basename
  local n=$1 dir="$DEST/$1" d name hint parent want have ext size live links=0 broken=0 missing=bad
  copy_in_flight "$n" && missing=not_yet
  for d in "$dir"/*.vmdk; do
    is_descriptor "$d" || continue
    hint=$(desc_value "$d" parentFileNameHint)
    [[ -n $hint ]] || continue
    links=$((links+1))
    name=$(basename "$d")
    parent="$dir/${hint##*/}"
    if [[ ! -f $parent ]]; then
      $missing "$n: snapshot $name needs ${hint##*/}, which is not in $dir"; broken=1
    else
      want=$(desc_value "$d" parentCID); have=$(desc_value "$parent" CID)
      if [[ -z $want || ${want,,} != "${have,,}" ]]; then
        bad "$n: snapshot $name expects parent CID ${want:-unset}, but ${hint##*/} has ${have:-unset}"; broken=1
      fi
    fi
    while IFS= read -r ext; do
      ext=${ext##*/}
      [[ -n $ext ]] || continue
      if [[ ! -f "$dir/$ext" ]]; then $missing "$n: snapshot $name needs $ext, which is not in $dir"; broken=1; continue; fi
      size=$(stat -c %s "$dir/$ext" 2>/dev/null || echo 0)
      live=$(probe stat -c %s "$SRC/$n/$ext" 2>/dev/null)
      if (( size == 0 )); then $missing "$n: $ext is empty, so what was written after snapshot $name is not here"; broken=1
      elif [[ -n $live && $live != "$size" ]]; then $missing "$n: $ext has $size bytes, the source has $live"; broken=1; fi
    done < <(sed -nE 's/^(RW|RDONLY)[[:space:]][^"]*"([^"]+)".*/\2/p' "$d")
  done
  (( links )) || return 0
  (( broken )) || ok "$n: snapshot chain is linked ($links snapshot descriptor(s), file contents not checked)"
  info "$n: keep every snapshot file. They hold everything written after the snapshot was taken."
}

check_3_descriptor_agreement() {
  local n dir f d sec typ ext s list missing
  hdr "3. Every disk the VM needs is here"
  for n in "$@"; do
    dir="$DEST/$n"; list=$(extents_of "$dir"); missing=bad
    copy_in_flight "$n" && missing=not_yet
    while IFS=$'\t' read -r d sec typ ext; do
      [[ $typ == VMFS ]] || continue
      if [[ ! -f "$dir/$ext" ]]; then $missing "$n: $d needs $ext, which is not in $dir"; continue; fi
      s=$(stat -c %s "$dir/$ext" 2>/dev/null || echo 0)
      if (( sec * 512 == s )); then ok "$n: $d and $ext agree on the size (contents not compared)"
      else $missing "$n: $d declares $((sec * 512)) bytes, $ext holds $s"; fi
    done <<<"$list"
    for f in "$dir"/*-flat.vmdk; do
      [[ -f $f ]] || continue
      awk -F'\t' -v f="$(basename "$f")" '$4 == f { hit = 1 } END { exit !hit }' <<<"$list" \
        || $missing "$n: no descriptor points at $(basename "$f")"
    done
    f=$(vmx_for "$dir" "$n")
    [[ -f $f ]] && while IFS= read -r d; do
      [[ -f "$dir/${d##*/}" ]] || $missing "$n: the .vmx uses $d, which is not in $dir"
      [[ ! -f "$dir/${d##*/}" ]] || is_descriptor "$dir/${d##*/}" \
        || $missing "$n: the .vmx uses $d, which is not a valid disk descriptor"
    done < <(tr -d '\r' < "$f" | sed -nE 's/^[a-z]+[0-9]+:[0-9]+\.fileName[[:space:]]*=[[:space:]]*"(.*\.vmdk)".*/\1/Ip')
    check_snapshot_chain "$n"
  done
}

check_4_vmx_structure() {
  local target_vms=("$@")
  hdr "4. vmx structure"
  for n in "${target_vms[@]}"; do
    local f; f=$(vmx_for "$DEST/$n" "$n")
    [[ -f $f ]] || { bad "$n: no vmx at $f"; continue; }
    local dup cr mal
    dup=$(sed 's/[[:space:]]*=.*//' "$f" | grep -vE '^(#|$)' | sort | uniq -d)
    [[ -z $dup ]] && ok "$n: no duplicate keys" || bad "$n: duplicate keys: $(echo $dup)"
    cr=$(tr -cd '\r' < "$f" | wc -c)
    [[ $cr -eq 0 ]] && ok "$n: LF endings, no CR" || bad "$n: $cr CR bytes - ESXi wants LF"
    mal=$(grep -vE '^[^[:space:]="#][^[:space:]="]*[[:space:]]*=[[:space:]]*".*"[[:space:]]*$|^[[:space:]]*(#.*)?$' "$f" 2>/dev/null || true)
    [[ -z $mal ]] && ok "$n: every line parses as key = \"value\"" || bad "$n: malformed -> $mal"
  done
}

check_5_dead_host_keys() {
  local target_vms=("$@")
  hdr "5. Settings from the old host, CD-ROM"
  for n in "${target_vms[@]}"; do
    local f; f=$(vmx_for "$DEST/$n" "$n")
    [[ -f $f ]] || continue
    local clean=1
    for k in 'numa\.autosize' 'migrate\.hostLog' 'migrate\.hostlog' \
             'sched\.swap\.derivedName' 'cdrom-image' '/vmfs/volumes/'; do
      grep -qE "$k" "$f" 2>/dev/null && { warn "$n: still contains $k"; clean=0; }
    done
    ((clean)) && ok "$n: no dead-host keys, no absolute /vmfs/volumes path"

    local cdrom
    cdrom=$(awk -F. '/[.]deviceType = "atapi-cdrom"/{print $1; exit}' "$f" 2>/dev/null || true)
    if [[ -z $cdrom ]]; then
      ok "$n: no CD-ROM device to detach"
    else
      grep -q "^$cdrom[.]fileName = .auto detect.$"   "$f" 2>/dev/null && ok "$n: $cdrom auto detect"        || warn "$n: $cdrom fileName"
      grep -q "^$cdrom[.]startConnected = .FALSE.$"   "$f" 2>/dev/null && ok "$n: $cdrom startConnected off" || warn "$n: $cdrom startConnected"
    fi
  done
}

check_6_sizing_and_budget() {
  local target_vms=("$@")
  hdr "6. Sizing - and the rule that stops power-on"
  local total=0
  local budget=$(( HOST_RAM - HOST_RESERVE ))
  for n in "${target_vms[@]}"; do
    local f; f=$(vmx_for "$DEST/$n" "$n")
    [[ -f $f ]] || continue
    local v m c
    v=$(grep -oP '(?<=^numvcpus = ")[0-9]+'             "$f" 2>/dev/null || echo "")
    m=$(grep -oP '(?<=^memSize = ")[0-9]+'              "$f" 2>/dev/null || echo "")
    c=$(grep -oP '(?<=^cpuid\.coresPerSocket = ")[0-9]+' "$f" 2>/dev/null || echo "")
    if (( RAM_SET )); then
      [[ ${m:-} == "$WANT_RAM" ]] && ok "$n: memSize $m" || bad "$n: memSize ${m:-unset}, expected $WANT_RAM"
    else
      [[ -n ${m:-} ]] && ok "$n: memSize $m MB" || warn "$n: memSize unset"
    fi
    if (( VCPU_SET )); then
      [[ ${v:-} == "$WANT_VCPU" ]] && ok "$n: numvcpus $v" || bad "$n: numvcpus ${v:-unset}, expected $WANT_VCPU"
    else
      [[ -n ${v:-} ]] && ok "$n: numvcpus $v" || ok "$n: numvcpus unset, so 1 vCPU"
    fi
    local c_eff=${c:-1}; v=${v:-1}
    if [[ -n ${v:-} ]] && (( v % c_eff == 0 )); then
      if [[ -n ${c:-} ]]; then
        ok "$n: coresPerSocket $c divides into numvcpus $v"
      else
        ok "$n: coresPerSocket unset (defaults to 1, divides into numvcpus $v)"
      fi
    else
      bad "$n: coresPerSocket ${c:-1} does not divide into ${v:-unset} - power-on fails"
    fi
    total=$((total + ${m:-0}))
  done

  # Visual Host RAM Allocation Gauge
  local pct=0
  if ((HOST_RAM > 0)); then pct=$(( total * 100 / HOST_RAM )); fi
  local gauge_w=20
  local g_fill=$(( pct * gauge_w / 100 ))
  ((g_fill > gauge_w)) && g_fill=$gauge_w
  local g_empty=$(( gauge_w - g_fill ))
  local g_bar="" gi
  for ((gi=0; gi<g_fill; gi++)); do g_bar+='█'; done
  local g_dim=""
  for ((gi=0; gi<g_empty; gi++)); do g_dim+='░'; done

  printf '\n'
  printf '  %sHost RAM Budget:%s [%s%s%s%s] %d%%  (%d MB of %d MB)\n' \
    "$DIM" "$R" "$CY" "$g_bar" "$DIM" "$g_dim" "$pct" "$total" "$HOST_RAM"
  if (( total <= budget )); then
    ok "leaves $(( (HOST_RAM - total) / 1024 )) GB for ESXi and headroom"
  else
    warn "over budget - ESXi needs about $(( HOST_RESERVE / 1024 )) GB of the $(( HOST_RAM / 1024 )) GB host"
  fi
}

check_7_identity() {
  local target_vms=("$@")
  hdr "7. Disk path and UUID"
  for n in "${target_vms[@]}"; do
    local f; f=$(vmx_for "$DEST/$n" "$n")
    [[ -f $f ]] || continue
    local ref=0 val ref_name=""
    while IFS= read -r val; do
      if [[ $val == "$n.vmdk" || $val == "$n"-*.vmdk || ($val == *.vmdk && $val != /*) ]]; then
        ref=1
        ref_name="$val"
      fi
    done < <(awk -F'"' '/^[a-z]+[0-9]+:[0-9]+[.]fileName = /{print $2}' "$f" 2>/dev/null)
    if (( ref )); then
      ok "$n: disk reference ($ref_name) is relative to its own folder"
    else
      bad "$n: no controller line points at $n.vmdk or snapshot descriptor"
    fi
    grep -q '^uuid.bios = ' "$f" 2>/dev/null && ok "$n: uuid.bios present (Windows activation)" || warn "$n: uuid.bios missing"
    local dname
    dname=$(grep -oP '(?<=^displayName = ").*(?=")' "$f" 2>/dev/null || echo "$n")
    info "       displayName: ${DIM}$dname${R}"
  done
}

check_8_backups() {
  local target_vms=("$@")
  hdr "8. Backups of edited files"
  for n in "${target_vms[@]}"; do
    local found=0
    shopt -s nullglob
    local backups=("$DEST/$n/"*original "$DEST/$n/"*.bak-*)
    shopt -u nullglob
    for b in "${backups[@]:-}"; do
      [[ -e $b ]] || continue
      found=$((found+1))
      case $b in
        *.vmx.original|*.vmx.testcfg-original)
          local orig=${b##*/}; orig="$SRC/$n/${orig%.vmx.*}.vmx"
          if [[ -f $orig ]]; then
            cmp -s "$b" "$orig" \
              && ok "$n: $(basename "$b") is byte-identical to live source" \
              || warn "$n: $(basename "$b") differs from live source vmx"
          else
            # A comparison that never ran is not a pass. Say so, otherwise an
            # unmounted or stale source turns every backup into a green tick.
            warn "$n: preserved $(basename "$b"), but the source is not readable - diff NOT performed"
          fi ;;
        *) ok "$n: preserved $(basename "$b")" ;;
      esac
    done
    (( found )) || info "       $n: no backup of the .vmx here. Keep one before you edit it."
  done
}

check_9_must_not_ship() {
  local target_vms=("$@")
  hdr "9. Lock files and saved memory"
  for n in "${target_vms[@]}"; do
    shopt -s nullglob
    local locks=("$DEST/$n/"*.lck) saved=("$DEST/$n/"*.vmss "$DEST/$n/"*.vmem)
    shopt -u nullglob
    local j
    for j in "${locks[@]}"; do warn "$n: remove before ESXi transfer -> $(basename "$j")"; done
    for j in "${saved[@]}"; do
      warn "$n: $(basename "$j") holds the memory of a suspended VM or a snapshot. Keep it until the VM has booted and its data is checked."
    done
    (( ${#locks[@]} + ${#saved[@]} )) || ok "$n: no lock files, no suspend state, no memory dump"
  done
}

#------------------------------------------------------------------------------
# Full 9-Point Verification Suite
#------------------------------------------------------------------------------
run_full_verification() {
  local target_vms=("$@")
  if ((${#target_vms[@]} == 0)); then
    while IFS= read -r l; do [[ -n $l ]] && target_vms+=("$l"); done < <(get_staged_vms)
  fi

  if ((${#target_vms[@]} == 0)); then
    printf '\n'
    warn "No VM folders with a -flat.vmdk or .vmdk found under '$DEST'."
    info "Run ${CY}./vmfs-copy.sh${R} first to stage VMs to ${B}$DEST${R}."
    return 1
  fi

  reset_counts
  printf '\n%sChecking %d copied VM folder(s) under %s%s\n' "$B" "${#target_vms[@]}" "$DEST" "$R"
  hr

  check_1_image_completeness "${target_vms[@]}"
  check_2_boot_structures "${target_vms[@]}"
  check_3_descriptor_agreement "${target_vms[@]}"
  check_4_vmx_structure "${target_vms[@]}"
  check_5_dead_host_keys "${target_vms[@]}"
  check_6_sizing_and_budget "${target_vms[@]}"
  check_7_identity "${target_vms[@]}"
  check_8_backups "${target_vms[@]}"
  check_9_must_not_ship "${target_vms[@]}"

  # Audit Verdict Card
  printf '\n'
  printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
  printf '  %s│%s  %sVERIFICATION AUDIT SUMMARY%s                                             %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  printf '  %s│%s  PASS: %s%-10d%s  FAIL: %s%-10d%s  WARN: %s%-10d%s           %s│%s\n' \
    "$BD" "$R" "$GR$B" "$PASS" "$R" "$RD$B" "$FAIL" "$R" "$YL$B" "$WARN" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  if (( FAIL == 0 && INCOMPLETE == 0 && LOSSY > 0 )); then
    printf '  %s│%s  STATUS: %s[ %-2d IMAGE(S) HAVE UNREADABLE AREAS - SOME DATA IS LOST ]%s    %s│%s\n' "$BD" "$R" "$RD$B" "$LOSSY" "$R" "$BD" "$R"
  elif (( FAIL == 0 && WARN == 0 && INCOMPLETE == 0 )); then
    printf '  %s│%s  STATUS: %s[ NO PROBLEMS FOUND BY THESE CHECKS ]%s                           %s│%s\n' "$BD" "$R" "$GR$B" "$R" "$BD" "$R"
  elif (( FAIL == 0 && INCOMPLETE == 0 )); then
    printf '  %s│%s  STATUS: %s[ NO FAILURES - REVIEW ADVISORY WARNINGS ABOVE ]%s               %s│%s\n' "$BD" "$R" "$YL$B" "$R" "$BD" "$R"
  elif (( FAIL == 0 )); then
    printf '  %s│%s  STATUS: %s[ %-2d IMAGE(S) INCOMPLETE - STAGING IS NOT FINISHED ]%s           %s│%s\n' "$BD" "$R" "$YL$B" "$INCOMPLETE" "$R" "$BD" "$R"
  else
    printf '  %s│%s  STATUS: %s[ FAILURES DETECTED - RESOLVE BEFORE IMPORTING TO ESXi ]%s       %s│%s\n' "$BD" "$R" "$RD$B" "$R" "$BD" "$R"
  fi
  printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"

  info "These checks cover sizes, ddrescue maps, descriptors and settings. They do not compare"
  info "file contents. Boot each VM on an isolated network before you reuse the source disk."

  # An incomplete image must not exit 0: a wrapper or operator reading only the
  # exit status would otherwise treat a half-copied disk as ready to import.
  (( FAIL || INCOMPLETE )) && return 1
  (( LOSSY )) && return 3
  return 0
}

# Specific VM selector
verify_specific_vm() {
  local all_vms=()
  while IFS= read -r l; do [[ -n $l ]] && all_vms+=("$l"); done < <(get_staged_vms)
  if ((${#all_vms[@]} == 0)); then
    warn "No staged VM folders found under '$DEST'."
    return 1
  fi

  printf '\n%sStaged VMs available for verification:%s\n' "$B" "$R"
  hr
  local i
  for ((i=0; i<${#all_vms[@]}; i++)); do
    printf '  %s[%d]%s %s\n' "$CY" "$((i+1))" "$R" "${all_vms[i]}"
  done
  printf '\n'
  local pick=""
  read -r -p "  Select a VM to verify [1-${#all_vms[@]}, q]: " pick
  if [[ $pick =~ ^[qQ] || -z $pick ]]; then info "Cancelled."; return 0; fi
  if [[ $pick =~ ^[0-9]+$ ]] && ((pick >= 1 && pick <= ${#all_vms[@]})); then
    local chosen="${all_vms[$((pick-1))]}"
    run_full_verification "$chosen"
  else
    warn "Invalid selection '$pick'"
    return 1
  fi
}

configure_constraints() {
  while true; do
    printf '\n'
    printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
    printf '  %s│%s  %sVERIFICATION CONSTRAINTS & LIMITS%s                                      %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
    printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
    printf '  %s│%s  [1] Host RAM Total:        %-45s %s│%s\n' "$BD" "$R" "${HOST_RAM} MB" "$BD" "$R"
    printf '  %s│%s  [2] ESXi Reserved RAM:     %-45s %s│%s\n' "$BD" "$R" "${HOST_RESERVE} MB" "$BD" "$R"
    printf '  %s│%s  [3] Required VM RAM:       %-45s %s│%s\n' "$BD" "$R" "$( ((RAM_SET)) && echo "${WANT_RAM} MB (enforced)" || echo "Flexible (advisory)" )" "$BD" "$R"
    printf '  %s│%s  [4] Required VM vCPU:      %-45s %s│%s\n' "$BD" "$R" "$( ((VCPU_SET)) && echo "${WANT_VCPU} vCPU (enforced)" || echo "Flexible (advisory)" )" "$BD" "$R"
    printf '  %s│%s  [5] Staged Directory:      %-45s %s│%s\n' "$BD" "$R" "$DEST" "$BD" "$R"
    printf '  %s│%s  [6] Source Datastore:      %-45s %s│%s\n' "$BD" "$R" "$SRC" "$BD" "$R"
    printf '  %s│%s  [B] Back to Main Menu%s                                                  %s│%s\n' "$BD" "$R" "$R" "$BD" "$R"
    printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"

    local opt val
    read -r -p "  Select setting to change [1-6, B]: " opt
    case ${opt,,} in
      1)
        read -r -p "  Enter new Host RAM in MB (current: $HOST_RAM): " val
        if [[ $val =~ ^[0-9]+$ ]] && ((val > 0)); then HOST_RAM=$val; ok "Host RAM set to $HOST_RAM MB"; fi
        ;;
      2)
        read -r -p "  Enter ESXi Reserve RAM in MB (current: $HOST_RESERVE): " val
        if [[ $val =~ ^[0-9]+$ ]] && ((val > 0)); then HOST_RESERVE=$val; ok "Host reserve set to $HOST_RESERVE MB"; fi
        ;;
      3)
        read -r -p "  Enter required VM RAM in MB (or 0 for flexible): " val
        if [[ $val =~ ^[0-9]+$ ]]; then
          if ((val > 0)); then WANT_RAM=$val; RAM_SET=1; ok "Enforcing memSize = $WANT_RAM"; else RAM_SET=0; ok "RAM check is flexible"; fi
        fi
        ;;
      4)
        read -r -p "  Enter required VM vCPU count (or 0 for flexible): " val
        if [[ $val =~ ^[0-9]+$ ]]; then
          if ((val > 0)); then WANT_VCPU=$val; VCPU_SET=1; ok "Enforcing numvcpus = $WANT_VCPU"; else VCPU_SET=0; ok "vCPU check is flexible"; fi
        fi
        ;;
      5)
        read -r -p "  Enter new staged destination path (current: $DEST): " val
        if [[ -n $val ]]; then DEST=$val; ok "Destination set to $DEST"; fi
        ;;
      6)
        read -r -p "  Enter source datastore path (current: $SRC): " val
        if [[ -n $val ]]; then SRC=$val; ok "Source set to $SRC"; fi
        ;;
      b|back|q|quit|"")
        break
        ;;
      *)
        warn "Unknown option '$opt'"
        ;;
    esac
  done
}

#------------------------------------------------------------------------------
# Main Execution
#------------------------------------------------------------------------------
show_header

# Non-interactive CLI invocation
if ((!MENU_LOOP)); then
  if [[ -n $SPECIFIC_VM ]]; then
    run_full_verification "$SPECIFIC_VM"
  else
    run_full_verification
  fi
  exit $?
fi

# Interactive Menu Loop
while true; do
  show_target_card
  show_main_menu

  choice=""
  printf '\n'
  read -r -p "  Select an option [1-7, Q]: " choice || [[ -n $choice ]] || exit 1
  choice=${choice:-1}

  all_vms=()
  while IFS= read -r l; do [[ -n $l ]] && all_vms+=("$l"); done < <(get_staged_vms)

  case ${choice,,} in
    1)
      run_full_verification
      return_or_exit $?
      ;;
    2)
      verify_specific_vm
      return_or_exit $?
      ;;
    3)
      reset_counts
      check_6_sizing_and_budget "${all_vms[@]}"
      return_or_exit $?
      ;;
    4)
      reset_counts
      check_1_image_completeness "${all_vms[@]}"
      return_or_exit $?
      ;;
    5)
      reset_counts
      check_3_descriptor_agreement "${all_vms[@]}"
      return_or_exit $?
      ;;
    6)
      reset_counts
      check_9_must_not_ship "${all_vms[@]}"
      return_or_exit $?
      ;;
    7)
      configure_constraints
      ;;
    q|quit|exit|0)
      printf '\n  %sExited.%s\n\n' "$DIM" "$R"
      exit 0
      ;;
    *)
      warn "Unknown choice '$choice'; please select from the menu."
      ;;
  esac
done

#!/usr/bin/env bash
#===============================================================================
# vmfs-copy.sh - interactive VMFS -> destination VM recovery copier
#
# Pulls VM folders off a mounted VMFS datastore onto a destination drive:
# large disk images go through ddrescue (retries + resumable via mapfile),
# small metadata files go through rsync. Live progress bar for both.
#
# Run inside WSL2, AFTER vmfs6-fuse has mounted the datastore.
# Companion to the VMFS-on-USB Recovery & ESXi 8 Restore Playbook.
#
#   ./vmfs-copy.sh                          # interactive menu & dashboard
#   ./vmfs-copy.sh --all --yes              # copy everything, no prompts
#   ./vmfs-copy.sh --src /mnt/vmfs --dest /mnt/d
#   ./vmfs-copy.sh --vm "VM_Folder"         # copy only this VM
#   ./vmfs-copy.sh --dry-run                # show the plan, copy nothing
#   ./vmfs-copy.sh --no-ddrescue            # rsync everything (faster, no retry)
#   ./vmfs-copy.sh --big-mb 512             # ddrescue threshold
#   ./vmfs-copy.sh --keep-logs              # also copy vmware-*.log
#   ./vmfs-copy.sh --no-sudo                # already root / source readable
#   ./vmfs-copy.sh --mapdir /mnt/d/.maps    # where ddrescue mapfiles live
#   ./vmfs-copy.sh --menu                   # force interactive menu mode
#   ./vmfs-copy.sh --allow-local-dest       # destination may be a Linux folder
#   ./vmfs-copy.sh --refresh-vmx            # replace .vmx files you have edited
#   ./vmfs-copy.sh --vm NAME --adopt-map F  # continue from map F, which you know is right
#   ./vmfs-copy.sh --vm NAME --restart      # move old disk images and maps aside, copy again
#
# Exit code: 0 copied, 1 something failed, 3 finished but some data was unreadable
#===============================================================================

set -uo pipefail

# Locate directory of this script so we can reference companion tools (like verify-staged.sh)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#------------------------------------------------------------------------------
# Defaults - override with flags or interactive menu
#------------------------------------------------------------------------------
SRC="/mnt/vmfs"                   # where vmfs6-fuse mounted the datastore
DEST="/mnt/d"                     # destination drive
TARGET_VM=""                      # specific VM folder to target (optional)
MAPDIR=""                         # ddrescue mapfiles + logs; default <DEST>/.vmfs-recovery
BIG_MB=1024                       # files >= this many MB go through ddrescue
ASSUME_ALL=0
ASSUME_YES=0
USE_DDRESCUE=1
KEEP_LOGS=0                       # keep vmware-*.log files from source folder
DRY_RUN=0
ALLOW_LOCAL_DEST=0                # accept a destination on the Linux root filesystem
REFRESH_VMX=0                     # replace staged .vmx files that were edited
RESTART=0                         # set old images and their maps aside first
ADOPT=()                          # maps the user vouches for
declare -A RESTARTED              # only once per image, also when the menu is used again
NO_SUDO=0                         # skip sudo (already root, or source is world-readable)
FORCE_MENU=0
BAR_W=38
SUDO="sudo"                       # ensure_sudo settles this once privileges are known

#------------------------------------------------------------------------------
# Arg parsing
#------------------------------------------------------------------------------
usage() { sed -n '2,28p' "$0" | sed 's/^#\{1,\} \{0,1\}//'; exit 0; }

ORIG_ARGS=("$@")

while (($#)); do
  case $1 in
    --src)          SRC=${2:?missing value}; shift 2 ;;
    --dest)         DEST=${2:?missing value}; shift 2 ;;
    --vm|--target)  TARGET_VM=${2:?missing value}; shift 2 ;;
    --mapdir)       MAPDIR=${2:?missing value}; shift 2 ;;
    --big-mb)       BIG_MB=${2:?missing value}; shift 2 ;;
    --all|-a)       ASSUME_ALL=1; shift ;;
    --yes|-y)       ASSUME_YES=1; shift ;;
    --no-ddrescue)  USE_DDRESCUE=0; shift ;;
    --keep-logs)    KEEP_LOGS=1; shift ;;
    --dry-run|-n)   DRY_RUN=1; shift ;;
    --no-sudo)      NO_SUDO=1; shift ;;
    --allow-local-dest) ALLOW_LOCAL_DEST=1; shift ;;
    --refresh-vmx)  REFRESH_VMX=1; shift ;;
    --restart)      RESTART=1; shift ;;
    --adopt-map)    ADOPT+=("${2:?missing value}"); shift 2 ;;
    --menu|-m)      FORCE_MENU=1; shift ;;
    -h|--help)      usage ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

# Absolute, without a trailing slash, because these paths are compared as text with
# /proc/mounts and command lines. -s leaves links alone and -m reads nothing.
norm_path() { realpath -ms -- "$1"; }
SRC=$(norm_path "$SRC"); DEST=$(norm_path "$DEST")
MAPDIR=$(norm_path "${MAPDIR:-$DEST/.vmfs-recovery}")

# Interactive menu loop is active if invoked interactively without automated run flags
MENU_LOOP=0
if [[ -t 0 && -t 1 ]] && (( !ASSUME_YES && !ASSUME_ALL )) || (( FORCE_MENU )); then
  MENU_LOOP=1
fi

#------------------------------------------------------------------------------
# Cosmetics & UI Styling
#------------------------------------------------------------------------------
if [[ -t 1 ]]; then
  B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
  CY=$'\033[38;5;39m'; GR=$'\033[38;5;41m'; YL=$'\033[38;5;214m'; RD=$'\033[38;5;203m'
  MG=$'\033[38;5;177m'; WH=$'\033[38;5;255m'
  BD=$'\033[38;5;244m' # subtle border
else
  B=''; DIM=''; R=''; CY=''; GR=''; YL=''; RD=''; MG=''; WH=''; BD=''
fi

hr()   { printf '  %s\n' "${DIM}────────────────────────────────────────────────────────────────────────${R}"; }
info() { printf '%s\n' "  $*"; }
ok()   { printf '%s\n' "  ${GR}[ ok ]${R} $*"; }
warn() { printf '%s\n' "  ${YL}[!   ]${R} $*"; }
err()  { printf '%s\n' "  ${RD}[FAIL]${R} $*" >&2; }
die()  {
  err "$*"
  if ((MENU_LOOP)); then
    return_or_exit 1
  else
    exit 1
  fi
}

human() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B K M G T P", u, " "); i=1
    while (b>=1024 && i<6) { b/=1024; i++ }
    if (i==1) printf "%dB", b; else printf "%.1f%s", b, u[i]
  }'
}

bar_str() {   # $1 filled  $2 empty
  local s='' i
  for ((i=0; i<$1; i++)); do s+='█'; done
  for ((i=0; i<$2; i++)); do s+='░'; done
  printf '%s' "$s"
}

draw_bar() {  # $1 pct  $2 suffix
  local pct=${1:-0} suffix=${2:-} filled
  [[ $pct =~ ^[0-9.]+$ ]] || pct=0
  filled=$(awk -v p="$pct" -v w="$BAR_W" 'BEGIN{f=int(p*w/100); if(f<0)f=0; if(f>w)f=w; print f}')
  local empty=$((BAR_W - filled))
  printf '\r    %s[%s%s%s%s]%s %6.2f%%  %s\033[K' \
    "$BD" "$GR" "$(bar_str "$filled" 0)" "$DIM" "$(bar_str 0 "$empty")" "$R" "$pct" "$suffix"
}

# Navigation helper: return to menu or exit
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

#------------------------------------------------------------------------------
# Cleanup / sudo keepalive
#------------------------------------------------------------------------------
KEEPALIVE_PID=""
cleanup() {
  [[ -n $KEEPALIVE_PID ]] && kill "$KEEPALIVE_PID" 2>/dev/null
  printf '\033[?25h'
}
trap cleanup EXIT
trap 'printf "\n"; err "Interrupted. Recovery progress is safely preserved on disk."; exit 130' INT TERM

#------------------------------------------------------------------------------
# Preflight & Escalation
#------------------------------------------------------------------------------
ensure_sudo() {
  SUDO="sudo"
  if ((NO_SUDO)) || [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    SUDO=""
    return 0
  fi
  if ! command -v sudo >/dev/null 2>&1; then
    SUDO=""
    warn "sudo not found - continuing unprivileged. VMFS files are normally root-only (mode 600);"
    return 0
  fi

  if sudo -n -v 2>/dev/null; then
    :
  elif [[ -t 0 ]]; then
    sudo -v || { err "sudo authentication failed. Rerun as root, or with --no-sudo."; return 1; }
  else
    warn "sudo credentials not cached and stdin is piped. Proceeding unprivileged."
    SUDO=""
  fi

  if [[ -z $KEEPALIVE_PID ]] || ! kill -0 "$KEEPALIVE_PID" 2>/dev/null; then
    ( while kill -0 $$ 2>/dev/null; do sudo -n true 2>/dev/null; sleep 50; done ) & KEEPALIVE_PID=$!
  fi
  return 0
}

src_is_mounted() {
  awk -v want="$1" '$2 == want { hit = 1 } END { exit !hit }' /proc/mounts 2>/dev/null
}

#------------------------------------------------------------------------------
# Source mount health: detect, repair and mount the vmfs6-fuse datastore
#
# A FUSE mount outlives its daemon. When the enclosure is unplugged, power
# cycled or re-attached through usbipd, the disk comes back under a different
# /dev node and the old vmfs6-fuse is orphaned: /proc/mounts still lists the
# mount, but every read returns ENOTCONN (Transport endpoint not connected).
# The old daemon may also still run and return other errors or an empty list.
#
# Slow is not stale. vmfs6-fuse answers one request at a time and retries bad
# sectors, so during a rescue a listing can take longer than the probe waits.
#------------------------------------------------------------------------------
PROBE_TIMEOUT=8

probe() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$PROBE_TIMEOUT" "$@"
  else
    "$@"
  fi
}

# LIVE, FREE (not mounted), BUSY (no answer in time), DENIED (root only), STALE
# (reads fail) or EMPTY. A VMFS root always lists its .sf system files, so a
# mounted source with nothing in it is not a working datastore. Anything that is
# not clearly an error counts as BUSY, as in vmfs-attach.ps1.
mount_state() {
  local p=${1:-$SRC} out rc
  src_is_mounted "$p" || { printf 'FREE\n'; return; }
  out=$(probe $SUDO env LC_ALL=C ls -1A -- "$p" 2>&1); rc=$?
  case $rc in
    0) if [[ -n $out ]]; then printf 'LIVE\n'; else printf 'EMPTY\n'; fi ;;
    1|2) if [[ $out == *'Permission denied'* || $out == sudo:* ]]; then printf 'DENIED\n'; else printf 'STALE\n'; fi ;;
    *) printf 'BUSY\n' ;;
  esac
}

# Copies running in any window of this distro, one per line. The copier itself
# counts, because between two disks neither ddrescue nor rsync is running. This
# script and its subshells share a process group, which tells them from others.
# The path may contain spaces. "bash -c ..." is skipped: it may have started this one.
running_copies() {
  local list
  list=$(ps -eo pid=,pgid=,comm=,args= 2>/dev/null) && [[ -n $list ]] \
    || { printf 'unknown, because the process list could not be read\n'; return; }
  awk -v me="$$" '
    $1 == me { own = $2 }
    $3 == "rsync" && / --daemon/ { next }
    $3 == "ddrescue" || $3 == "rsync" { print $3 " (pid " $1 ")"; next }
    $4 ~ /(^|\/)bash$/ && $5 !~ /^-/ && / ([^ ]*\/)?vmfs-copy\.sh( |$)/ { other[$1] = $2 }
    END { for (p in other) if (other[p] != own) print "vmfs-copy.sh (pid " p ")" }' <<<"$list"
}

no_copy_running() {   # false, with a message, while any copy may be running
  local copies; copies=$(running_copies)
  [[ -z $copies ]] && return 0
  err "A copy may be running: ${copies//$'\n'/, }. No mount was changed."
  info "    Let it finish, or stop it in its own window. Close a copier that only shows its menu."
  return 1
}

dev_size() {
  local n=${1#/dev/} f
  f="/sys/class/block/$n/size"
  if [[ -r $f ]]; then
    printf '%s' "$(( $(cat "$f") * 512 ))"
  else
    $SUDO blockdev --getsize64 "$1" 2>/dev/null || printf '0'
  fi
}

# Every partition ESXi tagged as a VMFS volume member, largest first. An ESXi
# system disk carries two: the small one is OSDATA, the large one is the
# datastore, so size is what tells them apart.
vmfs_candidates() {
  local line name size out=''
  while IFS= read -r line; do
    [[ $line == *'FSTYPE="VMFS_volume_member"'* ]] || continue
    [[ $line =~ NAME=\"([^\"]+)\" ]] || continue
    name=${BASH_REMATCH[1]}
    size=0
    [[ $line =~ SIZE=\"([0-9]+)\" ]] && size=${BASH_REMATCH[1]}
    out+="$size /dev/$name"$'\n'
  done < <($SUDO lsblk -b -P -o NAME,SIZE,FSTYPE,TYPE 2>/dev/null)

  if [[ -z $out ]]; then
    while IFS= read -r name; do
      [[ -b $name ]] || continue
      out+="$(dev_size "$name") $name"$'\n'
    done < <($SUDO blkid -t TYPE=VMFS_volume_member -o device 2>/dev/null)
  fi

  [[ -n $out ]] || return 1
  printf '%s' "$out" | sort -rn
}

detect_vmfs_device() {
  local first
  first=$(vmfs_candidates | head -n1)
  [[ -n $first ]] || return 1
  printf '%s\n' "${first#* }"
}

# PIDs of vmfs6-fuse daemons serving exactly this mount point. Matching whole
# argv entries keeps the path out of a regex and never touches a daemon that
# is serving a different datastore.
fuse_pids_for() {
  local p=$1 d args=()
  for d in /proc/[0-9]*; do
    [[ -r "$d/cmdline" ]] || continue
    mapfile -d '' -t args 2>/dev/null < "$d/cmdline" || continue
    [[ ${args[0]:-} =~ (^|/)vmfs6?-fuse$ ]] || continue
    printf '%s\n' "${args[@]:1}" | grep -qxF -e "$p" -e "$p/" || continue
    printf '%s\n' "${d#/proc/}"
  done
}

# Only after the user agreed, and never while a copy runs.
clear_stale_mount() {
  local p=$1 pid
  probe $SUDO fusermount -u -- "$p" 2>/dev/null \
    || probe $SUDO fusermount -uz -- "$p" 2>/dev/null \
    || probe $SUDO umount -l -- "$p" 2>/dev/null \
    || probe $SUDO umount -f -- "$p" 2>/dev/null \
    || true
  sleep 1
  for pid in $(fuse_pids_for "$p"); do $SUDO kill "$pid" 2>/dev/null; done
  sleep 1
  for pid in $(fuse_pids_for "$p"); do $SUDO kill -9 "$pid" 2>/dev/null; done

  $SUDO mkdir -p -- "$p" 2>/dev/null || true
  [[ $(mount_state "$p") == FREE ]]
}

# The same step as in vmfs-attach.ps1: ordinary writes to the source are refused.
# The whole disk only if it is a USB disk, because others may hold a running system.
protect_source() {
  local disk d
  disk=$($SUDO lsblk -n -d -o PKNAME "$1" 2>/dev/null)
  [[ $(readlink -f "/sys/class/block/$disk") == */usb[0-9]* ]] || disk=''
  for d in ${disk:+"/dev/$disk"} "$1"; do
    $SUDO blockdev --setro "$d" 2>/dev/null
    [[ $($SUDO blockdev --getro "$d" 2>/dev/null) == 1 ]] \
      || warn "$d could not be set read-only. vmfs6-fuse still opens it read-only, but nothing stops another command."
  done
}

mount_vmfs_source() {
  local dev=$1 p=$2 out i line
  protect_source "$dev"
  $SUDO mkdir -p -- "$p" 2>/dev/null || true
  out=$($SUDO vmfs6-fuse "$dev" "$p" 2>&1)
  for ((i = 0; i < 20; i++)); do
    [[ $(mount_state "$p") == LIVE ]] && return 0
    sleep 0.5
  done
  if [[ -n $out ]]; then
    while IFS= read -r line; do
      [[ -n $line ]] && info "    ${DIM}${line}${R}"
    done <<<"$out"
  fi
  return 1
}

confirm() {   # $1 prompt  $2 default (y|n)
  local prompt=$1 def=${2:-y} ans=''
  if ((ASSUME_YES)) || [[ ! -t 0 ]]; then
    [[ $def == y ]]
    return
  fi
  read -r -p "  $prompt " ans
  ans=${ans:-$def}
  [[ $ans =~ ^[yY] ]]
}

# Bring $SRC to a readable state, repairing or mounting it as needed.
ensure_source_ready() {
  local state dev n

  state=$(mount_state "$SRC")

  if [[ $state == BUSY && -z $(running_copies) ]]; then
    info "'$SRC' is slow to answer. Waiting up to a minute ..."
    state=$(PROBE_TIMEOUT=60; mount_state "$SRC")
  fi

  case $state in
    LIVE) return 0 ;;
    BUSY)
      warn "'$SRC' is busy or slow, so it was left alone. A running copy or bad sectors can cause this."
      info "    Try again later. If it never answers and no copy is running: sudo umount '$SRC'"
      return 1 ;;
    DENIED)
      err "'$SRC' is mounted, but only root can read it. Run this script with sudo."
      return 1 ;;
    STALE|EMPTY)
      if [[ $state == EMPTY ]]; then warn "'$SRC' is mounted but lists nothing, not even the VMFS system files."
      else warn "'$SRC' is mounted, but listing it fails."; fi
      info "    ${DIM}This happens when the drive was unplugged or attached again: the old${R}"
      info "    ${DIM}vmfs6-fuse still points at the device that is gone.${R}"
      if ! command -v vmfs6-fuse >/dev/null 2>&1; then
        err "vmfs6-fuse is not installed, so it could not be mounted again: sudo apt install vmfs6-tools"
        return 1
      fi
      no_copy_running || return 1
      if ! confirm "No copy is running. Unmount '$SRC' and mount it again? [y/N]:" n; then
        err "'$SRC' was left as it is. Unmount it yourself, then run this again: sudo umount '$SRC'"
        return 1
      fi
      no_copy_running || return 1
      if ! clear_stale_mount "$SRC"; then
        err "Could not unmount '$SRC'. Force it off, then run this again: sudo umount -l '$SRC'"
        return 1
      fi
      ok "Old mount removed."
      state=FREE ;;
  esac

  if [[ $state == FREE ]]; then
    dev=$(detect_vmfs_device) || dev=''
    if [[ -z $dev ]]; then
      warn "Source '$SRC' is not mounted, and no VMFS partition is visible in WSL."
      attach_help
      return 1
    fi
    if ! command -v vmfs6-fuse >/dev/null 2>&1; then
      err "vmfs6-fuse is not installed: sudo apt install vmfs6-tools"
      return 1
    fi
    info "Detected VMFS datastore: ${CY}${dev}${R} ${DIM}($(human "$(dev_size "$dev")"))${R}"
    n=$(vmfs_candidates | wc -l | tr -d ' ')
    if ((n > 1)); then
      info "    ${DIM}$n VMFS partitions present, using the largest. The smaller is ESXi OSDATA.${R}"
      while read -r size cand; do
        info "      ${DIM}${cand}  $(human "$size")${R}"
      done < <(vmfs_candidates)
    fi
    if ! confirm "Mount it read-only at '$SRC' now? [Y/n]:" y; then
      attach_help
      return 1
    fi
    if ! mount_vmfs_source "$dev" "$SRC"; then
      err "Mounting $dev at '$SRC' failed."
      attach_help
      return 1
    fi
    ok "Mounted ${CY}${dev}${R} at ${CY}${SRC}${R} (read-only)."
  fi
  return 0
}

# When the destination drive drops off, /mnt/d is still there as an empty folder
# on the Linux root filesystem. It lists and answers df like a drive would, so
# ask which mount the path is really on.
dest_is_mounted_drive() {
  ((ALLOW_LOCAL_DEST)) && return 0
  local on
  on=$(findmnt -n -o TARGET --target "$DEST" 2>/dev/null | tail -n1)
  [[ -n $on && $on != / ]]
}

dest_ready() {
  $SUDO ls -d "$DEST" >/dev/null 2>&1 && df -B1 "$DEST" >/dev/null 2>&1 && dest_is_mounted_drive
}

# Mounts a Windows drive that is missing from WSL. A drive that answers is never
# unmounted: then only the folder below it is missing.
remount_dest() {   # $1 = drive letter as in /mnt/<letter>
  local droot="/mnt/$1" dletter="${1^^}:" on
  on=$(findmnt -n -o TARGET --target "$droot" 2>/dev/null | tail -n1)
  # Another copy may use the plain folder that the drive would cover.
  if [[ $on != "$droot" ]]; then
    no_copy_running || return 1
  else
    probe df -B1 "$droot" >/dev/null 2>&1
    case $? in
      0)   err "$dletter is mounted at $droot, but '$DEST' is not there or cannot be read."; return 1 ;;
      124) err "$dletter is slow to answer, so it was left alone. Try again later."; return 1 ;;
    esac
    no_copy_running || return 1
    confirm "$dletter is mounted at $droot but returns errors. Unmount it and mount it again? [y/N]:" n || return 1
    no_copy_running || return 1
    $SUDO umount -l "$droot" 2>/dev/null || true
  fi
  info "Mounting $dletter at $droot ..."
  $SUDO mkdir -p "$droot" 2>/dev/null || true
  $SUDO mount -t drvfs "$dletter" "$droot" 2>/dev/null
}

check_environment_prereqs() {
  ensure_sudo || return 1

  command -v rsync >/dev/null 2>&1 \
    || { err "rsync not found. Install it first: sudo apt install rsync"; return 1; }

  if ((USE_DDRESCUE)) && ! command -v ddrescue >/dev/null 2>&1; then
    warn "ddrescue not found - falling back to rsync for large files."
    warn "Install for bad-sector resilience: sudo apt install gddrescue"
    USE_DDRESCUE=0
  fi

  local dest_ok=1
  dest_ready || dest_ok=0

  if ((!dest_ok)) && [[ $DEST =~ ^/mnt/([a-zA-Z])(/.*)?$ ]]; then
    if remount_dest "${BASH_REMATCH[1]}" && dest_ready; then
      ok "Destination '$DEST' is mounted again."
      dest_ok=1
    fi
  fi

  if ((!dest_ok)); then
    err "Destination '$DEST' is missing, unreadable, or not on a mounted drive."
    info "    Without the drive, the copy would go into the WSL virtual disk on C: and fill it."
    info "    Reconnect the drive and mount it: sudo mkdir -p /mnt/d && sudo mount -t drvfs D: /mnt/d"
    info "    To copy to this Linux filesystem on purpose, add --allow-local-dest."
    return 1
  fi
  return 0
}

# Auto-detect if --src was passed pointing directly to an individual VM directory
check_single_vm_target() {
  if [[ -d "$SRC" ]]; then
    local has_vm_files has_subdirs
    has_vm_files=$($SUDO find "$SRC" -maxdepth 1 -type f \( -name '*.vmdk' -o -name '*.vmx' \) 2>/dev/null | head -1)
    has_subdirs=$($SUDO find "$SRC" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
    if [[ -n $has_vm_files && -z $has_subdirs ]]; then
      TARGET_VM="$(basename "$SRC")"
      SRC="$(dirname "$SRC")"
      ok "Auto-detected direct VM directory. Datastore root set to '${CY}${SRC}${R}', target VM set to '${CY}${TARGET_VM}${R}'"
    fi
  fi
}

# Attach runbook guidance when datastore is unmounted
attach_help() {
  local dev
  dev=$(detect_vmfs_device 2>/dev/null) || dev=''
  printf '\n  %s\n' "${B}The datastore must be attached and mounted before copying:${R}"
  printf '  %s\n' \
    "  ${CY}1.${R} Windows PowerShell (Admin) - launch the attach helper:" \
    "       .\\vmfs-attach.ps1" \
    "" \
    "  ${CY}2.${R} Or attach manually from Windows Admin PowerShell:" \
    "       usbipd attach --wsl --busid <BUSID>" \
    "" \
    "  ${CY}3.${R} Mount VMFS6 inside WSL (read-only FUSE driver):" \
    "       sudo mkdir -p $SRC" \
    "       sudo vmfs6-fuse ${dev:-/dev/sdX1} $SRC" \
    ""
  [[ -n $dev ]] && printf '  %s\n\n' \
    "${DIM}${dev} is the VMFS partition WSL can see right now.${R}"
  return 0
}

#------------------------------------------------------------------------------
# Dashboard Header & Environment Status Card
#------------------------------------------------------------------------------
show_header() {
  printf '\n'
  printf '  %s╔══════════════════════════════════════════════════════════════════════════╗%s\n' "$CY" "$R"
  printf '  %s║%s     %sVMFS-6 DISK IMAGE EXTRACTION & DATASTORE RECOVERY ENGINE%s          %s║%s\n' "$CY" "$R" "$B$WH" "$R" "$CY" "$R"
  printf '  %s║%s     %sRead-Only Source Extraction  •  ddrescue Resumable  •  rsync%s      %s║%s\n' "$CY" "$R" "$DIM" "$R" "$CY" "$R"
  printf '  %s╚══════════════════════════════════════════════════════════════════════════╝%s\n' "$CY" "$R"
}

show_environment_card() {
  local src_st="${RD}UNMOUNTED / INACTIVE${R}"
  local src_detail="Not detected in /proc/mounts"
  local dev_line=""

  case "$(mount_state "$SRC")" in
    LIVE)
      src_st="${GR}${B}MOUNTED (LIVE)${R}"
      dev_line=$(awk -v m="$SRC" '$2 == m {print $1 " (" $3 ")"}' /proc/mounts 2>/dev/null)
      src_detail="${dev_line:-fuse.vmfs6}"
      ;;
    BUSY)
      src_st="${YL}${B}MOUNTED, BUSY OR SLOW${R}"
      src_detail="No answer in ${PROBE_TIMEOUT}s. A copy may be running."
      ;;
    DENIED)
      src_st="${YL}${B}MOUNTED (ROOT ONLY)${R}"
      src_detail="Run this script with sudo to read it"
      ;;
    STALE|EMPTY)
      src_st="${RD}${B}MOUNTED, NOT READABLE${R}"
      src_detail="Asks before it is unmounted and mounted again"
      ;;
    *)
      if [[ -d $SRC ]] && [[ -n $(probe $SUDO ls -A "$SRC" 2>/dev/null) ]]; then
        src_st="${YL}${B}ACTIVE (NOT MOUNTPOINT)${R}"
        src_detail="Directory has content"
      else
        dev_line=$(detect_vmfs_device 2>/dev/null) || dev_line=''
        if [[ -n $dev_line ]]; then
          src_detail="$dev_line detected, not mounted yet (auto-mount on next action)"
        fi
      fi
      ;;
  esac

  local d_free d_total d_used_pct
  d_free=$(df -B1 --output=avail "$DEST" 2>/dev/null | tail -1 | tr -d ' ')
  if ! dest_ready; then d_free=0; fi
  d_free=${d_free:-0}
  d_total=$(df -B1 --output=size "$DEST" 2>/dev/null | tail -1 | tr -d ' ')
  d_total=${d_total:-0}
  if ((d_total > 0)); then
    d_used_pct=$(( (d_total - d_free) * 100 / d_total ))
  else
    d_used_pct=0
  fi

  local gauge_w=16
  local g_fill=$(( d_used_pct * gauge_w / 100 ))
  local g_empty=$(( gauge_w - g_fill ))
  local g_bar=""
  local gi
  for ((gi=0; gi<g_fill; gi++)); do g_bar+='█'; done
  local g_dim=""
  for ((gi=0; gi<g_empty; gi++)); do g_dim+='░'; done
  local gauge_str="[${CY}${g_bar}${DIM}${g_dim}${R}] ${d_used_pct}%"

  local ddr_st="${GR}READY${R}"
  if ! command -v ddrescue >/dev/null 2>&1; then
    ddr_st="${YL}NOT INSTALLED (apt install gddrescue)${R}"
  elif ((!USE_DDRESCUE)); then
    ddr_st="${DIM}DISABLED (--no-ddrescue)${R}"
  fi

  local rsync_st="${GR}READY${R}"
  command -v rsync >/dev/null 2>&1 || rsync_st="${RD}MISSING (apt install rsync)${R}"

  local n_maps=0
  if [[ -d $MAPDIR ]]; then
    n_maps=$(find "$MAPDIR" -maxdepth 1 -type f \( -name '*.map' -o -name '*.mapfile' \) 2>/dev/null | wc -l | tr -d ' ')
  fi

  printf '\n'
  printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
  printf '  %s│%s  %sENVIRONMENT & STORAGE STATUS%s                                           %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  printf '  %s│%s  Source VMFS:      %-35b  %s│%s\n' "$BD" "$R" "$src_st" "$BD" "$R"
  printf '  %s│%s    Location:       %-53s %s│%s\n' "$BD" "$R" "$SRC" "$BD" "$R"
  if [[ -n $TARGET_VM ]]; then
    printf '  %s│%s    Target VM:      %-53s %s│%s\n' "$BD" "$R" "$TARGET_VM" "$BD" "$R"
  fi
  printf '  %s│%s    Details:        %-53.53s %s│%s\n' "$BD" "$R" "$src_detail" "$BD" "$R"
  printf '  %s│%s  Destination:      %-53s %s│%s\n' "$BD" "$R" "$DEST" "$BD" "$R"
  printf '  %s│%s    Free Space:     %-20s %-32b %s│%s\n' "$BD" "$R" "$(human "$d_free") available" "$gauge_str" "$BD" "$R"
  printf '  %s│%s  Recovery Vault:   %-53s %s│%s\n' "$BD" "$R" "$MAPDIR" "$BD" "$R"
  printf '  %s│%s    Mapfiles:       %-53s %s│%s\n' "$BD" "$R" "$n_maps session mapfile(s) on disk" "$BD" "$R"
  printf '  %s│%s  Engines:          ddrescue: %-18b rsync: %-14b %s│%s\n' "$BD" "$R" "$ddr_st" "$rsync_st" "$BD" "$R"
  printf '  %s│%s  Copy Config:      Big disk threshold: %-6s MB | Keep logs: %-3s       %s│%s\n' "$BD" "$R" "$BIG_MB" "$( ((KEEP_LOGS)) && echo YES || echo NO )" "$BD" "$R"
  printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"
}

show_main_menu() {
  printf '\n'
  printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
  printf '  %s│%s  %sOPERATION SELECTOR%s                                                     %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
  printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
  printf '  %s│%s  %s[1]%s  🚀 Copy All Detected VMs %s(ddrescue + rsync)%s                        %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[2]%s  🎯 Select Specific VM(s) to Copy %s(interactive picker)%s               %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[3]%s  📋 Dry-Run Simulation %s(calculate byte demands & test)%s               %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[4]%s  📁 Inspect Source Datastore Folders & Storage Breakdown%s           %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s│%s  %s[5]%s  🩺 Run Staged VM Verifier %s(verify-staged.sh audit)%s                   %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[6]%s  📜 View ddrescue Mapfiles & Recovery Logs%s                              %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s│%s  %s[7]%s  ⚙️  Configure Transfer Options %s(Threshold, Engines, Paths)%s            %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$DIM" "$R" "$BD" "$R"
  printf '  %s│%s  %s[Q]%s  🚪 Exit%s                                                                %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$R" "$BD" "$R"
  printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"
}

#------------------------------------------------------------------------------
# VM Folder Discovery & Sizing
#------------------------------------------------------------------------------
folder_bytes() {
  $SUDO find "$1" -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}'
}

folder_bytes_copyable() {
  if ((KEEP_LOGS)); then
    $SUDO find "$1" -type f ! -name '*.vswp' ! -name '*-ctk.vmdk' \
      -printf '%s\n' 2>/dev/null
  else
    $SUDO find "$1" -type f ! -name '*.vswp' ! -name '*-ctk.vmdk' ! -name '*.log' \
      -printf '%s\n' 2>/dev/null
  fi | awk '{s+=$1} END{print s+0}'
}

# Space really used: ddrescue can leave a partly copied image sparse.
folder_disk_bytes() {
  [[ -d $1 ]] || { printf '0\n'; return; }
  $SUDO find "$1" -type f -printf '%b\n' 2>/dev/null | awk '{s+=$1} END{printf "%.0f\n", s*512}'
}

NAMES=(); SIZES=(); NBIG=(); STATUS=()
LIST_ERROR=''                     # what went wrong while the datastore root was listed

# No folder is called $TARGET_VM. Another VM is copied only if it is the single one
# that contains the name, and only after a yes.
pick_similar_vm() {
  local d hits=()
  while IFS= read -r -d '' d; do
    d=${d##*/}
    [[ ${d,,} == *"${TARGET_VM,,}"* ]] && hits+=("$d")
  done < <($SUDO find "$SRC" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
  err "No VM folder is called '$TARGET_VM' in '$SRC'."
  ((${#hits[@]})) || return 1
  info "    Folders that contain this name:"
  for d in "${hits[@]}"; do info "      $d"; done
  if ((${#hits[@]} == 1 && !RESTART)) && confirm "Use '${hits[0]}' instead? [y/N]:" n; then
    TARGET_VM=${hits[0]}
    return 0
  fi
  info "    Nothing was copied. Give the full folder name with --vm."
  return 1
}

scan_datastore() {
  NAMES=(); SIZES=(); NBIG=(); STATUS=(); LIST_ERROR=''
  ensure_source_ready || return 1

  local spin_chars=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  local i=0
  printf '\033[?25l'

  local tmp_list; tmp_list=$(mktemp)
  if [[ -n $TARGET_VM ]]; then
    if ! $SUDO test -d "$SRC/$TARGET_VM"; then
      printf '\033[?25h'
      pick_similar_vm || { rm -f "$tmp_list"; return 1; }
    fi
    printf '%s\0' "$SRC/$TARGET_VM" > "$tmp_list"
  else
    local tmp_err; tmp_err=$(mktemp)
    ($SUDO find "$SRC" -mindepth 1 -maxdepth 1 -type d -print0 2>"$tmp_err" | sort -z > "$tmp_list") &
    local fpid=$!
    while kill -0 "$fpid" 2>/dev/null; do
      printf '\r  %s%s%s Scanning %s%s%s ...\033[K' "$CY" "${spin_chars[i]}" "$R" "$B" "$SRC" "$R"
      i=$(( (i + 1) % 10 ))
      sleep 0.08
    done
    wait "$fpid" || LIST_ERROR=$(tail -n 5 "$tmp_err" | grep . || printf 'find failed')
    rm -f "$tmp_err"
  fi

  local dir name sz big dsz pct st
  while IFS= read -r -d '' dir; do
    name=$(basename "$dir")
    printf '\r  %s%s%s Probing VM: %s%s%s ...\033[K' "$CY" "${spin_chars[i]}" "$R" "$B" "$name" "$R"
    i=$(( (i + 1) % 10 ))
    sz=$(folder_bytes_copyable "$dir")
    big=$($SUDO find "$dir" -maxdepth 1 -type f -name '*.vmdk' \
            -size +$((BIG_MB - 1))M 2>/dev/null | wc -l | tr -d ' ')
    if [[ -d "$DEST/$name" ]]; then
      dsz=$(folder_bytes_copyable "$DEST/$name")
      pct=$(awk -v d="$dsz" -v s="$sz" 'BEGIN{ if(s>0) printf "%d", d*100/s; else print 0 }')
      if   ((pct >= 100)); then st="${GR}full size${R}"
      elif ((pct  >   0)); then st="${YL}partial ${pct}%${R}"
      else                      st="${DIM}empty${R}"
      fi
    else
      st="${DIM}absent${R}"
    fi
    NAMES+=("$name"); SIZES+=("$sz"); NBIG+=("$big"); STATUS+=("$st")
  done < "$tmp_list"
  rm -f "$tmp_list"
  printf '\r\033[K\033[?25h'
  if [[ -n $LIST_ERROR ]]; then
    err "Listing '$SRC' returned an error, so folders may be missing below:"
    info "    ${LIST_ERROR//$'\n'/$'\n'      }"
  fi

  return 0
}

print_vm_table() {
  local N=${#NAMES[@]}
  if ((N == 0)); then
    warn "No VM folders found in '$SRC'."
    return 1
  fi
  printf '\n'
  printf '  %s┌─────┬──────────────────────────────────────────┬───────────┬─────────┬──────────────────────┐%s\n' "$CY" "$R"
  printf '  %s│ %-3s │ %-40s │ %-9s │ %-7s │ %-20s │%s\n' "$CY" "#" "VM FOLDER" "SIZE" "DISKS" "DESTINATION" "$R"
  printf '  %s├─────┼──────────────────────────────────────────┼───────────┼─────────┼──────────────────────┤%s\n' "$CY" "$R"
  local i
  for ((i=0; i<N; i++)); do
    printf '  %s│%s %-3s %s│%s %-40.40s %s│%s %9s %s│%s %-7s %s│%s %-30b %s│%s\n' \
      "$CY" "$R" "$((i+1))" "$CY" "$B" "${NAMES[i]}" "$CY" "$R" "$(human "${SIZES[i]}")" "$CY" "$R" "${NBIG[i]} vmdk" "$CY" "${STATUS[i]}" "$CY" "$R"
  done
  printf '  %s└─────┴──────────────────────────────────────────┴───────────┴─────────┴──────────────────────┘%s\n' "$CY" "$R"
  local TOTAL_ALL=0
  for s in "${SIZES[@]}"; do TOTAL_ALL=$((TOTAL_ALL + s)); done
  info "${DIM}$N folders, $(human "$TOTAL_ALL") total to copy. DISKS = .vmdk images >= ${BIG_MB}MB (ddrescue candidates).${R}"
}

#------------------------------------------------------------------------------
# Inspection & Audit Tools
#------------------------------------------------------------------------------
inspect_datastore_detailed() {
  printf '\n%s\n' "${B}Source Datastore Inventory ($SRC):${R}"
  hr
  if ! scan_datastore; then return 1; fi

  local i dir name f count
  for ((i=0; i<${#NAMES[@]}; i++)); do
    name="${NAMES[i]}"
    dir="$SRC/$name"
    printf '\n  %s%s%s %s(%s to copy)%s\n' "$CY$B" "$name" "$R" "$DIM" "$(human "${SIZES[i]}")" "$R"

    # List all files inside
    while IFS= read -r -d '' f; do
      local fname fsize ftype
      fname=$(basename "$f")
      fsize=$($SUDO stat -c %s "$f" 2>/dev/null || echo 0)
      if [[ $fname == *.vmx ]]; then
        ftype="${CY}VMX Configuration${R}"
      elif [[ $fname == *-flat.vmdk ]]; then
        ftype="${GR}Flat Disk Image Extent${R}"
      elif [[ $fname == *.vmdk ]]; then
        ftype="${WH}VMDK Descriptor${R}"
      elif [[ $fname == *.nvram ]]; then
        ftype="${DIM}BIOS NVRAM State${R}"
      elif [[ $fname == *.vswp ]]; then
        ftype="${YL}Virtual Swap (Skipped)${R}"
      elif [[ $fname == *.log ]]; then
        ftype="${DIM}VMware Log (Skipped)${R}"
      else
        ftype="${DIM}Metadata / Auxiliary${R}"
      fi
      printf '    %-38.38s  %9s  %b\n' "$fname" "$(human "$fsize")" "$ftype"
    done < <($SUDO find "$dir" -maxdepth 1 -type f -print0 2>/dev/null | sort -z)
  done
  printf '\n'
  ok "Datastore inspection complete. All files read directly via read-only FUSE mount."
}

view_mapfiles() {
  printf '\n%s\n' "${B}ddrescue Recovery Vault & Session Logs ($MAPDIR):${R}"
  hr
  if [[ ! -d $MAPDIR ]]; then
    warn "Mapfile directory '$MAPDIR' does not exist yet."
    return 0
  fi

  local maps=()
  while IFS= read -r -d '' m; do maps+=("$m"); done < <(find "$MAPDIR" -maxdepth 1 -type f \( -name '*.map' -o -name '*.mapfile' \) -print0 2>/dev/null | sort -z)

  if ((${#maps[@]} == 0)); then
    info "No ddrescue mapfiles found in '$MAPDIR'. Once a copy starts, mapfiles are saved here."
    return 0
  fi

  printf '\n'
  printf '  %s┌──────────────────────────────────────────────┬─────────────┬───────────┬──────────────┐%s\n' "$CY" "$R"
  printf '  %s│ %-44s │ %-11s │ %-9s │ %-12s │%s\n' "$CY" "MAPFILE / DISK IMAGE" "READ" "LOST" "STATUS" "$R"
  printf '  %s├──────────────────────────────────────────────┼─────────────┼───────────┼──────────────┤%s\n' "$CY" "$R"

  for m in "${maps[@]}"; do
    local mbase good lost pending st_str lost_str
    mbase=$(basename "$m")
    read -r good lost pending < <(map_tally "$m" 0)
    if ((good + lost + pending == 0)); then st_str="${YL}Not readable${R}"
    elif ((pending > 0)); then st_str="${YL}Unfinished${R}"
    elif ((lost > 0)); then  st_str="${RD}Data lost${R}"
    else                     st_str="${GR}All read${R}"
    fi
    lost_str="${GR}0${R}"
    if ((lost > 0)); then lost_str="${RD}$(human "$lost")${R}"; fi

    printf '  %s│%s %-44.44s %s│%s %11s %s│%s %17b %s│%s %-20b %s│%s\n' \
      "$CY" "$R" "$mbase" "$CY" "$R" "$(human "$good")" "$CY" "$lost_str" "$CY" "$st_str" "$CY" "$R"
  done
  printf '  %s└──────────────────────────────────────────────┴─────────────┴───────────┴──────────────┘%s\n' "$CY" "$R"
  info "${DIM}ddrescue resumes from these maps. It does not re-read areas already marked as read.${R}"
}

run_verify_staged() {
  printf '\n%s\n' "${B}Launching Staged VM Pre-flight Verifier...${R}"
  hr
  local v_script="$SCRIPT_DIR/verify-staged.sh"
  if [[ ! -f $v_script ]]; then
    v_script="./verify-staged.sh"
  fi
  if [[ -f $v_script ]]; then
    bash "$v_script" --dest "$DEST" --src "$SRC" --mapdir "$MAPDIR"
  else
    err "verify-staged.sh not found at '$v_script'."
  fi
}

configure_options() {
  while true; do
    printf '\n'
    printf '  %s┌────────────────────────────────────────────────────────────────────────┐%s\n' "$BD" "$R"
    printf '  %s│%s  %sTRANSFER CONFIGURATION & SETTINGS%s                                      %s│%s\n' "$BD" "$R" "$CY$B" "$R" "$BD" "$R"
    printf '  %s├────────────────────────────────────────────────────────────────────────┤%s\n' "$BD" "$R"
    printf '  %s│%s  [1] Big Disk Threshold:    %-45s %s│%s\n' "$BD" "$R" "${BIG_MB} MB (files >= this use ddrescue)" "$BD" "$R"
    printf '  %s│%s  [2] ddrescue Engine:       %-45s %s│%s\n' "$BD" "$R" "$( ((USE_DDRESCUE)) && echo "${GR}ENABLED (bad-sector retry)${R}" || echo "${YL}DISABLED (rsync only)${R}" )" "$BD" "$R"
    printf '  %s│%s  [3] Keep Log Files:        %-45s %s│%s\n' "$BD" "$R" "$( ((KEEP_LOGS)) && echo "${GR}YES (copy vmware*.log)${R}" || echo "${DIM}NO (exclude logs)${R}" )" "$BD" "$R"
    printf '  %s│%s  [4] Dry-Run Mode:          %-45s %s│%s\n' "$BD" "$R" "$( ((DRY_RUN)) && echo "${YL}ENABLED (no files written)${R}" || echo "${GR}DISABLED (live transfer)${R}" )" "$BD" "$R"
    printf '  %s│%s  [5] Source VMFS Mount:     %-45s %s│%s\n' "$BD" "$R" "$SRC" "$BD" "$R"
    printf '  %s│%s  [6] Destination Directory: %-45s %s│%s\n' "$BD" "$R" "$DEST" "$BD" "$R"
    printf '  %s│%s  [7] Mapfile Directory:     %-45s %s│%s\n' "$BD" "$R" "$MAPDIR" "$BD" "$R"
    printf '  %s│%s  [B] Back to Main Menu%s                                                  %s│%s\n' "$BD" "$R" "$R" "$BD" "$R"
    printf '  %s└────────────────────────────────────────────────────────────────────────┘%s\n' "$BD" "$R"

    local opt val
    read -r -p "  Select setting to change [1-7, B]: " opt
    case ${opt,,} in
      1)
        read -r -p "  Enter new threshold in MB (current: $BIG_MB): " val
        if [[ $val =~ ^[0-9]+$ ]] && ((val > 0)); then BIG_MB=$val; ok "Threshold set to $BIG_MB MB"; fi
        ;;
      2)
        USE_DDRESCUE=$(( 1 - USE_DDRESCUE ))
        ok "ddrescue set to $USE_DDRESCUE"
        ;;
      3)
        KEEP_LOGS=$(( 1 - KEEP_LOGS ))
        ok "Keep logs set to $KEEP_LOGS"
        ;;
      4)
        DRY_RUN=$(( 1 - DRY_RUN ))
        ok "Dry-run set to $DRY_RUN"
        ;;
      5)
        read -r -p "  Enter new source path (current: $SRC): " val
        if [[ -n $val ]]; then SRC=$(norm_path "$val"); ok "Source set to $SRC"; fi
        ;;
      6)
        read -r -p "  Enter new destination path (current: $DEST): " val
        if [[ -n $val ]]; then DEST=$(norm_path "$val"); MAPDIR="$DEST/.vmfs-recovery"; ok "Dest set to $DEST"; fi
        ;;
      7)
        read -r -p "  Enter new mapdir path (current: $MAPDIR): " val
        if [[ -n $val ]]; then MAPDIR=$(norm_path "$val"); ok "Mapdir set to $MAPDIR"; fi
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
# ddrescue & rsync Copy Engine
#------------------------------------------------------------------------------
ddr_field() {
  tail -c 8000 "$1" 2>/dev/null | tr '\r' '\n' \
    | grep -ao "$2[[:space:]]*[0-9.]*[[:space:]]*[A-Za-z%/]*" | tail -1
}

map_end() {   # $1 map  $2 block status; end of the last such block, or of any block
  local pos size st end max=0
  while read -r pos size st _; do
    [[ $pos == 0x* && $size == 0x* && $st == "${2:-$st}" ]] || continue
    end=$(( pos + size ))
    (( end > max )) && max=$end
  done < <($SUDO grep -a '^0x' -- "$1" 2>/dev/null)
  printf '%s\n' "$max"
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
  done < <($SUDO grep -a '^0x' -- "$1" 2>/dev/null)
  (( good + lost + pending < ${2:-0} )) && pending=$(( $2 - good - lost ))
  printf '%s %s %s\n' "$good" "$lost" "$pending"
}

map_path() { printf '%s/%s--%s.map' "$MAPDIR" "${1// /_}" "${2// /_}"; }   # $1 VM  $2 disk file

# The id of the datastore behind $SRC, as vmfs-attach.ps1 shows it. Prints nothing
# when it cannot be read, or when two daemons serve the path from different disks.
source_uuid() {
  local pid args a out one all=''
  for pid in $(fuse_pids_for "$SRC"); do
    mapfile -d '' -t args 2>/dev/null < "/proc/$pid/cmdline" || return 0
    one=''
    for a in "${args[@]:1}"; do
      [[ $a == /* && ${a%/} != "$SRC" ]] || continue
      out=$($SUDO blkid -c /dev/null -o export "$a" 2>/dev/null)
      a=$(sed -n 's/^UUID_SUB=//p' <<<"$out"); [[ -n $a ]] || a=$(sed -n 's/^UUID=//p' <<<"$out")
      [[ -n $a ]] || return 0
      one+="${one:++}$a"
    done
    [[ -n $one && ( -z $all || $all == "$one" ) ]] || return 0
    all=$one
  done
  printf '%s\n' "$all"
}

# What a map belongs to. Kept beside it as <map>.id.
identity() {   # $1 source image  $2 destination image  $3 size
  printf 'vmfs_uuid=%s\nsource_size=%s\nsource_mtime=%s\ndestination=%s\n' \
    "$SOURCE_UUID" "$3" "$($SUDO stat -c %Y -- "$1" 2>/dev/null)" "$(realpath -m -- "$2")"
}

write_identity() {   # $1 map  $2 identity
  printf '%s\n' "$2" | $SUDO tee "$1.id.tmp" >/dev/null && $SUDO mv -f -- "$1.id.tmp" "$1.id" && return 0
  err "Could not write $1.id"
  return 1
}

# True while the .id beside a map still describes the copy that is about to start.
map_is_ours() {   # $1 map  $2 identity
  local is; is=$($SUDO cat -- "$1.id" 2>/dev/null)
  if [[ -z $SOURCE_UUID ]]; then is=${is#*$'\n'}; set -- "$1" "${2#*$'\n'}"; fi
  [[ $is == "$2" ]]
}

# True when a map belongs to another image that is still there.
map_is_taken() {   # $1 image  $2 map
  local at; at=$($SUDO sed -n 's/^destination=//p' "$2.id" 2>/dev/null)
  [[ -n $at && $at != "$(realpath -m -- "$1")" && ! $at -ef $1 ]] && $SUDO test -s "$2" && $SUDO test -e "$at"
}

# Maps protect only what ddrescue copies. rsync replaces any file that differs, so
# each VM folder has its own record of the datastore it came from.
folder_record() { printf '%s/.vmfs-recovery/%s.folder' "$DEST" "$1"; }

folder_origin() {   # $1 VM -> NEW (nothing there), SAME, OTHER (datastore) or UNKNOWN
  local rec was name any
  $SUDO test -e "$DEST/$1" || { printf 'NEW\n'; return; }
  any=$($SUDO find "$DEST/$1/" ! -type d -print -quit 2>/dev/null) && [[ -z $any ]] && { printf 'NEW\n'; return; }
  rec=$(folder_record "$1").id
  was=$($SUDO sed -n 's/^vmfs_uuid=//p' "$rec" 2>/dev/null)
  name=$($SUDO sed -n 's/^folder=//p' "$rec" 2>/dev/null)
  if [[ -z $was || -z $SOURCE_UUID || $name != "$1" ]]; then printf 'UNKNOWN\n'
  elif [[ $was == "$SOURCE_UUID" ]]; then printf 'SAME\n'
  else printf 'OTHER\n'; fi
}

# After the images were settled: may rsync write into this folder?
settle_folder() {   # $1 VM  $2 origin
  local rec uuid=$SOURCE_UUID; rec=$(folder_record "$1")
  [[ $2 == SAME ]] && return 0
  if [[ $2 == UNKNOWN ]]; then
    if ((CONTINUED)); then   # an image was accepted as coming from the same disk
      [[ -n $uuid ]] || uuid=$($SUDO sed -n 's/^vmfs_uuid=//p' "$rec.id" 2>/dev/null)
    else
      warn "$DEST/$1 already holds files, and it is not known that they came from this datastore."
      info "    Files that differ from the source will be replaced, except an edited .vmx."
      if ! confirm "Copy into this folder? [y/N]:" n; then
        info "    $1 will not be copied. Use another --dest or rename that folder. With ddrescue, --restart moves it aside."
        return 1
      fi
    fi
  fi
  write_identity "$rec" "$(printf 'vmfs_uuid=%s\nfolder=%s' "$uuid" "$1")"
}

# The --adopt-map file meant for this image: it has the name of its map, or its
# command line names the image.
adopted_map() {   # $1 image  $2 map
  local cand dir=${1%/*}
  for cand in "${ADOPT[@]}"; do
    if [[ ${cand##*/} == "${2##*/}" || $($SUDO grep -am1 '^# Command line:' -- "$cand" 2>/dev/null) == *"/${dir##*/}/${1##*/}"* ]]; then
      printf '%s\n' "$cand"
      return
    fi
  done
}

start_over() {   # $1 image  $2 map  $3 identity; for an image that cannot be continued
  local free used
  if confirm "Move it aside and copy this disk from the start? [y/N]:" n; then
    free=$(df -B1 --output=avail "$DEST" 2>/dev/null | tail -1 | tr -d ' ')
    used=$($SUDO stat -c %b -- "$1" 2>/dev/null)
    ASIDE=$((ASIDE + ${used:-0} * 512))
    if ((SEL_BYTES + ASIDE > ${free:-0})); then
      err "There is not enough free space to keep the old image and copy it again."
    else
      set_aside "$1" "$2" && write_identity "$2" "$3"
      return
    fi
  fi
  info "    Nothing was changed. --restart moves it aside and starts again."
  info "    If you have the right map for it, use --adopt-map. If rsync copied it, use --no-ddrescue."
  return 1
}

# Decides where ddrescue starts. A map says which parts of one image were read
# from one disk, and ddrescue never reads those parts again. So a map is used
# only when it is known to belong to this image, or when the user says so, and an
# existing image is never written over from the start without asking.
prepare_image() {   # $1 source image  $2 destination image  $3 map  $4 size
  local df=$2 mf=$3 from=$3 total=$4 now have key a b vouched='' unsure='' other='' cand end
  [[ $total =~ ^[0-9]+$ ]] || { err "Could not read the size of $1"; return 1; }
  now=$(identity "$1" "$df" "$total")
  have=$($SUDO stat -c %s -- "$df" 2>/dev/null); have=${have:-0}

  cand=$(adopted_map "$df" "$mf")
  for a in "${ADOPT[@]}"; do [[ $a -ef $mf ]] && { vouched=1; USED[$a]=1; }; done
  if ! $SUDO test -s "$mf"; then
    if [[ -n $cand ]]; then
      from=$cand; vouched=1; USED[$cand]=1
    elif ((have == 0)); then
      write_identity "$mf" "$now"; return
    else
      warn "$df already exists, but has no map. How much of it is good, and from which disk, is unknown."
      start_over "$df" "$mf" "$now"; return
    fi
  fi

  for key in vmfs_uuid source_size source_mtime destination; do
    a=$($SUDO sed -n "s/^$key=//p" "$from.id" 2>/dev/null); b=$(sed -n "s/^$key=//p" <<<"$now")
    if [[ -z $a || -z $b ]]; then unsure+=" $key"
    elif [[ $a != "$b" ]]; then other+=" $key"; info "    $key was $a and is now $b"
    fi
  done

  if ((have == 0)) && [[ $from == "$mf" && $other != *destination* ]]; then
    info "$df is gone, so its old map is no use."
    set_aside "$df" "$mf" && write_identity "$mf" "$now"; return
  fi
  if [[ $other == *vmfs_uuid* || $other == *source_size* || ( -n $other && -z $vouched ) ]]; then
    err "$df is not continued: its map belongs to another copy (different:$other)."
    info "    Nothing was changed. Use another --dest and --mapdir to keep both copies, or --restart to move the old one aside."
    [[ $other == *vmfs_uuid* || $other == *source_size* ]] \
      || info "    If you know it is the same disk image: --adopt-map '$from'"
    return 1
  fi
  end=$(map_end "$from")
  if ((end != total)); then
    warn "The map $from covers $end bytes, but the source disk has $total. It cannot be used."
    start_over "$df" "$mf" "$now"; return
  fi
  end=$(map_end "$from" +)
  if ((end > have)); then
    warn "The map $from says $end bytes were written, but $df has $have. It cannot be used."
    start_over "$df" "$mf" "$now"; return
  fi
  if [[ -n $unsure && -z $vouched ]]; then
    warn "Cannot confirm that $df came from this datastore (unknown:$unsure)."
    info "    Continuing skips every part its map marks as read. Do it only if this is the same disk."
    if ! confirm "Continue from the old map? [y/N]:" n; then
      info "    Nothing was changed. Use --adopt-map '$mf' to continue from it, or --restart to start again."
      return 1
    fi
  fi
  if [[ $from != "$mf" ]]; then
    if ! { $SUDO cp -- "$from" "$mf.tmp" && $SUDO mv -f -- "$mf.tmp" "$mf"; }; then
      err "Could not copy $from to $mf"
      return 1
    fi
    ok "${df##*/} continues from ${from}"
  fi
  # The user said it is the same disk, so keep a UUID that cannot be read today.
  a=$($SUDO sed -n 's/^vmfs_uuid=//p' "$from.id" 2>/dev/null)
  [[ -n $SOURCE_UUID ]] || now=${now/vmfs_uuid=/vmfs_uuid=$a}
  CONTINUED=1
  [[ -z $unsure$other && $from == "$mf" ]] || write_identity "$mf" "$now"
}

set_aside() {   # $1 image  $2 map
  local vm=${1%/*}
  move_aside "${vm##*/}--${1##*/}" "$1" "$2" "$2.id" "${2%.map}.ddrescue.log"
}

# Moves old files into a new folder on the same drive, so the move needs no space
# and nothing is deleted or overwritten.
move_aside() {   # $1 label  $2.. files or folders, which need not exist
  local label=$1 dir f found=(); shift
  for f in "$@"; do $SUDO test -e "$f" && found+=("$f"); done
  ((${#found[@]})) || return 0
  dir="$DEST/.vmfs-recovery/set-aside/$(date +%Y%m%d-%H%M%S)--$label"
  if ! { $SUDO mkdir -p -- "${dir%/*}" && $SUDO mkdir -- "$dir"; }; then
    err "Could not create $dir. Nothing was moved."
    return 1
  fi
  for f in "${found[@]}"; do
    if ! $SUDO mv -n -- "$f" "$dir/" || $SUDO test -e "$f"; then
      err "Could not move $f to $dir."
      return 1
    fi
  done
  ok "Old files of $label were moved to $dir"
}

# Disk images ddrescue handles, largest first, separated by NUL.
big_images() {   # $1 source folder
  ((USE_DDRESCUE)) || return 0
  $SUDO find "$1" -maxdepth 1 -type f -name '*.vmdk' -size +$((BIG_MB - 1))M -printf '%s\t%p\0' 2>/dev/null \
    | sort -z -rn | sed -z 's/^[0-9]*\t//'
}

copy_big() {
  local sf=$1 df=$2 mf=$3 total=$4 label=$5
  local log="${mf%.map}.ddrescue.log"
  printf '    %sddrescue ->%s %s %s(%s)%s\n' "$CY" "$R" "$label" "$DIM" "$(human "$total")" "$R"
  printf '\033[?25l'

  $SUDO ddrescue -v -b 512 --retry-passes=3 "$sf" "$df" "$mf" >"$log" 2>&1 &
  local pid=$! t0=$SECONDS
  while kill -0 "$pid" 2>/dev/null; do
    local pct cur rate bad el
    pct=$(ddr_field "$log" 'pct rescued:' | grep -oE '[0-9.]+' | tail -1)
    if [[ -z ${pct:-} ]]; then
      cur=$($SUDO stat -c %s "$df" 2>/dev/null || echo 0)
      pct=$(awk -v c="$cur" -v t="$total" 'BEGIN{ if(t>0) printf "%.2f", c*100/t; else print 0 }')
    fi
    rate=$(ddr_field "$log" 'current rate:' | sed 's/current rate:[[:space:]]*//')
    bad=$(ddr_field  "$log" 'bad areas:'    | grep -oE '[0-9]+' | tail -1)
    el=$((SECONDS - t0))
    local bad_tag="bad:${bad:-0}"
    if [[ ${bad:-0} -gt 0 ]]; then bad_tag="${RD}bad:$bad${R}"; else bad_tag="${GR}bad:0${R}"; fi
    draw_bar "$pct" "${rate:-...}  ${bad_tag}  $((el/60))m$((el%60))s"
    sleep 1
  done
  wait "$pid"; local rc=$?
  printf '\033[?25h'

  local summary
  summary=$(tr '\r' '\n' <"$log" | grep -a 'rescued:' | tail -1 | sed 's/^[[:space:]]*//')
  if ((rc != 0)); then
    printf '\n'
    err "ddrescue exited $rc - log: $log"
    [[ -n $summary ]] && err "${DIM}${summary}${R}"
    return 1
  fi

  local good lost pending
  read -r good lost pending < <(map_tally "$mf" "$total")
  if ((pending > 0)); then
    printf '\n'
    err "$label is not finished: $pending bytes are still unread. Run the copy again to continue."
    return 1
  fi
  if ((lost > 0)); then
    printf '\n'
    # ddrescue leaves the file short when the end of the disk is unreadable.
    $SUDO truncate -s ">$total" -- "$df"
    warn "$label finished with $lost bytes that could not be read. Those areas are not valid data in the copy."
    return 2
  fi
  draw_bar 100 "complete"
  printf '\n'
  ok "Every byte was read. ${DIM}${summary}${R}"
  return 0
}

copy_rest() {
  local sd=$1 dd=$2; shift 2
  local rcfile; rcfile=$(mktemp)
  printf '    %srsync    ->%s metadata (.vmx / .vmdk descriptor / .nvram / .vmsd)\n' "$CY" "$R"
  printf '\033[?25l'
  local line p
  while IFS= read -r line; do
    p=$(grep -oE '[0-9]+%' <<<"$line" | tail -1 | tr -d '%')
    [[ -n ${p:-} ]] && draw_bar "$p" "files"
  done < <( { $SUDO rsync -ah --info=progress2 --no-inc-recursive "$@" "$sd/" "$dd/" 2>&1; \
              echo $? >"$rcfile"; } | tr '\r' '\n' )
  local rc; rc=$(cat "$rcfile" 2>/dev/null || echo 1); rm -f "$rcfile"
  printf '\033[?25h'
  if [[ ${rc:-1} == 0 ]]; then
    draw_bar 100 "complete"
    printf '\n'
  else
    printf '\n'; err "rsync exited $rc"
  fi
  return "${rc:-1}"
}

# rsync reads [ ] * ? in an exclude as wildcards; a VM name may contain them.
rsync_literal() { sed 's/[][*?]/\\&/g' <<<"$1"; }

sizes_match() {   # $1 source folder  $2 copy  $3.. .vmx files left alone
  local sd=$1 dd=$2 size path have k n=0 wrong=0; shift 2
  while IFS=$'\t' read -r -d '' size path; do
    case ${path##*/} in
      *.vswp|*-ctk.vmdk) continue ;;
      *.log) ((KEEP_LOGS)) || continue ;;
    esac
    for k in "$@"; do [[ $k == "$path" ]] && continue 2; done
    n=$((n + 1))
    have=$($SUDO stat -c %s -- "$dd/$path" 2>/dev/null || printf missing)
    [[ $have == "$size" ]] && continue
    err "$path: source has $size bytes, copy has $have"
    wrong=1
  done < <($SUDO find "$sd" -type f -printf '%s\t%P\0' 2>/dev/null)
  ((n > 0)) || { err "No source files could be listed in $sd"; return 1; }
  ((wrong)) && return 1
  ok "File sizes match for all $n file(s). Contents were not compared."
}

# One copy at a time per destination and per map folder. The lock file lives in /tmp because flock
# may not work on a Windows drive. It is created without following links and then
# only opened for reading, so a run as root and a run through sudo can share it.
LOCK_FDS=()
lock_path() {   # $1 = folder
  local f fd
  f=$(realpath -m -- "$1"); f="/tmp/vmfs-copy-$(cksum <<<"${f,,}" | cut -d' ' -f1).lock"
  ( umask 022; set -C; : > "$f" ) 2>/dev/null
  if [[ ! -f $f || -L $f ]] || ! exec {fd}<"$f"; then
    err "Cannot open the lock file $f, so it is not certain that no other copy is running."
    return 1
  fi
  LOCK_FDS+=("$fd")
  flock -n "$fd" && return 0
  err "Another copy to '$1' is running. Nothing was started."
  return 1
}

lock_dest() {
  local procs
  command -v flock >/dev/null 2>&1 || { err "flock not found. Install it first: sudo apt install util-linux"; return 1; }
  lock_path "$DEST" || { unlock_dest; return 1; }
  [[ $MAPDIR == "$DEST" ]] || lock_path "$MAPDIR" || { unlock_dest; return 1; }
  # A ddrescue started by hand, or left behind by a closed window, has no lock.
  procs=$(ps -eo pid=,pgid=,comm=,args= 2>/dev/null | awk '$3 == "ddrescue"')
  if [[ $procs == *" $DEST/"* ]]; then
    unlock_dest
    err "Another copy to '$DEST' is running. Nothing was started."
    return 1
  fi
}
unlock_dest() { local fd; for fd in "${LOCK_FDS[@]}"; do exec {fd}<&-; done; LOCK_FDS=(); }

# Execute copy for the given array of indices in SEL
execute_copy() {
  local count=0
  local DONE=() LOSSY=() FAILED=() BIG=()
  local -A REFUSED=() USED=() CLAIMED=()
  local SOURCE_UUID='' ASIDE=0 CONTINUED origin key
  # Every listed folder was chosen, but the list itself may lack some.
  local partial=0
  [[ -n $LIST_ERROR && ${#SEL[@]} -eq ${#NAMES[@]} ]] && partial=1

  if ((RESTART && !USE_DDRESCUE)); then
    err "--restart is for images copied with ddrescue, which is missing or switched off."
    return 1
  fi
  local f mapf
  for f in "${ADOPT[@]}"; do
    $SUDO test -s "$f" || { err "--adopt-map: cannot read $f, or it is empty."; return 1; }
  done

  local SEL_BYTES=0
  printf '\n%s\n' "${B}Recovery Plan Summary:${R}"
  local i idx
  for i in "${SEL[@]}"; do
    idx=$((i-1))
    printf '    %s*%s  %s %s(%s)%s\n' "$CY" "$R" "${NAMES[idx]}" "$DIM" "$(human "${SIZES[idx]}")" "$R"
    # Bytes already staged do not need space again, unless they are set aside.
    local todo=${SIZES[idx]}
    ((RESTART)) || todo=$((todo - $(folder_disk_bytes "$DEST/${NAMES[idx]}")))
    ((todo > 0)) && SEL_BYTES=$((SEL_BYTES + todo))
  done
  hr

  local DEST_FREE
  DEST_FREE=$(df -B1 --output=avail "$DEST" 2>/dev/null | tail -1 | tr -d ' ')
  DEST_FREE=${DEST_FREE:-0}
  info "Still to copy: ${B}$(human "$SEL_BYTES")${R}   Free at destination: ${B}$(human "$DEST_FREE")${R}"

  if ((SEL_BYTES > DEST_FREE)); then
    err "Not enough free space on destination - need $(human $((SEL_BYTES - DEST_FREE))) more."
    if ((ASSUME_YES)); then
      return 1
    else
      local f=""
      read -r -p "  Continue anyway? [y/N]: " f
      [[ ${f:-} == [yY]* ]] || return 1
    fi
  else
    ok "Destination space check passed ($(human $((DEST_FREE - SEL_BYTES))) would remain)."
  fi

  if ((DRY_RUN)); then
    printf '\n'
    info "Dry run finished. No files were copied, and old maps and folders were not checked."
    return $partial
  fi

  if ! ((ASSUME_YES)); then
    printf '\n'
    local go=""
    if ! read -r -p "  Start copy now? [Y/n]: " go && [[ -z $go ]]; then
      err "No answer could be read, so nothing was copied. Use --yes to copy without questions."
      return 1
    fi
    if [[ $go =~ ^[nN] ]]; then info "Copy cancelled by operator."; return 0; fi
  fi

  lock_dest || return 1
  if ! dest_ready; then
    unlock_dest
    err "Destination '$DEST' is no longer on a mounted drive. Nothing was written."
    return 1
  fi
  if ! $SUDO mkdir -p -- "$MAPDIR" "$DEST/.vmfs-recovery"; then
    unlock_dest
    err "Cannot create the map folder '$MAPDIR'. Choose another with --mapdir."
    return 1
  fi

  # Settle every image before the first long copy starts.
  SOURCE_UUID=$(source_uuid)
  [[ -n $SOURCE_UUID ]] \
    || info "The datastore UUID could not be read, so a later run will ask before it continues these copies."
  for i in "${SEL[@]}"; do
    local name=${NAMES[i-1]}
    # A Windows drive does not tell "VM" from "vm".
    key="$DEST/${name,,}"
    if [[ -n ${CLAIMED[$key]:-} ]]; then
      err "$name differs from another selected folder only in upper and lower case. Copy it to another --dest."
      REFUSED[$name]=1; continue
    fi
    CLAIMED[$key]=1
    mapfile -d '' -t BIG < <(big_images "$SRC/$name")

    origin=$(folder_origin "$name"); CONTINUED=0
    if ((RESTART)) && [[ $origin == OTHER || $origin == UNKNOWN ]] && [[ -z ${RESTARTED[$DEST/$name]:-} ]]; then
      info "$DEST/$name is not known to come from this datastore, so the whole folder is moved aside."
      local old=("$DEST/$name" "$(folder_record "$name").id")
      for f in "${BIG[@]}"; do
        mapf=$(map_path "$name" "${f##*/}")
        map_is_taken "$DEST/$name/${f##*/}" "$mapf" || old+=("$mapf" "$mapf.id" "${mapf%.map}.ddrescue.log")
      done
      if ! move_aside "$name" "${old[@]}"; then REFUSED[$name]=1; continue; fi
      origin=NEW
    fi
    ((RESTART)) && RESTARTED[$DEST/$name]=1
    if [[ $origin == OTHER ]]; then
      err "$DEST/$name holds a VM from another datastore. It was left alone."
      info "    vmfs_uuid was $($SUDO sed -n 's/^vmfs_uuid=//p' "$(folder_record "$name").id") and is now $SOURCE_UUID"
      info "    Use another --dest and --mapdir to keep both copies, or --restart to move the old folder aside."
      REFUSED[$name]=1; continue
    fi

    for f in "${BIG[@]}"; do
      mapf=$(map_path "$name" "${f##*/}")
      # Spaces become underscores in a map name, so two images can share one.
      if [[ -n ${CLAIMED[${mapf,,}]:-} ]]; then
        err "$name/${f##*/} would share a map with another selected image. Copy it alone, to another --dest and --mapdir."
        REFUSED[$name]=1; continue
      fi
      CLAIMED[${mapf,,}]=1
      if ((RESTART)) && map_is_taken "$DEST/$name/${f##*/}" "$mapf"; then
        err "$mapf belongs to another image that is still there. Copy $name to another --dest and --mapdir."
        REFUSED[$name]=1; continue
      fi
      if ((RESTART)) && [[ -z ${RESTARTED[$mapf]:-} ]]; then
        if set_aside "$DEST/$name/${f##*/}" "$mapf"; then RESTARTED[$mapf]=1; else REFUSED[$name]=1; continue; fi
      fi
      prepare_image "$f" "$DEST/$name/${f##*/}" "$mapf" "$($SUDO stat -c %s -- "$f")" || REFUSED[$name]=1
    done
    # rsync would replace an image that ddrescue made, without looking at its map.
    while IFS= read -r -d '' f; do
      for mapf in "${BIG[@]}"; do [[ $mapf == "$f" ]] && continue 2; done
      mapf=$(map_path "$name" "${f##*/}")
      $SUDO test -s "$mapf" && $SUDO test -s "$DEST/$name/${f##*/}" || continue
      err "$DEST/$name/${f##*/} was copied with ddrescue, and now rsync would replace it."
      info "    Use ddrescue and the same --big-mb as before, or move the image and $mapf away."
      REFUSED[$name]=1
    done < <($SUDO find "$SRC/$name" -maxdepth 1 -type f -name '*.vmdk' -print0 2>/dev/null)
    [[ -n ${REFUSED[$name]:-} ]] || settle_folder "$name" "$origin" || REFUSED[$name]=1
  done
  for f in "${ADOPT[@]}"; do
    [[ -n ${USED[$f]:-} ]] && continue
    warn "--adopt-map $f was not used: no selected image needs it, or none matches it."
    info "    It has to name the image in its command line, or have the file name of the image's own map."
  done

  for i in "${SEL[@]}"; do
    idx=$((i-1)); local name=${NAMES[idx]}
    count=$((count + 1))
    printf '\n%s\n' "${B}[$count/${#SEL[@]}] Transferring VM: $name${R}"
    hr

    if ! dest_ready; then
      err "Destination '$DEST' is no longer on a mounted drive. Nothing was written for $name."
      FAILED+=("$name"); continue
    fi
    if [[ -n ${REFUSED[$name]:-} ]]; then
      err "$name was not copied, for the reason given above."
      FAILED+=("$name"); continue
    fi
    local sdir="$SRC/$name"; local ddir="$DEST/$name"
    $SUDO mkdir -p "$ddir" || { err "mkdir failed: $ddir"; FAILED+=("$name"); continue; }

    local KEEP=(); local folder_rc=0 folder_lossy=0
    mapfile -d '' -t BIG < <(big_images "$sdir")

    local EXCL=(--exclude='*.vswp' --exclude='*-ctk.vmdk')
    ((KEEP_LOGS)) || EXCL+=(--exclude='vmware*.log' --exclude='*.log')

    if ((${#BIG[@]})); then
      for f in "${BIG[@]}"; do
        local fname; fname=$(basename "$f")
        local total; total=$($SUDO stat -c %s "$f")
        mapf=$(map_path "$name" "$fname")
        if map_is_ours "$mapf" "$(identity "$f" "$ddir/$fname" "$total")"; then
          copy_big "$f" "$ddir/$fname" "$mapf" "$total" "$fname"
          case $? in 0) ;; 2) folder_lossy=1 ;; *) folder_rc=1 ;; esac
        else
          err "$fname was not copied: $mapf.id or the source changed since this run started."
          folder_rc=1
        fi
        EXCL+=(--exclude="/$(rsync_literal "$fname")")
      done
    else
      info "${DIM}No .vmdk images >= ${BIG_MB}MB - rsync handles the entire folder.${R}"
    fi

    # A staged .vmx is usually edited by hand before import. Do not undo that.
    if ((!REFRESH_VMX)); then
      while IFS= read -r -d '' f; do
        local vmx; vmx=$(basename "$f")
        [[ -s "$ddir/$vmx" ]] && ! $SUDO cmp -s -- "$f" "$ddir/$vmx" || continue
        info "Keeping the staged $vmx, which differs from the source (--refresh-vmx replaces it)."
        KEEP+=("$vmx"); EXCL+=(--exclude="/$(rsync_literal "$vmx")")
      done < <($SUDO find "$sdir" -maxdepth 1 -type f -name '*.vmx' -print0 2>/dev/null)
    fi

    copy_rest "$sdir" "$ddir" "${EXCL[@]}" || folder_rc=1

    sizes_match "$sdir" "$ddir" "${KEEP[@]:-}" || folder_rc=1

    if   ((folder_rc));    then FAILED+=("$name")
    elif ((folder_lossy)); then LOSSY+=("$name")
    else                        DONE+=("$name")
    fi
  done

  unlock_dest

  # Summary
  printf '\n'; hr
  printf '%s\n' "${B}Recovery Run Summary:${R}"
  for n in "${DONE[@]:-}";   do [[ -n $n ]] && ok "$n copied: no read errors, file sizes match (contents not compared)"; done
  for n in "${LOSSY[@]:-}";  do [[ -n $n ]] && warn "$n copied with unreadable areas - some of its data is lost"; done
  for n in "${FAILED[@]:-}"; do [[ -n $n ]] && err "$n is not complete - see the messages above and the logs in $MAPDIR"; done
  hr
  info "ddrescue mapfiles are safely preserved in ${B}$MAPDIR${R}."
  info "Rerunning resumes cleanly without repeating finished bytes."
  info "Run ${CY}./verify-staged.sh${R} next to audit descriptors, MBR/GPT headers, and VM configuration."
  printf '\n'

  ((partial)) && err "The folder list was not complete, so VMs may be missing from this copy."
  ((${#FAILED[@]} || partial)) && return 1
  ((${#LOSSY[@]}))  && return 3
  return 0
}

# Interactive selection prompt
do_interactive_selection() {
  if ! scan_datastore; then return 1; fi
  print_vm_table
  local N=${#NAMES[@]}
  if ((N == 0)); then return 1; fi

  SEL=()
  printf '\n'
  local reply=""
  local prompt_default="q"
  if ((N == 1)); then prompt_default="1"; fi
  read -r -p "  Select folders [e.g. 1 3, 1-3, all, q] (default: $prompt_default): " reply \
    || [[ -n $reply ]] || { err "No answer could be read, so nothing was copied."; return 1; }
  reply=${reply:-$prompt_default}
  if [[ $reply == q || $reply == quit ]]; then info "Cancelled."; return 0; fi
  reply=${reply//,/ }
  for tok in $reply; do
    if [[ $tok == all || $tok == a ]]; then
      for ((i=1; i<=N; i++)); do SEL+=("$i"); done
    elif [[ $tok =~ ^([0-9]+)-([0-9]+)$ ]]; then
      local s=${BASH_REMATCH[1]} e=${BASH_REMATCH[2]}
      ((s<1)) && s=1
      ((e>N)) && e=$N
      for ((i=s; i<=e; i++)); do SEL+=("$i"); done
    elif [[ $tok =~ ^[0-9]+$ ]] && ((tok>=1 && tok<=N)); then
      SEL+=("$tok")
    else
      warn "Ignoring invalid selection: '$tok'"
    fi
  done

  if ((${#SEL[@]})); then
    mapfile -t SEL < <(printf '%s\n' "${SEL[@]}" | awk '!seen[$0]++')
  fi

  ((${#SEL[@]})) || { warn "No valid folders selected."; return 1; }
  execute_copy
}

# Copy all VMs
do_copy_all() {
  if ! scan_datastore; then return 1; fi
  print_vm_table
  local N=${#NAMES[@]}
  if ((N == 0)); then return 1; fi
  SEL=()
  for ((i=1; i<=N; i++)); do SEL+=("$i"); done
  execute_copy
}

# Dry run simulation
do_dry_run() {
  local prev_dry=$DRY_RUN
  DRY_RUN=1
  if ! scan_datastore; then DRY_RUN=$prev_dry; return 1; fi
  print_vm_table
  local N=${#NAMES[@]}
  if ((N == 0)); then DRY_RUN=$prev_dry; return 1; fi
  SEL=()
  for ((i=1; i<=N; i++)); do SEL+=("$i"); done
  execute_copy; local rc=$?
  DRY_RUN=$prev_dry
  return $rc
}

#------------------------------------------------------------------------------
# Main Execution Loop
#------------------------------------------------------------------------------
show_header
if ! check_environment_prereqs; then
  if ((!MENU_LOOP)); then exit 1; fi
  warn "Fix the above, or correct the paths under [7] Configure Transfer Options."
fi
check_single_vm_target

# Non-interactive CLI mode: execute directly without interactive loop
if ((!MENU_LOOP)); then
  if ((ASSUME_ALL || DRY_RUN || ${#TARGET_VM})); then
    do_copy_all
    exit $?
  else
    do_interactive_selection
    exit $?
  fi
fi

# Interactive Menu Loop
while true; do
  show_environment_card
  show_main_menu

  choice=""
  printf '\n'
  read -r -p "  Select an option [1-7, Q]: " choice || [[ -n $choice ]] || exit 1
  choice=${choice:-1}

  case ${choice,,} in
    1)
      do_copy_all
      return_or_exit $?
      ;;
    2)
      do_interactive_selection
      return_or_exit $?
      ;;
    3)
      do_dry_run
      return_or_exit $?
      ;;
    4)
      inspect_datastore_detailed
      return_or_exit $?
      ;;
    5)
      run_verify_staged
      return_or_exit $?
      ;;
    6)
      view_mapfiles
      return_or_exit $?
      ;;
    7)
      configure_options
      ;;
    q|quit|exit|0)
      printf '\n  %sExited without further operations.%s\n\n' "$DIM" "$R"
      exit 0
      ;;
    *)
      warn "Unknown choice '$choice'; please select from the menu."
      ;;
  esac
done

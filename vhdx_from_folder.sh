#!/bin/bash
#
# vhdx_from_folder.sh - Linux/Unraid port of VhdxFromFolder_v.2.ps1
#
# Creates an NTFS-formatted VHDX sized to fit a source folder and copies the
# folder into it. The result mounts in Windows by double-clicking it.
#
# How it works:
#   1. Measures the folder's "size on disk" (each file rounded up to 4 KB NTFS
#      clusters), adds NTFS metadata overhead plus a safety margin, rounds to MB.
#   2. Builds the disk with an MBR partition table and one primary NTFS partition
#      (same layout diskpart's "create partition primary" makes).
#   3. Copies the folder with rsync.
#   4. Leaves a finished, detached .vhdx.
#
# Two methods to build the disk:
#   nbd      Creates the .vhdx directly and writes into it through qemu-nbd.
#            No temporary space needed. Needs the "nbd" kernel module.
#   convert  Builds a sparse raw image, then converts it to .vhdx with qemu-img.
#            Needs temporary free space about equal to the data size.
#   auto     (default) uses convert; stops with a message if there is no room for
#            the temporary image. nbd is only used when asked for explicitly.
#
# Requirements (all present on a stock Unraid 6.x/7.x unless noted):
#   root, bash, find, awk, sfdisk, losetup, qemu-img (and qemu-nbd for nbd),
#   mkntfs + ntfs-3g (from the ntfs-3g package), rsync.
#
# Unraid notes:
#   * Scripts on the flash drive (/boot) can't be executed directly. Run with:
#         bash /boot/scripts/vhdx_from_folder.sh "/mnt/user/Games/Some Folder"
#     or copy the script to /tmp or a share and chmod +x it.
#   * For speed, put the output (and --temp-dir) on a disk or pool path such as
#     /mnt/cache/... or /mnt/disk1/... rather than /mnt/user/... (FUSE layer).
#   * Works fine from the User Scripts plugin; use "Run in background" for big folders.
#
# Examples:
#   ./vhdx_from_folder.sh "/mnt/user/Games/Graveyard Keeper 2" -o "/mnt/cache/vhdx/Graveyard.Keeper.2.vhdx"
#   ./vhdx_from_folder.sh "/mnt/user/Games/Graveyard Keeper 2" --contents-only
#   ./vhdx_from_folder.sh "/mnt/user/Games/Graveyard Keeper 2" --background   # survives closing SSH

set -Eeuo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_PATH=$(realpath -- "$0")
ORIG_ARGS=("$@")

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [options] SOURCE_FOLDER

Options:
  -o, --output PATH       VHDX to create. Default: <parent of source>/<FolderName>.vhdx
  -l, --label LABEL       NTFS volume label (max 32 chars). Default: folder name
      --fixed             Create a preallocated (fixed) VHDX instead of dynamic
      --extra-percent N   Safety margin in percent (0-100). Default: 3
      --extra-mb N        Extra headroom in MB for NTFS metadata/journal. Default: 128
      --contents-only     Copy the folder's contents to the VHDX root instead of the folder itself
  -b, --background        Detach and keep running after you close SSH. Output goes to
                          <output name>.log next to the VHDX
  -f, --foreground        Run attached to the terminal (don't ask about background)
                          Without -b or -f you are asked at startup; no answer in
                          10 seconds = background.
      --method M          auto | nbd | convert. Default: auto
      --temp-dir DIR      Where the temporary raw image goes (convert method).
                          Default: same folder as the output
      --ntfs-driver D     auto | ntfs-3g | ntfs3 (kernel driver, usually faster).
                          Default: auto (ntfs-3g if installed)
  -h, --help              Show this help
EOF
}

die()  { printf '\e[31mERROR: %s\e[0m\n' "$*" >&2; exit 1; }
info() { printf '\e[36m%s\e[0m\n' "$*"; }
ok()   { printf '\e[32m%s\e[0m\n' "$*"; }
warn() { printf '\e[33m%s\e[0m\n' "$*" >&2; }

# ---------- Parse arguments ----------
SOURCE=""
OUTPUT=""
LABEL=""
FIXED=0
EXTRA_PERCENT=3
EXTRA_MB=128
CONTENTS_ONLY=0
METHOD="auto"
TEMP_DIR=""
NTFS_DRIVER="auto"
BACKGROUND=0
FOREGROUND=0

need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "Option $1 needs a value."; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output)      need_arg "$@"; OUTPUT="$2"; shift 2 ;;
        -l|--label)       need_arg "$@"; LABEL="$2"; shift 2 ;;
        --fixed)          FIXED=1; shift ;;
        --extra-percent)  need_arg "$@"; EXTRA_PERCENT="$2"; shift 2 ;;
        --extra-mb)       need_arg "$@"; EXTRA_MB="$2"; shift 2 ;;
        --contents-only)  CONTENTS_ONLY=1; shift ;;
        -b|--background)  BACKGROUND=1; shift ;;
        -f|--foreground)  FOREGROUND=1; shift ;;
        --method)         need_arg "$@"; METHOD="$2"; shift 2 ;;
        --temp-dir)       need_arg "$@"; TEMP_DIR="$2"; shift 2 ;;
        --ntfs-driver)    need_arg "$@"; NTFS_DRIVER="$2"; shift 2 ;;
        -h|--help)        usage; exit 0 ;;
        --)               shift; [[ $# -gt 0 ]] && { SOURCE="$1"; shift; } ;;
        -*)               usage >&2; die "Unknown option: $1" ;;
        *)                [[ -z "$SOURCE" ]] || die "Only one source folder allowed (got '$SOURCE' and '$1')."
                          SOURCE="$1"; shift ;;
    esac
done

[[ -n "$SOURCE" ]] || { usage >&2; exit 1; }
[[ "$EXTRA_PERCENT" =~ ^[0-9]+$ ]] && (( EXTRA_PERCENT <= 100 )) || die "--extra-percent must be 0-100."
[[ "$EXTRA_MB" =~ ^[0-9]+$ ]] && (( EXTRA_MB <= 100000 )) || die "--extra-mb must be 0-100000."
[[ "$METHOD" =~ ^(auto|nbd|convert)$ ]] || die "--method must be auto, nbd or convert."
[[ "$NTFS_DRIVER" =~ ^(auto|ntfs-3g|ntfs3)$ ]] || die "--ntfs-driver must be auto, ntfs-3g or ntfs3."

# ---------- Root check ----------
if [[ $EUID -ne 0 ]]; then
    die "This script must run as root (it creates loop/nbd devices and mounts filesystems).
       On Unraid you are normally root already. Elsewhere use: sudo $0 ..."
fi

# ---------- Tool checks ----------
for cmd in find awk sfdisk losetup mkntfs mount umount qemu-img; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done
have_ntfs3()  { grep -qw ntfs3 /proc/filesystems 2>/dev/null || modprobe ntfs3 2>/dev/null; }
have_ntfs3g() { command -v ntfs-3g >/dev/null 2>&1; }
case "$NTFS_DRIVER" in
    ntfs-3g) have_ntfs3g || die "ntfs-3g not found."; NTFS_MOUNT="ntfs-3g" ;;
    ntfs3)   have_ntfs3  || die "The ntfs3 kernel driver is not available."; NTFS_MOUNT="ntfs3" ;;
    *)       if have_ntfs3g; then NTFS_MOUNT="ntfs-3g"
             elif have_ntfs3; then NTFS_MOUNT="ntfs3"
             else die "No way to mount NTFS read-write (neither ntfs-3g nor the ntfs3 kernel driver found)."; fi ;;
esac
HAVE_RSYNC=0
command -v rsync >/dev/null 2>&1 && HAVE_RSYNC=1

# ---------- Validate input ----------
[[ -d "$SOURCE" ]] || die "Source folder not found: $SOURCE"
SRC=$(realpath -e -- "$SOURCE")
[[ "$SRC" != "/" ]] || die "Refusing to package the root filesystem."
FOLDER_NAME=$(basename -- "$SRC")

if [[ -z "$OUTPUT" ]]; then
    OUTPUT="$(dirname -- "$SRC")/$FOLDER_NAME.vhdx"
fi
OUTPUT=$(realpath -m -- "$OUTPUT")
[[ "${OUTPUT,,}" == *.vhdx ]] || OUTPUT="$OUTPUT.vhdx"

[[ ! -e "$OUTPUT" ]] || die "VHDX already exists: $OUTPUT"
case "$OUTPUT/" in
    "$SRC"/*) die "VHDX path must not be inside the source folder." ;;
esac
OUT_DIR=$(dirname -- "$OUTPUT")
mkdir -p -- "$OUT_DIR"

[[ -n "$LABEL" ]] || LABEL="$FOLDER_NAME"
LABEL=${LABEL//\"/}
LABEL=${LABEL:0:32}

# ---------- Background mode: detach from the terminal ----------
# Relaunch this script in its own session with hang-up (SIGHUP) ignored, so closing
# SSH doesn't stop it. All checks above already ran here, so errors show up immediately.
# Ask (default: background after 10 s) unless -b/-f was given or there's no terminal.
if [[ $BACKGROUND -eq 0 && $FOREGROUND -eq 0 && -z "${VHDX_BG_CHILD:-}" && -t 0 && -t 1 ]]; then
    ans=""
    for (( i = 10; i > 0; i-- )); do
        printf '\r\e[KRun in the background, so it keeps going if SSH disconnects? [Y/n] (Yes in %2ds) ' "$i"
        if read -r -s -n 1 -t 1 ans; then break; fi
    done
    echo
    case "$ans" in
        n|N) info "Running in the foreground." ;;
        *)   BACKGROUND=1 ;;
    esac
fi

if [[ $BACKGROUND -eq 1 && -z "${VHDX_BG_CHILD:-}" ]]; then
    command -v setsid >/dev/null 2>&1 || die "setsid not found; can't run in background."
    LOG="${OUTPUT%.*}.log"
    : > "$LOG" || die "Can't write log file: $LOG"
    VHDX_BG_CHILD=1 setsid nohup bash "$SCRIPT_PATH" "${ORIG_ARGS[@]}" </dev/null >>"$LOG" 2>&1 &
    BG_PID=$!
    sleep 2
    if ! kill -0 "$BG_PID" 2>/dev/null; then
        cat "$LOG" >&2
        die "Background run exited straight away (see above)."
    fi
    ok "Running in the background (PID $BG_PID). You can close SSH now."
    echo
    echo "  Watch progress:  tail -f \"$LOG\"      (Ctrl+C only stops watching)"
    echo "  Still running?   ps -p $BG_PID"
    echo "  Cancel:          kill -TERM -- -$BG_PID      (deletes the unfinished VHDX)"
    echo
    exit 0
fi
if [[ -n "${VHDX_BG_CHILD:-}" ]]; then
    echo "=== $(date '+%F %T')  PID $$  background run: $SCRIPT_NAME ${ORIG_ARGS[*]}"
    echo "=== Cancel with: kill -TERM -- -$$"
fi

# ---------- Measure "size on disk" ----------
# The new volume uses 4 KB clusters, so round each file up to that.
# Symlinks are not counted and not copied (like robocopy /XJ skipping junctions).
CLUSTER=4096
info "Scanning '$SRC' ..."

read -r FILE_COUNT DIR_COUNT RAW_SIZE SIZE_ON_DISK SIZE_MB < <(
    find "$SRC" -mindepth 1 \( -type f -printf 'f %s\n' \) -o \( -type d -printf 'd 0\n' \) 2>/dev/null |
    awk -v c="$CLUSTER" -v pct="$EXTRA_PERCENT" -v xmb="$EXTRA_MB" '
        $1 == "f" { f++; r += $2; o += int(($2 + c - 1) / c) * c; next }
        $1 == "d" { d++ }
        END {
            # NTFS metadata: ~2 KB per file/folder entry (MFT record + index)
            req = (o + (f + d) * 2048) * (1 + pct / 100.0)
            mb  = req / 1048576
            mb  = (mb == int(mb)) ? mb : int(mb) + 1
            mb += xmb
            if (mb < 64) mb = 64          # sane minimum for NTFS
            printf "%.0f %.0f %.0f %.0f %.0f\n", f, d, r, o, mb
        }'
)

printf '  Files: %s   Folders: %s\n' "$FILE_COUNT" "$DIR_COUNT"
printf '  Size:         %s bytes\n' "$RAW_SIZE"
printf '  Size on disk: %s bytes\n' "$SIZE_ON_DISK"
ok "  VHDX maximum: $SIZE_MB MB ($([[ $FIXED -eq 1 ]] && echo fixed || echo dynamic))"

SUBFORMAT=$([[ $FIXED -eq 1 ]] && echo fixed || echo dynamic)
PART_START_SECTOR=2048                       # 1 MiB alignment, same as diskpart
PART_OFFSET=$(( PART_START_SECTOR * 512 ))
PART_BYTES=$(( SIZE_MB * 1024 * 1024 - PART_OFFSET ))

# ---------- Pick method ----------
nbd_available() {
    command -v qemu-nbd >/dev/null 2>&1 || return 1
    [[ -e /sys/module/nbd ]] || modprobe nbd max_part=0 2>/dev/null || return 1
    [[ -e /dev/nbd0 ]]
}

free_bytes() { df -PB1 -- "$1" 2>/dev/null | awk 'NR==2 {print $4}'; }

if [[ "$METHOD" == "auto" ]]; then
    # convert is much faster (plain loop file); nbd goes through qemu's slow VHDX
    # driver, so only use it when there isn't room for the temporary raw image.
    _tmp="${TEMP_DIR:-$OUT_DIR}"; mkdir -p -- "$_tmp"
    _need=$(( SIZE_ON_DISK + 256 * 1024 * 1024 ))
    if [[ "$(df -P -- "$_tmp" | awk 'NR==2{print $1}')" == "$(df -P -- "$OUT_DIR" | awk 'NR==2{print $1}')" ]]; then
        _need=$(( SIZE_ON_DISK * 2 + 512 * 1024 * 1024 ))
    fi
    _free=$(free_bytes "$_tmp"); _free=${_free:-0}
    if (( _free >= _need )); then
        METHOD="convert"
    else
        die "Not enough free space for the temporary raw image: need ~$(( _need / 1073741824 + 1 )) GB in $_tmp, have $(( _free / 1073741824 )) GB.
       Free up space, use --temp-dir on another drive, or (not recommended) --method nbd."
    fi
elif [[ "$METHOD" == "nbd" ]]; then
    nbd_available || die "nbd method requested but qemu-nbd or the nbd kernel module is unavailable."
    warn "WARNING: the nbd method is very slow, and if it is interrupted the kernel nbd device can"
    warn "         hang until the next reboot. Use --method convert whenever you have the space."
fi
info "Method: $METHOD"

# ---------- Live status helpers ----------
MNT=""; LOOPDEV=""; NBDDEV=""; NTFS_PID=""; RAW_TMP=""; STAT_DEV=""; CONVERT_PID=""; CONVERT_LOG=""
CREATED_OUTPUT=0; SUCCESS=0; CLEANING=0

fmt_time() {
    local s=$1
    printf '%02d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
}
dirty_bytes() {   # data still waiting in RAM to be written (system-wide, approximate)
    awk '/^(Dirty|Writeback):/ { s += $2 } END { printf "%.0f\n", s * 1024 }' /proc/meminfo
}
written_bytes() { # bytes written so far to the device we're flushing to
    if [[ -n "$STAT_DEV" && -r "/sys/block/$STAT_DEV/stat" ]]; then
        awk '{ printf "%.0f\n", $7 * 512 }' "/sys/block/$STAT_DEV/stat"
    else
        echo 0
    fi
}

# wait_status PID LABEL [TIMEOUT_SECONDS]
# Shows a live line (data left, speed, ETA, elapsed) until PID exits.
# Returns 0 when PID has exited, 1 if TIMEOUT was reached first.
wait_status() {
    local pid=$1 label=$2 timeout=${3:-0} start=$SECONDS
    local prev cur inst rate=0 left eta
    prev=$(written_bytes)
    while kill -0 "$pid" 2>/dev/null; do
        if (( timeout > 0 && SECONDS - start >= timeout )); then
            printf '\r\e[K'; return 1
        fi
        sleep 1 || true
        cur=$(written_bytes); inst=$(( cur - prev )); prev=$cur
        if (( inst < 0 )); then inst=0; fi
        if (( rate == 0 )); then rate=$inst; else rate=$(( (rate * 7 + inst * 3) / 10 )); fi
        left=$(dirty_bytes)
        if (( rate > 0 )); then eta=$(fmt_time $(( left / rate ))); else eta="--:--:--"; fi
        printf '\r\e[K  %s: ~%s MB left, %s MB/s, ETA %s, elapsed %s' "$label" \
            $(( left / 1048576 )) "$(awk -v r="$rate" 'BEGIN { printf "%.1f", r / 1048576 }')" \
            "$eta" "$(fmt_time $(( SECONDS - start )))"
    done
    printf '\r\e[K'
    return 0
}

# run_bg TIMEOUT LABEL CMD...  - run a step in the background with a live status line
run_bg() {
    local timeout=$1 label=$2; shift 2
    "$@" >/dev/null 2>&1 &
    local pid=$!
    if wait_status "$pid" "$label" "$timeout"; then
        wait "$pid" 2>/dev/null; return $?
    fi
    warn "  $label is still running after ${timeout}s - continuing without it."
    return 1
}

# convert_with_status RAW OUT - qemu-img convert with %, GB done, MB/s and ETA
convert_with_status() {
    local raw=$1 out=$2 total start=$SECONDS
    local pct="0.00" prev_rd=0 rd=0 inst rate=0 pct_rate=0 prev_pct=0 eta left rc
    # Only allocated data is actually read (holes are skipped), so that's the real workload
    total=$(( $(stat -c %b -- "$raw") * 512 ))
    (( total > 0 )) || total=1
    CONVERT_LOG=$(mktemp /tmp/vhdx_convert.XXXXXX)
    qemu-img convert -p -f raw -O vhdx -o subformat="$SUBFORMAT" -- "$raw" "$out" >"$CONVERT_LOG" 2>&1 &
    CONVERT_PID=$!
    while kill -0 "$CONVERT_PID" 2>/dev/null; do
        sleep 1 || true
        # qemu-img prints "    (28.06/100%)" separated by carriage returns; take the latest
        pct=$(tr '\r' '\n' < "$CONVERT_LOG" | grep -o '[0-9.]*/100%' | tail -n1 | cut -d/ -f1 || true)
        pct=${pct:-0.00}
        # bytes read so far by qemu-img (all its threads)
        rd=$(awk '/^rchar:/ { print $2 }' "/proc/$CONVERT_PID/io" 2>/dev/null || echo "$prev_rd")
        rd=${rd:-$prev_rd}
        inst=$(( rd - prev_rd )); prev_rd=$rd
        if (( inst < 0 )); then inst=0; fi
        if (( rate == 0 )); then rate=$inst; else rate=$(( (rate * 7 + inst * 3) / 10 )); fi
        if (( rd > 0 && rate > 0 )); then
            left=$(( total - rd )); if (( left < 0 )); then left=0; fi
            eta=$(fmt_time $(( left / rate )))
        else
            # fall back to qemu-img's own percentage rate
            eta=$(awk -v p="$pct" -v q="$prev_pct" -v r="$pct_rate" 'BEGIN {
                    d = p - q; if (d < 0) d = 0; r = (r == 0) ? d : (r * 0.7 + d * 0.3);
                    if (r > 0) { s = int((100 - p) / r); printf "%02d:%02d:%02d", s/3600, s%3600/60, s%60 }
                    else printf "--:--:--" }')
            pct_rate=$(awk -v p="$pct" -v q="$prev_pct" -v r="$pct_rate" 'BEGIN {
                    d = p - q; if (d < 0) d = 0; printf "%.4f", (r == 0) ? d : (r * 0.7 + d * 0.3) }')
        fi
        prev_pct=$pct
        printf '\r\e[K  Converting: %6s%%  %s / %s GB  %s MB/s  ETA %s  elapsed %s' "$pct" \
            "$(awk -v b="$rd" 'BEGIN { printf "%.1f", b / 1073741824 }')" \
            "$(awk -v b="$total" 'BEGIN { printf "%.1f", b / 1073741824 }')" \
            "$(awk -v r="$rate" 'BEGIN { printf "%.1f", r / 1048576 }')" \
            "$eta" "$(fmt_time $(( SECONDS - start )))"
    done
    printf '\r\e[K'
    rc=0; wait "$CONVERT_PID" || rc=$?
    CONVERT_PID=""
    if (( rc != 0 )); then
        tr '\r' '\n' < "$CONVERT_LOG" | grep -v '/100%' >&2
        rm -f -- "$CONVERT_LOG"; CONVERT_LOG=""
        die "qemu-img convert failed (exit code $rc)."
    fi
    rm -f -- "$CONVERT_LOG"; CONVERT_LOG=""
    ok "Converted in $(fmt_time $(( SECONDS - start )))."
}

# ---------- Fast abort: throw everything away without flushing ----------
# Nothing is written out, because the VHDX is deleted anyway.
abort_cleanup() {
    local p
    warn ""
    warn "Aborting - discarding the unfinished VHDX (unwritten data is dropped, not flushed)."
    warn "Cleanup is running - do NOT press Ctrl+C again, it only takes a few seconds."

    # 0. Stop a running qemu-img convert (background jobs don't get Ctrl+C on their own)
    [[ -n "$CONVERT_PID" ]] && kill -9 "$CONVERT_PID" 2>/dev/null && wait "$CONVERT_PID" 2>/dev/null
    [[ -n "$CONVERT_LOG" ]] && rm -f -- "$CONVERT_LOG"
    # 1. nbd: kill the qemu-nbd server first, so pending writes fail instantly instead of
    #    trickling through qemu's slow VHDX driver.
    if [[ -n "$NBDDEV" ]]; then
        p=$(cat "/sys/block/${NBDDEV##*/}/pid" 2>/dev/null)
        [[ -n "$p" ]] && kill -9 "$p" 2>/dev/null
        pkill -9 -f -- "qemu-nbd --connect=$NBDDEV " 2>/dev/null
    fi
    # 2. Kill the ntfs-3g driver (drops its buffers) and detach the mount
    [[ -n "$NTFS_PID" ]] && kill -9 "$NTFS_PID" 2>/dev/null
    if [[ -n "$MNT" ]]; then
        run_bg 30 "Unmounting" umount -l "$MNT"
        rmdir "$MNT" 2>/dev/null
    fi
    # 3. Delete the files now: unwritten data of a deleted file is simply discarded
    [[ -n "$RAW_TMP" ]] && rm -f -- "$RAW_TMP"
    if [[ $CREATED_OUTPUT -eq 1 ]]; then
        rm -f -- "$OUTPUT" && warn "Deleted incomplete $OUTPUT"
    fi
    # 4. Release the loop and nbd devices
    [[ -n "$LOOPDEV" ]] && run_bg 30 "Releasing $LOOPDEV" losetup -d "$LOOPDEV"
    [[ -n "$NBDDEV" ]]  && run_bg 30 "Releasing $NBDDEV" qemu-nbd -d "$NBDDEV"

    # Report anything that couldn't be released
    local left=()
    [[ -n "$MNT" ]] && mountpoint -q "$MNT" 2>/dev/null && left+=("mount $MNT")
    [[ -n "$LOOPDEV" ]] && losetup "$LOOPDEV" >/dev/null 2>&1 && left+=("loop device $LOOPDEV")
    if [[ -n "$NBDDEV" && "$(cat "/sys/block/${NBDDEV##*/}/size" 2>/dev/null)" != "0" ]]; then
        left+=("nbd device $NBDDEV")
    fi
    if (( ${#left[@]} )); then
        warn "Still busy (the kernel releases these on its own): ${left[*]}"
    else
        ok "Cleanup complete."
    fi
}

cleanup() {
    local rc=$?
    set +e
    trap 'printf "\n"; warn "Cleanup is running - please wait, do NOT press Ctrl+C again."' INT TERM HUP
    CLEANING=1
    if [[ $SUCCESS -ne 1 ]]; then
        abort_cleanup
        [[ $rc -eq 0 ]] && rc=1
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# ---------- Free-space check ----------
need_bytes=$(( SIZE_ON_DISK + 256 * 1024 * 1024 ))
[[ $FIXED -eq 1 ]] && need_bytes=$(( SIZE_MB * 1024 * 1024 ))
check_space() {   # dir bytes what
    local avail
    avail=$(df -PB1 -- "$1" | awk 'NR==2 {print $4}')
    if [[ -n "$avail" ]] && (( avail < $2 )); then
        die "Not enough free space in $1 for $3: need ~$(( $2 / 1048576 )) MB, have $(( avail / 1048576 )) MB."
    fi
}

# ---------- Create disk and get a block device for it ----------
if [[ "$METHOD" == "nbd" ]]; then
    check_space "$OUT_DIR" "$need_bytes" "the VHDX"

    info "Creating VHDX: $OUTPUT"
    qemu-img create -q -f vhdx -o subformat="$SUBFORMAT" "$OUTPUT" "${SIZE_MB}M"
    CREATED_OUTPUT=1

    for dev in /sys/block/nbd*; do
        n=${dev##*/}
        if [[ "$(cat "$dev/size")" == "0" && ! -e "$dev/pid" ]]; then
            if qemu-nbd --connect="/dev/$n" -f vhdx --cache=writeback "$OUTPUT" 2>/dev/null; then
                NBDDEV="/dev/$n"; break
            fi
        fi
    done
    [[ -n "$NBDDEV" ]] || die "No free /dev/nbdX device found."
    for _ in {1..50}; do [[ "$(cat "/sys/block/${NBDDEV##*/}/size")" != "0" ]] && break; sleep 0.1; done
    TARGET_DISK="$NBDDEV"
else
    if [[ -z "$TEMP_DIR" ]]; then TEMP_DIR="$OUT_DIR"; fi
    mkdir -p -- "$TEMP_DIR"
    RAW_TMP="$(realpath -m -- "$TEMP_DIR")/.$(basename -- "$OUTPUT").$$.raw"
    check_space "$TEMP_DIR" "$(( SIZE_ON_DISK + 256 * 1024 * 1024 ))" "the temporary raw image"
    if [[ "$(df -P -- "$TEMP_DIR" | awk 'NR==2{print $1}')" == "$(df -P -- "$OUT_DIR" | awk 'NR==2{print $1}')" ]]; then
        check_space "$OUT_DIR" "$(( SIZE_ON_DISK * 2 + 512 * 1024 * 1024 ))" "the raw image plus the VHDX"
    else
        check_space "$OUT_DIR" "$need_bytes" "the VHDX"
    fi

    info "Creating temporary sparse image: $RAW_TMP"
    truncate -s "${SIZE_MB}M" -- "$RAW_TMP"
    TARGET_DISK="$RAW_TMP"
fi

# ---------- Partition (MBR, one primary NTFS partition) ----------
info "Partitioning ..."
printf 'label: dos\nstart=%d, type=7\n' "$PART_START_SECTOR" |
    sfdisk --quiet --wipe always --no-reread --no-tell-kernel "$TARGET_DISK" >/dev/null

# Map just the partition through a loop device (no partition scanning needed)
LOOPDEV=$(losetup --find --show --offset "$PART_OFFSET" --sizelimit "$PART_BYTES" -- "$TARGET_DISK")

# ---------- Format NTFS ----------
info "Formatting NTFS (label \"$LABEL\") ..."
mkntfs -Q -F -q -L "$LABEL" -c "$CLUSTER" -s 512 \
       -p "$PART_START_SECTOR" -H 255 -S 63 "$LOOPDEV"

# ---------- Mount ----------
MNT=$(mktemp -d /tmp/vhdx_mnt.XXXXXX)
if [[ "$NTFS_MOUNT" == "ntfs-3g" ]]; then
    ntfs-3g -o rw,noatime,big_writes "$LOOPDEV" "$MNT" 2>/dev/null || ntfs-3g -o rw,noatime "$LOOPDEV" "$MNT"
else
    mount -t ntfs3 -o rw,noatime "$LOOPDEV" "$MNT"
fi
if [[ "$NTFS_MOUNT" == "ntfs-3g" ]]; then
    for p in $(pgrep -x ntfs-3g); do
        tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -qF -- " $MNT" && NTFS_PID=$p
    done
fi
ok "Mounted at $MNT ($NTFS_MOUNT)"
info "Press Ctrl+C at any time to cancel; the unfinished VHDX is deleted automatically."

# ---------- Copy ----------
if [[ $CONTENTS_ONLY -eq 1 ]]; then
    TARGET="$MNT"
else
    TARGET="$MNT/$FOLDER_NAME"
    mkdir -p -- "$TARGET"
fi

if [[ $CONTENTS_ONLY -eq 1 ]]; then info "Copying contents to the VHDX root ..."; else info "Copying into folder '$FOLDER_NAME' on the VHDX ..."; fi
if [[ $HAVE_RSYNC -eq 1 ]]; then
    # -r recursive, -t timestamps. No -l: symlinks are skipped (Windows can't use them anyway).
    # No owner/group/perms: NTFS without user mapping can't store Linux permissions.
    # --no-inc-recursive: list all files first so the progress percentage and ETA are stable.
    set +e
    rsync -rt --no-perms --no-owner --no-group --no-inc-recursive --info=progress2 -- "$SRC/" "$TARGET/"
    rc=$?
    set -e
    case $rc in
        0)  ;;
        24) warn "Some source files vanished during the copy (rsync exit 24)." ;;
        *)  die "rsync reported errors (exit code $rc). The VHDX may be too small or some files failed to copy." ;;
    esac
else
    warn "rsync not found, using cp."
    cp -r --preserve=timestamps -- "$SRC/." "$TARGET/" || die "cp reported errors."
fi
ok "Copy finished."

# ---------- Unmount / finalize (with live status) ----------
# Data rsync "finished" may still sit in RAM; it has to reach the disk before detaching.
if [[ -n "$NBDDEV" ]]; then STAT_DEV="${NBDDEV##*/}"; else STAT_DEV="${LOOPDEV##*/}"; fi
info "Writing remaining data to the VHDX and unmounting (Ctrl+C here cancels and deletes the VHDX) ..."

umount "$MNT" &
_pid=$!
wait_status "$_pid" "Unmounting"
wait "$_pid" || die "Unmount failed."
# ntfs-3g keeps writing for a moment after umount returns; wait for it to exit
if [[ -n "$NTFS_PID" ]]; then
    wait_status "$NTFS_PID" "Finishing ntfs-3g"
fi
NTFS_PID=""
rmdir "$MNT"; MNT=""

blockdev --flushbufs "$LOOPDEV" &
_pid=$!; wait_status "$_pid" "Flushing $LOOPDEV"; wait "$_pid" || true
losetup -d "$LOOPDEV"; LOOPDEV=""

if [[ "$METHOD" == "nbd" ]]; then
    blockdev --flushbufs "$NBDDEV" &
    _pid=$!; wait_status "$_pid" "Flushing $NBDDEV"; wait "$_pid" || true
    qemu-nbd -d "$NBDDEV" >/dev/null; NBDDEV=""
else
    info "Converting raw image to VHDX ($SUBFORMAT): $OUTPUT"
    CREATED_OUTPUT=1
    convert_with_status "$RAW_TMP" "$OUTPUT"
    rm -f -- "$RAW_TMP"; RAW_TMP=""
fi

SUCCESS=1
ok "Done: $OUTPUT  ($(du -h --apparent-size -- "$OUTPUT" | cut -f1) file, ${SIZE_MB} MB maximum)"
ok "Copy it to Windows and double-click it to mount."

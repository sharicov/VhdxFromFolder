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
#   auto     (default) uses nbd when available, otherwise convert.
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

set -Eeuo pipefail

SCRIPT_NAME=$(basename "$0")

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
      --method M          auto | nbd | convert. Default: auto
      --temp-dir DIR      Where the temporary raw image goes (convert method).
                          Default: same folder as the output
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

need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "Option $1 needs a value."; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output)      need_arg "$@"; OUTPUT="$2"; shift 2 ;;
        -l|--label)       need_arg "$@"; LABEL="$2"; shift 2 ;;
        --fixed)          FIXED=1; shift ;;
        --extra-percent)  need_arg "$@"; EXTRA_PERCENT="$2"; shift 2 ;;
        --extra-mb)       need_arg "$@"; EXTRA_MB="$2"; shift 2 ;;
        --contents-only)  CONTENTS_ONLY=1; shift ;;
        --method)         need_arg "$@"; METHOD="$2"; shift 2 ;;
        --temp-dir)       need_arg "$@"; TEMP_DIR="$2"; shift 2 ;;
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

# ---------- Root check ----------
if [[ $EUID -ne 0 ]]; then
    die "This script must run as root (it creates loop/nbd devices and mounts filesystems).
       On Unraid you are normally root already. Elsewhere use: sudo $0 ..."
fi

# ---------- Tool checks ----------
for cmd in find awk sfdisk losetup mkntfs mount umount qemu-img; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done
if command -v ntfs-3g >/dev/null 2>&1; then
    NTFS_MOUNT="ntfs-3g"
elif grep -qw ntfs3 /proc/filesystems 2>/dev/null || modprobe ntfs3 2>/dev/null; then
    NTFS_MOUNT="ntfs3"
else
    die "No way to mount NTFS read-write (neither ntfs-3g nor the ntfs3 kernel driver found)."
fi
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

if [[ "$METHOD" == "auto" ]]; then
    if nbd_available; then METHOD="nbd"; else METHOD="convert"; fi
elif [[ "$METHOD" == "nbd" ]]; then
    nbd_available || die "nbd method requested but qemu-nbd or the nbd kernel module is unavailable."
fi
info "Method: $METHOD"

# ---------- Cleanup on exit/failure ----------
MNT=""; LOOPDEV=""; NBDDEV=""; RAW_TMP=""; CREATED_OUTPUT=0; SUCCESS=0

cleanup() {
    local rc=$?
    set +e
    if [[ -n "$MNT" ]]; then
        if mountpoint -q "$MNT"; then
            sync
            umount "$MNT" 2>/dev/null || { sleep 2; umount "$MNT" 2>/dev/null; } || umount -l "$MNT"
        fi
        rmdir "$MNT" 2>/dev/null
    fi
    [[ -n "$LOOPDEV" ]] && losetup -d "$LOOPDEV" 2>/dev/null
    if [[ -n "$NBDDEV" ]]; then
        blockdev --flushbufs "$NBDDEV" 2>/dev/null
        qemu-nbd -d "$NBDDEV" >/dev/null 2>&1
    fi
    [[ -n "$RAW_TMP" ]] && rm -f -- "$RAW_TMP"
    if [[ $SUCCESS -ne 1 && $CREATED_OUTPUT -eq 1 ]]; then
        warn "Failed (exit $rc) - removing incomplete $OUTPUT"
        rm -f -- "$OUTPUT"
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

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
    ntfs-3g -o rw,big_writes "$LOOPDEV" "$MNT" 2>/dev/null || ntfs-3g -o rw "$LOOPDEV" "$MNT"
else
    mount -t ntfs3 -o rw "$LOOPDEV" "$MNT"
fi
ok "Mounted at $MNT ($NTFS_MOUNT)"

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
    set +e
    rsync -rt --no-perms --no-owner --no-group --info=progress2 -- "$SRC/" "$TARGET/"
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

# ---------- Unmount / finalize ----------
info "Unmounting ..."
sync
umount "$MNT"
rmdir "$MNT"; MNT=""
losetup -d "$LOOPDEV"; LOOPDEV=""

if [[ "$METHOD" == "nbd" ]]; then
    blockdev --flushbufs "$NBDDEV" 2>/dev/null || true
    qemu-nbd -d "$NBDDEV" >/dev/null; NBDDEV=""
else
    info "Converting raw image to VHDX ($SUBFORMAT): $OUTPUT"
    CREATED_OUTPUT=1
    qemu-img convert -p -f raw -O vhdx -o subformat="$SUBFORMAT" -- "$RAW_TMP" "$OUTPUT"
    rm -f -- "$RAW_TMP"; RAW_TMP=""
fi

SUCCESS=1
ok "Done: $OUTPUT  ($(du -h --apparent-size -- "$OUTPUT" | cut -f1) file, ${SIZE_MB} MB maximum)"
ok "Copy it to Windows and double-click it to mount."

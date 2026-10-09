#!/bin/bash
# native-build-worker.sh
# Runs ON cubox-1, as root, launched by scripts/07-build-native.sh.
#
# Builds the target rootfs NATIVELY onto scratch space on the SD card, then it
# is published to Backup-NAS as the shared netboot rootfs.
#
# WHY NATIVE. The Mac path (01/06) has to run every armhf binary under qemu,
# which is where every failure in this project has come from: exec-by-shebang
# of an armhf script dies silently inside a qemu chroot, and the FFmpeg build
# is budgeted in hours. On this 4x1GHz Cortex-A9 the same work is minutes to
# tens of minutes, and a native chroot has none of those failure modes.
#
# WHY THE SD. The build tree is 2-4 GB once Jellyfin and FFmpeg are in it.
# tmpfs is RAM (2 GB total) so it cannot hold it, and building directly on the
# Backup-NAS would mean thousands of small writes over 1 Gbit to a box with
# 515 MB of RAM. Local SD scratch, then one rsync, is the cheap path.
#
# The SD partition created here is SCRATCH. It is never booted: the target
# rootfs is destined for NFS, so its initramfs is configured for an NFS root
# (see configs/initramfs), not for a local one.
#
# NOTHING HERE TOUCHES PARTITION 1. The boot FAT belongs to uBoot and
# repartitioning must not disturb it.
#
# This script is idempotent-ish: re-running reuses an existing partition and an
# existing debootstrap tree rather than starting over. Set FORCE=1 to wipe the
# target tree.

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

# The scratch mountpoint lives UNDER /build, not at /mnt/build.
#
# This used to be /mnt/build and it cannot be any more. The root filesystem is a
# READ-ONLY NFS mount with tmpfs over the writable paths (docs/08-forensic-lessons.md item 24), and
# /mnt is not one of them -- so `mkdir -p /mnt/build` fails outright with
#
#     mkdir: cannot create directory '/mnt/build': Read-only file system
#
# which is exactly how the first native build died, at step 3, after it had
# already created the partition. It worked before only because / used to be an
# overlayfs whose upper was a tmpfs, so every path on the box looked writable --
# the same arrangement the overlay removal took away.
#
# /build is a tmpfs the boot hook mounts (and 07 checks for writability before it
# launches anything), so a directory inside it is always creatable. Only the
# MOUNTPOINT goes in RAM; the build tree itself is on the SD partition mounted
# over it, so the 64M tmpfs cap is not a constraint.
TARGET="${TARGET:-/build/scratch/rootfs}"
MOUNTPOINT="${MOUNTPOINT:-/build/scratch}"
LABEL="${LABEL:-CUBOXBUILD}"
DISK="${DISK:-}"
FILESYSTEM="${FILESYSTEM:-ext4}"
DEBIAN_SUITE="${DEBIAN_SUITE:-trixie}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
FORCE="${FORCE:-0}"
# -j3, raised from -j2 on 2026-10-04. See the measured note at step 9: the old
# value was asserted from "2 GB of RAM" without measuring gcc or subtracting the
# 256 MiB CMA carve-out, and the box was sitting at 1762 MB available while
# compiling at -j2. Step 9 now logs this run's true peak, so the next value is
# chosen from a measurement instead of another estimate.
MAKE_JOBS="${MAKE_JOBS:-3}"

log()  { echo "--- $*"; }
die()  { echo "!!! $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

# ---------------------------------------------------------------------------
log "step 0: check the build tooling is present"
# ---------------------------------------------------------------------------
# NOTHING IS INSTALLED HERE, and that is the point. This runs on a NETBOOTED
# box whose / is a READ-ONLY NFS mount: apt has nowhere to put a package. The
# tools are baked into the shared rootfs at build time by
# configs/rootfs/provision-rootfs.sh, which is the only path on this fleet that
# can install anything.
#
# An earlier revision of this script ran
#     apt-get install debootstrap e2fsprogs util-linux fdisk
# right here. It worked only because / was an overlayfs whose upper was a
# tmpfs, so every path looked writable. That arrangement is gone -- overlayfs
# over an NFSv3 lower breaks every non-root read on the box (docs/08-forensic-lessons.md item 22)
# -- and with it went the ability to install anything at runtime. Do not
# reintroduce an apt call here.
#
# Checked rather than assumed: a missing debootstrap would otherwise surface
# four hours into the FFmpeg build, or as an opaque error from the chroot.
for t in debootstrap mkfs.ext4 sfdisk lsblk blkid blockdev; do
    command -v "$t" >/dev/null 2>&1 || die "$t is missing. It is baked into the
    shared rootfs by configs/rootfs/provision-rootfs.sh; a CuBox cannot install
    it at runtime because its root is read-only. Rebuild and redeploy the rootfs."
done
echo "    build tooling present (baked into the shared rootfs; nothing installed here)"

# The RAM available to this build is a small, fixed budget: every writable path
# on the box is a tmpfs mounted by the boot hook, /build included. The build
# TREE lives on the SD card, not in RAM -- but the sources and the log do not,
# and a nearly-full tmpfs produces errors that name anything except the cause.
for d in /build /tmp /var/tmp; do
    FREE_KB="$(df -k --output=avail "$d" 2>/dev/null | tail -1 | tr -d ' ')"
    [ -n "$FREE_KB" ] || die "cannot read free space on $d (is it mounted?)"
    echo "    $d free: $(( FREE_KB / 1024 )) MB (tmpfs, from RAM)"
    if [ "$FREE_KB" -lt $((8 * 1024)) ]; then
        die "only $(( FREE_KB / 1024 )) MB free on $d. The boot hook sizes these
    tmpfs mounts; reboot the box to clear them."
    fi
done

# ---------------------------------------------------------------------------
log "step 1: locate the scratch SD card"
# ---------------------------------------------------------------------------
# We netboot, so no local disk holds /. The scratch card is therefore the only
# mmcblk whole-disk device present. Anything else means an unexpected storage
# device is attached and guessing would be dangerous.
# The netbooted builder has never touched its own SD card. The i.MX6 SDHC
# controller is a platform device, so its driver normally binds from the DTB at
# boot -- but if udev's coldplug pass missed it there is simply no /dev/mmcblk*
# node at all, and the detection below would report "found 0" for a reason that
# has nothing to do with the card or the slot. Loading them explicitly costs
# nothing.
#
# The card is mmcblk1, never mmcblk0, and that is a property of the board rather
# than of this script: the SoC exposes four SDHC controllers, the DT keeps the
# stock aliases (mmc0 = usdhc1, muxed to the eMMC this board does not populate;
# mmc1 = usdhc2, the microSD), and the kernel numbers mmcblkN by that host
# index. So host 0 is claimed by an enabled-but-empty controller and the SD is
# 1. Measured on cubox-1, netbooted: /dev/mmcblk1 exists and /dev/mmcblk0 does
# not, while /sys/class/mmc_host/mmc0 and mmc1 both do. See also the comment
# above PART= below, and scripts/04-flash-cubox.sh's --builder section.
modprobe sdhci_esdhc_imx 2>/dev/null || true
modprobe mmc_block       2>/dev/null || true

if [ -z "$DISK" ]; then
    CANDIDATES="$(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk" && $1 ~ /^mmcblk/ {print "/dev/"$1}')"
    COUNT="$(printf '%s\n' "$CANDIDATES" | grep -c . || true)"
    if [ "$COUNT" -ne 1 ]; then
        echo "!!! expected exactly one mmcblk disk, found $COUNT:" >&2
        printf '      %s\n' $CANDIDATES >&2
        echo "    pass --disk /dev/mmcblkX explicitly" >&2
        exit 1
    fi
    DISK="$CANDIDATES"
fi

[ -b "$DISK" ] || die "$DISK is not a block device"
echo "    disk: $DISK ($(lsblk -dno SIZE "$DISK" 2>/dev/null | tr -d ' '))"

# Resolve the partition node name: mmcblk1 -> mmcblk1p2, sda -> sda2. Computed
# HERE rather than after partitioning, because the in-use check below has to
# recognise the worker's own scratch partition by name.
case "$DISK" in
    *[0-9]) PART="${DISK}p2" ;;
    *)      PART="${DISK}2"  ;;
esac
PART_NAME="${PART##*/}"

# Refuse to touch a disk that is in use. Repartitioning a mounted device either
# fails outright or corrupts it, and a corrupted BOOT partition means a card
# that no longer starts uBoot -- recoverable only by reflashing on the Mac.
#
# EXCEPT when the mount is this worker's OWN scratch partition at MOUNTPOINT.
# The guard exists to protect a disk something is actively using, and a previous
# run of this script leaves exactly that mount behind: cleanup_mounts() on the
# failure path unmounts the binds inside the TARGET tree but not MOUNTPOINT, so
# after any failed build the scratch partition is still mounted. Refusing then
# makes the worker unrunnable a second time, which is how the retry after the
# Jellyfin version pin died at step 1 with
#
#     !!! partitions of /dev/mmcblk1 are mounted:
#           mmcblk1p2 -> /build/scratch
#
# against a partition this very script had mounted. Reusing it is both correct
# and desirable: the build tree on it is what makes a retry cheap, since step 4
# skips debootstrap when /etc/debian_version is already there. Any OTHER mount
# on this disk is still fatal, which is the part worth keeping.
IN_USE="$(lsblk -nro NAME,MOUNTPOINT "$DISK" 2>/dev/null \
    | awk -v p="$PART_NAME" -v m="$MOUNTPOINT" \
        '$2!="" && !($1==p && $2==m) {print $1" -> "$2}')"
if [ -n "$IN_USE" ]; then
    echo "!!! partitions of $DISK are mounted:" >&2
    printf '      %s\n' "$IN_USE" >&2
    echo "    unmount them first; refusing to repartition a live disk" >&2
    exit 1
fi
if mountpoint -q "$MOUNTPOINT"; then
    echo "    $MOUNTPOINT already mounted (a previous run); reusing it"
fi

# The boot FAT must exist. It is how uBoot found us, and its absence means we
# are looking at the wrong device.
if ! lsblk -nro NAME "$DISK" | grep -q "${DISK##*/}p\?1$"; then
    die "no partition 1 on $DISK; this does not look like the boot card"
fi

# ---------------------------------------------------------------------------
log "step 2: create the scratch partition (partition 1 is left alone)"
# ---------------------------------------------------------------------------
# HOW MUCH SCRATCH WILL THIS CARD GIVE US? Answered BEFORE anything is written
# to the card, because the answer can be "not enough" and the cost of learning
# that afterwards is a card that has already been modified.
#
# This gate exists because of a measured near-miss. scripts/07-build-native.sh
# has no capacity preflight of its own -- deliberately, since a second copy of
# this rule on the Mac would be a retyping of this one (docs/08-forensic-lessons.md
# item 58) -- so before this gate, running 07 against a box whose card is too
# small ran the sfdisk append below, modifying the partition table, and only then
# died at step 3's filesystem gate. cubox-2's card is the case: 2.0 GB,
# whole-card FAT, 0 B unpartitioned and no p2, so it is below the floor even
# fully repartitioned and no amount of retrying changes that.
#
# WHERE THE THRESHOLD COMES FROM -- and it is deliberately NOT step 3's number.
# Step 3 asks for 4 GiB free on the FORMATTED filesystem, and mkfs.ext4 consumes
# a fixed overhead before any of it is available (journal, inode tables, group
# descriptors). Measured on cubox-1 with the same invocation this script uses,
# `mkfs.ext4 -m 0`:
#
#     a 4.000 GiB partition -> df avail 4,030,152 kB   SHORT of 4,194,304
#     a 5.000 GiB partition -> df avail 5,058,184 kB
#
# so a card sized at exactly the 4 GiB floor PASSES a naive reading of step 3,
# gets its partition table written, and then fails step 3 anyway -- short by
# ~160 MiB. The overhead is ~165 MiB at 4 GiB against ~180 MiB at 5 GiB, i.e.
# near-flat rather than proportional, so one flat allowance covers it. 256 MiB
# is that allowance, rounded up from what was measured rather than derived.
#
# THREE-VALUED, deliberately (docs/08-forensic-lessons.md items 46/62): "this card is
# too small" and "I could not read the partition table" must not share a branch.
# They call for opposite responses, and only one of them is a fact about the card.
SCRATCH_MIN_KB=$(( 4 * 1024 * 1024 ))     # step 3's floor, unmoved
MKFS_OVERHEAD_KB=$(( 256 * 1024 ))        # measured ~165-180 MiB, rounded up
SCRATCH_MIN_BYTES=$(( (SCRATCH_MIN_KB + MKFS_OVERHEAD_KB) * 1024 ))

# The gsub is LOAD-BEARING. sfdisk prints the byte count as "156237824 bytes,"
# -- with a TRAILING COMMA -- so matching the bare word "bytes" matches nothing,
# and the parse then yields empty. That is not a cosmetic bug: empty is the
# "unknown" state below, so the gate would report "cannot read the partition
# table" about a card it had just read correctly. Measured on cubox-2, whose
# whole-card FAT leaves no free space at all: sfdisk --list-free -b exits 0 and
# prints "Unpartitioned space /dev/mmcblk1: 0 B, 0 bytes, 0 sectors", which is a
# perfectly good answer of zero and must grade as TOO SMALL, not as unknown.
#
# Note also that a zero answer and a failed read are indistinguishable by exit
# status -- both can be rc=0 -- so the parse result is the only discriminator.
parse_free_bytes() {
    printf '%s\n' "$1" | awk 'NR==1 { gsub(/,/,""); for (i=1; i<NF; i++) if ($(i+1)=="bytes") { print $i; exit } }'
}

# Both are read by the "unknown" branch below, which can be reached from EITHER
# arm of the if -- so both are initialised HERE rather than inside one arm. An
# unset FREE_OUT referenced under `set -u` would abort the script inside the
# very diagnostic written to explain an unreadable card, turning a clear refusal
# into an "unbound variable" that names nothing.
#
# SCRATCH_BYTES starts EMPTY so that any path which fails to produce a figure
# falls into the unknown branch by default, rather than needing to remember to
# set it there.
FREE_OUT=""
FREE_RC=0
SCRATCH_BYTES=""
SCRATCH_SRC="the partition table of $DISK"

# The `|| LSBLK_RC=$?` is load-bearing, and so is guarding this at all. Under
# `set -e` an unguarded assignment aborts the script on lsblk's exit status, and
# lsblk exits 32 for a device it cannot find -- so the gate's own diagnostic
# never runs and the whole output is a bare exit code. Measured: `DISK=/dev/mmcblk9`
# against this block produced no message and exit 32, which is strictly worse
# than the collapse this branch exists to prevent, because it does not even say
# which of the two things went wrong.
LSBLK_RC=0
HAS_P2="$(lsblk -nro NAME "$DISK" 2>/dev/null | awk -v p="$PART_NAME" '$1==p {f=1} END {print (f?"yes":"no")}')" || LSBLK_RC=$?
[ "$HAS_P2" = yes ] || HAS_P2=no

if [ "$LSBLK_RC" -ne 0 ]; then
    # Cannot enumerate the disk, so the p2 question is unanswerable. Leave
    # SCRATCH_BYTES empty and let the unknown branch say so, naming lsblk rather
    # than sfdisk -- the reader is about to go and check one of them.
    :
elif [ "$HAS_P2" = yes ]; then
    # An existing p2 is REUSED, not extended -- see the branch below -- so the
    # scratch size is exactly what p2 is now. Free space beyond it is
    # deliberately NOT added to this figure: nothing in this script would
    # consume it, so counting it would pass a card on space the build never gets.
    SCRATCH_BYTES="$(blockdev --getsize64 "$PART" 2>/dev/null || true)"
    SCRATCH_SRC="the existing $PART"
else
    # Read-only probe. This is the whole point: ask without writing.
    FREE_OUT=""
    FREE_OUT="$(sfdisk --list-free -b "$DISK" 2>/dev/null)" || FREE_RC=$?
    SCRATCH_BYTES="$(parse_free_bytes "$FREE_OUT")"
    SCRATCH_SRC="the unpartitioned space on $DISK"
fi

case "$SCRATCH_BYTES" in
    ''|*[!0-9]*)
        die "cannot tell how much scratch space $DISK would provide.
    Asked about $SCRATCH_SRC, and could not read an answer from it
    (lsblk rc=$LSBLK_RC, sfdisk rc=$FREE_RC, output: ${FREE_OUT:-(none)}).
    This is NOT 'the card is too small' -- the card was not READABLE, and that
    calls for a different response: reseat it or check the reader. Writing a
    partition table on a guess is the thing this gate exists to avoid. Check:
      lsblk -nro NAME,SIZE,FSTYPE $DISK
      sfdisk --list-free -b $DISK" ;;
esac

SCRATCH_MIB=$(( SCRATCH_BYTES / 1024 / 1024 ))
SCRATCH_MIN_MIB=$(( SCRATCH_MIN_BYTES / 1024 / 1024 ))
if [ "$SCRATCH_BYTES" -lt "$SCRATCH_MIN_BYTES" ]; then
    die "$DISK has only ${SCRATCH_MIB} MiB for scratch, from $SCRATCH_SRC, and
    the build needs ${SCRATCH_MIN_MIB} MiB.
    Nothing has been written to the card.
    ${SCRATCH_MIN_MIB} MiB is not an arbitrary number: step 3 wants 4 GiB free on
    the formatted filesystem, and mkfs.ext4 spends a measured ~165 MiB of that
    on metadata before any of it is available, so the partition itself must
    exceed 4 GiB. Use a larger SD card -- scripts/04-flash-cubox.sh <cubox-id>
    --builder writes a FAT boot partition and leaves the rest unallocated for
    exactly this."
fi
echo "    scratch capacity: ${SCRATCH_MIB} MiB (from $SCRATCH_SRC; need ${SCRATCH_MIN_MIB} MiB)"

# MBR, matching how the card was written on the Mac. sfdisk appends into the
# first free space, which is the unallocated remainder diskutil left behind.
if [ "$HAS_P2" = yes ]; then
    echo "    partition 2 already exists; reusing it"
else
    command -v sfdisk >/dev/null || die "sfdisk is unavailable (step 0 should have installed it)"
    # ",+,83": first free space, maximum size, type 83 (Linux). The hex type is
    # used rather than sfdisk's "L" alias, which older util-linux does not know.
    printf ',+,83\n' | sfdisk --append "$DISK" >/dev/null
    partprobe "$DISK" 2>/dev/null || blockdev --rereadpt "$DISK" 2>/dev/null || true
    sleep 2
fi

# PART was resolved up at step 1, so the in-use check could recognise its own
# scratch mount by name. Only the existence check belongs here, after the
# partitioning above has had a chance to create it.
[ -b "$PART" ] || die "$PART did not appear after partitioning"

# ---------------------------------------------------------------------------
log "step 3: format and mount"
# ---------------------------------------------------------------------------
# -m 0: this is scratch, reserve blocks for root are wasted space.
#
# The gate tests what blkid REPORTS, not whether it exited 0. Measured on cubox-1
# against a freshly created, unformatted /dev/mmcblk1p2:
#
#     blkid /dev/mmcblk1p2                  -> no output, rc=0
#     blkid -s TYPE -o value /dev/mmcblk1p2 -> empty,     rc=0
#
# so `! blkid "$PART" >/dev/null 2>&1` is false for an unformatted partition. The
# old form therefore announced "already carries ; reusing" -- note the empty type
# in that message, which was the tell -- skipped mkfs entirely, and left the
# subsequent mount to fail on a bad superblock. An empty TYPE is the question
# being asked here, so ask it directly.
PART_TYPE="$(blkid -s TYPE -o value "$PART" 2>/dev/null || true)"
if [ "$FORCE" = "1" ] && mountpoint -q "$MOUNTPOINT"; then
    # FORCE means "wipe the build", and wiping a mounted filesystem is how you
    # corrupt it. mkfs.ext4 refuses a mounted device outright, so without this
    # the run dies on an EBUSY that names the device rather than the reason.
    echo "    FORCE=1: unmounting $MOUNTPOINT before reformatting"
    umount "$MOUNTPOINT"
fi
if [ "$FORCE" = "1" ] || [ -z "$PART_TYPE" ]; then
    echo "    mkfs.$FILESYSTEM on $PART (blkid reports no filesystem)"
    mkfs."$FILESYSTEM" -L "$LABEL" -m 0 -F "$PART" >/dev/null
else
    echo "    $PART already carries $PART_TYPE; reusing"
fi

mkdir -p "$MOUNTPOINT"
mountpoint -q "$MOUNTPOINT" || mount "$PART" "$MOUNTPOINT"
AVAIL="$(df -h --output=avail "$MOUNTPOINT" | tail -1 | tr -d ' ')"

# Fail here rather than four hours into the FFmpeg build. A base rootfs is
# ~800 MB, Jellyfin adds ~300 MB, and the FFmpeg build wants ~2 GB of working
# space on top of the ~200 MB it installs -- all of it on this one partition,
# because the build tree lives inside the chroot.
AVAIL_KB="$(df -k --output=avail "$MOUNTPOINT" | tail -1 | tr -d ' ')"
if [ "$AVAIL_KB" -lt $((4 * 1024 * 1024)) ]; then
    die "only $AVAIL available on $MOUNTPOINT; the build needs at least 4G.
    Use a larger SD card, or --fat-size with a smaller FAT partition."
fi
if [ "$AVAIL_KB" -lt $((6 * 1024 * 1024)) ]; then
    echo "    WARNING: $AVAIL available. 6G or more is comfortable; this may"
    echo "             run out during the FFmpeg build."
fi
echo "    mounted at $MOUNTPOINT, $AVAIL available"

# ---------------------------------------------------------------------------
log "step 4: debootstrap $DEBIAN_SUITE (native, no emulation)"
# ---------------------------------------------------------------------------
# debootstrap is baked into the shared rootfs; step 0 confirmed it is there.
# A CuBox cannot install it at runtime -- its root is a read-only NFS mount.
command -v debootstrap >/dev/null || die "debootstrap is unavailable; it must be baked into the shared rootfs by configs/rootfs/provision-rootfs.sh"

if [ "$FORCE" = "1" ]; then
    rm -rf "$TARGET"
fi

if [ -e "$TARGET/etc/debian_version" ]; then
    # REUSE IS SUITE-AWARE, and that is load-bearing rather than tidy. The test
    # used to be "debian_version exists", so a tree left behind by a build of a
    # DIFFERENT suite was reused in silence and the run would publish an image of
    # the old release while every log line named the new one. That is not
    # hypothetical: docs/12 task 3 moves the fleet bookworm -> trixie, and the
    # scratch tree on cubox-1 predates it, so the first trixie run would have
    # found a bookworm tree and reused it.
    #
    # It refuses rather than wiping: FORCE=1 already means "discard the tree and
    # debootstrap again", and a run that destroys a 1.6 GB tree because a
    # variable changed is a surprise nobody asked for.
    HAVE_SUITE="$(sed -n 's/^VERSION_CODENAME=//p' "$TARGET/etc/os-release" 2>/dev/null | head -1)"
    if [ "$HAVE_SUITE" != "$DEBIAN_SUITE" ]; then
        die "the tree at $TARGET is '$HAVE_SUITE' (debian_version $(cat "$TARGET/etc/debian_version" 2>/dev/null)), not '$DEBIAN_SUITE'. Re-run with --force to wipe it and debootstrap again."
    fi
    echo "    reusing existing tree at $TARGET ($(cat "$TARGET/etc/debian_version"))"
else
    # Native debootstrap runs both stages directly -- there is no --foreign
    # here, because the target architecture IS this machine's architecture.
    # The --foreign detour exists only for cross-architecture builds.
    debootstrap --arch=armhf "$DEBIAN_SUITE" "$TARGET" "$DEBIAN_MIRROR"
fi

[ -e "$TARGET/etc/debian_version" ] || die "debootstrap did not produce a usable tree"

# ---------------------------------------------------------------------------
log "step 5: verify the staged sources"
# ---------------------------------------------------------------------------
# 07-build-native.sh uploads these straight into /build, which is exactly where
# provision-rootfs.sh refers to them by absolute path -- the same paths it uses
# inside the Mac build container. One definition and one set of paths, so the two
# build paths cannot drift.
#
# No copying happens here: /build IS the staging area. It used to be /root, and
# that cannot work any more -- the root filesystem is a read-only NFS mount, so
# /root is not writable at all. /build is a tmpfs mounted by the boot hook.
#
# Verify rather than assume. An empty mac_id.pub would ship a rootfs that
# accepts no SSH key, on a box that may have no console, and the failure would
# not appear until somebody tried to log in. monitor_id.pub fails the same way
# and is quieter still: the fleet looks fine and the monitor can only ping it,
# so every box-side check reads UNKNOWN with nothing naming the cause.
for f in provision-rootfs.sh mac_id.pub monitor_id.pub; do
    [ -s "/build/$f" ] || die "/build/$f is missing or empty; 07-build-native.sh uploads it"
done
for d in state-src initramfs-src rootfs-src firmware-src transcode-src shared-src; do
    [ -d "/build/$d" ] || die "/build/$d is missing; 07-build-native.sh uploads it"
done
# Size, not existence -- see the matching guard in 01-build-rootfs.sh. A
# zero-byte VPU blob builds cleanly and ships a box that cannot transcode.
for f in firmware-src/vpu/vpu_fw_imx6q.bin firmware-src/imx/sdma/sdma-imx6q.bin; do
    [ -s "/build/$f" ] || die "/build/$f is missing or empty; 07-build-native.sh uploads it"
done
# The transcode worker and its unit, for the same reason and a different
# consequence: `install -D` of a 0-byte worker.sh succeeds, lands in the /etc
# seed archive, and boots as a unit that starts an empty script which exits 0
# instantly -- Restart=always then reports a rising NRestarts and no work, with
# nothing anywhere saying why. Same guard pair as 01-build-rootfs.sh.
for f in transcode-src/worker.sh transcode-src/cubox-transcode.service; do
    [ -s "/build/$f" ] || die "/build/$f is missing or empty; 07-build-native.sh uploads it"
done
# The shared layer's machinery. A 0-byte applier is the quietest failure in this
# whole build: it installs, it lands in the /etc seed, its oneshot ExecStart runs
# an empty file, exits 0, and the unit reads `active` -- while no box ever
# converges and every surface check stays green.
for f in shared-src/cubox-shared-apply shared-src/cubox-shared-apply.service \
         shared-src/transcode-ctl-shim; do
    [ -s "/build/$f" ] || die "/build/$f is missing or empty; 07-build-native.sh uploads it"
done
chmod +x /build/provision-rootfs.sh
ls -la /build

# ---------------------------------------------------------------------------
log "step 6: provision the target rootfs"
# ---------------------------------------------------------------------------
# Named shells throughout, for the same reason as everywhere else in this
# project: it is what works. Natively the shebang would resolve fine, but
# keeping the form identical means the two build paths stay comparable.
for d in dev proc sys; do
    mkdir -p "$TARGET/$d"
    mountpoint -q "$TARGET/$d" || mount --bind "/$d" "$TARGET/$d"
done
mkdir -p "$TARGET/build"
mountpoint -q "$TARGET/build" || mount --bind /build "$TARGET/build"

cleanup_mounts() {
    for mp in build dev proc sys; do
        mountpoint -q "$TARGET/$mp" && umount "$TARGET/$mp" || true
    done
}
trap cleanup_mounts EXIT

cp /etc/resolv.conf "$TARGET/etc/resolv.conf"

chroot "$TARGET" /bin/bash /build/provision-rootfs.sh

# ---------------------------------------------------------------------------
log "step 7: initramfs configuration for an NFS root"
# ---------------------------------------------------------------------------
# The target is destined for NFS netboot, so it gets the netboot config, NOT a
# local-root one. This is the same set 01-build-rootfs.sh installs.
install -D -m 0644 /build/initramfs-src/initramfs.conf \
    "$TARGET/etc/initramfs-tools/initramfs.conf"
install -D -m 0644 /build/initramfs-src/modules \
    "$TARGET/etc/initramfs-tools/modules"
install -D -m 0755 /build/initramfs-src/hooks/cubox-overlay \
    "$TARGET/etc/initramfs-tools/hooks/cubox-overlay"
install -D -m 0755 /build/initramfs-src/scripts/nfs-bottom/cubox-overlay \
    "$TARGET/etc/initramfs-tools/scripts/nfs-bottom/cubox-overlay"

# provision-rootfs.sh disables initramfs generation while it installs packages,
# and re-arms it at its end. If that re-arm did not take, the call below prints
# "Not updating initramfs." and exits 0 -- and we would publish a rootfs with no
# initramfs, which fails only at boot, on a device that may have no console
# attached. Assert the switch, not the call: the call reports success either way.
#
# (The /usr/local/sbin/update-initramfs stub this used to check for never ran --
# apt strips /usr/local from the PATH it hands maintainer scripts -- and is gone.)
grep -qx 'update_initramfs=yes' \
    "$TARGET/etc/initramfs-tools/update-initramfs.conf" \
    || die "update_initramfs is not re-armed; the generation below would be a silent no-op"

# -c, NOT -u: provisioning suppresses generation, so /boot is empty here and
# "-u -k all" would enumerate zero existing initramfs files, print nothing,
# exit 0 and create nothing. See the long note in 01-build-rootfs.sh.
chroot "$TARGET" /bin/sh /usr/sbin/update-initramfs -c -k all

KVER="$(ls "$TARGET/lib/modules" | tail -1)"
[ -e "$TARGET/boot/initrd.img-$KVER" ] || die "initramfs missing for $KVER"
IRD_SIZE="$(wc -c < "$TARGET/boot/initrd.img-$KVER")"
[ "$IRD_SIZE" -gt 1000000 ] || die "initramfs is only $IRD_SIZE bytes; generation failed"
echo "    initrd.img-$KVER: $IRD_SIZE bytes"

# The boot hook seeds /etc by extracting a cpio archive with KLIBC'S cpio, so
# two things must be true of what was just built: the archive must exist in the
# target, and klibc's cpio must be inside the initramfs to extract it. Both are
# produced by the build-time hook (configs/initramfs/hooks/cubox-overlay) during
# the mkinitramfs above, so this is the last place a silent failure is cheap to
# find -- the alternative is a console-less CuBox, at boot, with an /etc that
# never got seeded.
[ -s "$TARGET/usr/lib/cubox/etc.cpio" ] \
    || die "the /etc seed archive is missing from $TARGET; the build-time hook did not run"
echo "    /etc seed archive: $(wc -c < "$TARGET/usr/lib/cubox/etc.cpio") bytes"

if command -v lsinitramfs >/dev/null 2>&1; then
    CPIO_HITS="$(lsinitramfs "$TARGET/boot/initrd.img-$KVER" 2>/dev/null \
        | grep -cE '(^|/)bin/cpio$' || true)"
else
    CPIO_HITS="$(gzip -dc "$TARGET/boot/initrd.img-$KVER" 2>/dev/null \
        | grep -ac 'bin/cpio' || true)"
fi
[ "${CPIO_HITS:-0}" -ge 1 ] \
    || die "klibc's bin/cpio is not in the generated initramfs; the /etc seed could not be extracted at boot"

# ---------------------------------------------------------------------------
log "step 8: install Jellyfin -- RETIRED, deliberately a no-op"
# ---------------------------------------------------------------------------
# This step used to chroot install-jellyfin.sh. The bare-metal Jellyfin server
# was dropped from the fleet on 2026-09-25: transcoded content is served by the
# containerized Jellyfin on Storage-NAS, and these boxes are transcoding
# appliances, so nothing on them has ever needed a local Jellyfin.
#
# The step is kept as a numbered no-op rather than deleted so that the count
# stays stable. "The first native build died at worker step 8" is a real
# forensic reference (docs/08-forensic-lessons.md item 30), and renumbering
# 9 and 10 would quietly invalidate it -- a pointer to the wrong thing is worse
# than no pointer.
#
# The installer it used to chroot is gone from the repo as of 2026-10-09. It
# held the measured account of why armhf is pinned at jellyfin-server 10.10.7
# and why an unpinned install resolves to a mismatched server/web pair, and
# item 30 now states that finding itself instead of citing the file. Read the
# item before proposing to install Jellyfin on armhf again.
log "          (no Jellyfin server install: retired 2026-09-25)"

# ---------------------------------------------------------------------------
log "step 9: build FFmpeg with V4L2 mem2mem"
# ---------------------------------------------------------------------------
# PARALLELISM HERE IS RAM-BOUND, NOT CORE-BOUND. The box has four Cortex-A9
# cores but 2 GiB of DDR3 and NO SWAP, so oversubscribing does not slow the
# build down -- it gets something hard-killed, and with the transcode worker
# live the victim is not guaranteed to be the build.
#
# MEASURED 2026-10-04 on both boxes, and they are identical:
#     MemTotal      2,060,028 kB   (2011 MiB = 2 GiB less ~37 MiB kernel/reserved)
#     CmaTotal        262,144 kB   (256 MiB, from cma=256M on the cmdline)
#     SwapTotal             0 kB
# CmaTotal sits INSIDE MemTotal and is migratable, so a compiler CAN spill into
# it -- but that is exactly what makes a later VPU allocation fail to migrate.
# The budget that cannot endanger a concurrent transcode is therefore
# MemTotal - CmaTotal ~= 1.75 GiB, not the 2 GiB the old comment reasoned from.
#
# -j2 WAS NOT MEASURED. It was asserted from the 2 GB figure before CMA was
# subtracted, and at -j2 the box sat at 1762 MB available WHILE COMPILING. -j3
# is the next step up, and the sampler below is what decides whether it holds --
# so that whichever way it goes, the claim ends up with a measurement under it
# rather than a second guess (docs/08 items 91/92: a comment claiming behaviour
# is a hypothesis until an assertion sits under it).
echo "    parallelism: -j$MAKE_JOBS (set MAKE_JOBS to change)"

# THE SAMPLER. One awk every 5 s -- cheap enough to leave in permanently, and
# left in deliberately, because the number it prints is the only thing that can
# justify the value above. min CmaFree is the one that matters most: it says
# whether the build ate the VPU's buffer pool. min MemAvailable says how much
# headroom -j$MAKE_JOBS actually left.
#
# It writes to a FILE, never into a command substitution, and that is
# structural rather than stylistic: item 74 was a watchdog whose orphaned
# `sleep` held the inherited write end of a pipe open, adding a flat 30 s to
# every command it wrapped. Do not "tidy" this into `$( ... )`.
MEM_TRACE=/build/native-build.mem
: > "$MEM_TRACE"
( while :; do
      awk '/^MemAvailable:/{a=$2} /^CmaFree:/{c=$2} END{print a+0, c+0}' /proc/meminfo
      sleep 5
  done ) >>"$MEM_TRACE" 2>/dev/null &
MEM_SAMPLER=$!
# A trap rather than a trailing kill: `die` exits from inside the build, which
# would otherwise leave the sampler spinning for the life of the box.
trap 'kill "$MEM_SAMPLER" 2>/dev/null || true' EXIT

MAKE_JOBS="$MAKE_JOBS" chroot "$TARGET" /bin/bash /build/rootfs-src/build-ffmpeg.sh

kill "$MEM_SAMPLER" 2>/dev/null || true
MEM_MIN_AVAIL=$(awk 'NR==1||$1<m{m=$1} END{print m+0}' "$MEM_TRACE")
MEM_MIN_CMA=$(awk 'NR==1||$2<m{m=$2} END{print m+0}' "$MEM_TRACE")
MEM_SAMPLES=$(wc -l < "$MEM_TRACE" | tr -d ' ')
log "peak memory at -j$MAKE_JOBS: min MemAvailable ${MEM_MIN_AVAIL}kB, min CmaFree ${MEM_MIN_CMA}kB (${MEM_SAMPLES} samples)"
# Guarded on a non-zero sample count so a sampler that never ran reports
# nothing rather than firing a false alarm (item 72: a permanent false FAIL is
# worse than no check).
if [ "$MEM_SAMPLES" -gt 0 ] && [ "$MEM_MIN_CMA" -gt 0 ] && [ "$MEM_MIN_CMA" -lt 131072 ]
then
    log "WARNING: the build drove CmaFree below 128 MiB (min ${MEM_MIN_CMA}kB)."
    log "         CMA is the VPU's buffer pool, so a concurrent transcode job could"
    log "         have failed to allocate. Drop MAKE_JOBS by one and re-measure."
fi

# ---------------------------------------------------------------------------
log "step 10: finalise"
# ---------------------------------------------------------------------------
# Regenerate the initramfs -- and with it the /etc seed archive -- from the tree
# as it now stands.
#
# Step 7 generates both, but Jellyfin is not installed until step 8 and the VPU
# FFmpeg not until step 9, so the archive made there describes a tree that has
# neither. The runtime hook seeds the live /etc by extracting THAT archive, so
# every file the two installs add under /etc is absent from the running system.
#
# The one that matters is /etc/default/jellyfin, because jellyfin.service carries
#
#     EnvironmentFile = /etc/default/jellyfin
#
# with NO leading hyphen. systemd treats a missing EnvironmentFile without the
# "-" prefix as a hard failure, so the unit does not start at all. The build is
# green, the boot is clean, 05-verify-boot's other checks all pass, and Jellyfin
# is simply not running -- which is the exact failure shape this project keeps
# having to dig out of.
#
# This run escaped it by accident: the tree was REUSED from an earlier attempt
# that had already been through step 8, so /etc/default/jellyfin was present when
# step 7 built the archive. On a fresh tree -- which is what every clean build
# and every emulated 01/06 build produces -- it would not be.
#
# Regenerated by re-running update-initramfs rather than by repeating the cpio
# command here. The generation lives in configs/initramfs/hooks/cubox-overlay,
# which mkinitramfs sources; a second copy in this script would be a second thing
# to keep in sync, and a duplicated definition is how the two copies come to
# differ. Re-running also re-packs the initramfs from the FINAL
# tree, which is strictly more correct than the step-7 one.
echo "    regenerating initramfs + /etc seed archive from the final tree"
# -c, NOT -u. Same reason as the call above: -u -k all walks the initramfs files
# that already exist, so on a tree where generation has been suppressed it is a
# silent no-op that still exits 0 -- and the seed archive, which is regenerated
# by this very call, would silently not refresh.
chroot "$TARGET" /bin/sh /usr/sbin/update-initramfs -c -k all \
    || die "update-initramfs failed at step 10; the seed archive was not refreshed"

# Assert the archive now carries what the image's /etc should. A SIZE check would
# not do it -- the step-7 archive is already ~100 KB and 865 entries, so a stale
# one sails past any plausible size gate -- so name the files that must be in it.
#
# These three are the boot's own dependencies, not a convenience sample:
# /etc/passwd is the user database the whole box reads, nsswitch.conf decides how
# every name resolves, and fstab is what mounts the transcode output root. All
# three are asserted again at runtime by 05-verify-boot.sh.
#
# THE SENTINEL WAS `default/jellyfin` until 2026-09-25, when the bare-metal
# Jellyfin server was retired. That entry existed only because Jellyfin's package
# shipped it, so leaving the check as it was would have made this gate fire on
# every build from here on -- a gate that is always false, which is the same
# defect as one that is always true. Re-anchored rather than deleted, because
# what it guards (the archive actually refreshed) has not changed.
#
# Listed with the TARGET's own cpio, inside the chroot. Members carry NO ./
# prefix: the hook builds the archive as `cd /etc && find . -mindepth 1`, whose
# output would be ./passwd, but GNU cpio strips the ./ when it writes the name.
# Measured on cubox-1 (2026-09-19) -- `cpio -t` prints `udev`,
# `default/jellyfin`, `jellyfin/...`.
#
# Stated explicitly because the first version of this check matched
# `^\./default/jellyfin$` and so failed against an archive that had the file all
# along. That is docs/08-forensic-lessons.md items 26/28 again: prove the check can express the
# question before believing its answer.
#
# No `printf | grep -q` here, deliberately: under `set -o pipefail` a producer
# killed by SIGPIPE returns 141 even when grep MATCHED, and the answer reads as
# "not found" (docs/08-forensic-lessons.md item 26). A here-string has no pipe to break.
SEED_ENTS="$(chroot "$TARGET" /bin/sh -c \
    'cpio -t --quiet < /usr/lib/cubox/etc.cpio' 2>/dev/null || true)"
SEED_MISSING=""
for _e in passwd nsswitch.conf fstab; do
    grep -qx "$_e" <<<"$SEED_ENTS" || SEED_MISSING="$SEED_MISSING $_e"
done
if [ -n "$SEED_MISSING" ]; then
    die "/etc/$SEED_MISSING is missing from the seed archive, so the booted box would come up without it. The archive did not refresh -- check that the build-time hook ran during the update-initramfs above."
fi
echo "    seed archive refreshed; $(printf '%s\n' "$SEED_ENTS" | wc -l) entries"

# Left in place, this silently blocks every service on the netbooted CuBox from
# ever starting -- including cubox-transcode, which is the one that matters now.
#
# policy-rc.d exists so that package postinsts in a chroot do not try to start
# services there is no systemd for. It is correct DURING the build and fatal
# AFTER it, which is why the gate below is one of the last things this script
# does rather than one of the first.
rm -f "$TARGET/usr/sbin/policy-rc.d"

# Ask INSIDE the target, via chroot, and that is not decoration.
#
# `test -x` follows symlinks, and /usr/bin/jellyfin is a symlink to an ABSOLUTE
# path:
#
#     /usr/bin/jellyfin -> /usr/lib/jellyfin/bin/jellyfin
#
# Resolved from the BUILD HOST, that target names the host's own /usr/lib -- not
# the tree's -- so the link dangles and test -x returns 1. On 2026-09-18 that
# killed a completed build at its very last step:
#
#     !!! jellyfin binary missing
#
# against a tree where both the symlink and its target were perfectly intact:
#
#     ls -l   $TARGET/usr/bin/jellyfin       -> /usr/lib/jellyfin/bin/jellyfin
#     ls -l   $TARGET/usr/lib/jellyfin/bin/jellyfin
#                                            -> -rwxr-xr-x 47912 Apr 5 2025
#     test -e $TARGET/usr/bin/jellyfin       -> rc=1   (dangling, from the host)
#     test -L $TARGET/usr/bin/jellyfin       -> rc=0   (it is there)
#     chroot $TARGET command -v jellyfin     -> /usr/bin/jellyfin
#
# Only this one path is a symlink -- the other four are real files and would
# have passed either way -- which is exactly why it went unnoticed until a
# build reached step 10, and why the check must not be "fixed" by special-casing
# the symlink. Inside the chroot, absolute paths mean what the tree means by
# them, which is the only place these questions have the right answer.
in_target() { chroot "$TARGET" /bin/sh -c "$1"; }

# NEGATIVE since 2026-09-25: the Jellyfin server was retired, so a tree that
# still carries any of it was built from a stale source and must not be
# published. This is the same assertion 06-extend-rootfs-ffmpeg.sh makes for the
# emulated path, in the same direction -- both build paths refuse to ship a
# server the fleet does not want, rather than one of them silently reinstating
# it.
#
# It is a SCAN, not a list of forbidden paths, and that is the whole point. The
# first version of this gate tested /usr/bin/jellyfin alone, and the retirement
# then turned out to leave behind jellyfin-web and jellyfin-server (still
# installed as packages, with 60 MB of web assets), jellyfin-ffmpeg7, an apt
# source and keyring, and /var/{lib,cache,log}/jellyfin. That one path caught
# none of it: the build passed this gate, and published every byte of it.
#
# A gate that names what it forbids can only forbid what someone thought of. This
# one names what it ALLOWS -- and as of 2026-10-09 it allows NOTHING. It used to
# spare the VPU FFmpeg prefix, under a Jellyfin name, and the single
# jellyfin-named thing this fleet kept; FFmpeg is now the fleet's own mainline
# build at the packaging locations, so there is no such path left and the scan is
# total (docs/12 task 3, item 69).
#
# The dpkg half catches the mirror image: a package still installed whose files
# were removed by hand. That is not hypothetical -- it is exactly the state the
# incomplete removal produced -- and `find` cannot see it, because the files it
# would have found are already gone.
#
# /build is excluded because it is the build's own scaffolding: mounted over the
# tree while the build runs, empty by the time the image is tarred. It carries
# the staged sources, and none of that ships.
in_target 'test -z "$(find / -xdev -iname "*jellyfin*" -not -path "/build/*" 2>/dev/null)"' \
    || die "jellyfin-named files remain in the tree -- the retirement did not complete. Run the tree scan by hand to see them; do not publish."
in_target 'test -z "$(dpkg-query -W 2>/dev/null | grep -i jellyfin)"' \
    || die "a jellyfin package is still installed in the tree -- the retirement did not complete"
in_target 'test -x /usr/bin/ffmpeg' || die "VPU FFmpeg missing (expected the fleet's own build at the packaging location -- docs/11)"
in_target 'test -e /usr/local/sbin/cubox-state'           || die "state machinery missing"
in_target 'test ! -e /usr/sbin/policy-rc.d'               || die "policy-rc.d still present"
in_target 'test -e /etc/modules-load.d/cubox-vpu.conf'    || die "VPU module list missing"

# Drop the downloaded package files. They are the .debs apt fetched during steps
# 0, 8 and 9, whose contents are already installed -- 322 MB of the 1.6 GB tree
# measured on cubox-1 (2026-09-19), and dead weight that otherwise ships inside
# the served NFS image for the life of the rootfs.
#
# /var/cache/apt is NOT one of the paths the boot hook masks with tmpfs (the set
# is /etc, /tmp, /var/tmp, /var/log, /build), so unlike the Jellyfin data dirs
# this directory is genuinely part of the read-only image and is served forever.
#
# ONLY the archives, deliberately. /var/lib/apt/lists must stay: the native
# build worker's step 0 runs apt-get install against the LIVE root to get
# debootstrap and friends, and it relies on those lists already being present --
# stripping them would turn the next native build into an apt update away from
# working, on a box whose clock is months wrong (item 23) and which therefore
# cannot always complete an apt update at all.
if [ -d "$TARGET/var/cache/apt/archives" ]; then
    BEFORE="$(du -sm "$TARGET/var/cache/apt/archives" | cut -f1)"
    find "$TARGET/var/cache/apt/archives" -name '*.deb' -delete 2>/dev/null || true
    # partial/ holds in-progress downloads that will never be resumed here
    rm -rf "$TARGET/var/cache/apt/archives/partial"/* 2>/dev/null || true
    echo "    apt archives: ${BEFORE}M -> $(du -sm "$TARGET/var/cache/apt/archives" | cut -f1)M"
fi

echo "    installed size: $(du -sh "$TARGET" | cut -f1)"
echo "    VPU module list:"; sed 's/^/      /' "$TARGET/etc/modules-load.d/cubox-vpu.conf"

cleanup_mounts
trap - EXIT

echo
echo "=== NATIVE BUILD OK ==="
echo "Target tree: $TARGET"
echo "Next: publish it to Backup-NAS with scripts/08-publish-rootfs.sh"

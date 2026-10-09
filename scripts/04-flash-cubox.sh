#!/bin/bash
# 04-flash-cubox.sh
# Flash a CuBox i4Pro MicroSD card with uBoot and a per-device boot script.
#
# Usage: ./scripts/04-flash-cubox.sh <cubox-id> [--disk /dev/diskN] [--builder]
#        ./scripts/04-flash-cubox.sh <cubox-id> --push [--dry-run]
#   Example: ./scripts/04-flash-cubox.sh cubox-1
#            ./scripts/04-flash-cubox.sh cubox-1 --disk /dev/disk4
#            ./scripts/04-flash-cubox.sh cubox-1 --builder
#            ./scripts/04-flash-cubox.sh cubox-1 --push --dry-run
#
# --push: install a regenerated boot.scr onto a RUNNING box's own SD card over
# ssh. No card handling, no reflash, no reboot: the box mounts its own FAT
# partition (/dev/mmcblk1p1), the new script is written alongside and then
# RENAMED over boot.scr, and the previous one is kept as boot.scr.bak-<md5>.
# It takes effect at the NEXT boot; the running system is never touched.
#
# This is what makes boot parameters -- server IP, device IP, nfsroot, DNS, cma,
# the TFTP filenames, the memory layout -- editable without pulling a card. It
# covers everything T0 holds except uBoot itself, which no running system can
# replace and which has never needed to change. --dry-run shows the decoded
# diff and writes nothing (the mount is read-only).
#
# The MicroSD card holds ONLY the bootloader and a boot script:
#   - MBR partition table
#   - SPL         at offset 1 KiB   (i.MX6 boot ROM load point)
#   - u-boot.img  at offset 69 KiB
#   - FAT32 partition containing boot.scr (per-device)
#
# Everything else -- kernel, initrd, DTB, rootfs -- comes over the network.
#
# --builder: make a card for building the rootfs, not just booting it. The FAT
# partition is kept small and the REMAINDER IS LEFT UNALLOCATED, so the CuBox
# can carve its own ext4 scratch partition out of it once it is up (see
# 07-build-native.sh). Without this flag the FAT is given the whole card, which
# leaves nowhere to build.
#
# The unallocated remainder has to be requested EXPLICITLY, as a trailing
# "Free Space" partition. diskutil's usage text:
#
#   "The last partition will be lengthened to the end of the disk; to specify
#    an exact size for the last usable partition, specify an additional
#    partition of type "Free Space"."
#
# So a lone `FAT32 NAME 256M` does not produce a 256 MB partition -- it produces
# a 256 MB REQUEST that diskutil then stretches to fill the card. Measured on a
# 4.0 GB card: one DOS_FAT_32 partition of 4.0 GB, 256M ignored, nothing free.
#
# Card size: the scratch volume must hold the build tree, which is 2-4 GB once
# the base system and FFmpeg are in it (the worker's step-3 gate dies below 4 GB
# available on the formatted filesystem and warns below 6 GB). Add the FAT on
# top, plus the ~165 MiB mkfs.ext4 spends on metadata: 8 GB minimum, 16 GB
# comfortable, and the exact floor this script enforces is 4352 MiB free.
# A 4 GB card cannot do this job at all.
#
# The gate is NOT in 07-build-native.sh, which has no capacity preflight by
# design -- one home for the rule, not two (docs/08-forensic-lessons.md item 58). It is in
# configs/rootfs/native-build-worker.sh step 2, and this script's number is kept
# in step with that one deliberately.
#
# Why the CuBox has to do that partitioning itself: macOS cannot create ext4.
# There is no mkfs.ext4 on Darwin and no third-party driver worth trusting with
# a build tree, so the card ships with free space and Linux formats it.
#
# uBoot is built from MAINLINE u-boot (mx6cuboxi_defconfig) inside a Docker
# container on this Mac. The old SolidRun/u-boot "v2024.01-cubox-i" tag does not
# exist (newest SolidRun tag is v2017.09-rc2, and it predates working TFTP
# distro boot here). mkimage is built in the same container, so no Homebrew
# dependency is introduced.
#
# Environment overrides: BACKUP_IP, BUILD_DIR, UBOOT_VERSION, DOCKER_IMAGE

set -euo pipefail

# --- Arguments ---------------------------------------------------------------

CUBOX_ID=""
DISK=""
BUILDER=0
PUSH=0
DRY_RUN=0
# The SD card's FAT partition, as seen FROM the box. It is mmcblk1 and not
# mmcblk0 on this board -- there is no eMMC, so the microSD enumerates as the
# second mmc host. Derived by measurement on both boxes, not assumed.
CARD_PART="${CARD_PART:-/dev/mmcblk1p1}"
# 256 MiB is generous for a boot script and a README, and leaves the rest of any
# realistic card for the build tree -- which needs 3-4 GB once Jellyfin and
# FFmpeg are in it. Override with --fat-size.
FAT_SIZE="256M"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --disk) DISK="${2:-}"; shift 2 ;;
        --disk=*) DISK="${1#--disk=}"; shift ;;
        --builder) BUILDER=1; shift ;;
        --push) PUSH=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --card-part) CARD_PART="${2:-}"; shift 2 ;;
        --card-part=*) CARD_PART="${1#--card-part=}"; shift ;;
        --fat-size) FAT_SIZE="${2:-}"; shift 2 ;;
        -h|--help)
            # Printed up to the header's own terminator, not by a line count. The
            # old range stopped 21 lines early and cut this file's help off
            # mid-paragraph -- notably withholding "A 4 GB card cannot do this job
            # at all." See docs/08-forensic-lessons.md item 57.
            awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        cubox-*) CUBOX_ID="$1"; shift ;;
        *) echo "Error: unexpected argument: $1" >&2; exit 1 ;;
    esac
done

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
#
# BACKUP_IP matters more here than anywhere else: it is boot.scr's `serverip`, so
# a defaulted value is a card that boots from the wrong host or from none. Every
# value this script bakes into the card comes from .env now -- there is no
# literal left to fall back on, which is the point.
#
# Loaded BEFORE the device table and its usage message, because both print
# addresses: a usage message is a diagnostic, and one that says "cubox-1" with
# an empty address is worse than the .env error that replaces it.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require GATEWAY_IP       "the default gateway and only DNS server"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"

# cubox-id -> address. bash 3.2 (macOS /bin/bash) has no associative arrays,
# so this is a case lookup rather than the CLAUDE.md declare -A convention.
#
# The role names are the stable handle; the addresses are .env parameters. The
# table is duplicated in 02, 05, 07, 08, 11 and 16 -- a fork deploying a
# different fleet edits all of them, or none.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

if [[ -z "$CUBOX_ID" ]] || ! CUBOX_IP="$(ip_for "$CUBOX_ID")"; then
    echo "Usage: $0 <cubox-id> [--disk /dev/diskN]" >&2
    echo "" >&2
    echo "  cubox-1  $CUBOX_1_IP" >&2
    echo "  cubox-2  $CUBOX_2_IP" >&2
    exit 1
fi

# The gateway is the only DNS server on the LAN, and this box gets a STATIC
# address from boot.scr, so nothing hands it a resolver -- it has to be told,
# here and in the rootfs.
#
# DNSSERVER derives from GATEWAY_IP rather than repeating it. One host answers
# both today, and these were two independent hardcodes of the same address, which
# is the kind of pair that drifts. Two names, one source: a site that splits the
# roles sets DNSSERVER and the rootfs keeps following the gateway.
DNSSERVER="${DNSSERVER:-$GATEWAY_IP}"
BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"
UBOOT_SRC_DIR="$BUILD_DIR/u-boot"
UBOOT_VERSION="${UBOOT_VERSION:-v2024.10}"
DOCKER_IMAGE="${DOCKER_IMAGE:-cubox-uboot-builder}"
# The build happens in a Docker VOLUME, not in $UBOOT_SRC_DIR. See the long note
# at step 2 -- building in a bind-mounted macOS directory cannot work.
UBOOT_VOLUME="${UBOOT_VOLUME:-cubox-uboot}"
TFTP_SUBDIR="cubpxe-boot"

# SHORT (advertised) path form -- /cubpxe/nfsroot, NOT the real filesystem path
# /share/<BACKUP_VOLUME>/cubpxe/nfsroot.
#
# QTS's mountd resolves a requested path against its EXPORT NAMESPACE, where
# this share lives at /cubpxe (that is what `showmount -e` advertises). Given
# the real filesystem path it fails to match an export and serves the EXPORT
# ROOT instead -- rc=0, no error, wrong directory.
#
# The trap is that the failure is NFS-version dependent, so it does not present
# as a path problem at all. Measured on cubox-1 with klibc's own /bin/nfsmount
# staged out of the deployed initrd:
#
#     real  /share/<BACKUP_VOLUME>/cubpxe/nfsroot + nfsvers=3  -> export root   (WRONG)
#     real  /share/<BACKUP_VOLUME>/cubpxe/nfsroot + nfsvers=2  -> the rootfs
#     short /cubpxe/nfsroot                + nfsvers=3  -> the rootfs
#     short /cubpxe/nfsroot                + nfsvers=2  -> the rootfs
#
# So the real form resolves ONLY under NFSv2. With vers=3 it quietly mounts the
# export root, /etc/debian_version is absent, and the A/B/C/D fallback in the
# initrd's /scripts/nfs walks down to its NFSv2 variant and boots anyway -- on
# NFSv2, UDP-only, by accident. That is what cubox-1 was doing: /proc/fs/nfsfs/
# volumes showed the root on v2 (dev 0:23) with the failed v3 export-root
# attempt (dev 0:22) still stacked underneath it.
#
# The short form resolves correctly under both versions, so every variant in
# that fallback chain succeeds and the root lands on NFSv3 as intended.
#
# Do NOT "correct" this to match $BACKUP_CUBOX_DIR, which is a NAS-side
# filesystem path used over SSH and is correctly spelled in full.
NFSROOT="${BACKUP_IP}:/cubpxe/nfsroot"

echo "==> Preparing MicroSD for $CUBOX_ID ($CUBOX_IP)"
echo "    uBoot:  mainline $UBOOT_VERSION (mx6cuboxi_defconfig)"
echo "    Boot:   tftp://$BACKUP_IP/$TFTP_SUBDIR/"
echo "    Root:   $NFSROOT (ro) + tmpfs writable layers"
if (( BUILDER )); then
    echo "    Mode:   BUILDER -- FAT p1 is $FAT_SIZE, remainder left unallocated"
    echo "            for the CuBox to format as ext4 scratch (07-build-native.sh)"
fi
if (( PUSH )); then
    if (( DRY_RUN )); then
        echo "    Mode:   PUSH (dry run) -- box $CARD_PART mounted READ-ONLY, nothing written"
    else
        echo "    Mode:   PUSH -- box $CARD_PART mounted rw, boot.scr replaced by rename"
    fi
    echo "            No card handling. Effective at $CUBOX_ID's NEXT boot."
fi

mkdir -p "$BUILD_DIR"

# --- Step 1: build uBoot + mkimage in a container ----------------------------
# A dedicated image keeps the cross toolchain and the u-boot build deps cached
# between runs; rebuilding it is a no-op after the first time.

echo ""
echo "==> Step 1: uBoot build image"

# Built for the HOST architecture, never forced to amd64: on an Apple Silicon
# Mac an amd64 image runs the whole cross-build under emulation for no reason.
HOST_ARCH="$(docker version --format '{{.Server.Arch}}')"
IMAGE_ARCH="$(docker image inspect --format '{{.Architecture}}' "$DOCKER_IMAGE" 2>/dev/null || echo missing)"
if [[ "$IMAGE_ARCH" != "$HOST_ARCH" ]]; then
    if [[ "$IMAGE_ARCH" != "missing" ]]; then
        echo "  $DOCKER_IMAGE is $IMAGE_ARCH but this host is $HOST_ARCH; rebuilding"
        docker image rm -f "$DOCKER_IMAGE" >/dev/null 2>&1 || true
    else
        echo "  building $DOCKER_IMAGE for $HOST_ARCH (first run only, a few minutes)"
    fi
    docker build -t "$DOCKER_IMAGE" - <<'DOCKERFILE'
FROM debian:bookworm

# Cross toolchain and the u-boot build dependencies. libssl-dev is what
# tools/mkimage links against; the rest are binman/u-boot's own requirements.
RUN apt-get update && apt-get install -y --no-install-recommends \
        git make bc bison flex \
        gcc gcc-arm-linux-gnueabihf \
        libssl-dev libgnutls28-dev uuid-dev \
        device-tree-compiler \
        python3 python3-dev python3-setuptools python3-pkg-resources \
        swig ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
DOCKERFILE
else
    echo "  $DOCKER_IMAGE already present"
fi

echo ""
echo "==> Step 2: build SPL and u-boot.img"

# THE BUILD MUST NOT HAPPEN IN A BIND-MOUNTED macOS DIRECTORY.
#
# macOS APFS is case-INSENSITIVE by default, and u-boot's i.MX build needs two
# paths that differ only in case:
#
#     spl/   the SPL build tree          (lowercase, a directory)
#     SPL    the SPL image mkimage writes (uppercase, a FILE, at the repo root)
#
# On a case-insensitive filesystem those are one and the same path. The `spl`
# directory wins, so mkimage is handed a directory as its output and dies with
#
#     ./tools/mkimage: Can't open SPL: Is a directory
#     make[1]: *** [arch/arm/mach-imx/Makefile:248: SPL] Error 1
#
# which reads like a broken Makefile rather than a filesystem limitation. The
# rule itself is fine: `SPL: MKIMAGEOUTPUT = SPL.log` and the mkimage call
# underneath it are exactly what an i.MX6 with SPL is supposed to do.
#
# A Docker volume lives on the VM's ext4, which IS case-sensitive, so both names
# coexist there. The finished artifacts are then copied out to the Mac, where
# nothing collides. This is the same lesson as the rootfs build in
# 01-build-rootfs.sh, which cannot use a macOS directory because it is nodev.
docker volume create "$UBOOT_VOLUME" >/dev/null

docker run --rm \
    -v "$UBOOT_VOLUME:/uboot" \
    -v "$UBOOT_SRC_DIR:/out" \
    -e UBOOT_VERSION="$UBOOT_VERSION" \
    "$DOCKER_IMAGE" \
    bash -euo pipefail -c '
        mkdir -p /out
        cd /uboot
        if [ ! -d u-boot/.git ]; then
            echo "  cloning mainline u-boot $UBOOT_VERSION"
            rm -rf u-boot
            git clone --depth 1 --branch "$UBOOT_VERSION" \
                https://source.denx.de/u-boot/u-boot.git u-boot
        else
            echo "  reusing existing clone in the build volume"
        fi
        cd u-boot
        # A stale tree from an aborted run can carry half-written objects; the
        # defconfig is cheap and makes the build reproducible.
        make mx6cuboxi_defconfig
        # Single-threaded-ish: u-boot links a large static binary and the
        # container may be memory-limited on a laptop.
        make -j4 CROSS_COMPILE=arm-linux-gnueabihf-

        # Verify in place, while the case-sensitive filesystem is still around
        # us -- this is the check the macOS-side build could never reach.
        test -f SPL       || { echo "ERROR: SPL is not a regular file" >&2; exit 1; }
        test -f u-boot.img || { echo "ERROR: u-boot.img missing" >&2; exit 1; }

        cp SPL u-boot.img /out/
        # "mkimage-host": the container architecture, whatever it is. Naming it
        # after amd64 would be a lie on an Apple Silicon host.
        cp tools/mkimage /out/mkimage-host
        ls -la /out
    '

if [[ ! -f "$UBOOT_SRC_DIR/SPL" || ! -f "$UBOOT_SRC_DIR/u-boot.img" ]]; then
    echo "ERROR: uBoot build did not produce SPL and u-boot.img" >&2
    exit 1
fi

# Fail fast if the build lacks TFTP. The boot script below depends on it and
# there is no way to recover at the uBoot prompt without a serial console.
#
# Checked against the ELF in the build VOLUME, not against anything copied out:
# only SPL, u-boot.img and mkimage cross to the Mac, and the unstripped `u-boot`
# binary stays behind because it is large and is not needed to flash a card.
echo "  verifying tftp support is compiled in"
if ! docker run --rm -v "$UBOOT_VOLUME:/uboot" \
        "$DOCKER_IMAGE" bash -c '
            nm -a /uboot/u-boot/u-boot 2>/dev/null | grep -q "tftp" \
            || strings /uboot/u-boot/u-boot | grep -qx "tftp"
        '; then
    echo "WARNING: could not confirm tftp in the uBoot binary." >&2
    echo "         Check at the uBoot prompt with 'help tftp' before relying on it." >&2
fi

ls -la "$UBOOT_SRC_DIR/SPL" "$UBOOT_SRC_DIR/u-boot.img"

# The FAT partition starts at sector 2048 (1 MiB) on an MBR disk. u-boot.img
# must finish before that or it corrupts the filesystem.
UBOOT_END=$(( 69 * 1024 + $(stat -f%z "$UBOOT_SRC_DIR/u-boot.img") ))
if (( UBOOT_END > 1048576 )); then
    echo "ERROR: SPL + u-boot.img reach $UBOOT_END bytes, past the 1 MiB partition start." >&2
    exit 1
fi
echo "  bootloader occupies $UBOOT_END bytes of the reserved 1048576"

# --- Step 3: generate the boot script ---------------------------------------

echo ""
echo "==> Step 3: generate boot.scr"

BOOT_CMD="$UBOOT_SRC_DIR/boot-$CUBOX_ID.cmd"
# No @TFTP_SUBDIR@ substitution: boot.cmd fetches bare filenames, because
# opentftpd's configured root already IS the cubpxe-boot directory.
sed -e "s|@SERVERIP@|$BACKUP_IP|g" \
    -e "s|@IPADDR@|$CUBOX_IP|g" \
    -e "s|@CUBOX_ID@|$CUBOX_ID|g" \
    -e "s|@NFSROOT@|$NFSROOT|g" \
    -e "s|@GATEWAYIP@|$GATEWAY_IP|g" \
    -e "s|@DNSSERVER@|$DNSSERVER|g" \
    "$(dirname "$0")/../configs/cubox-boot.cmd" > "$BOOT_CMD"

echo "  boot script:"
sed 's/^/    /' "$BOOT_CMD"

# --- Gate: the nfsroot= options must be in klibc's vocabulary ---------------
#
# nfsroot= is parsed by the INITRAMFS's klibc nfsmount, not by mount.nfs, and
# klibc's entire option vocabulary is:
#
#     hard nfsvers noac nocto nointr nolock retrans rsize soft timeo wsize
#
# Anything else is rejected with "bad option" and the mount fails BEFORE a
# single packet is sent. The box then cycles on the i.MX6 watchdog with no
# console output, which on the wire is indistinguishable from a dead NFS server
# -- docs/08-forensic-lessons.md item 14 is the same trap one layer down.
#
# The two spellings that get written by mistake are `vers=` (util-linux's name
# for klibc's `nfsvers=`) and `tcp` (klibc is UDP-only). Both are correct for
# mount.nfs and fatal here, which is why this is a gate and not a comment.
#
# Checked against the GENERATED file, so it covers a bad @NFSROOT@ substitution
# as well as a bad template. Failing here is the last cheap moment: the card has
# not been written yet.
BOOTARGS_LINE="$(grep -m1 '^setenv bootargs' "$BOOT_CMD" || true)"
if [[ -z "$BOOTARGS_LINE" ]]; then
    echo "ERROR: no 'setenv bootargs' line in $BOOT_CMD, so this gate cannot" >&2
    echo "       read the NFS options. Refusing to flash a script it cannot check." >&2
    exit 1
fi

_tmp="${BOOTARGS_LINE#*nfsroot=}"
if [[ "$_tmp" == "$BOOTARGS_LINE" ]]; then
    echo "ERROR: the bootargs in $BOOT_CMD carry no nfsroot= at all." >&2
    exit 1
fi
NFSROOT_TOKEN="${_tmp%%[[:space:]]*}"

# The path form is a silent-wrong-directory trap, not a cosmetic one: QTS's
# mountd resolves against its export namespace (/cubpxe), and given the real
# filesystem path it serves the EXPORT ROOT with rc=0 and no error. See
# docs/08-forensic-lessons.md item 20. The real form resolves only under NFSv2, so a card carrying
# it boots the rootfs over NFSv2/UDP by accident, via the fallback chain in
# /scripts/nfs.
case "$NFSROOT_TOKEN" in
    "${BACKUP_IP}:/cubpxe/"*) ;;
    *)
        echo "ERROR: nfsroot= is '$NFSROOT_TOKEN'." >&2
        echo "       It must be the SHORT, as-advertised export path" >&2
        echo "       (${BACKUP_IP}:/cubpxe/nfsroot), not the NAS filesystem path" >&2
        echo "       $BACKUP_CUBOX_DIR/... . The real form silently serves the export" >&2
        echo "       root under NFSv3 and only resolves under NFSv2." >&2
        exit 1
        ;;
esac

NFSROOT_OPTS="${NFSROOT_TOKEN#*,}"
if [[ "$NFSROOT_OPTS" == "$NFSROOT_TOKEN" ]]; then
    echo "ERROR: nfsroot= carries no options ('$NFSROOT_TOKEN')." >&2
    echo "       nolock is required: the initramfs has no rpc.statd." >&2
    exit 1
fi

_opt_count=0
_bad_opts=""
_rest="$NFSROOT_OPTS"
while [[ -n "$_rest" ]]; do
    if [[ "$_rest" == *,* ]]; then
        _opt="${_rest%%,*}"
        _rest="${_rest#*,}"
    else
        _opt="$_rest"
        _rest=""
    fi
    [[ -z "$_opt" ]] && continue
    _opt_count=$((_opt_count + 1))
    _name="${_opt%%=*}"
    case "$_name" in
        hard|nfsvers|noac|nocto|nointr|nolock|retrans|rsize|soft|timeo|wsize) ;;
        *) _bad_opts="$_bad_opts $_opt" ;;
    esac
done

if [[ "$_opt_count" -eq 0 ]]; then
    echo "ERROR: nfsroot= options parsed to nothing, which means this gate could" >&2
    echo "       not express the question. Refusing rather than reporting a pass." >&2
    exit 1
fi

if [[ -n "$_bad_opts" ]]; then
    echo "" >&2
    echo "ERROR: nfsroot= carries options klibc's nfsmount does not understand:" >&2
    for _b in $_bad_opts; do
        echo "         $_b" >&2
    done
    echo "       The mount would fail before sending a packet, and the box would" >&2
    echo "       reset on the watchdog with no console output. Use \`nfsvers=\`," >&2
    echo "       never \`vers=\`; there is no TCP option at all." >&2
    exit 1
fi

echo "  nfsroot options: $_opt_count checked, all in klibc's vocabulary"

docker run --rm \
    -v "$UBOOT_SRC_DIR:/build" \
    "$DOCKER_IMAGE" \
    /build/mkimage-host -A arm -O linux -T script -C none \
        -n "CuBox $CUBOX_ID network boot" \
        -d "/build/boot-$CUBOX_ID.cmd" "/build/boot-$CUBOX_ID.scr"

if [[ ! -s "$UBOOT_SRC_DIR/boot-$CUBOX_ID.scr" ]]; then
    echo "ERROR: mkimage did not produce boot-$CUBOX_ID.scr" >&2
    exit 1
fi
ls -la "$UBOOT_SRC_DIR/boot-$CUBOX_ID.scr"

# --- Step 3b (--push): install boot.scr on a RUNNING box's own card ----------
#
# A running CuBox can read AND write the FAT partition it booted from, so boot
# parameters change without pulling the card: no reflash, no card handling, no
# reboot. uBoot reads the new script at the next boot; nothing in the running
# system is touched. Measured on both boxes -- /dev/mmcblk1p1 mounts vfat rw
# (mmcblk1, not mmcblk0: there is no eMMC, so the microSD is the second host).
#
# WHY NOT TFTP THE BOOT PARAMETERS INSTEAD, which is what the four-tier plan
# proposed: uBoot must have ipaddr and serverip set BEFORE it can tftp anything,
# so a script fetched over TFTP still needs those two baked on the card -- and
# those are exactly the values a server-IP change would have to alter. Making
# them dynamic means DHCP, which adds a boot-time dependency on the router that
# this fleet does not have today and deliberately does not want ("an unreachable
# NAS must not be able to stop the box coming up"). Writing the card from the box
# costs none of that and covers MORE than the TFTP design would have: cubox.id,
# cma, the TFTP filenames and the memory layout all come along for free.
#
# TWO GUARDS, because this writes the only thing that can make a box unbootable:
#
#   1. The card must identify itself as THIS device's. The card's current
#      boot.scr is decoded and its `setenv cubox_id` read. A card belonging to
#      the other box is refused -- writing cubox-1's address onto cubox-2's card
#      would not fail here, it would fail at cubox-2's next boot, with a wrong
#      static address and no console. "Carries no cubox_id at all" is refused
#      separately from "carries a different one", and both are distinct from
#      "could not read the card" (docs/08-forensic-lessons.md items 46/62).
#
#   2. Replace by RENAME, never in place. The old script is copied to
#      boot.scr.bak-<md5> first, the new one is written to boot.scr.new, synced,
#      and only then renamed over boot.scr. A power cut mid-write therefore
#      leaves the old script intact -- the same reason 02 --deploy swaps nfsroot
#      by rename rather than extracting over it.
#
# The write is read back and md5-compared before the card is unmounted, so a
# short write is reported here rather than discovered at the next boot.

if (( PUSH )); then
    echo ""
    if (( DRY_RUN )); then
        echo "==> Step 3b: push boot.scr to $CUBOX_ID (DRY RUN -- nothing is written)"
    else
        echo "==> Step 3b: push boot.scr to $CUBOX_ID's SD card"
    fi

    NEW_SCR="$UBOOT_SRC_DIR/boot-$CUBOX_ID.scr"
    NEW_CMD="$UBOOT_SRC_DIR/boot-$CUBOX_ID.cmd"
    # The uImage header carries a build TIMESTAMP, so two builds of byte-identical
    # scripts never share a file md5 -- a whole-file comparison would report
    # "different" forever and rewrite the card on every push. Identity is judged
    # on the SCRIPT TEXT. The full-file md5 is still what the write is read back
    # against, because there it must match the local artifact exactly.
    #
    # MEASURED layout of a `mkimage -T script -C none` image, on both boxes and
    # on the artifact this Mac builds:
    #
    #     file size   = 64 + dataSize          (64-byte legacy uImage header)
    #     dataSize    = 8  + innerLen          (8-byte prefix inside the data)
    #     bytes 64..67 = innerLen, big-endian; bytes 68..71 = zero
    #     script text = bytes [72, 72 + innerLen), no padding, no NULs
    #
    # Verified on both: card innerLen 5040 / dataSize 5048 / file 5112, and new
    # innerLen 6359 / dataSize 6367 / file 6431, each ending exactly at
    # "${fdtaddr}\n". So the text starts at byte 73 in `tail -c` terms.
    NEW_FULL_MD5="$(md5 -q "$NEW_SCR")"
    NEW_PAY_MD5="$(tail -c +73 "$NEW_SCR" | md5 -q)"

    # "could not ask" is not "the answer is no": --push needs the box up, and a
    # box that is down is a very different situation from a card that is wrong.
    if ! ssh -o ConnectTimeout=8 -o BatchMode=yes "$CUBOX_ID" true 2>/dev/null; then
        echo "ERROR: cannot ssh to $CUBOX_ID, so its card cannot be reached." >&2
        echo "       --push only ever writes the card; it never touches the" >&2
        echo "       running system. Bring the box up, or use a card reader." >&2
        exit 1
    fi

    if (( DRY_RUN )); then MOUNT_OPT=ro; else MOUNT_OPT=rw; fi

    scp -q "$NEW_SCR" "$CUBOX_ID:/tmp/boot-$CUBOX_ID.scr.new"
    scp -q "$NEW_CMD" "$CUBOX_ID:/tmp/boot-$CUBOX_ID.cmd.new"

    # The remote body is a QUOTED heredoc, so nothing is expanded locally, and
    # the values it needs arrive as positional parameters. Passing a multi-line
    # command as an ssh ARGUMENT cannot work at all -- ssh joins argv with spaces
    # for the remote shell to re-split (item 81) -- and stdin is not argv, so the
    # newlines survive. The values are all single tokens.
    #
    # Only the CARD path crosses: the script and its text are named by convention
    # from $ID, because the local paths do not exist on the box. Passing those
    # would have "worked" in --dry-run (which returns before the first use) and
    # failed on the first real push.
    ssh "$CUBOX_ID" bash -s -- \
        "$CARD_PART" "$NEW_FULL_MD5" "$NEW_PAY_MD5" "$MOUNT_OPT" "$CUBOX_ID" <<'REMOTE'
set -euo pipefail

PART="$1"; NEW_FULL_MD5="$2"; NEW_PAY_MD5="$3"; MOUNT_OPT="$4"; ID="$5"
NEW="/tmp/boot-$ID.scr.new"
NEWCMD="/tmp/boot-$ID.cmd.new"
MNT=/tmp/cardmnt

for m in vfat nls_cp437 nls_iso8859-1; do modprobe "$m" 2>/dev/null || true; done

mkdir -p "$MNT"
# A trap, because the guard branches exit from half a dozen places and a mount
# left behind makes the NEXT run fail with "already mounted" -- which is a
# confusing error that points at the wrong cause. The pre-emptive umount makes
# the body self-healing if an earlier run was interrupted.
umount "$MNT" 2>/dev/null || true
trap 'umount "$MNT" 2>/dev/null || true' EXIT

if ! mount -t vfat -o "$MOUNT_OPT" "$PART" "$MNT"; then
    echo "FAIL: cannot mount $PART on the box. It may be absent, or the card"
    echo "      may have been removed after boot."
    exit 1
fi

if [ ! -f "$MNT/boot.scr" ]; then
    echo "FAIL: $PART carries no boot.scr, so it is not a boot card."
    umount "$MNT"
    exit 1
fi

tail -c +73 "$MNT/boot.scr" > /tmp/card-old.cmd
if [ ! -s /tmp/card-old.cmd ]; then
    echo "FAIL: could not read a script out of the card's boot.scr -- the payload"
    echo "      is empty, so this is not a uImage script this repo produced."
    umount "$MNT"
    exit 1
fi

# Extracted with awk ALONE, and that is load-bearing rather than stylistic.
# `grep -ao PATTERN file` exits 1 when it matches NOTHING, so under `set -e` a
# grep|awk pipeline dies on the no-match case -- which is precisely the case the
# next branch exists to report. Measured: with grep, an unidentifiable card
# exited 1 having printed NO explanation, so the "unknown provenance" refusal was
# unreachable and the operator saw a silent failure (docs/08-forensic-lessons.md
# items 26 and 80). awk matches, prints and exits 0 either way.
#
# `setenv cubox_id ` is 16 characters; the id follows it.
CARD_ID="$(awk 'match($0, /setenv cubox_id [A-Za-z0-9._-]*/) {
                   print substr($0, RSTART + 16, RLENGTH - 16); exit
               }' /tmp/card-old.cmd)"
if [ -z "$CARD_ID" ]; then
    echo "FAIL: this card's boot.scr sets no cubox_id, so it cannot be identified"
    echo "      as $ID's. Refusing to overwrite a script of unknown provenance."
    umount "$MNT"
    exit 1
fi
if [ "$CARD_ID" != "$ID" ]; then
    echo "FAIL: this card belongs to $CARD_ID, not $ID. Writing $ID's script onto"
    echo "      it would give $CARD_ID the wrong static address at its next boot,"
    echo "      which fails with no console output. Refusing."
    umount "$MNT"
    exit 1
fi

CUR_FULL_MD5="$(md5sum "$MNT/boot.scr" | awk '{print $1}')"
CUR_PAY_MD5="$(tail -c +73 "$MNT/boot.scr" | md5sum | awk '{print $1}')"
echo "  card boot.scr: payload $CUR_PAY_MD5 (device $CARD_ID, version $CUR_FULL_MD5)"
echo "  new  boot.scr: payload $NEW_PAY_MD5"

if [ "$MOUNT_OPT" = "ro" ]; then
    if [ "$CUR_PAY_MD5" = "$NEW_PAY_MD5" ]; then
        echo "  identical -- there is nothing to push"
    else
        echo ""
        echo "  --- decoded diff, card -> new ---"
        diff -u /tmp/card-old.cmd "$NEWCMD" || true
    fi
    umount "$MNT"
    exit 0
fi

if [ "$CUR_PAY_MD5" = "$NEW_PAY_MD5" ]; then
    echo "  already current -- nothing written"
    umount "$MNT"
    exit 0
fi

if [ ! -f "$MNT/boot.scr.bak-$CUR_FULL_MD5" ]; then
    cp "$MNT/boot.scr" "$MNT/boot.scr.bak-$CUR_FULL_MD5"
fi
cp "$NEW" "$MNT/boot.scr.new"
cp "$NEW" "$MNT/boot-$ID.scr"
sync

mv "$MNT/boot.scr.new" "$MNT/boot.scr"
sync

GOT_MD5="$(md5sum "$MNT/boot.scr" | awk '{print $1}')"
if [ "$GOT_MD5" != "$NEW_FULL_MD5" ]; then
    echo "FAIL: read back $GOT_MD5, not $NEW_FULL_MD5. The card may not boot."
    echo "      Restore the previous script with:"
    echo "        mount -t vfat $PART /mnt && cp /mnt/boot.scr.bak-$CUR_FULL_MD5 /mnt/boot.scr"
    umount "$MNT"
    exit 1
fi

umount "$MNT"
echo "  OK: boot.scr replaced and verified ($CUR_FULL_MD5 -> $GOT_MD5)"
echo "  previous script kept as boot.scr.bak-$CUR_FULL_MD5"
REMOTE

    echo ""
    if (( DRY_RUN )); then
        echo "==> Dry run complete. Nothing was written to $CUBOX_ID's card."
    else
        echo "==> $CUBOX_ID's card now carries the script above."
        echo "    It takes effect at the NEXT boot. The running system is unchanged,"
        echo "    so this can be done at any time, including mid-pass."
        echo ""
        echo "    To revert: mount $CARD_PART on the box and copy the"
        echo "    boot.scr.bak-<md5> named above back over boot.scr, then reboot."
        echo "    If the box does not boot at all, the card must be reflashed."
    fi
    exit 0
fi

# --- Step 4: select and erase the SD card -----------------------------------

echo ""
echo "==> Step 4: select SD card"
diskutil list
echo ""

if [[ -z "$DISK" ]]; then
    read -r -p "SD card device for $CUBOX_ID (e.g. /dev/disk4): " DISK
fi

if [[ ! -b "$DISK" ]]; then
    echo "ERROR: $DISK is not a block device" >&2
    exit 1
fi

# Refuse to touch the internal disk.
if diskutil info "$DISK" | grep -q "Internal: *Yes"; then
    echo "ERROR: $DISK is an internal disk. Refusing to erase it." >&2
    exit 1
fi

echo ""
diskutil info "$DISK" | grep -E "Device / Media Name|Disk Size|Removable Media|Volume Name" || true
echo ""
echo "WARNING: ALL DATA ON $DISK WILL BE ERASED."
read -r -p "Type the device name again to confirm ($DISK): " CONFIRM
if [[ "$CONFIRM" != "$DISK" ]]; then
    echo "Aborted."
    exit 1
fi

RAW_DISK="${DISK/disk/rdisk}"

# --- Step 4b: prove we can use the privilege the writes need ----------------
#
# The ONLY root-requiring calls in this script are the unmount and the raw writes
# in step 6; diskutil, partitionDisk and the mount are all content to run as the
# user. That is why sudo's first real use is the SPL write -- which means an
# unusable sudo is not discovered until the card has already been erased and
# partitioned, and was then (measured 2026-10-05) reported as a stuck device
# claim and answered with "eject the card and re-attach it", while the real
# message -- "sudo: a terminal is required to read the password" -- sat on the
# terminal the whole time.
#
# So settle it before the first write. The NON-INTERACTIVE probe is the single
# source of truth, and it is re-run after the attempt below: ask for the password
# if sudo can, then test the thing that actually matters. No guess about ttys --
# sudo decides for itself whether it can prompt, and a script that second-guesses
# it gets the redirected-stdin case wrong in both directions.
echo ""
echo "==> Step 4b: check the write privilege"

if ! sudo -n true 2>/dev/null; then
    echo "  sudo has no cached credential -- asking now, so that a failure in"
    echo "  step 6 means contention on the card and not an expired password."
    sudo -v || true
fi

if ! sudo -n true 2>/dev/null; then
    echo "ERROR: this script must write to $RAW_DISK as root, and sudo cannot" >&2
    echo "       obtain it here -- no cached credential, and no way to prompt for" >&2
    echo "       one (the message above is sudo's own reason)." >&2
    echo >&2
    echo "       NOTHING HAS BEEN WRITTEN TO $DISK. It is exactly as it was." >&2
    echo "       Run this in a terminal, and then re-run the script:" >&2
    echo >&2
    echo "         sudo -v" >&2
    exit 1
fi

echo "  sudo is available"

echo ""
echo "==> Step 5: erase and partition"
diskutil unmountDisk "$DISK" 2>/dev/null || true
sleep 2

LABEL="CUBOX${CUBOX_ID//[^0-9]/}"
(( BUILDER )) && LABEL="CUBOXBLD"

if (( BUILDER )); then
    # partitionDisk, not eraseDisk: eraseDisk takes the WHOLE card for the FAT.
    # A builder card needs the opposite -- a small FAT and a large hole.
    #
    # The trailing "Free Space" triplet is LOAD-BEARING, not tidiness. Without
    # it this partition is the last one, so diskutil lengthens it to the end of
    # the disk and "$FAT_SIZE" is discarded -- the resulting card has no free
    # space at all. The name is ignored for a Free Space triplet but the
    # argument must still be present, and 0 means "the remainder".
    diskutil partitionDisk "$DISK" MBR FAT32 "$LABEL" "$FAT_SIZE" \
        "Free Space" FREE 0
    sleep 3

    # Defensive: if some macOS build materialises the gap as a real second
    # partition instead of free space, free it by device rather than by parsing
    # the table. With the triplet above this should never fire.
    if diskutil info "${DISK}s2" >/dev/null 2>&1; then
        echo "  freeing ${DISK}s2 so the CuBox has unallocated space to build in"
        diskutil eraseVolume free none "${DISK}s2"
        sleep 2
    fi

    echo "  layout:"
    diskutil list "$DISK" | sed 's/^/    /'

    # Confirm there really is free space, and REFUSE TO CONTINUE WITHOUT IT.
    #
    # This used to grep `diskutil list -plist` for a <key>FreeSpace</key>. That
    # key DOES NOT EXIST -- verified on this Mac, where the plist carries only
    # AllDisksAndPartitions, Partitions, Size, VolumeName and friends. The probe
    # therefore always returned 0, so the warning fired on every card including
    # a perfectly good one, and an unusable card was indistinguishable from a
    # good one. Parse the text table instead, which does print a "(free space)"
    # row: its last three fields are the size and unit, e.g. "4.0 GB".
    #
    # Converted to MiB because that is the unit the gate below is written in
    # (4352 MiB fatal; 6144 MiB warns). The fatal figure is the worker's, kept
    # in step with it -- see the comment on the gate below and step 2 of
    # configs/rootfs/native-build-worker.sh. diskutil prints decimal units, so
    # 1000 MB to the GB, which is why this is not a simple shift. awk does the
    # float arithmetic; bash cannot.
    #
    # Severity is now fatal rather than a warning. The worker on the CuBox will
    # die anyway, and by then the card has been carried to the device and the
    # failure is only visible on a console. Fail here, on the Mac, with the card
    # still in hand.
    FREE_MIB="$(diskutil list "$DISK" | awk '
        /\(free space\)/ {
            v = $(NF-2); u = $(NF-1)
            if      (u == "TB") b = v * 1000000000000
            else if (u == "GB") b = v * 1000000000
            else if (u == "MB") b = v * 1000000
            else if (u == "KB") b = v * 1000
            else                b = v
            printf "%d", b / 1048576
            exit
        }')"
    FREE_MIB="${FREE_MIB:-0}"

    # 4352 MiB, NOT 4096, and the extra 256 is the same measured allowance the
    # worker applies -- see the capacity gate at step 2 of
    # configs/rootfs/native-build-worker.sh, which is the authority on this and
    # where the mkfs.ext4 measurement behind the number is written down. The two
    # gates must AGREE: this one flashes the card (uBoot, boot.scr, a new
    # partition table), so a card that passes here and is then refused by the
    # worker costs a flash and a walk to the device to learn nothing new. 4096
    # here against 4352 there left exactly that band of cards flashing
    # successfully and building never.
    #
    # The old comment here also cited 07-build-native.sh as the gate. It is not:
    # 07 has no capacity preflight at all, deliberately, so that this rule has
    # one home rather than two (docs/08-forensic-lessons.md item 58).
    if [ "$FREE_MIB" -lt $((4 * 1024 + 256)) ]; then
        echo >&2
        echo "ERROR: $DISK has only ${FREE_MIB} MiB unallocated; at least 4352" >&2
        echo "       MiB (4 GiB + 256 MiB) is required for the build tree." >&2
        echo >&2
        echo "       The scratch partition is formatted ext4 and must end up with" >&2
        echo "       4 GiB free on it, and mkfs spends ~165 MiB of the partition" >&2
        echo "       on metadata before any of it is available. With the $FAT_SIZE" >&2
        echo "       FAT on top, that means an 8 GB card minimum and 16 GB" >&2
        echo "       comfortable." >&2
        echo >&2
        echo "       --fat-size cannot rescue this: a 4 GB card holds only about" >&2
        echo "       3.7 GiB in total, so no FAT size gets it to 4 GiB of scratch." >&2
        echo "       A card this small is still fine as the FINAL boot-only card" >&2
        echo "       (re-run without --builder) -- it just cannot host the build." >&2
        echo >&2
        echo "       Nothing has been written to the card yet. Re-run with a" >&2
        echo "       larger card:  $0 $CUBOX_ID --builder --disk $DISK" >&2
        exit 1
    fi
    if [ "$FREE_MIB" -lt $((6 * 1024)) ]; then
        echo "  WARNING: only ${FREE_MIB} MiB unallocated. 6144 MiB or more is" >&2
        echo "           comfortable for the base tree plus the FFmpeg build." >&2
    fi
    echo "  unallocated: ${FREE_MIB} MiB"
else
    diskutil eraseDisk FAT32 "$LABEL" MBR "$DISK"
    sleep 3
fi

# Both paths remount the volume they just created. Writing SPL/u-boot.img into
# the first megabyte of a mounted disk fails, so unmount again before the raw dd.
#
# TWO SEPARATE FAULTS live here, and they produced two different errnos on two
# runs of the same card. Both are now fixed; neither was what it first looked
# like.
#
# 1. EBUSY -- "dd: /dev/rdisk4: Resource busy" -- THE UNMOUNT MUST RUN AS ROOT.
#
#    `diskutil unmountDisk` run as the user prints
#
#        Unmount of all volumes on disk4 was successful
#
#    and the very next write to /dev/rdisk4 still fails. An unprivileged
#    unmountDisk reports success whether or not it actually released the disk's
#    claim, so that message is not evidence that anything happened. Run it under
#    the same sudo the dd below uses and the release is real. `force` still
#    matters on top of that: it unmounts a volume another process has open.
#
# 2. EINVAL -- "dd: /dev/rdisk4: Invalid argument" -- THE WRITE LENGTH MUST BE A
#    MULTIPLE OF THE DEVICE'S 512-BYTE BLOCK.
#
#    Measured, on a loopback disk image as well as a physical card:
#
#        SPL          60416 B = 118 x 512 +   0   -> writes fine
#        u-boot.img  608648 B = 1188 x 512 + 392  -> EINVAL
#
#    It is the LENGTH, not the offset and not the block size: u-boot.img fails
#    at offset 1 KiB and at offset 69 KiB, and fails the same way under bs=512,
#    while 594 whole blocks of zeroes write happily to those very offsets.
#    dd reads its input in whole blocks, so a file whose size is not a multiple
#    of bs leaves a short final read, and the short write() that follows is
#    rejected by the raw device. SPL happens to divide evenly by 512, which is
#    exactly why the first failure looked like it was about the card rather than
#    about the second file.
#
#    `conv=sync` pads that final short block with zeroes and the write succeeds.
#    The padding lands past the end of the image and inside the 1 MiB reserved
#    before the FAT partition (u-boot.img ends at 679304 B; the partition starts
#    at 1048576), so nothing is overwritten. Read back and compared, the image
#    is byte-for-byte intact.
#
# The retry loop in write_bootloader() re-unmounts before every attempt, so a
# volume macOS remounts mid-flight is not fatal either.
echo "  unmounting before raw write"

unmount_card() {
    sudo diskutil unmountDisk force "$DISK" >/dev/null 2>&1 || true
    # Report the state the write is about to run against. Not fatal on its own:
    # write_bootloader() unmounts again immediately before each attempt.
    if mount | grep -q "^/dev/${DISK#/dev/}"; then
        return 1
    fi
    return 0
}

unmount_card || {
    echo "  NOTE: still mounted from $DISK -- retrying will re-unmount:"
    mount | grep "^/dev/${DISK#/dev/}" | sed 's/^/    /'
}

echo "==> Step 6: write uBoot"

# The last failure's own words. Global, so the post-mortem below can quote them:
# the retry loop used to discard them and report only "write failed", which left
# the reader to supply a cause -- and the cause it invited was wrong.
LAST_DD_ERR=""

# Which of three things went wrong. Its own function so that it can be exercised
# without a card (scripts/test-flash-postmortem.sh) and so the post-mortem cannot
# quietly re-acquire a single-cause assumption.
#
# "sudo could not get root", "the device is claimed" and "something else" are
# different problems with different remedies. Printing the second for the first
# is what sent an operator to eject a card that was never busy (items 46/62).
dd_failure_cause() {
    case "${1:-}" in
        "")
            echo unknown ;;
        *"a terminal is required"*|*"no tty present"*|*"a password is required"*|\
        *"incorrect password"*|*"Sorry, try again"*|*"not in the sudoers"*)
            echo sudo ;;
        *"Resource busy"*|*"Device busy"*|*"Device or resource busy"*)
            echo claimed ;;
        *)
            echo other ;;
    esac
}

write_bootloader() {
    local attempt err
    for attempt in 1 2 3 4 5; do
        # Unmount and write back to back, with NO sleep between them. Sleeping
        # here is what gave diskarbitrationd the time to hand the volume back
        # out again: the earlier version waited 2 s after the unmount and the
        # write lost the race every time.
        unmount_card || true
        # conv=fsync,sync: fsync flushes, and sync pads the final short block --
        # without it u-boot.img (608648 B) dies with EINVAL, because 608648 is
        # not a multiple of the device's 512-byte block. See the note above.
        #
        # stderr is CAPTURED, not merely shown, so the post-mortem can quote the
        # real reason rather than infer one. status=none keeps dd's own output
        # off, so what lands here is only ever an error.
        if err="$({ sudo dd if="$UBOOT_SRC_DIR/SPL" of="$RAW_DISK" \
                        bs=1024 seek=1 conv=fsync,sync status=none \
                   && sudo dd if="$UBOOT_SRC_DIR/u-boot.img" of="$RAW_DISK" \
                        bs=1024 seek=69 conv=fsync,sync status=none; } 2>&1)"; then
            return 0
        fi
        LAST_DD_ERR="$err"
        echo "  write to $RAW_DISK failed (attempt $attempt of 5): ${err:-no error text}" >&2
        [ "$attempt" -lt 5 ] || break
        sleep 4
    done
    return 1
}

if ! write_bootloader; then
    CAUSE="$(dd_failure_cause "${LAST_DD_ERR:-}")"
    echo >&2
    echo "ERROR: could not write the bootloader to $RAW_DISK." >&2
    echo "       Nothing will boot from this card as it stands." >&2
    echo >&2
    echo "       WHAT THE WRITE ITSELF SAID (the only direct evidence here):" >&2
    if [ -n "${LAST_DD_ERR:-}" ]; then
        printf '         %s\n' "$LAST_DD_ERR" >&2
    else
        echo "         (nothing -- it failed without saying why)" >&2
    fi
    echo >&2
    echo "       WHO HOLDS THE DEVICE:" >&2
    # EBUSY names a holder. If lsof names one, that is the answer. If it names
    # none, that is NOT evidence that the kernel holds a claim -- lsof itself runs
    # under sudo, so a broken sudo makes it fail just as silently as an idle
    # device makes it print nothing, and the two need opposite responses. Say
    # which it was, or say that we cannot tell (items 46/62).
    LSOF_OUT="$(sudo lsof "$DISK" "$RAW_DISK" 2>/dev/null || true)"
    if [ -n "$LSOF_OUT" ]; then
        echo "$LSOF_OUT" | sed 's/^/         /' >&2
    elif sudo -n true 2>/dev/null; then
        echo "         (lsof ran, and named no process -- nothing in userland holds it)" >&2
    else
        echo "         (lsof COULD NOT RUN: sudo is not usable, so this says nothing" >&2
        echo "          whatever about who holds the device)" >&2
    fi
    echo >&2
    echo "       mounted from $DISK:" >&2
    mount | grep -i "${DISK#/dev/}" | sed 's/^/         /' >&2 || \
        echo "         (nothing)" >&2
    echo >&2
    echo "       disk and slices:" >&2
    diskutil list "$DISK" 2>&1 | sed 's/^/         /' >&2
    for sl in "$DISK" "${DISK}s1"; do
        [ -e "$sl" ] || continue
        printf '       %s: mounted=%s read-only=%s\n' "$sl" \
            "$(diskutil info "$sl" 2>/dev/null | awk -F': *' '/^   Mounted:/{print $2}')" \
            "$(diskutil info "$sl" 2>/dev/null | awk -F': *' '/^   Media Read-Only:/{print $2}')" >&2
    done
    ls -l "$DISK" "$RAW_DISK" 2>&1 | sed 's/^/         /' >&2
    echo >&2
    # The remedy follows the CAUSE. Offering the one remedy we happen to know
    # about, whatever actually went wrong, is the fault this block was fixed for.
    case "$CAUSE" in
      sudo)
        echo "       THE CAUSE IS SUDO, AND NOTHING IS CONTENDING FOR THE CARD." >&2
        echo "       It could not obtain root, so no write was ever attempted. Do" >&2
        echo "       NOT eject the card -- that cannot help. In a terminal:" >&2
        echo >&2
        echo "         sudo -v" >&2
        echo >&2
        echo "       then re-run this command. Step 4b checks this before writing" >&2
        echo "       anything, so reaching here means the credential expired mid-run." >&2
        ;;
      claimed)
        echo "       THE DEVICE IS CLAIMED BY SOMETHING. Eject the card and re-attach" >&2
        echo "       it -- a fresh device node clears a stuck claim, and the retries" >&2
        echo "       above cannot outlast one -- then:" >&2
        echo "         $0 $CUBOX_ID$([ "$BUILDER" = 1 ] && echo " --builder") --disk $DISK" >&2
        ;;
      *)
        echo "       THE CAUSE IS NOT ESTABLISHED HERE. The quoted message is the only" >&2
        echo "       real evidence; the dump above it is context, not a diagnosis, and" >&2
        echo "       the card may be perfectly idle. Do not eject it on the strength" >&2
        echo "       of this output alone." >&2
        ;;
    esac
    echo >&2
    echo "       The card has a valid layout and can be reused as-is; only the" >&2
    echo "       first megabyte is missing. Re-running rewrites it from scratch." >&2
    exit 1
fi
sync

# Read back and compare. dd exiting 0 only means the writes were accepted, and
# this project has already been bitten twice by steps that reported success
# while producing nothing (an empty TFTP root, a zero-byte authorized_keys).
# A card that silently did not receive SPL does not boot, and with no serial
# console that failure is indistinguishable from a dead board.
#
# dd writes to a file rather than into a pipe so that head cannot SIGPIPE it,
# and head reads from a file so there is no early-close race either. `cmp -s`
# covers a short write and a corrupted one alike.
verify_written() {
    local img="$1" offset_kib="$2" size blocks tmp
    size="$(stat -f%z "$img")"
    blocks=$(( size / 1024 + 1 ))
    tmp="$(mktemp /tmp/cubox-verify.XXXXXX)"
    sudo dd if="$RAW_DISK" bs=1024 skip="$offset_kib" count="$blocks" \
        status=none of="$tmp" 2>/dev/null
    head -c "$size" "$tmp" | cmp -s - "$img"
    local rc=$?
    rm -f "$tmp"
    return $rc
}

if ! verify_written "$UBOOT_SRC_DIR/SPL" 1; then
    echo "ERROR: SPL read back from $RAW_DISK does not match the image." >&2
    exit 1
fi
if ! verify_written "$UBOOT_SRC_DIR/u-boot.img" 69; then
    echo "ERROR: u-boot.img read back from $RAW_DISK does not match the image." >&2
    exit 1
fi
echo "  SPL and u-boot.img written and verified by readback"

# --- Step 7: install the boot script on the FAT partition --------------------

echo ""
echo "==> Step 7: install boot script"

PARTITION="${DISK}s1"
MOUNT_POINT="/Volumes/$LABEL"

diskutil mount "$PARTITION" >/dev/null 2>&1 || diskutil mount "$DISK" >/dev/null 2>&1 || true
sleep 3

if [[ ! -d "$MOUNT_POINT" ]]; then
    echo "ERROR: $MOUNT_POINT did not appear; cannot install boot.scr" >&2
    exit 1
fi

# mainline u-boot's distro boot scans for the literal name "boot.scr". Each SD
# card belongs to exactly one device, so the per-device name is kept alongside
# it only for reference.
cp "$UBOOT_SRC_DIR/boot-$CUBOX_ID.scr" "$MOUNT_POINT/boot.scr"
cp "$UBOOT_SRC_DIR/boot-$CUBOX_ID.scr" "$MOUNT_POINT/boot-$CUBOX_ID.scr"

cat > "$MOUNT_POINT/README.txt" <<EOF
CuBox boot MicroSD -- $CUBOX_ID
Mode: $([ "$BUILDER" = 1 ] && echo "BUILDER (netboot, then build the rootfs on the free space)" || echo "BOOT ONLY")

Device:  $CUBOX_ID
Address: $CUBOX_IP

This card contains uBoot and a boot script. Nothing else is stored locally.
EOF

if (( BUILDER )); then
cat >> "$MOUNT_POINT/README.txt" <<EOF

BUILDER CARD
  Partition 1 (this FAT, $FAT_SIZE) holds only boot.scr.
  The rest of the card is deliberately UNALLOCATED. macOS cannot create ext4,
  so the CuBox carves /dev/mmcblk1p2 out of that free space itself and formats
  it as the scratch volume the rootfs is built onto.

  mmcblk1, not mmcblk0: this board has no eMMC, so the microSD enumerates as the
  second mmc host. The worker resolves the same name deliberately -- see the
  comment above PART= in configs/rootfs/native-build-worker.sh.

  Do not "fix" the unallocated space by formatting it on a Mac. It has to be
  ext4, and it has to be created by the device that will mount it.

  After the box is up:
     ./scripts/07-build-native.sh $CUBOX_ID
     ./scripts/08-publish-rootfs.sh $CUBOX_ID
EOF
fi

cat >> "$MOUNT_POINT/README.txt" <<EOF

Network boot chain:
  1. uBoot loads SPL/u-boot.img from this card
  2. boot.scr sets a static address and fetches over TFTP from $BACKUP_IP.
     Names are bare because opentftpd's root is $TFTP_SUBDIR:
       tftp $BACKUP_IP zImage
       tftp $BACKUP_IP imx6q-cubox-i.dtb
       tftp $BACKUP_IP initrd.img
  3. Kernel mounts its root over NFS, read-only:
       $NFSROOT
  4. initramfs mounts a tmpfs over /etc (seeded from an archive baked into the
     rootfs) and over /tmp, /var/tmp, /var/log and /build. NOTHING is layered
     over / itself: overlayfs over an NFSv3 lower breaks every non-root read on
     the box (docs/08-forensic-lessons.md item 22).
  5. Per-device state is restored from:
       $BACKUP_IP:$BACKUP_CUBOX_DIR/state/$CUBOX_ID

If the box does not boot, connect a serial console at 115200 baud to ttymxc0.
At the uBoot prompt:  'dhcp' then 'setenv serverip $BACKUP_IP' to retry.

To boot with the plain read-only NFS root and skip the writable layers
entirely, append cubox.overlay=off to the bootargs line in boot-$CUBOX_ID.cmd
and re-run scripts/04-flash-cubox.sh. The cpufreq mask is baked into the image
as well as written by the hook, so that path no longer risks the CPU wedge.
EOF

sync
echo "  installing:"
ls -la "$MOUNT_POINT"
diskutil unmount "$MOUNT_POINT" >/dev/null 2>&1 || true

echo ""
echo "==> SD card for $CUBOX_ID is ready."
echo ""
echo "Next:"
echo "  1. Insert the card into $CUBOX_ID"
echo "  2. Connect Ethernet and power"
echo "  3. Watch the serial console at 115200 baud (strongly recommended for"
echo "     the first boot -- uBoot and initramfs failures are invisible otherwise)"
if (( BUILDER )); then
    echo "  4. Wait for it to netboot, then check it came up:"
    echo "       ./scripts/05-verify-boot.sh $CUBOX_ID"
    echo "  5. Build the real rootfs natively on it, onto the card's free space:"
    echo "       ./scripts/07-build-native.sh $CUBOX_ID"
    echo "  6. Publish that result and redeploy:"
    echo "       ./scripts/08-publish-rootfs.sh $CUBOX_ID"
else
    echo "  4. Then: ./scripts/05-verify-boot.sh $CUBOX_ID"
fi

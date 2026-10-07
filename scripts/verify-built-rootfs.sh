#!/bin/bash
# Pre-deploy gate for the built rootfs: inspect the tree in the Docker volume
# BEFORE it is uploaded and swapped in on a box that has no console attached.
#
# 01-build-rootfs.sh already asserts the seed archive exists, is non-empty, and
# that the generated initramfs carries klibc's cpio. What it does NOT check is
# whether the runtime hook that ended up INSIDE the generated initramfs is the
# current one, whether the ORDER entry actually registers it, and whether the
# stale overlay module list survived somewhere. Those are the failure modes that
# produce a box which boots perfectly and silently refuses to write -- the
# condition that reads as "everything is fine" right up until Jellyfin cannot
# start.
#
# ALL archive inspection happens on the Mac, after the artifacts are copied out
# of the volume. Two reasons, both measured:
#
#   * the cubox-rootfs-builder image has NO cpio installed, so an in-container
#     cpio -t returns "command not found" -- and with stderr discarded that is
#     indistinguishable from "the archive holds nothing". Every member check
#     would report FAIL against a perfectly good archive.
#   * cpio -t piped into grep -q is the pipefail/SIGPIPE trap. Even where it
#     happens not to bite, there is no reason to keep the shape around.
#
# Read-only: touches nothing in the volume.
#
# Usage: ./scripts/verify-built-rootfs.sh

set -euo pipefail

VOLUME="${VOLUME:-cubox-rootfs}"
IMAGE="${IMAGE:-cubox-rootfs-builder}"
BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"
TARBALL="$BUILD_DIR/cubox-rootfs-bookworm-armhf.tar.gz"

FAIL=0
note() { printf '  %s\n' "$*"; }
ok()   { printf '  \033[32mok\033[0m    %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAIL=1; }

echo "==> Inspecting volume '$VOLUME' with image '$IMAGE'"
echo

# --- 0. the tarball on the Mac, which is what --deploy actually uploads --------
# This is checked FIRST and out here because 02-prepare-pxe.sh --deploy does not
# build anything: it uploads whatever sits at $BUILD_DIR/$TARBALL_NAME. A stale
# tarball therefore swaps yesterday's rootfs in while looking like a successful
# deploy, and every check below would still pass against the volume. The volume
# and the tarball are different objects and can disagree.
if [ ! -f "$TARBALL" ]; then
    echo "  FAIL  $TARBALL does not exist -- nothing to deploy"
    exit 1
fi
TAR_MTIME="$(stat -f '%m' "$TARBALL")"
TAR_AGE="$(( $(date +%s) - TAR_MTIME ))"
printf '  tarball: %s\n           %s bytes, modified %s (%s ago)\n' \
    "$TARBALL" "$(stat -f %z "$TARBALL")" \
    "$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$TARBALL")" \
    "$(printf '%dh%02dm' $((TAR_AGE/3600)) $(((TAR_AGE%3600)/60)))"
if [ "$TAR_AGE" -gt 3600 ]; then
    echo "  FAIL  the tarball is more than an hour old -- it is almost certainly"
    echo "        from a previous build. Re-run ./scripts/01-build-rootfs.sh, or"
    echo "        delete it if the build did not reach the packaging step."
    exit 1
fi
# tar's own check that it is a complete gzip stream, not a half-written file.
if ! gzip -t "$TARBALL" 2>/dev/null; then
    echo "  FAIL  the tarball is not a valid gzip stream (truncated write?)"
    exit 1
fi
ok "tarball is recent and a complete gzip stream"
echo

# --- scratch space on the Mac, and a way to get files out of the volume -------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# cat-ing a file out of the volume is the whole trick: it needs no tool inside
# the container beyond cat, which is in every image.
pull() { docker run --rm -v "$VOLUME:/r:ro" "$IMAGE" cat "$1"; }

KVER="$(docker run --rm -v "$VOLUME:/r:ro" "$IMAGE" ls /r/lib/modules | tail -1)"
if [ -z "$KVER" ]; then
    echo "  FAIL  no kernel in the volume at /lib/modules -- the build did not finish"
    exit 1
fi
echo "  kernel: $KVER"
echo

# --- 1. paths the boot depends on --------------------------------------------
# One container start for all of them rather than one each: the argument list is
# passed after the command, so bash -c sees them as $@ with $0 set to the
# placeholder below.
echo "--- 1. the paths the boot and the build both depend on ---"
docker run --rm -v "$VOLUME:/r:ro" "$IMAGE" \
    bash -uo pipefail -c '
FAIL=0
for p in "$@"; do
    if [ -e "/r/$p" ]; then
        printf "  ok    /%s\n" "$p"
    else
        printf "  FAIL  /%s is missing\n" "$p"
        FAIL=1
    fi
done
# qemu must NOT ship: it is the emulation crutch, and a rootfs carrying it is a
# rootfs that was packaged before the cleanup step ran.
if [ -e /r/usr/bin/qemu-arm-static ]; then
    printf "  FAIL  qemu-arm-static was shipped in the image\n"
    FAIL=1
else
    printf "  ok    no qemu-arm-static in the image\n"
fi
exit "$FAIL"
' _ "boot/initrd.img-$KVER" \
    usr/lib/cubox/etc.cpio \
    usr/local/sbin/cubox-state \
    build \
    mnt/transcoded \
    etc/modprobe.d/cubox-cpufreq.conf \
    etc/modules-load.d/cubox-vpu.conf \
    || FAIL=1
echo

# --- 2. the baked cpufreq mask, in the image --------------------------------
# Item 19: with no cpufreq driver there is no thermal throttling either, so this
# mask is the thing standing between the board and the driver that hangs it. It
# is asserted here because the seeded /etc can fall back to the image copy.
echo "--- 2. the baked cpufreq mask (image copy) ---"
if pull /r/etc/modprobe.d/cubox-cpufreq.conf > "$TMP/cpufreq.conf" 2>/dev/null \
     && [ -s "$TMP/cpufreq.conf" ]; then
    sed 's/^/      /' "$TMP/cpufreq.conf"
    grep -q 'blacklist imx6q_cpufreq' "$TMP/cpufreq.conf" \
        && ok "the mask blacklists imx6q_cpufreq" \
        || bad "the mask does not blacklist imx6q_cpufreq"
    grep -q 'install imx6q_cpufreq /bin/true' "$TMP/cpufreq.conf" \
        && ok "the mask installs a no-op in its place" \
        || bad "the mask has no install line -- modprobe could still load it"
else
    bad "etc/modprobe.d/cubox-cpufreq.conf could not be read from the image"
fi
echo

# --- 3. the /etc seed archive ------------------------------------------------
# Members are stored with a ./ prefix: the archive is built as
# "cd /etc && find . -mindepth 1 ... | cpio -o", so the names are ./passwd and
# ./modprobe.d/..., never etc/passwd. Normalise before matching, or every check
# here fails against a correct archive.
echo "--- 3. the /etc seed archive (what the runtime hook unpacks) ---"
if pull /r/usr/lib/cubox/etc.cpio > "$TMP/etc.cpio" 2>/dev/null && [ -s "$TMP/etc.cpio" ]; then
    ok "etc.cpio: $(wc -c < "$TMP/etc.cpio" | tr -d ' ') bytes"
    if cpio -it < "$TMP/etc.cpio" 2>/dev/null | sed 's|^\./||' > "$TMP/etc.list"; then
        ENTS="$(wc -l < "$TMP/etc.list" | tr -d ' ')"
        ok "archive lists $ENTS members"
        if [ "$ENTS" -lt 100 ]; then bad "entry count implausibly low"; fi
        # passwd and nsswitch.conf are the exact sentinel the runtime hook
        # checks before it will move the seeded tmpfs over /etc. If either is
        # absent the hook falls back to a read-only /etc and every User= unit
        # on the box fails -- so these two are the ones that must be fatal.
        for m in passwd nsswitch.conf; do
            grep -qx "$m" "$TMP/etc.list" \
                && ok "archive carries $m (the hook sentinel)" \
                || bad "archive is MISSING $m -- the hook would refuse the seed"
        done
        # Not part of the sentinel, but their absence means the seeded /etc is
        # wrong in a way that only shows up later.
        for m in fstab shadow modprobe.d/cubox-cpufreq.conf; do
            grep -qx "$m" "$TMP/etc.list" \
                && ok "archive carries $m" \
                || bad "archive is MISSING $m"
        done
        # If the seed ever fails, /etc falls back to the image copy -- and this
        # file is then the only thing between the board and the item-19 wedge.
        grep -qx 'modprobe.d/cubox-cpufreq.conf' "$TMP/etc.list" \
            && ok "the cpufreq mask is in the seed as well as the image" \
            || bad "the cpufreq mask is missing from the SEED"
    else
        bad "cpio could not list the seed archive -- it is not a newc archive"
    fi
else
    bad "usr/lib/cubox/etc.cpio is missing or empty -- /etc would stay read-only"
fi
echo

# --- 4. the generated initramfs ---------------------------------------------
echo "--- 4. the generated initramfs ---"
if pull "/r/boot/initrd.img-$KVER" > "$TMP/initrd.img" 2>/dev/null && [ -s "$TMP/initrd.img" ]; then
    ok "initrd.img-$KVER: $(wc -c < "$TMP/initrd.img" | tr -d ' ') bytes"
    if gzip -dc "$TMP/initrd.img" > "$TMP/initrd.cpio" 2>/dev/null && [ -s "$TMP/initrd.cpio" ]; then
        cpio -it < "$TMP/initrd.cpio" 2>/dev/null > "$TMP/initrd.list"
        ok "initramfs lists $(wc -l < "$TMP/initrd.list" | tr -d ' ') members"

        # usr-merge: the image has NO bin/ children. bin is a top-level SYMLINK
        # to usr/bin, so the binaries live at usr/bin/... and the hook's
        # "/bin/cpio" resolves through the symlink at runtime. Naming bin/cpio
        # here would fail against a correct image, and it would also match
        # usr/bin/cpio as a substring if the match were not anchored.
        for m in usr/bin/cpio usr/bin/mount usr/bin/nfsmount \
                 scripts/nfs-bottom/cubox-overlay scripts/nfs-bottom/ORDER; do
            grep -qx "$m" "$TMP/initrd.list" \
                && ok "contains $m" \
                || bad "MISSING $m from the initramfs"
        done

        cd "$TMP"
        cpio -id scripts/nfs-bottom/ORDER conf/modules \
            scripts/nfs-bottom/cubox-overlay < "$TMP/initrd.cpio" 2>/dev/null || true

        # The ORDER entry is what makes run_scripts run the hook at all. A hook
        # present but unregistered is the silent case: the boot looks normal and
        # nothing is writable. This is the check that would have caught it.
        if [ -s "$TMP/scripts/nfs-bottom/ORDER" ]; then
            note "ORDER: $(tr '\n' ' ' < "$TMP/scripts/nfs-bottom/ORDER")"
            grep -q 'cubox-overlay' "$TMP/scripts/nfs-bottom/ORDER" \
                && ok "ORDER registers cubox-overlay" \
                || bad "ORDER does NOT register cubox-overlay -- the hook never runs"
            # ORDER entries are EXECUTED, not sourced, and the hook relies on
            # that: its many "exit 0" failure paths are only safe because it
            # runs as its own process. If this ever becomes a sourced entry, an
            # "exit 0" inside the hook takes the whole boot down with it.
            grep -qE '^[[:space:]]*\.' "$TMP/scripts/nfs-bottom/ORDER" \
                && bad "ORDER sources a script (leading dot) -- exit inside the hook would kill init" \
                || ok "ORDER entries are executed, not sourced"
        else
            bad "could not extract scripts/nfs-bottom/ORDER from the initramfs"
        fi

        # conf/modules is the only unconditional module-load path in this image
        # (item 12). The lines carry a TRAILING SPACE, so grep -qx fails against
        # a correct file -- match with the whitespace tolerated.
        if [ -s "$TMP/conf/modules" ]; then
            note "conf/modules: $(tr '\n' ' ' < "$TMP/conf/modules")"
            grep -qE '^overlay[[:space:]]*$' "$TMP/conf/modules" \
                && bad "conf/modules still lists overlay -- wrong module set" \
                || ok "conf/modules has no overlay"
            for m in nfs nfsv3 sunrpc af_packet fec imx2_wdt at803x; do
                grep -qE "^${m}[[:space:]]*$" "$TMP/conf/modules" \
                    && ok "conf/modules lists $m" \
                    || bad "conf/modules lacks $m"
            done
        else
            bad "could not extract conf/modules from the initramfs"
        fi

        # The runtime hook inside the image must be the CURRENT one. Grepping
        # for a string only the rewrite emits is what distinguishes it from a
        # stale overlay-era copy, which would still be installed by an older 01.
        if [ -s "$TMP/scripts/nfs-bottom/cubox-overlay" ]; then
            grep -q 'no /etc seed archive in the image' "$TMP/scripts/nfs-bottom/cubox-overlay" \
                && ok "the runtime hook in the image is the tmpfs/seed rewrite" \
                || bad "the runtime hook in the image is NOT the rewrite (stale copy?)"
            grep -q 'mount -o move \${rootmnt}' "$TMP/scripts/nfs-bottom/cubox-overlay" \
                && bad "the hook still moves the root -- the overlay path is back" \
                || ok "the hook never moves the root"
        else
            bad "could not extract scripts/nfs-bottom/cubox-overlay"
        fi
    else
        bad "the initramfs did not gunzip -- it is not a gzip archive"
    fi
else
    bad "boot/initrd.img-$KVER could not be read from the volume"
fi
echo

echo "==> Result"
if [ "$FAIL" -ne 0 ]; then
    echo "  GATE FAILED. Do NOT deploy this tree."
    exit 1
fi
echo "  Gate passed: the tree is safe to deploy."

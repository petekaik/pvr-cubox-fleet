#!/bin/bash
# 01-build-rootfs.sh
# Build the shared Debian 13 (trixie) armhf rootfs for the CuBox fleet.
#
# Runs Docker on the Mac, using debootstrap + QEMU user emulation.
#
# Output:
#   ~/cubpxe-build/cubox-rootfs-trixie-armhf.tar.gz   (the deployable artifact)
#
# The unpacked tree lives in the Docker volume "cubox-rootfs", never on the Mac.
# A bind-mounted macOS directory is nodev, and debootstrap refuses to install
# into one ("Cannot install into target ... mounted with noexec or nodev"). A
# Docker volume lives on the VM's own filesystem, which supports mknod. Only the
# finished tarball crosses into the mounted volume, and 06-extend-rootfs-ffmpeg.sh
# extends the same volume rather than re-unpacking it.
#
# The rootfs is deliberately generic: NO hostname, NO static IP, NO Jellyfin.
# Per-device identity and state are restored at boot from the per-device state
# export on Backup-NAS (see 03-build-state.sh).
#
# The rootfs is exported read-only over NFS and STAYS that way at boot: the boot
# hook mounts tmpfs over the handful of paths that must be writable, and nothing
# is layered over /. So nothing installed here can be changed at runtime.
# Anything the CuBox needs at runtime must be baked in at this step -- or by
# 06-extend-rootfs-ffmpeg.sh, which extends this same tree.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"
TARBALL_NAME="cubox-rootfs-trixie-armhf.tar.gz"
TARBALL="$BUILD_DIR/$TARBALL_NAME"
INITRAMFS_SRC="${INITRAMFS_SRC:-$REPO_DIR/configs/initramfs}"
STATE_SRC="${STATE_SRC:-$REPO_DIR/configs/state}"
# The offline batch transcode worker, its unit, its control tool and its operator
# template -- the same checked-in files scripts/03-build-state.sh delivers in
# Phase A. One home for each, in configs/transcode/, and both paths read it.
TRANSCODE_SRC="${TRANSCODE_SRC:-$REPO_DIR/configs/transcode}"
# The shared dynamic layer's machinery: the applier, the authoring tool, their
# units and the transcode-ctl shim. T1, because the applier is the bootstrap --
# the fallback must not depend on the thing it is a fallback for.
SHARED_SRC="${SHARED_SRC:-$REPO_DIR/configs/shared}"
# Proprietary i.MX6 firmware (CODA VPU + SDMA), vendored -- see its README for
# provenance. Without it the VPU driver cannot probe at all, so this is not
# optional for a media box.
FIRMWARE_SRC="${FIRMWARE_SRC:-$REPO_DIR/configs/firmware}"
DOCKER_IMAGE="${DOCKER_IMAGE:-cubox-rootfs-builder}"
ROOTFS_VOLUME="${ROOTFS_VOLUME:-cubox-rootfs}"

FRESH=0
for arg in "$@"; do
    case "$arg" in
        --fresh) FRESH=1 ;;
        # The header is printed up to its own terminator, never by a line count.
        # A range must be widened whenever the header grows and otherwise prints a
        # truncated page with nothing to say it is short -- and this one had been
        # leaking 9 lines of the body into --help. See docs/08-forensic-lessons.md item 57.
        -h|--help) awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

# The site's addresses and NAS paths, from the gitignored .env at the repo root.
# REQUIRED -- see the note in scripts/fleet-env.sh for why these have no defaults.
#
# The requirement is doing real work on THIS script rather than merely being
# tidy. These values are baked into the image's /etc/fstab, /etc/resolv.conf and
# /etc/cubox-fleet.env, and 07-build-native.sh has to hand the identical set to
# the chroot on the other build path. A default here is how the two paths drift
# apart without a word in either log.
. "$SCRIPT_DIR/fleet-env.sh"
fleet_require BACKUP_IP       "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER     "the SSH user on the NASes"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require STORAGE_IP      "the media host"
fleet_require GATEWAY_IP      "the default gateway and only DNS server"
fleet_require SHARED_EXPORT   "the T2 shared layer's NFS source"
# Fleet-wide constants. These are the same on every CuBox, so they belong in the
# shared rootfs rather than in per-device state.
fleet_require RECORDINGS_PATH "the recordings tree on Storage-NAS"
# The offline transcode worker's OUTPUT tree. Same export as the recordings path
# above and the same x86 pool writes it, but read-WRITE, so it is a separate
# fstab line rather than a different option on that one.
fleet_require TRANSCODED_PATH "the transcode output tree on Storage-NAS"

# SSH public key authorised for root on every CuBox. Prefer ed25519 (the modern
# macOS default) and fall back to RSA.
SSH_PUB="${SSH_PUB:-}"
if [[ -z "$SSH_PUB" ]]; then
    for key in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
        if [[ -f "$key" ]]; then SSH_PUB="$key"; break; fi
    done
fi
if [[ -z "$SSH_PUB" || ! -f "$SSH_PUB" ]]; then
    echo "ERROR: no SSH public key found." >&2
    echo "Looked for ~/.ssh/id_ed25519.pub and ~/.ssh/id_rsa.pub." >&2
    echo "Generate one with: ssh-keygen -t ed25519" >&2
    exit 1
fi
echo "==> Using SSH public key: $SSH_PUB"

for d in "$INITRAMFS_SRC" "$STATE_SRC" "$FIRMWARE_SRC" "$TRANSCODE_SRC"; do
    if [[ ! -d "$d" ]]; then
        echo "ERROR: expected sources not found at $d" >&2
        exit 1
    fi
done

mkdir -p "$BUILD_DIR"

if (( FRESH )); then
    echo "==> --fresh: discarding the existing rootfs volume '$ROOTFS_VOLUME'"
    echo "    Any Jellyfin/FFmpeg work from 06-extend-rootfs-ffmpeg.sh is lost."
    docker volume rm "$ROOTFS_VOLUME" >/dev/null 2>&1 || true
fi
docker volume create "$ROOTFS_VOLUME" >/dev/null

# ---------------------------------------------------------------------------
echo "==> Step 1/4: build image"
# ---------------------------------------------------------------------------
# A dedicated image keeps debootstrap and the cross tools cached between runs.
#
# The image is built for the HOST architecture, never forced to amd64. On an
# Apple Silicon Mac an amd64 image means every step runs amd64-on-arm64 while
# qemu-arm-static emulates armhf inside that -- two emulation layers for no
# benefit. Built natively, qemu-arm-static is an arm64 binary emulating armhf
# directly.
HOST_ARCH="$(docker version --format '{{.Server.Arch}}')"
IMAGE_ARCH="$(docker image inspect --format '{{.Architecture}}' "$DOCKER_IMAGE" 2>/dev/null || echo missing)"
if [[ "$IMAGE_ARCH" != "$HOST_ARCH" ]]; then
    if [[ "$IMAGE_ARCH" != "missing" ]]; then
        echo "  $DOCKER_IMAGE is $IMAGE_ARCH but this host is $HOST_ARCH; rebuilding"
        docker image rm -f "$DOCKER_IMAGE" >/dev/null 2>&1 || true
    else
        echo "  building $DOCKER_IMAGE for $HOST_ARCH (first run only)"
    fi
    docker build -t "$DOCKER_IMAGE" - <<'DOCKERFILE'
FROM debian:trixie
RUN apt-get update && apt-get install -y --no-install-recommends \
        debootstrap qemu-user-static binfmt-support \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /build
DOCKERFILE
else
    echo "  $DOCKER_IMAGE already present ($IMAGE_ARCH)"
fi

# ---------------------------------------------------------------------------
echo "==> Step 2/4: provision rootfs (debootstrap + packages)"
# ---------------------------------------------------------------------------
# The provisioning script is COPIED from the checked-in definition, never
# generated here. It used to be an inline heredoc, so the same script existed
# twice -- once in this file, once in configs/rootfs/provision-rootfs.sh for
# the native path (07/08) to ship -- and nothing but a byte-comparison
# assertion kept them together. docs/08-forensic-lessons.md item 7. That assertion could only
# catch drift after somebody had already written the two copies differently;
# copying makes divergence impossible rather than merely detectable.
#
# To change provisioning, edit configs/rootfs/provision-rootfs.sh. This script
# picks the change up. Do not reintroduce a second copy.
cp "$REPO_DIR/configs/rootfs/provision-rootfs.sh" \
   "$BUILD_DIR/provision-rootfs.sh"

# Guard the copy rather than trusting it. A missing, empty or truncated file
# here would otherwise surface as a debootstrap failure half an hour into the
# container run, with the error pointing at debootstrap rather than at this.
# The syntax check is the one that earns its keep: it catches a truncated or
# half-written script before any of the build time is spent.
if [ ! -s "$BUILD_DIR/provision-rootfs.sh" ]; then
    echo "ERROR: $REPO_DIR/configs/rootfs/provision-rootfs.sh is missing or" >&2
    echo "       empty; cannot provision the rootfs." >&2
    exit 1
fi
if ! bash -n "$BUILD_DIR/provision-rootfs.sh"; then
    echo "ERROR: the provisioning script does not parse; see above." >&2
    exit 1
fi
chmod +x "$BUILD_DIR/provision-rootfs.sh"

# --- Stage the build sources as REAL files inside $BUILD_DIR -----------------
#
# These used to be bind-mounted straight onto /build/<name> with -v. That works
# in the container and fails in the chroot, because the chroot reaches /build
# through `mount --bind /build $ROOTFS/build`, and a plain --bind is NOT
# recursive: a mount that sits *under* /build does not come along.
#
# What the chroot actually saw was whatever the underlying $BUILD_DIR happened
# to contain -- and an older revision of this script left empty placeholder
# directories and a 0-byte mac_id.pub there. The result was the worst possible
# shape of failure: provisioning "succeeded" at copying an empty authorized_keys
# (so the finished CuBox would accept no SSH key at all, on a box that may have
# no console), and then died at the first state unit it could not find.
#
# Copying removes the whole class of problem. The sources are a few KB, and it
# makes this path structurally identical to the native one, where
# native-build-worker.sh stages real files into /build the same way.
rm -rf "$BUILD_DIR/state-src" "$BUILD_DIR/initramfs-src" "$BUILD_DIR/rootfs"
rm -rf "$BUILD_DIR/firmware-src" "$BUILD_DIR/transcode-src" "$BUILD_DIR/shared-src"
rm -f  "$BUILD_DIR/mac_id.pub" "$BUILD_DIR/monitor_id.pub"
cp -a "$STATE_SRC"     "$BUILD_DIR/state-src"
cp -a "$INITRAMFS_SRC" "$BUILD_DIR/initramfs-src"
cp -a "$FIRMWARE_SRC"  "$BUILD_DIR/firmware-src"
cp -a "$TRANSCODE_SRC" "$BUILD_DIR/transcode-src"
cp -a "$SHARED_SRC"    "$BUILD_DIR/shared-src"
cp    "$SSH_PUB"       "$BUILD_DIR/mac_id.pub"
# The monitor's key is CHECKED IN rather than operator-supplied: its public half
# is not a secret, and it needs exactly one home so both build paths stage the
# same bytes (the item 7 rule). The operator's key stays an env override because
# it differs per operator; this one must not.
cp    "$REPO_DIR/configs/rootfs/monitor_id.pub" "$BUILD_DIR/monitor_id.pub"

test -s "$BUILD_DIR/mac_id.pub" \
    || { echo "ERROR: $SSH_PUB is empty; the rootfs would ship with no SSH key" >&2; exit 1; }
# Same class of failure as the line above, and worth its own guard: a missing
# monitor_id.pub would build and deploy cleanly and produce a fleet the monitor
# can only ping -- every box-side check UNKNOWN, with nothing saying why.
test -s "$BUILD_DIR/monitor_id.pub" \
    || { echo "ERROR: $REPO_DIR/configs/rootfs/monitor_id.pub is missing or empty;" >&2
         echo "       every box-side monitor check would be UNKNOWN. See" >&2
         echo "       <MONITOR_REPO>/docs/architecture.md." >&2; exit 1; }
test -s "$BUILD_DIR/state-src/cubox-state" \
    || { echo "ERROR: $STATE_SRC/cubox-state is missing" >&2; exit 1; }
test -s "$BUILD_DIR/initramfs-src/hooks/cubox-overlay" \
    || { echo "ERROR: $INITRAMFS_SRC/hooks/cubox-overlay is missing" >&2; exit 1; }
# The firmware guard is a SIZE check, not an existence check: a zero-byte blob
# is exactly the failure this class of bug produces, and `install`/`cp` both
# succeed against one. A truncated VPU firmware would build cleanly and produce
# a box that cannot transcode -- the same shape as the empty authorized_keys
# this block was written to prevent.
test -s "$BUILD_DIR/firmware-src/vpu/vpu_fw_imx6q.bin" \
    || { echo "ERROR: $FIRMWARE_SRC/vpu/vpu_fw_imx6q.bin is missing or empty" >&2; exit 1; }
test -s "$BUILD_DIR/firmware-src/imx/sdma/sdma-imx6q.bin" \
    || { echo "ERROR: $FIRMWARE_SRC/imx/sdma/sdma-imx6q.bin is missing or empty" >&2; exit 1; }
# Same size-not-existence reasoning as the firmware above, and the consequence is
# sharper here: provision-rootfs.sh installs all four with `install -D`, whose
# source is /build/transcode-src. A zero-byte worker.sh would install cleanly,
# land in the /etc seed archive, and boot as a unit that starts a 0-byte script,
# exits 0 instantly, and -- with Restart=always on a 60s timer -- produces a
# rising NRestarts and no work. Nothing in the build would say a word.
test -s "$BUILD_DIR/transcode-src/worker.sh" \
    || { echo "ERROR: $TRANSCODE_SRC/worker.sh is missing or empty" >&2; exit 1; }
test -s "$BUILD_DIR/transcode-src/cubox-transcode.service" \
    || { echo "ERROR: $TRANSCODE_SRC/cubox-transcode.service is missing or empty" >&2; exit 1; }
# Same size-not-existence reasoning, and the consequence is the whole tier: a
# zero-byte applier would install cleanly, land in the /etc seed archive, and
# boot as a oneshot whose ExecStart is an empty file. It would exit 0, so the
# unit would read as `active` -- and no box would ever converge onto the shared
# layer, with every surface check green.
test -s "$BUILD_DIR/shared-src/cubox-shared-apply" \
    || { echo "ERROR: $SHARED_SRC/cubox-shared-apply is missing or empty" >&2; exit 1; }
test -s "$BUILD_DIR/shared-src/cubox-shared-apply.service" \
    || { echo "ERROR: $SHARED_SRC/cubox-shared-apply.service is missing or empty" >&2; exit 1; }
test -s "$BUILD_DIR/shared-src/transcode-ctl-shim" \
    || { echo "ERROR: $SHARED_SRC/transcode-ctl-shim is missing or empty;" >&2
         echo "       /usr/local/sbin/transcode-ctl would be a 0-byte command." >&2; exit 1; }
echo "    staged: $(ls "$BUILD_DIR/state-src" | wc -l | tr -d ' ') state units, \
initramfs config, $(wc -c < "$BUILD_DIR/mac_id.pub" | tr -d ' ')-byte operator SSH key, \
$(wc -c < "$BUILD_DIR/monitor_id.pub" | tr -d ' ')-byte monitor SSH key, \
$(wc -c < "$BUILD_DIR/firmware-src/vpu/vpu_fw_imx6q.bin" | tr -d ' ')-byte VPU firmware"

# ---------------------------------------------------------------------------
echo "==> Step 3/4: initramfs and packaging"
# ---------------------------------------------------------------------------
# One container run for everything. The rootfs lives in the named volume, which
# is on the VM's filesystem; only the tarball is written to the mount.
#
# No -v for the sources: they are inside $BUILD_DIR now, and a bind mount placed
# under /build would be dropped by the non-recursive bind into the chroot above.
docker run --rm --privileged \
    -v "$ROOTFS_VOLUME:/rootfs" \
    -v "$BUILD_DIR:/build" \
    # Every value provision-rootfs.sh asserts as REQUIRED must appear here, or
    # the container build stops on a name the message will blame on the .env
    # rather than on this line. BACKUP_IP was the one missing until 2026-10-07,
    # which meant provision-rootfs.sh's old default was pinned into /etc/fstab
    # for every image this path ever built, whatever the operator exported.
    -e "BACKUP_IP=$BACKUP_IP" \
    -e "GATEWAY_IP=$GATEWAY_IP" \
    -e "SHARED_EXPORT=$SHARED_EXPORT" \
    -e "STORAGE_IP=$STORAGE_IP" \
    -e "RECORDINGS_PATH=$RECORDINGS_PATH" \
    -e "TRANSCODED_PATH=$TRANSCODED_PATH" \
    "$DOCKER_IMAGE" \
    bash -euo pipefail -c '
        ROOTFS=/rootfs

        # debootstrap calls detect_container(), which sees Docker here and so
        # takes its "inside a container" code path -- and that path calls
        # setup_proc_symlink(), which does exactly this to the target:
        #
        #     setup_proc_symlink () { rm -rf "$TARGET/proc"; ln -s /proc "$TARGET"; }
        #
        # Inside the target /proc -> /proc is an infinite loop, so EVERY lookup
        # of /proc/self/fd/N returns ELOOP -- and that is precisely how GNU tar
        # chmods a directory it holds open. dpkg-deb -x therefore fails on every
        # package containing a directory, debootstrap dies on the first one, and
        # because its extract step runs in a subshell under set -e it exits with
        # no message whatsoever. The failure is silent and looks like a qemu bug;
        # it is a symlink loop.
        #
        # The symlink is expected here, not a surprise: it is repaired below,
        # before anything runs in the target.

        echo "--- debootstrap (armhf, second stage under qemu)"
        rm -rf "$ROOTFS"/* "$ROOTFS"/.[!.]* 2>/dev/null || true
        debootstrap --arch armhf --foreign trixie "$ROOTFS" \
            http://deb.debian.org/debian

        # Belt and braces for the above, and insurance against a rerun over a
        # tree an older revision produced: whatever the first stage left behind,
        # /proc /sys /dev must be real directories before anything executes in
        # the target. A symlink here is fatal, not cosmetic.
        for d in proc sys dev; do
            if [ -L "$ROOTFS/$d" ]; then
                echo "--- repairing the $d symlink debootstrap left in the target"
                rm -f "$ROOTFS/$d"
            fi
            mkdir -p "$ROOTFS/$d"
        done

        # Mounted up front and kept for the whole build. A fresh procfs is what
        # debootstrap would have mounted itself on a normal host; the chrooted
        # emulated tar cannot chmod a directory without it.
        for mp in dev proc sys; do
            umount "$ROOTFS/$mp" 2>/dev/null || true
        done
        mount -t proc  proc  "$ROOTFS/proc" 2>/dev/null \
            || mount --bind /proc "$ROOTFS/proc"
        mount -t sysfs sysfs "$ROOTFS/sys" 2>/dev/null \
            || mount --bind /sys  "$ROOTFS/sys"
        mount --bind /dev "$ROOTFS/dev"

        # The provisioning script and the state/initramfs sources live at /build
        # in THIS container -- but the chroot below resolves /build against the
        # target root, where nothing is mounted. Without this bind the chroot
        # looks for /build/provision-rootfs.sh at /rootfs/build/provision-rootfs.sh
        # and bash dies with "No such file or directory", exit 127.
        mkdir -p "$ROOTFS/build"
        mount --bind /build "$ROOTFS/build"

        trap "umount $ROOTFS/build $ROOTFS/dev $ROOTFS/sys $ROOTFS/proc 2>/dev/null || true" EXIT

        cp /usr/bin/qemu-arm-static "$ROOTFS/usr/bin/"

        # /bin/sh is named explicitly -- never left to the shebang inside the
        # script itself. Under qemu + binfmt_misc, exec of an armhf interpreter
        # from inside the chroot fails, and it fails with no message at all:
        # debootstrap just exits 1 having printed nothing. That silent death is
        # what this script suffered from. Every run that ever got past the
        # second stage did so by naming the shell; every run that used the
        # shebang died. Same applies to every other chroot invocation below.
        chroot "$ROOTFS" /usr/bin/qemu-arm-static \
            /bin/sh /debootstrap/debootstrap --second-stage

        echo "--- provisioning"
        chroot "$ROOTFS" /usr/bin/qemu-arm-static \
            /bin/bash /build/provision-rootfs.sh

        echo "--- initramfs configuration"
        install -D -m 0644 /build/initramfs-src/initramfs.conf \
            "$ROOTFS/etc/initramfs-tools/initramfs.conf"
        install -D -m 0644 /build/initramfs-src/modules \
            "$ROOTFS/etc/initramfs-tools/modules"
        install -D -m 0755 /build/initramfs-src/hooks/cubox-overlay \
            "$ROOTFS/etc/initramfs-tools/hooks/cubox-overlay"
        install -D -m 0755 /build/initramfs-src/scripts/nfs-bottom/cubox-overlay \
            "$ROOTFS/etc/initramfs-tools/scripts/nfs-bottom/cubox-overlay"

        # provision-rootfs.sh disables initramfs generation while it installs
        # packages, and re-arms it at its end. If that re-arm did not take, the
        # command below prints "Not updating initramfs." and exits 0 -- and this
        # build ships a CuBox with no initramfs at all, which fails only at
        # boot, on a device with no console attached. So assert the switch, not
        # the command: the command reports success either way.
        #
        # Do not go looking for the /usr/local/sbin/update-initramfs stub this
        # used to check for. It never ran -- apt strips /usr/local from the PATH
        # it hands maintainer scripts -- and it is gone. See provision-rootfs.sh.
        grep -qx 'update_initramfs=yes' \
            "$ROOTFS/etc/initramfs-tools/update-initramfs.conf" \
            || { echo "update_initramfs is not re-armed, so the call below" >&2
                 echo "would be a silent no-op. Refusing to continue." >&2
                 exit 1; }

        # -c, NOT -u. This is a CREATE, and the distinction is now load-bearing:
        # provisioning suppresses initramfs generation, so /boot is empty at this
        # point, and "-u -k all" enumerates the initramfs FILES that already
        # exist. On an empty /boot that list is empty, so it prints nothing,
        # exits 0, and creates nothing. Measured on debian:bookworm
        # (2026-09-22), all with no initrd present:
        #
        #   -u -k all        -> rc=0, silent, /boot still empty
        #   -c -k all        -> generates
        #   -u -k <version>  -> generates (an explicit version needs no list)
        #
        # The old -u form only ever worked because the three wasted generations
        # this build used to produce had left a file behind for it to update.
        # rc cannot tell the two apart -- both exit 0 -- so the checks below
        # assert the ARTIFACT, not the command.
        chroot "$ROOTFS" /usr/bin/qemu-arm-static \
            /bin/sh /usr/sbin/update-initramfs -c -k all

        echo "--- sanity checks"
        test -x "$ROOTFS/usr/bin/apt"           || { echo "no apt" >&2; exit 1; }
        test -e "$ROOTFS/usr/local/sbin/cubox-state" \
            || { echo "state machinery missing" >&2; exit 1; }
        test -e "$ROOTFS/etc/modules-load.d/cubox-vpu.conf" \
            || { echo "VPU module list missing" >&2; exit 1; }
        KVER="$(ls "$ROOTFS/lib/modules" | tail -1)"
        test -e "$ROOTFS/boot/initrd.img-$KVER" \
            || { echo "initramfs missing for $KVER" >&2; exit 1; }
        # A truncated or aborted mkinitramfs leaves a file behind, so existence
        # alone is not enough. A real armmp initramfs is several MB.
        IRD_SIZE="$(wc -c < "$ROOTFS/boot/initrd.img-$KVER")"
        test "$IRD_SIZE" -gt 1000000 \
            || { echo "initramfs is only $IRD_SIZE bytes; generation failed" >&2; exit 1; }
        echo "      initrd.img-$KVER: $IRD_SIZE bytes"

        # The boot hook seeds /etc by extracting a cpio archive with the KLIBC
        # cpio binary, so two things must be true of what was just built: the
        # archive must exist in the target, and that binary must be inside the
        # initramfs to extract it. Both come from the build-time hook during the
        # mkinitramfs above. Checked here because the alternative is finding out
        # on a console-less CuBox, at boot, as an /etc that never got seeded.
        #
        # NO APOSTROPHES AND NO QUOTING ANYWHERE BELOW. This whole block is a
        # single-quoted string in the outer script, so one stray quote character
        # terminates it and breaks this script with "unexpected EOF while looking
        # for matching". That is not hypothetical: an earlier revision of these
        # very lines carried both, and it is why they read the way they do.
        #
        # THIS WARNING HAS NOW BEEN WALKED PAST THREE TIMES IN ONE SESSION. On
        # 2026-09-25 a comment added three lines below it carried a possessive
        # apostrophe and cost the script its syntax -- and the replacement comment
        # written to record that fact carried another one, and broke it again.
        #
        # The lesson is not "read the warning harder". A warning that is only
        # read once is not a control, and the second failure is the proof: the
        # text explaining the rule violated the rule. What actually detects this
        # is `bash -n`, in under a second, via the pre-commit loop CLAUDE.md
        # already documents. Editing this file without running that loop is the
        # real mistake, and that loop is the only thing that has ever caught it.
        #
        #     for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
        test -s "$ROOTFS/usr/lib/cubox/etc.cpio" \
            || { echo "the /etc seed archive was not generated" >&2; exit 1; }

        # The runtime hook extracts that archive with /bin/cpio, and in this
        # image /bin is a SYMLINK to usr/bin, so the entry that must exist is
        # usr/bin/cpio. Two corrections are folded in below, both measured on the
        # 2026-09-18 build.
        #
        #   * The previous form piped zcat into grep -q. grep -q exits the moment
        #     it matches, closing the pipe while zcat is still writing 19 MB;
        #     zcat then dies of SIGPIPE (141), and under pipefail that 141
        #     becomes the PIPELINE status, so the || branch fired on a perfectly
        #     good initramfs. Measured on this exact image: rc=141 with pipefail,
        #     rc=0 without, where the match WAS found. The build aborted here
        #     with the artifact correct. Decompress to a file and grep the file:
        #     no pipe, no SIGPIPE, no false verdict.
        #   * The old pattern was the unanchored string bin/cpio, which matched
        #     usr/bin/cpio as a SUBSTRING -- and would equally have matched the
        #     text of any script that merely mentioned the path, including the
        #     source of the runtime hook itself. Name the entry that must exist.
        zcat "$ROOTFS/boot/initrd.img-$KVER" > /tmp/cubox-initrd.check \
            || { echo "the generated initramfs did not decompress" >&2; exit 1; }
        grep -a usr/bin/cpio /tmp/cubox-initrd.check > /dev/null \
            || { echo "the klibc cpio binary is not in the generated initramfs" >&2; exit 1; }
        rm -f /tmp/cubox-initrd.check

        echo "      /etc seed archive: $(wc -c < "$ROOTFS/usr/lib/cubox/etc.cpio") bytes"

        # The mountpoint the transcode worker output root needs. Phase B mounts
        # /mnt/transcoded from /etc/fstab, and a missing directory is a mount
        # that silently does nothing -- so it is asserted here, where catching it
        # costs seconds, rather than after a reboot. (The three
        # /var/{lib,cache,log}/jellyfin assertions that used to sit here went
        # away with the bare-metal Jellyfin server on 2026-09-25.)
        test -d "$ROOTFS/mnt/transcoded" \
            || { echo "/mnt/transcoded missing; the fstab mount has nowhere to land" >&2; exit 1; }
        test -d "$ROOTFS/build" \
            || { echo "/build missing; the native build has nowhere to stage" >&2; exit 1; }
        ls "$ROOTFS/boot/" | sed "s/^/      /"

        # Unmount and drop the emulator BEFORE tarring. The EXIT trap does both
        # as well, but it fires after the tar -- which would archive the mount
        # points and ship the host emulator to an armhf device.
        for mp in dev sys proc build; do
            umount "$ROOTFS/$mp" 2>/dev/null || true
        done
        rm -f "$ROOTFS/usr/bin/qemu-arm-static"

        # The bind has to be gone before the tar, or the shipped image carries
        # the provisioning sources -- and, since the tar is written to
        # /build/$TARBALL_NAME, the tarball itself. Refuse rather than clean up:
        # an rm -rf through a surviving bind would delete the Mac-side build
        # directory, so failing loudly is the only safe response.
        if mountpoint -q "$ROOTFS/build"; then
            echo "the /build bind is still mounted; refusing to package" >&2
            exit 1
        fi
        rm -rf "$ROOTFS/build"

        # Put the directory BACK, empty. The rmdir that used to be here removed
        # the bind mountpoint -- which is also the real /build that the runtime
        # hook mounts tmpfs over at boot. That mount cannot create its own
        # mountpoint, because the NFS root is mounted read-only, so an image
        # shipped without this directory boots with no /build at all: the hook
        # logs a WARN and skips it, and 05-verify-boot.sh fails on it. The two
        # roles are different and both are needed -- the empty directory is the
        # mountpoint, the bind was staging.
        mkdir -p -m 0755 "$ROOTFS/build"
        test -d "$ROOTFS/build" \
            || { echo "/build missing from the packaged image" >&2; exit 1; }

        # The shipped image must never carry a /proc symlink: on the CuBox the
        # same loop would break anything that chmods a directory it holds open.
        for d in proc sys dev; do
            if [ -L "$ROOTFS/$d" ]; then
                rm -f "$ROOTFS/$d"
                mkdir -p "$ROOTFS/$d"
            fi
        done

        # Checked here rather than above, because the teardown is what makes
        # these true.
        test ! -e "$ROOTFS/usr/bin/qemu-arm-static" \
            || { echo "host emulator left in the image" >&2; exit 1; }
        for d in proc sys dev; do
            if [ -L "$ROOTFS/$d" ]; then
                echo "$d is a symlink; would break any chmod through it" >&2
                exit 1
            fi
        done

        echo "--- packaging to /build/'"$TARBALL_NAME"'"
        tar czf "/build/'"$TARBALL_NAME"'" -C "$ROOTFS" .
    '

# ---------------------------------------------------------------------------
echo "==> Step 4/4: result"
# ---------------------------------------------------------------------------
if [[ ! -f "$TARBALL" ]]; then
    echo "ERROR: $TARBALL was not produced" >&2
    exit 1
fi
ls -lh "$TARBALL"

# Reclaim the tree left behind by the pre-2026-09-17 design, which unpacked onto
# the Mac. It cannot be used for anything now.
if [[ -d "$BUILD_DIR/rootfs" ]]; then
    echo "==> Removing the obsolete unpacked tree at $BUILD_DIR/rootfs"
    rm -rf "$BUILD_DIR/rootfs"
fi

cat <<EOF

==> Done.

Rootfs tarball: $TARBALL

Next:
  1. Prepare Backup-NAS (tree, NFS export, TFTP):
       ./scripts/02-prepare-pxe.sh

  2. Deploy this rootfs via atomic swap:
       ./scripts/02-prepare-pxe.sh --deploy

  3. Create the cubox-1 state export:
       ./scripts/03-build-state.sh cubox-1 192.0.2.66

  4. Flash the SD card:
       ./scripts/04-flash-cubox.sh cubox-1
EOF

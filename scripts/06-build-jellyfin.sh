#!/bin/bash
# 06-build-jellyfin.sh
# Add a VPU-enabled FFmpeg to the shared rootfs volume, then repackage the
# deployment tarball.
#
# The FILENAME is historical and is kept deliberately -- it is cited by name in
# CLAUDE.md, README.md and several docs. What it builds changed on 2026-09-25:
# the bare-metal Jellyfin server was dropped from the fleet, and the VPU FFmpeg
# that the transcode worker drives is now the only thing this step adds.
#
# Usage: ./scripts/06-build-jellyfin.sh [--status]
#   --ffmpeg-only is still accepted and is now the DEFAULT; it changes nothing.
#
#   BUILD_DIR=~/cubpxe-build ./scripts/06-build-jellyfin.sh
#
# This EXTENDS the rootfs produced by 01-build-rootfs.sh, in place, inside the
# Docker volume "cubox-rootfs". It does not touch Backup-NAS and it does not
# unpack anything onto the Mac.
#
# Why in a volume and not a Mac directory: a bind-mounted macOS directory is
# nodev, so debootstrap, mknod and the device nodes FFmpeg's build wants all
# fail there. A Docker volume lives on the VM's filesystem and supports them.
#
# Why here and not on the CuBox: the shared rootfs is exported read-only over
# NFS and the only writable paths on a booted CuBox are the tmpfs layers the
# boot hook mounts, so a CuBox physically cannot install packages into itself --
# anything it needs must be baked in at build time and redeployed by the atomic
# swap. (The tmpfs layers are RAM, and package FILES have to land in the
# read-only /usr and /sbin in any case; making /var/lib/dpkg writable is not
# enough. That is why the native build's tooling is baked in, not installed.)
#
# Why not on Backup-NAS: that box is a Marvell Feroceon (ARMv5). It cannot
# execute armhf binaries at all, so an armhf chroot there dies with SIGILL.
#
# Run this ONLY after cubox-1 has booted and Phase 5 has confirmed the VPU
# works. The FFmpeg build takes hours under emulation and is wasted effort if
# the platform turns out not to support V4L2 mem2mem.
#
# Environment overrides: BUILD_DIR, MAKE_JOBS, FORCE_REBUILD, ROOTFS_VOLUME,
#                        DOCKER_IMAGE

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"
TARBALL_NAME="cubox-rootfs-bookworm-armhf.tar.gz"
TARBALL="$BUILD_DIR/$TARBALL_NAME"
ROOTFS_SRC="$REPO_DIR/configs/rootfs"
MAKE_JOBS="${MAKE_JOBS:-4}"
ROOTFS_VOLUME="${ROOTFS_VOLUME:-cubox-rootfs}"
DOCKER_IMAGE="${DOCKER_IMAGE:-cubox-rootfs-builder}"
ROOTFS=/rootfs

FFMPEG_ONLY=0
STATUS_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --ffmpeg-only) FFMPEG_ONLY=1 ;;
        --status)      STATUS_ONLY=1 ;;
        # Printed up to the header's own terminator, not by a line count -- the old
        # range stopped 5 lines early and withheld the Environment overrides line.
        # See docs/08-forensic-lessons.md item 57.
        -h|--help)     awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

if ! docker volume inspect "$ROOTFS_VOLUME" >/dev/null 2>&1; then
    echo "ERROR: no rootfs volume named '$ROOTFS_VOLUME'." >&2
    echo "Run ./scripts/01-build-rootfs.sh first." >&2
    exit 1
fi

# The image must be the host's architecture. An amd64 image on an Apple Silicon
# Mac means every chroot here runs amd64-on-arm64 with qemu emulating armhf
# inside it, which is slow and fails unpredictably. 01 builds it correctly;
# refuse rather than repeat the mistake.
HOST_ARCH="$(docker version --format '{{.Server.Arch}}')"
IMAGE_ARCH="$(docker image inspect --format '{{.Architecture}}' "$DOCKER_IMAGE" 2>/dev/null || echo missing)"
if [[ "$IMAGE_ARCH" == "missing" ]]; then
    echo "ERROR: image '$DOCKER_IMAGE' is missing." >&2
    echo "Run ./scripts/01-build-rootfs.sh once to build it." >&2
    exit 1
fi
if [[ "$IMAGE_ARCH" != "$HOST_ARCH" ]]; then
    echo "ERROR: image '$DOCKER_IMAGE' is $IMAGE_ARCH but this host is $HOST_ARCH." >&2
    echo "Run ./scripts/01-build-rootfs.sh to rebuild it for this machine." >&2
    exit 1
fi

# --- Stage the chroot scripts as REAL files inside $BUILD_DIR -----------------
#
# These were bind-mounted onto /build/rootfs-src with -v. That works in the
# container and fails in the chroot, for the same reason as in
# 01-build-rootfs.sh: the chroot reaches /build through a plain
# `mount --bind`, which is NOT recursive, so a mount sitting *under* /build is
# dropped. /build/rootfs-src was then simply absent and every
# `chroot ... /build/rootfs-src/...` died with exit 127.
#
# Copying costs a few KB and removes the whole class of problem.
rm -rf "$BUILD_DIR/rootfs-src"
cp -a "$ROOTFS_SRC" "$BUILD_DIR/rootfs-src"
test -s "$BUILD_DIR/rootfs-src/build-ffmpeg.sh" \
    || { echo "ERROR: $ROOTFS_SRC/build-ffmpeg.sh is missing" >&2; exit 1; }

# Every container run needs the same mounts, the same qemu binary in place and
# the same bind mounts inside the target. This wrapper keeps that in one place.
#
# The emulator is copied in and removed again around the chroot: leaving it in
# the image would ship a 5 MB amd64 binary to the CuBox.
run_in_rootfs() {
    docker run --rm --privileged \
        -v "$ROOTFS_VOLUME:$ROOTFS" \
        -v "$BUILD_DIR:/build" \
        -e "MAKE_JOBS=$MAKE_JOBS" \
        -e "FORCE_REBUILD=${FORCE_REBUILD:-0}" \
        "$DOCKER_IMAGE" \
        bash -euo pipefail -c "
            ROOTFS=$ROOTFS

            # Debootstrap run inside Docker replaces the target /proc with a
            # symlink to /proc (setup_proc_symlink). Inside the chroot that is an
            # infinite loop, and every chmod of an open directory -- which is how
            # GNU tar restores modes -- fails with ELOOP. 01-build-rootfs.sh
            # removes the symlink, but repair it here too so this script also
            # works against a volume an older revision produced.
            for d in proc sys dev; do
                if [ -L \"\$ROOTFS/\$d\" ]; then
                    echo \"--- repairing the \$d symlink in the target\" >&2
                    rm -f \"\$ROOTFS/\$d\"
                    mkdir -p \"\$ROOTFS/\$d\"
                fi
            done

            # /build exists at the container root, but the chroot below resolves
            # it against the target -- so without this bind every
            # chroot ... /build/rootfs-src/... invocation dies with exit 127.
            mkdir -p \"\$ROOTFS/build\"
            mount --bind /build \"\$ROOTFS/build\"

            cp /usr/bin/qemu-arm-static \"\$ROOTFS/usr/bin/\"
            cleanup() {
                for mp in dev proc sys build; do
                    umount \"\$ROOTFS/\$mp\" 2>/dev/null || true
                done
                # rmdir, not rm -rf, and only once unmounted for real: removing
                # through a surviving bind would delete the Mac-side build dir.
                if ! mountpoint -q \"\$ROOTFS/build\"; then
                    rmdir \"\$ROOTFS/build\" 2>/dev/null || true
                fi
                rm -f \"\$ROOTFS/usr/bin/qemu-arm-static\"
            }
            trap cleanup EXIT
            $1
        "
}

# ---------------------------------------------------------------------------
echo "==> Rootfs volume: $ROOTFS_VOLUME"
# ---------------------------------------------------------------------------
if (( STATUS_ONLY )); then
    run_in_rootfs '
        echo "  debian_version: $(cat $ROOTFS/etc/debian_version 2>/dev/null || echo MISSING)"
        echo "  cubox-state:    $( [ -e $ROOTFS/usr/local/sbin/cubox-state ] && echo present || echo MISSING)"
        echo "  vpu ffmpeg:     $( [ -x $ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg ] && echo installed || echo absent)"
        echo "  policy-rc.d:    $( [ -e $ROOTFS/usr/sbin/policy-rc.d ] && echo PRESENT-still-in-place || echo absent)"
        echo "  kernel:         $( (ls $ROOTFS/boot/vmlinuz-* 2>/dev/null || true) | xargs -r -n1 basename | tr "\n" " ")"
        echo "  initrd:         $( (ls $ROOTFS/boot/initrd.img-* 2>/dev/null || true) | xargs -r -n1 basename | tr "\n" " ")"
    '
    exit 0
fi

# The rootfs 01 produced has to actually be there. Checking inside the volume
# rather than trusting a marker file on the Mac: the volume is the state.
if ! run_in_rootfs 'test -e $ROOTFS/etc/debian_version && test -e $ROOTFS/usr/local/sbin/cubox-state' 2>/dev/null; then
    echo "ERROR: the volume does not hold a rootfs built by 01-build-rootfs.sh." >&2
    echo "Re-run ./scripts/01-build-rootfs.sh (add --fresh to discard the volume)." >&2
    exit 1
fi

echo "    FFmpeg build parallelism: -j$MAKE_JOBS"
echo "    (set MAKE_JOBS to change; each job is an emulated armhf gcc)"

# ---------------------------------------------------------------------------
# Step 1 used to chroot install-jellyfin.sh. RETIRED 2026-09-25: the bare-metal
# Jellyfin server is gone from the fleet (transcoded content is served by the
# containerized Jellyfin on Storage-NAS). The number is kept -- step 2 and step
# 3 are cited by number in the docs and in this script own history -- and the
# slot now does the OPPOSITE of what it did: it strips the retired server out of
# whatever tree the volume holds, instead of putting it in.
#
# WHY REMOVE RATHER THAN ONLY REFUSE. Step 3 refuses to publish a tree carrying
# any jellyfin-named path, and that gate is right to fail closed. But it runs
# AFTER step 2, so on a stale volume it refuses only once the hours-long
# emulated FFmpeg build has already been spent -- and the remedy it prints
# (rebuild from scratch with 01) discards that build, so the tree that would
# have passed is thrown away rather than cleaned.
#
# That was not hypothetical. Measured 2026-09-26, the volume on this Mac held
# /var/lib/jellyfin, /var/cache/jellyfin and /var/log/jellyfin -- all three
# EMPTY, no packages left, no server anywhere -- and because step 3 matches on
# NAME, it would have refused that materially clean tree at full cost. An empty
# directory is exactly the leftover a package database cannot record, which is
# why the removal below is a filesystem scan and not a package list.
#
# --ffmpeg-only is still the same as the default. The flag is retained because it
# is in operator muscle memory and is harmless; it no longer changes anything.
echo ""
echo "==> Step 1/3: remove the retired Jellyfin server"
run_in_rootfs '
    # SAME ALLOW-LIST AS THE STEP-3 GATE, deliberately: everything
    # jellyfin-named goes, and /usr/lib/jellyfin-ffmpeg-v4l2 -- our own VPU
    # FFmpeg build, which is not a package and which the fleet depends on -- is
    # the single thing allowed to remain. The cleaner and the checker are
    # therefore two uses of ONE criterion and cannot disagree about what is
    # permitted. That is the rule item 69 was written for.
    #
    # -xdev IS LOAD-BEARING, in both this scan and the gate. run_in_rootfs
    # bind-mounts /build at $ROOTFS/build, and the staged copy under it holds
    # configs/rootfs/install-jellyfin.sh -- a jellyfin-named file, in the
    # build inputs, that must NOT be deleted and must NOT fail the build.
    # Without -xdev this scan would rm the staged scripts step 2 needs.
    #
    # NOTE THE QUOTING. This entire body is single-quoted at the call site, so
    # no apostrophe may appear anywhere in it, and the patterns below use double
    # quotes. See docs/08-forensic-lessons.md item 25.

    # Packages first, so dpkg stays consistent with the filesystem. Matched by
    # PATTERN rather than by a list of names, for the same reason as the scan:
    # a stale tree may carry a jellyfin package nobody predicted, and this also
    # catches jellyfin-ffmpeg7, the retired server dependency. Both of those
    # live under prefixes that the v4l2 allow-list does not cover.
    JPKGS=$(dpkg-query -W "jellyfin*" 2>/dev/null | cut -f1 || true)
    for pkg in $JPKGS; do
        echo "    purging retired package: $pkg"
        dpkg --purge --force-all "$pkg" >/dev/null 2>&1 || true
    done

    # Then the filesystem, which is what catches the empty directory. Belt and
    # braces for a tree whose dpkg is already confused, too.
    STALE=$(find "$ROOTFS" -xdev -iname "*jellyfin*" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/*" 2>/dev/null || true)
    if [ -n "$STALE" ]; then
        printf "%s\n" "$STALE" | while read -r p; do
            [ -n "$p" ] || continue
            rm -rf "$p"
            echo "    removed: ${p#$ROOTFS}"
        done
    else
        echo "    nothing jellyfin-named in the tree -- already clean"
    fi

    # Report what is left, so the operator sees the outcome here rather than
    # only as a step-3 failure hours later. This is a report, NOT the gate: the
    # gate stays in step 3, where it grades the FINAL tree.
    LEFT=$(find "$ROOTFS" -xdev -iname "*jellyfin*" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/*" 2>/dev/null | wc -l)
    echo "    jellyfin-named paths remaining: $LEFT (0 expected)"
'

# ---------------------------------------------------------------------------
echo ""
echo "==> Step 2/3: build FFmpeg with V4L2 mem2mem"
echo "    This is the slow step. Expect hours under qemu emulation."
# ---------------------------------------------------------------------------
run_in_rootfs '
    for mp in dev proc sys; do
        mount --bind "/$mp" "$ROOTFS/$mp"
    done
    chroot "$ROOTFS" /usr/bin/qemu-arm-static \
        /bin/bash /build/rootfs-src/build-ffmpeg.sh
'

# ---------------------------------------------------------------------------
echo ""
echo "==> Step 3/3: finalise and repackage"
# ---------------------------------------------------------------------------
run_in_rootfs '
    # Leaving policy-rc.d in place would silently block every service on the
    # running CuBox from ever starting.
    rm -f "$ROOTFS/usr/sbin/policy-rc.d"

    # The initramfs is served over TFTP separately from the rootfs tarball, so
    # it has to be regenerated here or the CuBox boots a kernel whose initramfs
    # predates everything just installed.
    for mp in dev proc sys; do
        mount --bind "/$mp" "$ROOTFS/$mp"
    done
    # /bin/sh named explicitly: under qemu + binfmt a script shebang cannot
    # exec its interpreter from inside the chroot, and it fails with no message
    # at all. See the same note in 01-build-rootfs.sh.
    #
    # -c, NOT -u: this rebuilds the image from scratch. "-u -k all" updates the
    # initramfs files that already exist, so on a tree whose generation was
    # suppressed it would be a silent no-op that still exits 0. See the long
    # note in 01-build-rootfs.sh.
    chroot "$ROOTFS" /usr/bin/qemu-arm-static \
        /bin/sh /usr/sbin/update-initramfs -c -k all

    echo "--- sanity checks"
    test -x "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg" \
        || { echo "ERROR: VPU FFmpeg missing" >&2; exit 1; }
    # SCAN, not a single path. This used to test /usr/bin/jellyfin alone, which
    # was too narrow to catch what the 2026-09-25 retirement actually left
    # behind -- jellyfin-web and jellyfin-server still installed as packages,
    # 60 MB of web assets, jellyfin-ffmpeg7, an apt source and keyring. The
    # native path carries the full account; the shape is the same here: name
    # the one thing that is ALLOWED and fail on everything else, so a leftover
    # nobody predicted still fails closed.
    #
    # NOTE THE QUOTING. Every line here sits inside the single-quoted body of
    # run_in_rootfs (see the call above), so a single apostrophe or a pair of
    # single quotes around the find pattern would end that string early and
    # surface as a syntax error hundreds of lines further down. That is
    # docs/08-forensic-lessons.md item 25, and it is why this comment is
    # worded the way it is and why the patterns below use double quotes.
    #
    # This does NOT make the emulated path safe against a stale volume -- 06
    # never runs provision-rootfs.sh, so it cannot REMOVE what an old build
    # left. It only refuses to publish it.
    # This gate grades the FINAL tree, after the FFmpeg build, and it is
    # deliberately still a REFUSAL. Step 1 now strips the retired server out of
    # a stale volume, so this is the backstop rather than the only defence:
    # reaching this line means step 1 did not remove something it should have,
    # and an unexplained leftover is exactly what must not be published. The
    # earlier revision of this comment said 06 could never remove -- true when
    # it was written, false since step 1 gained the removal above.
    REMNANT=$(find "$ROOTFS" -xdev -iname "*jellyfin*" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2" \
        ! -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/*" 2>/dev/null)
    if [ -n "$REMNANT" ]; then
        echo "ERROR: jellyfin-named files remain in the tree, and only /usr/lib/jellyfin-ffmpeg-v4l2 may." >&2
        echo "The server was retired on 2026-09-25, and step 1 of this script" >&2
        echo "removes it, so this tree defeated that removal:" >&2
        echo "$REMNANT" | sed "s/^/  /" >&2
        echo "Rebuild with ./scripts/01-build-rootfs.sh, which clears the" >&2
        echo "volume contents before debootstrap. That discards the FFmpeg" >&2
        echo "build this run just spent, so prefer fixing the step-1 removal." >&2
        exit 1
    fi
    test ! -e "$ROOTFS/usr/sbin/policy-rc.d" \
        || { echo "ERROR: policy-rc.d still present" >&2; exit 1; }
    test -e "$ROOTFS/usr/local/sbin/cubox-state" \
        || { echo "ERROR: state machinery missing" >&2; exit 1; }
    echo "    ok"

    # Unmount before tarring, or the archive picks up the bind mounts. The EXIT
    # trap would handle both of these too, but tar runs before the trap fires --
    # so the emulator would be archived into the image if it were left here.
    for mp in dev proc sys build; do
        umount "$ROOTFS/$mp" 2>/dev/null || true
    done
    rm -f "$ROOTFS/usr/bin/qemu-arm-static"
    if ! mountpoint -q "$ROOTFS/build"; then
        rmdir "$ROOTFS/build" 2>/dev/null || true
    fi

    echo "--- packaging"
    tar czf "/build/'"$TARBALL_NAME"'.new" -C "$ROOTFS" .
    mv "/build/'"$TARBALL_NAME"'.new" "/build/'"$TARBALL_NAME"'"
'

if [[ ! -f "$TARBALL" ]]; then
    echo "ERROR: $TARBALL was not produced" >&2
    exit 1
fi
ls -lh "$TARBALL"

cat <<EOF

==> Done. The shared rootfs now carries a VPU-enabled FFmpeg.

Deploy it with the atomic swap (never overwrite a live rootfs in place):

  ./scripts/02-prepare-pxe.sh --deploy
  ./scripts/02-prepare-pxe.sh

BOTH are required. --deploy swaps the rootfs tree only; the second line
re-extracts kernel, initrd and DTB into the TFTP root. A new rootfs paired with
the old initramfs boots the old path, and the TFTP files are overwritten in
place with no backup once that second line runs.

Then reboot cubox-1.

Check the volume at any time with:
  ./scripts/06-build-jellyfin.sh --status

Verify after reboot with:
  ./scripts/05-verify-boot.sh cubox-1
EOF

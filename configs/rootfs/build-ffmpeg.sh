#!/bin/bash
# Builds mainline FFmpeg 9 with i.MX6 VPU (V4L2 mem2mem) support into the shared
# rootfs at the PACKAGING locations: /usr/bin/ffmpeg, /usr/bin/ffprobe and the
# libraries in /usr/lib/arm-linux-gnueabihf.
#
# Runs INSIDE the rootfs chroot (via qemu-arm-static in Docker on the Mac).
# Invoked by scripts/06-extend-rootfs-ffmpeg.sh, and natively by
# configs/rootfs/native-build-worker.sh.
#
# Why a custom build at all: to get the option set the fleet wants at the location
# the packaging system would use. Debian trixie's ffmpeg may well carry v4l2_m2m --
# the option autodetects -- but it also carries a 7.1 branch patched only for
# trixie's lifetime, and this fleet would rather build from an upstream release
# branch it can follow. Nothing here claims the package is broken; that claim was
# never measured.
#
# Expect tens of minutes natively and hours under emulation. The source tree is
# left in place on failure so a re-run resumes rather than starting over; set
# FORCE_REBUILD=1 to start clean.

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# The packaging locations, and the whole reason for them: /usr/bin is where a
# user expects an ffmpeg and /usr/lib/arm-linux-gnueabihf is already on the
# dynamic loader's default search path. Installing here rather than under a
# private prefix is not cosmetic -- it RETIRES item 33's trap class, a correct
# build that nothing can load, because the loader needs no help to find it. The
# --extra-ldflags="-Wl,-rpath,..." line that used to be mandatory here is gone
# with the prefix, and it must stay gone: an RPATH would be a private loader
# path smuggled back in.
FFMPEG_PREFIX="${FFMPEG_PREFIX:-/usr}"
FFMPEG_LIBDIR="${FFMPEG_LIBDIR:-/usr/lib/arm-linux-gnueabihf}"
SRC_DIR="${SRC_DIR:-/usr/src/ffmpeg}"

# The FFmpeg source revision, PINNED to a tag on upstream's release BRANCH. It
# used to be whatever the default branch happened to be, which is a
# reproducibility bug and not a theoretical one: on 2026-09-18 the clone
# silently resolved to FFmpeg 8.1.2 while the configure line below had been
# written against the 7.x option set.
#
# n9.0.2 is the newest n9.0.x point release, verified by the gate that Task 1 of
# docs/12 added (scripts/18-probe-ffmpeg9.sh, measured 2026-10-09: commit
# 946fcce07b6dcd0331c8cc609192aeff5e1924f8, CONFIG_V4L2_M2M=yes,
# CONFIG_H264_V4L2M2M_ENCODER=yes on armhf). The n9.0.x branch keeps taking
# point releases, which is the runway that made building preferable to taking
# trixie's 7.1 package -- and collecting a newer point release is a manual,
# periodic rebuild, because a hand-built binary in a read-only image receives no
# security updates and has no automatic delivery path at all (docs/11).
#
# This was the jellyfin-ffmpeg fork's tag (v7.1.4-3) until 2026-10-09. The fork
# is where the armhf removal (PR #571, 2025-05-08) happened; mainline never
# dropped 32-bit ARM, so moving here retires the fork, the private prefix and
# the abandonment in one change.
FFMPEG_TAG="${FFMPEG_TAG:-n9.0.2}"

# Canonical upstream, and there is deliberately NO fallback URL. The clone below
# used to fall back to nyanmisaka/jellyfin-ffmpeg, which is a FORK OF FFMPEG and
# not a mirror: falling back to it would silently reinstall the very thing this
# change removes, under a tag whose option set nobody checked.
FFMPEG_REPO="${FFMPEG_REPO:-https://git.ffmpeg.org/ffmpeg.git}"
# Constrained deliberately: each armhf gcc here is qemu-emulated, and a wide -j
# exhausts host memory long before it runs out of cores.
MAKE_JOBS="${MAKE_JOBS:-4}"

if [ "${FORCE_REBUILD:-0}" = "1" ]; then
    rm -rf "$SRC_DIR"
fi

echo "--- installing build dependencies"
# Deliberately minimal, because the configure line below is. Twelve
# --enable-lib* flags and their -dev packages used to sit here; every one of
# them was for the retired Jellyfin SERVER (live transcode, subtitle burn-in),
# and the worker invokes none of them -- it calls h264_v4l2m2m, aac, yadif,
# `-c:v copy` and the mp4 muxer. Each cost a package and minutes of compile on
# a 1 GHz Cortex-A9.
#
# libdrm-dev stays: the V4L2 m2m path uses DRM for buffer allocation.
# libv4l-dev/v4l-utils do NOT: FFmpeg talks to /dev/video* through
# linux/videodev2.h, which comes from linux-libc-dev (already in build-essential).
apt-get install -y --no-install-recommends \
    build-essential pkg-config \
    libdrm-dev \
    git ca-certificates

# A tree left by an earlier run must be at the PINNED tag, not merely present.
# The old clone had no --branch, so a tree from before this pin sits on a
# floating revision -- reusing it would make the pin cosmetic and build whatever
# that run happened to fetch. Re-clone instead of silently building the wrong
# thing: a fresh FFmpeg clone is a couple of minutes against a build that is
# about to run for tens of them.
#
# A tree left by the FORK will fail this check on every run: its tags are v*,
# not n*, so it is re-cloned rather than reused. That is the intent, and it is
# also why a build that fails after this point does not resume onto the fork.
if [ -d "$SRC_DIR/.git" ]; then
    if git -C "$SRC_DIR" describe --tags --exact-match 2>/dev/null | grep -qx "$FFMPEG_TAG"; then
        echo "--- reusing existing source tree at $SRC_DIR ($FFMPEG_TAG)"
    else
        echo "--- existing tree is not at $FFMPEG_TAG; re-cloning"
        rm -rf "$SRC_DIR"
    fi
fi

if [ ! -d "$SRC_DIR/.git" ]; then
    echo "--- cloning FFmpeg at $FFMPEG_TAG"
    git clone --depth 1 --branch "$FFMPEG_TAG" "$FFMPEG_REPO" "$SRC_DIR"
fi

cd "$SRC_DIR"

echo "--- configuring"
# --enable-v4l2-m2m is the flag the stock packages lack, and it is the one that
# matters here: the i.MX6 VPU is a STATEFUL mem2mem device driven by the
# coda-vpu driver, so it surfaces as h264_v4l2m2m.
#
# A --enable-v4l2-request sat on this line until 2026-09-18, when it aborted the
# build at worker step 9 with
#
#     Unknown option "--enable-v4l2-request".
#
# It was never valid. Measured against the configure in BOTH the v7.1.4-3 and
# the v8.1.2-5 tag: the string v4l2_request appears 0 times in each, while the
# control string v4l2_m2m appears 27 times in each, and the only v4l2 option
# either one offers is --disable-v4l2-m2m. It had simply never been exercised,
# because step 9 had never run to completion on any build path.
#
# Nothing is lost by removing it. The Request API is for STATELESS decoders
# (Rockchip rkvdec, Allwinner cedrus) -- a different mechanism this board does
# not use. Do not add it back.
#
# --enable-v4l2-m2m, by contrast, IS accepted even though --help lists only the
# disable form: v4l2_m2m is an [autodetect] option and takes both spellings. The
# proof is that this line did not error while the one below it did. What
# actually confirms it worked is the verification at the foot of this script,
# which fails the build if h264_v4l2m2m is absent from the encoder list.
# --extra-ldflags with an RPATH used to sit on this line, and it is deliberately
# NOT here any more. It existed only because the old --prefix was a private
# directory nothing puts on the loader path, so without it the binary did not run
# AT ALL:
#
#     error while loading shared libraries: libavdevice.so.61: cannot open
#     shared object file: No such file or directory          rc=127
#
# Measured on cubox-1, 2026-09-18 -- and that RPATH, not a missing encoder, is
# what item 33's "the VPU FFmpeg build was correct and unreachable" was about.
#
# The prefix is now /usr with --libdir=/usr/lib/arm-linux-gnueabihf, which the
# loader searches by default, so there is nothing to point it at. Adding an
# RPATH back would re-create the trap this change removes. The check that
# replaces it is the verification at the foot of this script: `ldd` on the
# installed binary must resolve everything.
#
# Twelve --enable-lib* flags and --enable-gpl/--enable-version3 are gone too.
# --enable-gpl and --enable-version3 existed only to license libx264, libx265
# and friends; with those gone, a GPL build would be a licence nobody needs on a
# binary that runs a V4L2 encoder. Nothing the worker invokes is behind any of
# them, so the removal is a smaller binary and a shorter build, not a lost
# feature.
./configure \
    --prefix="$FFMPEG_PREFIX" \
    --libdir="$FFMPEG_LIBDIR" \
    --enable-v4l2-m2m \
    --enable-libdrm \
    --enable-shared \
    --disable-static \
    --disable-doc

echo "--- building with -j$MAKE_JOBS starting at $(date -u +%H:%M:%S) UTC"
make -j"$MAKE_JOBS"
echo "--- build finished at $(date -u +%H:%M:%S) UTC"

make install

echo "--- verifying FFmpeg runs, and that the VPU encoder is present"

# Run it ONCE, KEEP stderr, and ask the two questions separately. The previous
# form was
#
#     if ffmpeg -encoders 2>/dev/null | grep -q h264_v4l2m2m
#
# which answers "the encoder is MISSING from the build" for a binary that never
# executed -- and that is exactly what it said on 2026-09-18, against a build
# whose config.h read CONFIG_H264_V4L2M2M_ENCODER=yes and whose encoder list was
# one LD_LIBRARY_PATH away from correct. The stderr that explained it was the
# one thing being thrown away. Same family as item 26: the gate was lying, and
# the artifact was fine.
#
# "Does it run" and "does it contain the encoder" are different questions and
# must not share an answer.
ENCODERS="$("$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -encoders 2>&1)" && FFMPEG_RC=0 || FFMPEG_RC=$?
if [ "$FFMPEG_RC" -ne 0 ]; then
    printf '%s\n' "$ENCODERS" | head -5 >&2
    echo "    ERROR: $FFMPEG_PREFIX/bin/ffmpeg does not run (rc=$FFMPEG_RC)," >&2
    echo "    so the encoder cannot be verified either way. This is a load-path" >&2
    echo "    or link failure, NOT a missing encoder. Run:" >&2
    echo "      ldd $FFMPEG_PREFIX/bin/ffmpeg | grep 'not found'" >&2
    echo "    A 'not found' line means the library is missing from the tree; an" >&2
    echo "    EMPTY result here would mean the build itself is broken." >&2
    exit 1
fi

if printf '%s\n' "$ENCODERS" | grep -q h264_v4l2m2m; then
    echo "    h264_v4l2m2m encoder: present"
else
    echo "    ERROR: ffmpeg ran fine but has no h264_v4l2m2m encoder." >&2
    echo "    That is a real configure/build gap -- check that --enable-v4l2-m2m" >&2
    echo "    was accepted and that $FFMPEG_PREFIX was built from this source." >&2
    exit 1
fi

# The packaging locations' whole benefit, asserted directly rather than inferred
# from the prefix string: nothing is left for the loader to fail on. Under the
# old private prefix this could not be asked at all -- the answer was "not
# found" until an RPATH papered over it.
#
# Two questions, two answers. A `grep -q` here would collapse "every library
# resolved" with "ldd itself did not run" (items 46/62), so the output is kept.
LDD="$(ldd "$FFMPEG_PREFIX/bin/ffmpeg" 2>&1)" || {
    echo "    ERROR: ldd on $FFMPEG_PREFIX/bin/ffmpeg failed -- cannot verify the" >&2
    echo "    loader path either way:" >&2
    printf '%s\n' "$LDD" | head -5 >&2
    exit 1
}
if printf '%s\n' "$LDD" | grep -q 'not found'; then
    echo "    ERROR: unresolved shared libraries on the installed binary:" >&2
    printf '%s\n' "$LDD" | grep 'not found' >&2
    exit 1
fi
echo "    ldd: every shared library resolves, with no RPATH"

# Best-effort, and explicitly not fatal: the encoder is what the worker needs for
# the VPU. A missing decoder is worth knowing about but is not a build failure.
DECODERS="$("$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -decoders 2>&1)" || DECODERS=""
if printf '%s\n' "$DECODERS" | grep -q h264_v4l2m2m; then
    echo "    h264_v4l2m2m decoder: present"
else
    echo "    WARNING: h264_v4l2m2m decoder missing" >&2
fi

"$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -version | head -1

echo "--- removing build dependencies"
# No "apt-get autoremove": the custom FFmpeg links against runtime libraries
# that only the -dev packages currently depend on, and autoremove would take
# them out. The verification below catches it if that reasoning is wrong.
#
# The list matches the install list above, and it must: a package installed and
# not purged ships in a read-only image for the life of the rootfs, and a package
# purged but not installed is a silent no-op. libdrm2 (the runtime half of
# libdrm-dev) is a separate package and is NOT purged -- removing libdrm-dev
# leaves it, which is what the m2m path links against.
apt-get remove -y --purge \
    build-essential pkg-config libdrm-dev

echo "--- re-verifying FFmpeg still runs after the purge"
if ! "$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
    echo "    ERROR: FFmpeg no longer runs; a runtime library was removed" >&2
    exit 1
fi
"$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -encoders 2>/dev/null | grep h264_v4l2m2m

# Only discard the source tree once everything above succeeded, so a failed
# build can resume.
rm -rf "$SRC_DIR"

# NOT `du -sh $FFMPEG_PREFIX`: the prefix is /usr, which is most of the image --
# a number that says nothing about this build. The binaries and the libraries it
# installed are what is worth reporting, and the libdir is the one that would be
# missed.
echo "--- installed:"
ls -l "$FFMPEG_PREFIX/bin/ffmpeg" "$FFMPEG_PREFIX/bin/ffprobe"
echo "    $FFMPEG_LIBDIR: $(du -sh "$FFMPEG_LIBDIR" | cut -f1) total"

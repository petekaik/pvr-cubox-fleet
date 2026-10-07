#!/bin/bash
# Builds FFmpeg with i.MX6 VPU (V4L2 mem2mem) support into the shared rootfs
# at /usr/lib/jellyfin-ffmpeg-v4l2.
#
# Runs INSIDE the rootfs chroot (via qemu-arm-static in Docker on the Mac).
# Invoked by scripts/06-build-jellyfin.sh.
#
# Why a custom build at all: the Debian and Jellyfin packages of FFmpeg are
# configured without --enable-v4l2-m2m, so h264_v4l2m2m is simply absent and
# every transcode falls back to libx264 on a 1 GHz Cortex-A9.
#
# Expect this to take hours under emulation. The source tree is left in place on
# failure so a re-run resumes rather than starting over; set FORCE_REBUILD=1 to
# start clean.

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

FFMPEG_PREFIX="${FFMPEG_PREFIX:-/usr/lib/jellyfin-ffmpeg-v4l2}"
SRC_DIR="${SRC_DIR:-/usr/src/jellyfin-ffmpeg}"

# The FFmpeg source revision, PINNED. It used to be whatever the default branch
# happened to be, which is a reproducibility bug and not a theoretical one: on
# 2026-09-18 the clone silently resolved to FFmpeg 8.1.2 while the configure
# line below had been written against the 7.x option set.
#
# v7.1.4-3 is the 7.1 line, and the reason is now only this: the configure line
# below was written against the 7.x option set, and pinning is what stops a
# floating branch from invalidating that again.
#
# This USED to be justified by matching the jellyfin-ffmpeg7 (7.1.1-2) that
# Jellyfin 10.10.7 depended on -- "this build REPLACES the ffmpeg binary Jellyfin
# was tested against, so it must be the same major version". The bare-metal
# Jellyfin server was retired 2026-09-25; nothing on the fleet is version-matched
# to it, so that constraint is gone and the rationale must not be quoted as if it
# still held.
#
# Moving to the 8.x line (v8.1.2-5) or to mainline FFmpeg is therefore NOT
# forbidden by a dependency -- but it is an unmeasured re-validation, not a
# rename. Every VPU number this project has (items 41, 49, 52, 70) was measured
# against THIS binary, and --enable-v4l2-m2m being a mainline option is not
# evidence that mainline behaves the same on this SoC. Re-measure before moving.
FFMPEG_TAG="${FFMPEG_TAG:-v7.1.4-3}"

# Canonical upstream. Do NOT point this back at nyanmisaka/jellyfin-ffmpeg: the
# fork's branches track upstream so it looks current, but fork tags do not sync
# -- its newest tag is v4.3.1-1, FFmpeg 4.x -- so there is nothing in it to pin
# to. Measured 2026-09-18. jellyfin/jellyfin-ffmpeg is where the armhf removal
# (PR #571) actually happened, and it carries real v7.1.x and v8.1.x tags.
FFMPEG_REPO="${FFMPEG_REPO:-https://github.com/jellyfin/jellyfin-ffmpeg.git}"
# Constrained deliberately: each armhf gcc here is qemu-emulated, and a wide -j
# exhausts host memory long before it runs out of cores.
MAKE_JOBS="${MAKE_JOBS:-4}"

if [ "${FORCE_REBUILD:-0}" = "1" ]; then
    rm -rf "$SRC_DIR"
fi

echo "--- installing build dependencies"
# libfdk-aac is deliberately absent: it lives in Debian non-free, which this
# rootfs does not enable, and Jellyfin's native AAC encoder is sufficient.
apt-get install -y --no-install-recommends \
    build-essential pkg-config yasm nasm cmake \
    libx264-dev libx265-dev libvpx-dev \
    libmp3lame-dev libopus-dev libvorbis-dev \
    libssl-dev libxml2-dev \
    libbluray-dev libass-dev \
    libfreetype6-dev libfontconfig1-dev \
    libgnutls28-dev libdrm-dev \
    libv4l-dev v4l-utils \
    python3-docutils \
    git ca-certificates

# A tree left by an earlier run must be at the PINNED tag, not merely present.
# The old clone had no --branch, so a tree from before this pin sits on a
# floating revision -- reusing it would make the pin cosmetic and build whatever
# that run happened to fetch. Re-clone instead of silently building the wrong
# thing: a fresh FFmpeg clone is a couple of minutes against a build that is
# about to run for tens of them.
if [ -d "$SRC_DIR/.git" ]; then
    if git -C "$SRC_DIR" describe --tags --exact-match 2>/dev/null | grep -qx "$FFMPEG_TAG"; then
        echo "--- reusing existing source tree at $SRC_DIR ($FFMPEG_TAG)"
    else
        echo "--- existing tree is not at $FFMPEG_TAG; re-cloning"
        rm -rf "$SRC_DIR"
    fi
fi

if [ ! -d "$SRC_DIR/.git" ]; then
    echo "--- cloning jellyfin-ffmpeg at $FFMPEG_TAG"
    git clone --depth 1 --branch "$FFMPEG_TAG" "$FFMPEG_REPO" "$SRC_DIR" \
        || git clone --depth 1 --branch "$FFMPEG_TAG" \
               https://github.com/nyanmisaka/jellyfin-ffmpeg.git "$SRC_DIR"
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
# --extra-ldflags with an RPATH, and this is NOT optional.
#
# The build uses --enable-shared --disable-static, so every binary needs the
# libraries that were installed beside it in $FFMPEG_PREFIX/lib -- and nothing
# puts that directory on the loader path. Without this the binary does not run
# AT ALL:
#
#     error while loading shared libraries: libavdevice.so.61: cannot open
#     shared object file: No such file or directory          rc=127
#
# Measured on cubox-1, 2026-09-18.
#
# The fix is deliberately RPATH rather than an /etc/ld.so.conf.d entry plus
# ldconfig, because on this fleet /etc is a tmpfs SEEDED FROM A CPIO ARCHIVE
# (item 24), and that archive is generated at worker step 7 -- two steps BEFORE
# Jellyfin and FFmpeg are installed. A file added to /etc down here would not be
# in the archive, so it would exist in the chroot and vanish at the next boot:
# the build would pass and the running box would fail, which is the worst shape
# available. RPATH is self-contained -- it travels in the ELF headers of the
# artifacts themselves and depends on nothing at boot.
./configure \
    --prefix="$FFMPEG_PREFIX" \
    --extra-ldflags="-Wl,-rpath,$FFMPEG_PREFIX/lib" \
    --enable-v4l2-m2m \
    --enable-libdrm \
    --enable-gpl \
    --enable-version3 \
    --enable-shared \
    --disable-static \
    --disable-doc \
    --enable-libx264 \
    --enable-libx265 \
    --enable-libvpx \
    --enable-libmp3lame \
    --enable-libopus \
    --enable-libvorbis \
    --enable-libbluray \
    --enable-libass \
    --enable-libfreetype \
    --enable-libfontconfig \
    --enable-libxml2 \
    --enable-gnutls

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
    echo "    or link failure, NOT a missing encoder -- check the RPATH is set" >&2
    echo "    on the binary (readelf -d $FFMPEG_PREFIX/bin/ffmpeg | grep -i path)." >&2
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

# Best-effort, and explicitly not fatal: the encoder is what Jellyfin needs for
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
apt-get remove -y --purge \
    build-essential pkg-config yasm nasm cmake \
    libx264-dev libx265-dev libvpx-dev \
    libmp3lame-dev libopus-dev libvorbis-dev \
    libssl-dev libxml2-dev \
    libbluray-dev libass-dev \
    libfreetype6-dev libfontconfig1-dev \
    libgnutls28-dev libdrm-dev \
    libv4l-dev python3-docutils

echo "--- re-verifying FFmpeg still runs after the purge"
if ! "$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
    echo "    ERROR: FFmpeg no longer runs; a runtime library was removed" >&2
    exit 1
fi
"$FFMPEG_PREFIX/bin/ffmpeg" -hide_banner -encoders 2>/dev/null | grep h264_v4l2m2m

# Only discard the source tree once everything above succeeded, so a failed
# build can resume.
rm -rf "$SRC_DIR"

echo "--- installed size: $(du -sh "$FFMPEG_PREFIX" | cut -f1)"

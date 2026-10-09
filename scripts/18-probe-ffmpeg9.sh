#!/usr/bin/env bash
# 18-probe-ffmpeg9.sh -- DIAGNOSTIC: does mainline FFmpeg 9 configure for armhf with
# the V4L2 mem2m encoder this fleet's worker actually calls?
#
# docs/11 trades the jellyfin-ffmpeg fork for mainline at a pinned tag. Three things
# must be measured before any of that matters, because all three have moved under this
# project before:
#
#   1. armhf is still a supported architecture in mainline. The FORK abandoned 32-bit
#      ARM (PR #571, 2025-05-08, "support for 32bit arm CPU is discontinued for
#      10.11"), which says nothing about FFmpeg itself -- and the fleet runs
#      ./configure directly, so it was never blocked. Not inferable either way.
#   2. --enable-v4l2-m2m still resolves to yes against the headers, AND the h264
#      encoder that follows from it will be compiled in. The option set moves between
#      majors.
#   3. the tag exists and its commit hash is recordable. On 2026-09-18 an unpinned
#      clone silently resolved to FFmpeg 8.1.2 while the configure line had been
#      written against the 7.x option set, and nothing noticed until the build failed.
#
# Answers 1-3 by CONFIGURING, not by building. A full armv7 build under qemu is hours;
# this is minutes, and it is the option set -- not the object code -- that Task 3's
# configure line is written against. The encoder itself is proven by the real build's
# gate (docs/12 task 3 step 10) and by a real transcode (task 7 step 5).
#
# Runs on the Mac. Needs Docker. Nothing here touches a CuBox or the fleet.
set -euo pipefail

TAG="${FFMPEG_TAG:-n9.0.2}"
IMAGE="${IMAGE:-debian:trixie}"
PLATFORM="${PLATFORM:-linux/arm/v7}"
SRC_DIR="${SRC_DIR:-/usr/src/ffmpeg}"

echo "=== mainline FFmpeg $TAG on $PLATFORM ($IMAGE) ==="

docker run --rm --platform "$PLATFORM" \
    -e TAG="$TAG" -e SRC_DIR="$SRC_DIR" \
    "$IMAGE" bash -euo pipefail -c '
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    build-essential pkg-config git ca-certificates libdrm-dev >/dev/null

echo "--- fetch the pinned tag ---"
git init -q "$SRC_DIR"
cd "$SRC_DIR"
git remote add origin https://git.ffmpeg.org/ffmpeg.git
git fetch -q --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG"
git checkout -q "tags/$TAG"
echo "tag     $TAG -> $(git rev-parse HEAD)"
echo "triplet $(gcc -dumpmachine)"

echo "--- configure, with the fleet line (docs/12 task 3) ---"
./configure \
    --prefix=/usr \
    --libdir=/usr/lib/arm-linux-gnueabihf \
    --enable-v4l2-m2m \
    --enable-libdrm \
    --enable-shared \
    --disable-static \
    --disable-doc >/dev/null

echo "--- what configure decided ---"
grep -E "^CONFIG_(V4L2_M2M|H264_V4L2M2M_ENCODER|H264_V4L2M2M_DECODER)=" \
    ffbuild/config.mak || true

# config.mak is where a completed configure writes its decisions. Grep THAT, in its
# own encoding: a check written against a format that does not exist can never go
# green, which is the same defect as a check that can never go red.
if ! grep -q "^CONFIG_V4L2_M2M=yes" ffbuild/config.mak; then
    echo "ABSENT: configure did NOT enable v4l2_m2m on this architecture" >&2
    grep -iE "v4l2" ffbuild/config.log | tail -10 >&2 || true
    exit 1
fi
if ! grep -q "^CONFIG_H264_V4L2M2M_ENCODER=yes" ffbuild/config.mak; then
    echo "ABSENT: v4l2_m2m is on but the h264 encoder is NOT compiled in" >&2
    echo "That is the encoder the worker calls: -c:v h264_v4l2m2m (worker.sh:963-990)" >&2
    exit 1
fi
echo "OK: v4l2_m2m enabled and h264_v4l2m2m encoder compiled in"
'
echo
echo "VERDICT: mainline FFmpeg $TAG configures for armhf with the VPU encoder the worker calls."

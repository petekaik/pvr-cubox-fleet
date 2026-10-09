#!/bin/sh
# 17-stall-probe.sh -- reproduce item 52's VPU encoder deadlock and, while ffmpeg is
# wedged, record what every one of its threads is ACTUALLY blocked on.
#
# A diagnostic, not fleet content: it answers "no" to all three tier questions.
# Runs ON a CuBox. Wired into nothing.
#
#   usage: 17-stall-probe.sh <source.ts> <outfile> [capture_buffers] [ss_seconds]
#
#   MUX   overrides the container options, inserted where an output option belongs
#         (after the output codec options, before the output path). This is how the
#         item-98 fix was measured: MUX="-max_interleave_delta 1 -f mp4 -movflags
#         +faststart" completes where the default wedges.
#   BR    overrides the video bitrate (default 5903k, the value the failing
#         production runs of the Dinofarmi source actually used).
#
# ONE ARM AT A TIME, PER BOX. Two arms launched on one box in the same second share
# /dev/video2, and this hardware has only ever run one 1080p VPU stream at a time --
# so they measure each other and both "wedge". That collision is what made the first
# test of the item-98 fix worthless, and it is why the frame number is printed with
# every run: two arms that stop at the same frame with the same artifact size are a
# collision, not a result.
#
# What it deliberately does not do: it applies no `timeout` and no stall watchdog,
# because the point is to leave the wedge standing so it can be inspected. Its own
# classifier is only "the frame counter was frozen in every sample for IDLE_S".
#
# The deadlock: the frame counter stops, ffmpeg stays alive holding /dev/video2, and
# the stderr log keeps being written with a byte-identical `frame=` record. Item 52
# recorded a thread named `enc0:0:h264_v4l` in an infinite poll() with everything else
# behind it on a futex -- but "everything else is parked" is also what a healthy
# process looks like from outside, so this records the KERNEL state of each thread
# instead of inferring it. Reproduced on cubox-1 2026-10-09: `enc0:0:h264_v4l` in
# syscall 168 (ppoll) with arg1 = 0xffffffff, i.e. an infinite timeout.
set -u

SRC="$1"
OUT="$2"
CB="${3:-64}"
SS="${4:-}"
# MUX lets an arm swap the container without touching anything else.
MUX="${MUX:--f mp4 -movflags +faststart}"

PREFIX=/usr/lib/jellyfin-ffmpeg-v4l2/bin
FF="$PREFIX/ffmpeg"
PROBE="$PREFIX/ffprobe"
HERE=$(dirname "$OUT")
LOG="$OUT.log"
REPORT="$OUT.report.txt"
IDLE_S=120          # frame counter frozen this long => wedged
POLL_S=10

mkdir -p "$HERE" || exit 3
: > "$LOG"

DUR=$("$PROBE" -v error -show_entries format=duration -of default=nw=1:nk=1 "$SRC" 2>/dev/null)
# 5903k is the bitrate the failing production runs of this file actually used
# (worker.sh logged "[yadif + VPU @ 5903k]"); it is passed through rather than
# recomputed so the probe's packet sizes match the runs it is reproducing.
BR="${BR:-5903k}"

seek=""
[ -n "$SS" ] && seek="-ss $SS"

echo "start $(date -u +%H:%M:%SZ)  cb=$CB ss=${SS:-none} dur=$DUR br=$BR mux=[$MUX]" | tee -a "$REPORT"

# Production argv, verbatim shape except: no `timeout` wrapper (we want the
# wedge to persist so we can look at it) and no stall watchdog.
"$FF" -y -hide_banner -nostdin -benchmark $seek \
    -i "$SRC" -map 0:v:0 -map 0:a \
    -vf yadif=0:-1:0 \
    -c:v h264_v4l2m2m -num_capture_buffers "$CB" \
    -b:v "$BR" -pix_fmt yuv420p \
    -c:a aac -b:a 192k -sn \
    $MUX \
    "$OUT" > "$LOG" 2>&1 &
FFPID=$!
echo "ffmpeg pid=$FFPID" | tee -a "$REPORT"

last_frame=x
frozen=0

sample_frame() {
    tail -c 8192 "$LOG" 2>/dev/null | tr '\r' '\n' | \
        sed -n 's/.*\(frame=[ ]*[0-9][0-9]*\).*/\1/p' | tail -1
}

while kill -0 "$FFPID" 2>/dev/null; do
    sleep "$POLL_S"
    f=$(sample_frame)
    if [ "$f" = "$last_frame" ]; then
        frozen=$((frozen + POLL_S))
    else
        frozen=0
        last_frame="$f"
    fi
    [ "$frozen" -ge "$IDLE_S" ] && break
done

if ! kill -0 "$FFPID" 2>/dev/null; then
    wait "$FFPID"; rc=$?
    echo "ffmpeg exited rc=$rc at $(date -u +%H:%M:%SZ) after $last_frame -- NOT A STALL" | tee -a "$REPORT"
    exit 0
fi

# ---------------- wedged: record what is actually happening ----------------
{
    echo "=============================================================="
    echo "WEDGED  $(date -u +%Y-%m-%dT%H:%M:%SZ)  frozen at '$last_frame' for ${frozen}s"
    echo "ffmpeg pid=$FFPID  threads=$(ls /proc/$FFPID/task 2>/dev/null | wc -l)"
    echo "--- per-thread: tid  comm  wchan ---"
    for t in /proc/$FFPID/task/*; do
        tid=$(basename "$t")
        printf '%s\t%s\t%s\n' "$tid" "$(cat "$t/comm" 2>/dev/null)" "$(cat "$t/wchan" 2>/dev/null)"
    done
    echo "--- per-thread kernel stack (root only; empty = no stacktrace) ---"
    for t in /proc/$FFPID/task/*; do
        tid=$(basename "$t")
        st=$(cat "$t/stack" 2>/dev/null)
        [ -n "$st" ] && { echo "== tid $tid $(cat "$t/comm")"; printf '%s\n' "$st"; }
    done
    echo "--- per-thread current syscall (nr arg0..arg5 sp pc) ---"
    for t in /proc/$FFPID/task/*; do
        printf '%s %s  %s\n' "$(basename "$t")" "$(cat "$t/comm" 2>/dev/null)" "$(cat "$t/syscall" 2>/dev/null)"
    done
    echo "--- open fds ---"
    ls -l /proc/$FFPID/fd 2>/dev/null
    echo "--- artifact growth over 20s ---"
    a=$(stat -c %s "$OUT" 2>/dev/null || echo 0); sleep 20; b=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
    echo "size $a -> $b  (delta $((b - a)))"
    echo "--- log growth over 20s ---"
    a=$(stat -c %s "$LOG" 2>/dev/null || echo 0); sleep 20; b=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    echo "logsize $a -> $b  (delta $((b - a)))"
    echo "--- last 3 distinct progress records ---"
    tr '\r' '\n' < "$LOG" | grep '^frame=' | uniq | tail -3
    echo "--- NFS mounts / mtab ---"
    cat /proc/mounts | grep -E "nfs|transcoded"
    echo "--- dmesg tail ---"
    dmesg | tail -15
    echo "--- v4l2 devices held ---"
    for p in /proc/[0-9]*; do
        for f in "$p"/fd/*; do
            case "$(readlink "$f" 2>/dev/null)" in /dev/video*) echo "$p $f -> $(readlink "$f")";; esac
        done
    done
} >> "$REPORT" 2>&1

# kill the encoder thread first so /dev/video2 is released, then the wrapper
for c in $(cat /proc/$FFPID/task/$FFPID/children 2>/dev/null); do kill -9 "$c" 2>/dev/null; done
kill -9 "$FFPID" 2>/dev/null
echo "killed $FFPID $(date -u +%H:%M:%SZ)" | tee -a "$REPORT"

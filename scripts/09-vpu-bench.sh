#!/bin/bash
#
# 09-vpu-bench.sh -- measure VPU transcode throughput and concurrency on a CuBox.
#
# This is a DIAGNOSTIC, not part of the deployment flow. It runs ON a CuBox, not
# on the Mac:
#
#     scp scripts/09-vpu-bench.sh cubox-1:/build/
#     ssh cubox-1 '/build/09-vpu-bench.sh'             # matrix + split
#     ssh cubox-1 '/build/09-vpu-bench.sh --matrix'    # 4-cell CPU/VPU matrix
#     ssh cubox-1 '/build/09-vpu-bench.sh --split'     # where the cost goes
#     ssh cubox-1 '/build/09-vpu-bench.sh --deint'     # the REAL library, item 41
#
# It exists because the numbers that decide this fleet's usefulness -- 0.35x
# realtime for one transcode, and the second concurrent VPU transcode failing at
# setup with ENOMEM -- were measured with a harness that lived in /tmp. /tmp is
# tmpfs (docs/08-forensic-lessons.md item 24), so it was destroyed by the first reboot and the
# measurement could not be repeated. Read docs/08-forensic-lessons.md items 39 and 41 before
# changing anything here.
#
# --deint is the suite that answers the question the fleet actually turned on, and
# it is the one to run first. --matrix and --split use a SYNTHETIC PROGRESSIVE
# source, which is why they never showed the deinterlace cost; the recordings are
# all DVB 1080i (ffprobe: field_order=tt), so Jellyfin inserts yadif on every
# playback and that filter is 58% of the total. --deint reproduces Jellyfin's own
# command line against a real recording instead. Its defaults are the exact file
# and offset item 41 was measured with, so the numbers are comparable across runs;
# override DSRC/DSS if that recording is ever deleted.
#
# Four things in this script are load-bearing. Each was learned the hard way, and
# each produces a *plausible* wrong number rather than an error:
#
#   * `timeout -s KILL` around every stream. A VPU decode hang is SILENT -- zero
#     frames, zero errors -- and blocks forever (docs/08-forensic-lessons.md item 35's caveat).
#   * bash's `time` KEYWORD, per stream, in its own subshell. bash's `times`
#     builtin reports 0m0.000s for children on this box even after reaping a
#     known CPU hog.
#   * Per-stream logs in FILES, parsed after the fact. ffmpeg writes progress
#     with \r, so `grep ^frame=` sees one enormous line; and piping over ssh into
#     `tail` yields nothing at all, because tail waits for an EOF that a killed
#     ffmpeg never sends.
#   * rc is reported PER STREAM and never collapsed. A second stream dying at
#     setup is the single most important result this script produces, and an
#     aggregate "realtime" figure hides it completely.
#
# Do NOT `pkill -f ffmpeg` to clean up: that pattern also matches the ffmpeg
# Jellyfin runs for real playback. This script kills only the PIDs it started.
#
# Do NOT add `dmesg -c` anywhere here. It is tempting -- it isolates this run's
# kernel messages -- and it destroys the boot-time `Initialized CODA960` lines
# that 05-verify-boot.sh's VPU check greps for, turning a healthy box into a
# reported failure. Measured 2026-09-22: exactly that made verify report "no
# CODA960 init ... state unclear" against a box whose VPU had encoded 858 frames
# minutes earlier. Filter with `dmesg | grep` instead; never clear.
# (05-verify-boot.sh now falls back to `journalctl -b -k`, which survives a
# clear, but do not rely on that to cover a diagnostic's own damage.)

set -uo pipefail

FF=${FF:-/usr/bin/ffmpeg}
SRC=${SRC:-/mnt/recordings/Futurama/Futurama_2026-09-17_16-55.ts}
SS=${SS:-600}          # seek offset. NOT arbitrary: this source's coda decode has
                       # hung at its 300s mark, silently -- zero frames, zero errors.
                       # docs/08-forensic-lessons.md item 49 then measured the SAME hang from t=0 with
                       # no seek at all, so it is NOT seek-specific: 600 is merely
                       # known-good here, and any offset is suspect.
DUR=${DUR:-30}
CAP=${CAP:-200}        # seconds per stream before SIGKILL
LOGDIR=${LOGDIR:-/build}
# The --deint suite measures the real library rather than a synthetic source, so it
# is pointed at a real recording at the offset Jellyfin itself used. Both are
# overridable, and both are the values docs/08-forensic-lessons.md item 41 was measured with.
DSRC=${DSRC:-/mnt/recordings/Elokuva_ 007 No Time to Die (16)/Elokuva_ 007 No Time to Die (16)_2026-09-17_22-05.ts}
DSS=${DSS:-324}
RUN_MATRIX=0
RUN_SPLIT=0
RUN_DEINT=0

while [ $# -gt 0 ]; do
    case "$1" in
        --matrix) RUN_MATRIX=1 ;;
        --split)  RUN_SPLIT=1 ;;
        --deint)  RUN_DEINT=1 ;;
        # Printed up to the header's own terminator, not by a line count. This one
        # was only one blank line short, so nothing was lost TODAY -- but it is the
        # same range that must be widened whenever the header grows, and the header
        # is where the "do not add dmesg -c" warning lives. See docs/08-forensic-lessons.md item 57.
        -h|--help) awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
[ "$RUN_MATRIX" = 0 ] && [ "$RUN_SPLIT" = 0 ] && [ "$RUN_DEINT" = 0 ] && {
    RUN_MATRIX=1; RUN_SPLIT=1; }

[ -x "$FF" ]   || { echo "no VPU ffmpeg at $FF" >&2; exit 2; }
# Only the synthetic suites need SRC. --deint alone reads DSRC, and requiring the
# Futurama file for a deint-only run would exit 2 before the block that does not
# use it -- an unnecessary dependency on a recording that may have been deleted.
[ "$RUN_MATRIX$RUN_SPLIT" = "00" ] || [ -r "$SRC" ] \
    || { echo "cannot read source: $SRC" >&2; exit 2; }
mkdir -p "$LOGDIR" || exit 2

# ffmpeg reports progress with \r, so normalise before matching.
#
# Prints 0, never nothing, when the log carries no frame count. A stream killed by
# $CAP has none, and on this library that is the EXPECTED result rather than a
# failed run: the VPU-decode rows hang by design (docs/08 item 49), and the prose
# below says so. par() sums these inside $(( )), where an empty value is not "no
# frames" but a syntax error that kills the whole suite -- measured on cubox-1,
# 2026-10-09, where the matrix block died at its first killed stream and the split
# and deint blocks below it never ran at all. one() prints the same value, so the
# zero-frames case now reads as `frames=0` instead of a blank column.
frames() { local n; n=$(tr '\r' '\n' < "$1" 2>/dev/null \
    | sed -n 's/^frame=[ ]*\([0-9][0-9]*\).*/\1/p' | sort -n | tail -1); echo "${n:-0}"; }
# bash's TIMEFORMAT writes "<user> <sys>" as the last line of the stream.
cpusec() { tr '\r' '\n' < "$1" 2>/dev/null \
    | sed -n 's/^\([0-9][0-9]*\.[0-9]*\) \([0-9][0-9]*\.[0-9]*\)$/\1 \2/p' | tail -1; }

cma() { awk '/CmaFree/ {print $2}' /proc/meminfo 2>/dev/null; }

echo "ffmpeg : $FF"
echo "segment: ${DUR}s, cap ${CAP}s/stream"
[ "$RUN_MATRIX$RUN_SPLIT" = "00" ] || echo "source : $SRC  from ${SS}s"
[ "$RUN_DEINT" = 1 ] && echo "deint  : $DSRC  from ${DSS}s"
echo "CmaFree: $(cma) kB of 262144 kB at start"
echo

# ---------------------------------------------------------------- concurrency
# <label> <streams> <ffmpeg-args...>  -- N identical streams, started together.
par() {
    local label="$1" n="$2"; shift 2
    local i t0 t1 wall rt ftot=0 ctot=0 c r rcs=()
    rm -f "$LOGDIR"/par.*.log "$LOGDIR"/par.*.rc
    t0=$(date +%s%N)
    for i in $(seq 1 "$n"); do
        (
            TIMEFORMAT='%3U %3S'
            { time timeout -s KILL "$CAP" "$FF" -hide_banner -nostdin \
                -loglevel info "$@" ; } >/dev/null 2>"$LOGDIR/par.$i.log"
            echo $? > "$LOGDIR/par.$i.rc"
        ) &
    done
    wait
    t1=$(date +%s%N)
    wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f",(b-a)/1e9}')
    for i in $(seq 1 "$n"); do
        ftot=$((ftot + $(frames "$LOGDIR/par.$i.log")))
        rcs+=("$(cat "$LOGDIR/par.$i.rc" 2>/dev/null || echo '?')")
        c=$(cpusec "$LOGDIR/par.$i.log")
        [ -n "$c" ] && ctot=$(awk -v a="$ctot" -v u="$c" \
            'BEGIN{ split(u,x," "); print a + x[1] + x[2] }')
    done
    # realtime is only meaningful if EVERY stream finished. If any was killed or
    # errored, the wall clock describes an incomplete run and dividing by it
    # produces a real-looking aggregate for work that never happened. Report "-"
    # instead -- and note that a stream dying at setup is the single most
    # important result this script produces, so never paper over it.
    local bad=0
    for r in "${rcs[@]}"; do [ "$r" = "0" ] || bad=1; done
    rt="-"
    [ "$bad" = 0 ] && rt=$(awk -v d="$DUR" -v n="$n" -v w="$wall" \
        'BEGIN{ if (w>0) printf "%.2f", (n*d)/w; else print "n/a" }')
    printf '%-38s wall=%7ss  realtime=%-6s frames=%-6s cpu=%-8s rc=[%s]\n' \
        "$label" "$wall" "$rt" "$ftot" \
        "$(awk -v c="$ctot" 'BEGIN{printf "%.1f", c}')" "${rcs[*]}"
}

# ------------------------------------------------------------------- one at a time
one() {
    local label="$1"; shift
    local t0 t1 wall rt rc c
    rm -f "$LOGDIR/one.log" "$LOGDIR/one.rc"
    t0=$(date +%s%N)
    (
        TIMEFORMAT='%3U %3S'
        { time timeout -s KILL "$CAP" "$FF" -hide_banner -nostdin \
            -loglevel info "$@" ; } >/dev/null 2>"$LOGDIR/one.log"
        echo $? > "$LOGDIR/one.rc"
    )
    t1=$(date +%s%N)
    rc=$(cat "$LOGDIR/one.rc" 2>/dev/null || echo '?')
    wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f",(b-a)/1e9}')
    rt=$(awk -v d="$DUR" -v w="$wall" 'BEGIN{ if (w>0) printf "%.2f", d/w; else print "n/a" }')
    c=$(cpusec "$LOGDIR/one.log")
    printf '%-38s wall=%7ss  realtime=%-6s frames=%-6s cpu=%-8s rc=%s\n' \
        "$label" "$wall" "$rt" "$(frames "$LOGDIR/one.log")" "${c:-?}" "$rc"
}

VDEC=(-c:v h264_v4l2m2m -ss "$SS" -t "$DUR" -i "$SRC")
SWIN=(-ss "$SS" -t "$DUR" -i "$SRC")

# The real playback shape: decode, scale to 720p, encode, and map the audio too.
VPU_SESS=("${VDEC[@]}" -map 0:v:0 -map 0:a:0 -c:v h264_v4l2m2m -b:v 3000k \
          -s 1280x720 -c:a aac -b:a 128k -f null -)
CPU_SESS=("${SWIN[@]}" -map 0:v:0 -map 0:a:0 -c:v libx264 -b:v 3000k \
          -s 1280x720 -c:a aac -b:a 128k -f null -)

if [ "$RUN_MATRIX" = 1 ]; then
    echo "=== matrix: 1 vs 2 concurrent sessions, VPU vs CPU ==="
    par "VPU  x1" 1 "${VPU_SESS[@]}"
    par "VPU  x2" 2 "${VPU_SESS[@]}"
    par "x264 x1" 1 "${CPU_SESS[@]}"
    par "x264 x2" 2 "${CPU_SESS[@]}"
    echo
fi

if [ "$RUN_SPLIT" = 1 ]; then
    echo "=== split: where the single-stream cost goes (video only, -an) ==="
    echo "   NOTE: video-only, so NOT comparable with the matrix above, which"
    echo "   maps audio. Compare within a block, never across."
    one "1 VPU decode only"                 "${VDEC[@]}" -map 0:v:0 -an -f null -
    one "2 VPU dec+enc, NO SCALE (1080p out)" "${VDEC[@]}" -map 0:v:0 -an -c:v h264_v4l2m2m -b:v 3000k -f null -
    one "3 VPU dec+enc 720p"                "${VDEC[@]}" -map 0:v:0 -an -c:v h264_v4l2m2m -b:v 3000k -s 1280x720 -f null -
    one "4 VPU dec + x264 veryfast 720p"    "${VDEC[@]}" -map 0:v:0 -an -c:v libx264 -preset veryfast -b:v 3000k -s 1280x720 -f null -
    one "5 sw  dec + x264 veryfast 720p"    "${SWIN[@]}" -map 0:v:0 -an -c:v libx264 -preset veryfast -b:v 3000k -s 1280x720 -f null -
    echo
    echo "   Rows 2 and 3 are the pair that matters: keeping the resolution is"
    echo "   far cheaper than downscaling. See docs/08-forensic-lessons.md item 39."
    echo
fi

if [ "$RUN_DEINT" = 1 ]; then
    echo "=== deint: the REAL library, Jellyfin's own command line (item 41) ==="
    FP="${FF%/*}/ffprobe"
    if [ ! -r "$DSRC" ]; then
        echo "   SKIP: cannot read $DSRC"
        echo "   Override with DSRC=<a real 1080i recording> and re-run."
    else
        echo "   source: $(basename "$(dirname "$DSRC")") at ${DSS}s"
        # field_order is the authority on interlacing. Jellyfin's own IsInterlaced
        # flag is a heuristic over the same data, so confirm rather than trust it
        # -- and note "tt"/"bb" mean interlaced while "progressive" means the
        # deinterlace cost below does not apply to this file at all.
        [ -x "$FP" ] && "$FP" -v error -i "$DSRC" -select_streams v:0 \
            -show_entries stream=field_order,profile,level -of default=nw=1 2>/dev/null | head -4
        echo
        DIN=(-ss "$DSS" -t "$DUR" -f mpegts -i "$DSRC")
        DVIN=(-c:v h264_v4l2m2m -ss "$DSS" -t "$DUR" -f mpegts -i "$DSRC")
        DVENC=(-map 0:v:0 -c:v h264_v4l2m2m -b:v 5101351 -maxrate 5101351 \
               -bufsize 10202702 -level 40 -g 75)
        DAENC=(-map 0:a:0 -c:a aac -b:a 256000 -ac 2)
        DSP='setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709'
        DSC='scale=trunc(min(max(iw\,ih*a)\,min(1920\,1080*a))/64)*64:trunc(min(max(iw/a\,ih)\,min(1920/a\,1080))/2)*2'
        DYAD='yadif=0:-1:0'
        DFMT='format=yuv420p'

        one "A exact Jellyfin chain"    "${DIN[@]}"  "${DVENC[@]}" "${DAENC[@]}" -vf "$DSP,$DYAD,$DSC,$DFMT" -f null -
        one "B  no yadif"               "${DIN[@]}"  "${DVENC[@]}" "${DAENC[@]}" -vf "$DSP,$DSC,$DFMT"      -f null -
        one "C  no scale"               "${DIN[@]}"  "${DVENC[@]}" "${DAENC[@]}" -vf "$DSP,$DYAD,$DFMT"     -f null -
        one "D  no yadif, no scale"     "${DIN[@]}"  "${DVENC[@]}" "${DAENC[@]}" -vf "$DFMT"                -f null -
        one "E  VPU decode + filters"   "${DVIN[@]}" "${DVENC[@]}" "${DAENC[@]}" -vf "$DSP,$DYAD,$DSC,$DFMT" -f null -
        one "F  VPU decode, no filters" "${DVIN[@]}" "${DVENC[@]}" "${DAENC[@]}" -vf "$DFMT"                -f null -
        one "G  video COPY + aac"       "${DIN[@]}" -map 0:v:0 -c:v copy "${DAENC[@]}" -f null -
        echo
        echo "   A is the control and it must match Jellyfin's own logged speed= for"
        echo "   this file -- 0.303x against the server's 0.304x when item 41 was"
        echo "   measured. If it does not, the recording or the build has changed and"
        echo "   the whole comparison is void."
        echo "   B vs A is the deinterlace cost, and it is the number that matters:"
        echo "   202 of 348 CPU-seconds, 58% of the total."
        echo "   C vs A should be NIL. Jellyfin's scale filter is a no-op at 1920x1080;"
        echo "   do not read it as a resize (see item 41, which corrects item 39)."
        echo "   E and F are EXPECTED to hang with zero frames -- the coda decode"
        echo "   hang, docs/08-forensic-lessons.md item 49. rc=137 with frames=0 IS the"
        echo "   result, not a failed run, and it means VPU decode is unavailable"
        echo "   for this content."
        echo "   G is the one that decides the fleet's role: video copied, audio only."
        echo
    fi
fi

echo "CmaFree: $(cma) kB of 262144 kB at end"
echo "=== DONE ==="

#!/bin/bash
#
# 10-probe-offline-transcode.sh -- DIAGNOSTIC. Runs ON a CuBox, not on the Mac.
#
# Settles the two questions the offline (batch) transcode cluster's design
# depends on, before any of it is built:
#
#   1. Does the intended pipeline -- deinterlace + VPU H.264 encode -- complete
#      on REAL 1080i library content, and at what rate?  docs/04 Test 5 measured
#      a 30 s window at 0.30x realtime, but that was reproducing Jellyfin's
#      command. No document in this repo records a successful BATCH run.
#
#   2. Does VPU *decode* work on a whole-file run from t=0?  ANSWERED: NO --
#      item 49. This script's own arm 2 ran the VPU decoder from t=0 with no seek
#      at all and did not finish: rc=137 at the cap, zero frames, no artifact,
#      and 15668 `coda 2040000.vpu: decode failed` kernel lines. So the fault is
#      NOT seek-specific, which is what item 41's variants E and F were read as
#      showing. Position is still not exonerated -- item 49's T1 remuxed the same
#      content at -ss 600 and completed at ~1.6x -- and three variables remain
#      confounded (position, an encoder in the same filter graph, and the box):
#      task #66, not isolated. Software decode is the design's decode path; the
#      VPU does the ENCODE, which is what the fleet exists for.
#
# Writes ONLY to the box's own tmpfs (/build, /tmp). Both are RAM and both are
# discarded at reboot. It changes no configuration, mounts nothing, and touches
# no persistent path. Safe to re-run.
#
# Per item 39, the harness rules that cost real time to learn are respected here:
#   - /usr/bin/time does NOT exist on this rootfs -> ffmpeg's own -benchmark
#     prints utime/stime/rtime, which needs no external binary at all.
#   - every run is wrapped in `timeout -s KILL`; a VPU decode hang is silent and
#     blocks forever. 137 means killed (did not finish), which is a different
#     answer from a low frame count.
#   - ffmpeg writes progress with \r, so a plain grep sees one enormous line.
#     Frame counts come from tr '\r' '\n' | sed.
#   - logs are written to files and read back; piping ffmpeg's output over ssh
#     into tail/tr yields nothing at all.
#
# Item 40: there is deliberately NO `dmesg -c` anywhere in this file. It would
# delete the boot-time `Initialized CODA960` lines that 05-verify-boot.sh grades
# on. Coda lines are read from the journal, which is not cleared.
#
# Usage, from the Mac:
#   scp scripts/10-probe-offline-transcode.sh cubox-1:/build/
#   ssh cubox-1 'chmod +x /build/10-probe-offline-transcode.sh && \
#                nohup /build/10-probe-offline-transcode.sh > /build/probe.log 2>&1 &'
#   ssh cubox-1 'cat /build/probe-results.txt'
#
# Env overrides: SRC, SEG (seconds of source to process), BR (video bitrate).

set -uo pipefail

FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe}"

# A real recording off the Storage-NAS share, already automounted ro on both
# boxes. 1080i25 h264 Main L4.0, field_order=tt, mp2 audio, dvb_teletext subs.
SRC="${SRC:-/mnt/recordings/Futurama/Futurama_2026-09-23_17-25.ts}"

SEG="${SEG:-60}"          # seconds of source per arm
BR="${BR:-8000k}"         # VPU has no CRF; preservation-grade wants a high rate
CAP="${CAP:-900}"         # per-arm kill deadline; item 49 hangs are silent

OUT=/tmp/probe
RESULTS=/build/probe-results.txt
mkdir -p "$OUT"
: > "$RESULTS"

say() { printf '%s\n' "$*" | tee -a "$RESULTS"; }

say "=== probe start $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
say "box      : $(hostname)"
say "ffmpeg   : $FF"
say "source   : $SRC"
say "segment  : ${SEG}s   bitrate: $BR   cap: ${CAP}s"

for f in "$FF" "$FFPROBE"; do
    [ -x "$f" ] || { say "FATAL: $f is not executable"; exit 1; }
done
[ -r "$SRC" ] || { say "FATAL: source not readable: $SRC"; exit 1; }

say ""
say "--- source ---"
"$FFPROBE" -v error -show_entries \
    format=duration,bit_rate:stream=index,codec_name,codec_type,width,height,field_order \
    -of default=noprint_wrappers=1 "$SRC" 2>&1 | tee -a "$RESULTS"

# ---------------------------------------------------------------------------
# probe_one <label> <input-opts...> -- <output-opts...>
#
# Runs one arm, records rc/wall/frames/CPU, then ffprobes the artifact for the
# property that actually decides whether Jellyfin will direct-play it:
# field_order. An output that is still flagged interlaced is worthless here even
# if the encode succeeded, so it is checked, not assumed.
# ---------------------------------------------------------------------------

probe_one() {
    label="$1"; shift
    log="$OUT/$label.log"
    mp4="$OUT/$label.mp4"
    rm -f "$mp4"

    start=$(date +%s)
    # shellcheck disable=SC2086
    timeout -s KILL "$CAP" "$FF" -y -hide_banner -nostdin -benchmark \
        $INPUT_OPTS -i "$SRC" -t "$SEG" \
        -map 0:v:0 -map 0:a:0 \
        $FILTER_OPTS \
        -c:v h264_v4l2m2m -b:v "$BR" -pix_fmt yuv420p \
        -c:a aac -b:a 192k -sn -movflags +faststart \
        "$mp4" > "$log" 2>&1
    rc=$?
    end=$(date +%s)

    frames=$(tr '\r' '\n' < "$log" \
        | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | sort -n | tail -1)
    bench=$(grep -a '^bench:' "$log" | tail -1)
    [ -n "$bench" ] || bench="(no bench line -- ffmpeg did not reach the end)"

    say ""
    say "--- $label ---"
    say "  rc=$rc  wall=$((end-start))s  frames=${frames:-none}"
    say "  $bench"

    if [ "$rc" = "137" ] || [ "$rc" = "124" ]; then
        say "  VERDICT: DID NOT FINISH (killed at the ${CAP}s cap)."
        say "           This is the item 49 signature. Not a low frame count --"
        say "           an absence of a result."
    fi

    if [ -s "$mp4" ]; then
        say "  output: $(stat -c '%s bytes' "$mp4")"
        fo=$("$FFPROBE" -v error -select_streams v:0 \
             -show_entries stream=field_order,codec_name,width,height \
             -of default=noprint_wrappers=1 "$mp4" 2>&1 | tr '\n' ' ')
        say "  ffprobe: $fo"
        case "$fo" in
            *progressive*) say "  field_order=progressive -> direct-playable." ;;
            *tt*|*bb*|*tb*|*bt*) say "  STILL FLAGGED INTERLACED -> Jellyfin would transcode this. FAIL." ;;
            *) say "  field_order not reported; inspect manually." ;;
        esac
        rm -f "$mp4"
    else
        say "  output: NONE (no artifact produced)"
    fi
}

# ---------------------------------------------------------------------------
# Arm 1 -- software decode + yadif + VPU encode.
# The shape docs/04 Test 5 measured at 0.30x (variant A). The known-good
# baseline; this re-measures it from t=0 rather than from a seek offset.
# ---------------------------------------------------------------------------
INPUT_OPTS="" FILTER_OPTS="-vf yadif=0:-1:0"
probe_one arm1_swdec_vpuenc

# ---------------------------------------------------------------------------
# Arm 2 -- VPU decode + yadif + VPU encode.
# Identical except for the decoder, which is the only variable. Two VPU
# contexts, which item 39 measured as fine for a SINGLE stream (four is where
# the CMA allocation fails). If this completes, the cheap decode path is open.
# ---------------------------------------------------------------------------
INPUT_OPTS="-c:v h264_v4l2m2m" FILTER_OPTS="-vf yadif=0:-1:0"
probe_one arm2_vpudec_vpuenc

# ---------------------------------------------------------------------------
# Kernel-side evidence. Read from the journal, never from a cleared ring buffer.
# ---------------------------------------------------------------------------
say ""
say "--- coda / cma kernel messages this boot (journal, not cleared) ---"
journalctl -b -k --no-pager 2>/dev/null \
    | grep -aiE 'coda|cma_alloc|dma alloc' | tail -20 | tee -a "$RESULTS"

say ""
say "=== probe end $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="

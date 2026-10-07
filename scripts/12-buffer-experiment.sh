#!/bin/bash
# 12-buffer-experiment.sh -- DIAGNOSTIC, runs ON a CuBox. Not part of a pass.
#
# Item 52's VPU encoder deadlock, and the one hypothesis left standing: that the
# capture-buffer COUNT is what the EOF drain runs out of. `-num_capture_buffers 16`
# is already in the worker's argv and was measured NOT to prevent the deadlock, so
# the question this answers is whether 32 or 64 does.
#
# WHY A SHORT CUT AND NOT THE REAL FILE. The deadlock fires at source EOF after
# ~92 minutes of work, so one full arm costs the 3h05m cap. The trigger is the EOF
# DRAIN, not a position in the content (item 49 measured that the failure is not
# seek-specific), so a 180 s head cut of the same file should deadlock at its OWN
# EOF in ~9 minutes. ARM 16 IS THE CONTROL: if the cut does not deadlock at 16,
# the cut is not a faithful model and the remaining arms are uninformative, so the
# script stops rather than spending 18 more minutes proving nothing.
#
# The argv is the worker's, byte for byte, from run_transcode() in worker.sh --
# including `-movflags +faststart`, which is what makes a naive progress watchdog
# dangerous. Only -num_capture_buffers varies. No `-t`: a real pass reads to EOF,
# and -t is exactly the mistake item 50 records (the duration argument sized the
# watchdog, not the content).
#
# Usage: 12-buffer-experiment.sh [src] [outdir]
#
# Positional args take precedence, and the ENV FALLBACK IS NESTED rather than a
# plain `"${1:-default}"`. Written the flat way -- which this file did until
# 2026-09-25 -- an `SRC=tail180.ts ./12-buffer-experiment.sh` run SILENTLY IGNORES
# SRC and re-tests the default head cut, while printing a banner that looks like a
# fresh run. Measured: the tail-cut test launched, reported itself, and was
# transcoding cut180.ts. Same defect as the `WORKER=` constant in
# scripts/test-worker.sh, and the same family as item 28's always-true gate: an
# override that is accepted and then discarded is worse than one that is rejected,
# because the run looks like it did what was asked.
set -uo pipefail

FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
SRC="${1:-${SRC:-/mnt/transcoded/_bufexp/cut180.ts}}"
OUT="${2:-${OUT:-/mnt/transcoded/_bufexp}}"
BR="${BR:-4404k}"
AUDIO_BR="${AUDIO_BR:-192k}"
ARMS="${ARMS:-16 32 64}"

# A deadlock is a FROZEN frame counter with the log STILL ADVANCING. A healthy
# +faststart tail freezes the output but goes SILENT, so requiring both halves is
# the only reason this can tell them apart (same discriminator as stall_watch()).
POLL=15
STALL_SAMPLES=20          # 20 x 15 = 300 s, 1.7x the measured faststart window
CAP=$(( 180 * 6 + 300 ))  # the worker's own cap formula, for this 180 s input

host="$(hostname)"
SUM="$OUT/bufexp-$host.summary"

say() { printf '%s\n' "$*" | tee -a "$SUM"; }

# Kill the `timeout`/ffmpeg pair WITHOUT orphaning the encoder: SIGKILL to
# `timeout` does not reap its child, and an ffmpeg left holding /dev/video* would
# make the next arm measure two encodes on one VPU (item 39). Children first.
kill_tree() {
    local t
    for t in $(pgrep -P "$1" 2>/dev/null); do kill -9 "$t" 2>/dev/null; done
    kill -9 "$1" 2>/dev/null
}

[ -s "$SRC" ] || { echo "no such source: $SRC" >&2; exit 2; }

{
    echo "==================================================================="
    echo "buffer experiment on $host, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "src: $SRC  ($(stat -c %s "$SRC") bytes)"
    echo "arms: $ARMS   cap: ${CAP}s per arm"
    echo "==================================================================="
} | tee "$SUM"

for B in $ARMS; do
    log="$OUT/arm$B.log"
    out="$OUT/out$B.mp4"
    rm -f "$out" "$log"

    say ""
    say "--- arm buffers=$B : starting $(date -u +%H:%M:%SZ) ---"
    start=$(date -u +%s)

    timeout -s KILL "$CAP" "$FF" -y -hide_banner -nostdin -benchmark \
        -i "$SRC" -map 0:v:0 -map 0:a \
        -vf yadif=0:-1:0 \
        -c:v h264_v4l2m2m -num_capture_buffers "$B" \
        -b:v "$BR" -pix_fmt yuv420p \
        -c:a aac -b:a "$AUDIO_BR" -sn \
        -f mp4 -movflags +faststart \
        "$out" > "$log" 2>&1 &
    pid=$!

    # Watchdog. Samples the frame counter and the log's mtime together.
    #
    # TWO DEFECTS WERE FOUND HERE ON 2026-09-25, by running 14 and reading its
    # report against the process table -- this block came from the same shape and
    # had both. `pid=$!` is the `timeout` WRAPPER, not ffmpeg (its child), so the
    # state/thread dump described a one-thread process waiting in sigsuspend and
    # item 52's discriminator (which thread parks: enc0:0:h264_v4l in poll()/
    # syscall 168, the rest on futex/240) was invisible. And a detected DEADLOCK
    # only broke the loop, falling through to `wait "$pid"` -- which blocks until
    # the CAP, so the detection saved nothing. Resolve the child, and kill it.
    n=0; prev_frame=""; prev_mtime=""; verdict=""; pidwarned=""
    while kill -0 "$pid" 2>/dev/null; do
        sleep "$POLL"
        kill -0 "$pid" 2>/dev/null || break
        # The fallback ANNOUNCES ITSELF. Silently substituting the wrapper is how
        # this reported `rss 744 kB` and one `sigsuspend` thread for a job whose
        # real RSS was 136,120 kB across 8 threads (item 56's family).
        ffpid="$(pgrep -P "$pid" -x ffmpeg 2>/dev/null | head -1)"
        if [ -z "$ffpid" ]; then
            ffpid="$pid"
            if [ -z "$pidwarned" ]; then
                say "  WARNING: cannot resolve ffmpeg under wrapper $pid; samples"
                say "  below describe the WRAPPER, not the encoder."
                pidwarned=1
            fi
        fi
        frame="$(tail -c 4096 "$log" 2>/dev/null | tr '\r' '\n' \
                 | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | tail -1)"
        mtime="$(stat -c %Y "$log" 2>/dev/null)"
        if [ -n "$frame" ] && [ "$frame" = "$prev_frame" ] && [ "$mtime" != "$prev_mtime" ]; then
            n=$(( n + 1 ))
        else
            n=0
        fi
        prev_frame="$frame"; prev_mtime="$mtime"
        [ "$n" -ge "$STALL_SAMPLES" ] || continue
        verdict="DEADLOCK"
        say "  frame $frame frozen for $(( STALL_SAMPLES * POLL ))s with the log still advancing"
        say "  process state: $(ps -o stat=,wchan= -p "$ffpid" 2>/dev/null)"
        # The thread that parks, and what every other thread is behind.
        for t in /proc/$ffpid/task/*; do
            [ -r "$t/comm" ] || continue
            say "    tid $(basename "$t") $(cat "$t/comm" 2>/dev/null) \
wchan=$(cat "$t/wchan" 2>/dev/null) syscall=$(awk '{print $1}' "$t/syscall" 2>/dev/null)"
        done
        kill_tree "$ffpid"
        [ "$ffpid" = "$pid" ] || kill -9 "$pid" 2>/dev/null
        break
    done

    wait "$pid"; rc=$?
    secs=$(( $(date -u +%s) - start ))

    # The drain signature, straight from the driver's own message.
    drain="$(tr '\r' '\n' < "$log" | grep -ac 'All capture buffers returned to userspace')"
    lastframe="$(tr '\r' '\n' < "$log" | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | tail -1)"

    if [ -z "$verdict" ]; then
        case "$rc" in
            0)   [ -s "$out" ] && verdict="COMPLETED" || verdict="RC0-NO-ARTIFACT" ;;
            137) verdict="KILLED-AT-CAP" ;;
            *)   verdict="RC$rc" ;;
        esac
    fi

    say "  arm buffers=$B : $verdict  rc=$rc  ${secs}s  lastframe=${lastframe:-none}  drain-msgs=$drain"
    say "  artifact: $(stat -c %s "$out" 2>/dev/null || echo none) bytes"
    say "  log tail: $(tr '\r' '\n' < "$log" | grep -av '^$' | tail -2 | tr '\n' ' | ')"

    # CONTROL: arm 16 completing means the cut does not model the deadlock, so
    # the higher arms cannot answer the question. Stop and say so.
    if [ "$B" = "16" ] && [ "$verdict" = "COMPLETED" ]; then
        say ""
        say "STOPPING: the 180s cut COMPLETED at the worker's own 16 buffers, so it"
        say "does NOT reproduce item 52. The cut is not a faithful model of the"
        say "full-length source and arms 32/64 on it would prove nothing. The"
        say "experiment must run against a full-length file instead."
        break
    fi
done

say ""
say "=== done $(date -u +%H:%M:%SZ) ==="

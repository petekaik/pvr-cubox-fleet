#!/bin/bash
# 14-fulllength-experiment.sh -- DIAGNOSTIC, runs ON a CuBox. Not part of a pass.
#
# Item 52's VPU encoder deadlock, on a FULL-LENGTH source. This is the experiment
# scripts/12 could not run.
#
# WHY 12 WAS NOT ENOUGH. 12 drove the arms against a 180 s cut of a deadlocking
# file, on the theory that the trigger is the EOF drain rather than a position in
# the content. Both cuts -- a 180 s HEAD cut and a 180 s TAIL cut ending at the
# true end of the recording -- COMPLETED at the worker's own 16 buffers. The tail
# cut even carried corruption in its final frames (one at 4467 of 4477) and a
# drain warning, and still finished. So the cut does not reproduce item 52 at
# all, and arms 32/64 on it would have measured nothing. 12 detected that
# correctly and stopped; the conclusion is that the experiment must run against a
# real full-length source, which is this script.
#
# THE GATE, AND WHY ARM 16 RUNS FIRST. The deadlock fires at source EOF after
# ~92 minutes. If arm 16 does not reproduce it HERE, under today's conditions,
# then any higher arm "completing" proves nothing -- it would be measuring the
# absence of the failure, not the effect of the buffer count. So the first arm is
# the worker's own configuration and the run STOPS unless it reproduces. That is
# ~97 minutes to buy the right to interpret the rest.
#
# ARM SPECS. `ARMS` is a space-separated list of `<buffers>[:nofs]`. The optional
# `:nofs` drops `-movflags +faststart` -- the moov rewrite is the only thing that
# makes the MUXER apply backpressure at drain, and the muxer is the other end of
# the poll() that parks. `16:nofs` is therefore the direct test of whether the
# deadlock is the encoder or the muxer, and it is cheap to include.
#
# CMA WAS EXPECTED TO BE THE HARD CEILING, AND THAT EXPECTATION WAS WRONG --
# recorded here because the wrong prediction is the useful part. The reasoning
# was: CmaTotal is 256 MB (262144 kB), a 1080p NV12 capture buffer is ~3.1 MB,
# so 64 buffers is ~200 MB of the pool and an arm might fail to ALLOCATE rather
# than fail to drain. Measured on cubox-1, 2026-09-25:
#
#   arm 16, during the run        CmaFree   12 kB   (flat over 1005 frames)
#   arm 64, during the run        CmaFree    8 kB   and ENCODING NORMALLY
#
# So arm 64 allocates fine, and the pool size barely moves the CMA footprint --
# a single job saturates ~260 MB of the 262 MB pool at EITHER size, so the
# CAPTURE BUFFERS are not what is spending it. CMA is therefore not the reason
# to prefer 16 over 64, and any future "64 will not fit" claim has to explain
# these two numbers first. Both CMA and the process RSS are still sampled per
# arm, because a failure at 64 must never be readable as "the pool was never
# usable" when it might have been "more buffers do not help".
#
# Usage: 14-fulllength-experiment.sh [src] [outdir]
#
# The ENV FALLBACK IS NESTED, not a flat `"${1:-default}"`. Written flat -- as 12
# was until 2026-09-25 -- an `SRC=x ./14-...` run silently ignores SRC and tests
# the default source while printing a banner that looks like a fresh run.
set -uo pipefail

FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe}"
SRC="${1:-${SRC:-/mnt/recordings/Futurama/Futurama_2026-09-19_10-30.ts}}"
OUT="${2:-${OUT:-/mnt/transcoded/_bufexp}}"
BR="${BR:-4392k}"
AUDIO_BR="${AUDIO_BR:-192k}"
ARMS="${ARMS:-16 64}"

# A deadlock is a FROZEN frame counter with the log STILL ADVANCING. A healthy
# +faststart tail freezes the output but goes SILENT, so requiring both halves is
# the only thing that separates them (same discriminator as stall_watch(), and
# the same constants: 20 x 15 = 300 s).
POLL=15
STALL_SAMPLES=20

host="$(hostname)"
SUM="$OUT/bufexp-full-$host.summary"
[ -d "$OUT" ] || mkdir -p "$OUT"

say() { printf '%s\n' "$*" | tee -a "$SUM"; }

[ -s "$SRC" ] || { echo "no such source: $SRC" >&2; exit 2; }

# Cap from the source's OWN duration, by the worker's formula, so the arms are
# bounded the way a real pass is bounded.
dur="$("$FFPROBE" -v error -show_entries format=duration -of default=nw=1:nk=1 "$SRC" 2>/dev/null)"
case "$dur" in ''|*[!0-9.]*) echo "no duration for $SRC" >&2; exit 2 ;; esac
secs="${dur%.*}"
CAP=$(( secs * 6 + 300 ))

cma() { awk '/^CmaFree/ {print $2}' /proc/meminfo 2>/dev/null; }

# Kill the `timeout`/ffmpeg pair WITHOUT orphaning the encoder. SIGKILL to
# `timeout` does not reap its child -- the ffmpeg is reparented to init and keeps
# /dev/video*, so the next arm would measure two encodes contending for one VPU
# (item 39 measured exactly one 1080p stream works). Children first, then the
# argument: correct whether the argument is the wrapper or the encoder itself.
kill_tree() {
    local t
    for t in $(pgrep -P "$1" 2>/dev/null); do kill -9 "$t" 2>/dev/null; done
    kill -9 "$1" 2>/dev/null
}

{
    echo "==================================================================="
    echo "FULL-LENGTH buffer experiment on $host, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "src: $SRC"
    echo "     $(stat -c %s "$SRC") bytes, ${dur}s"
    echo "arms: $ARMS   cap: ${CAP}s per arm   CmaFree at start: $(cma) kB"
    echo "==================================================================="
} | tee "$SUM"

first=1
for spec in $ARMS; do
    B="${spec%%:*}"
    case "$B" in ''|*[!0-9]*) say "bad arm spec: $spec"; continue ;; esac
    # FSTAG is carried EXPLICITLY. An empty array is still "set", so the obvious
    # `${MOV:+fs}` is true for BOTH cases and would give the +faststart and
    # no-faststart arms the same filename -- the second silently overwriting the
    # first, which is the flat-default defect again in a different costume.
    case "$spec" in *:nofs) FSTAG="nofs"; MOV=() ;; *) FSTAG="fs"; MOV=(-movflags +faststart) ;; esac

    log="$OUT/full-$B-$FSTAG.log"
    out="$OUT/full-$B-$FSTAG.mp4"
    rm -f "$out" "$log"

    say ""
    say "--- arm buffers=$B ($FSTAG) : starting $(date -u +%H:%M:%SZ) — CmaFree $(cma) kB ---"
    start=$(date -u +%s)
    peak_rss=0

    timeout -s KILL "$CAP" "$FF" -y -hide_banner -nostdin -benchmark \
        -i "$SRC" -map 0:v:0 -map 0:a \
        -vf yadif=0:-1:0 \
        -c:v h264_v4l2m2m -num_capture_buffers "$B" \
        -b:v "$BR" -pix_fmt yuv420p \
        -c:a aac -b:a "$AUDIO_BR" -sn \
        -f mp4 "${MOV[@]}" \
        "$out" > "$log" 2>&1 &
    pid=$!

    # Watchdog. Samples the frame counter and the log's mtime together, and the
    # buffer pool's real cost alongside them.
    #
    # THE PID THAT MATTERS IS NOT `$!`. `timeout -s KILL` is what gets
    # backgrounded, so `pid=$!` is the WRAPPER and ffmpeg is its CHILD. Measured
    # on cubox-1, 2026-09-25, the first version of this block reported
    #
    #     tid 16339 timeout sigsuspend      <- ONE thread
    #     peak rss 744 kB                   <- not an encoder's RSS
    #
    # because it was describing the wrapper, which does nothing but wait. Item
    # 52's entire discriminator -- WHICH thread parks, `enc0:0:h264_v4l` in
    # poll()/syscall 168 with the rest on futex/syscall 240 -- is invisible that
    # way, and 744 kB is absurd on its face. Resolve the child; fall back to the
    # wrapper only so the loop still ends.
    #
    # AND IT MUST KILL. The first version set verdict, broke the loop and fell
    # through to `wait "$pid"`, which blocks until the CAP -- so a detected
    # deadlock still cost the full 11100 s. Measured: arm 16 sat from 20:44 to
    # 22:33 and ended only when the wrapper's own timeout fired, which is the
    # exact waste stall_watch() exists to prevent. Same family as item 56: a
    # check that reports a verdict and then does not act on it.
    n=0; prev_frame=""; prev_mtime=""; verdict=""; cma_min=""; pidwarned=""
    while kill -0 "$pid" 2>/dev/null; do
        sleep "$POLL"
        kill -0 "$pid" 2>/dev/null || break
        # THE FALLBACK MUST ANNOUNCE ITSELF. `[ -n "$ffpid" ] || ffpid="$pid"` --
        # which this was -- fails silently, and the run then reports the wrapper's
        # RSS and the wrapper's single thread as if they were the encoder's. That
        # is not hypothetical: arm 16 of this script printed `rss 744 kB` and one
        # `sigsuspend` thread for a process whose real RSS was 136,120 kB across 8
        # threads, and the fix was found only by dumping the process table by
        # hand. Item 56's family: a check that reports a verdict it cannot support.
        ffpid="$(pgrep -P "$pid" -x ffmpeg 2>/dev/null | head -1)"
        if [ -z "$ffpid" ]; then
            ffpid="$pid"
            if [ -z "$pidwarned" ]; then
                say "  WARNING: cannot resolve ffmpeg under wrapper $pid."
                say "  Samples below describe the WRAPPER, not the encoder, and item"
                say "  52's discriminator (which thread parks) is NOT available."
                pidwarned=1
            fi
        fi
        r="$(ps -o rss= -p "$ffpid" 2>/dev/null | tr -d ' ')"
        case "$r" in ''|*[!0-9]*) ;; *) [ "$r" -gt "$peak_rss" ] && peak_rss="$r" ;; esac
        c="$(cma)"; case "$c" in ''|*[!0-9]*) ;; *)
            [ -z "$cma_min" ] && cma_min="$c"
            [ "$c" -lt "$cma_min" ] && cma_min="$c" ;; esac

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
        say "  CmaFree now $(cma) kB   peak rss ${peak_rss} kB (ffmpeg pid $ffpid)"
        say "  process state: $(ps -o stat=,wchan= -p "$ffpid" 2>/dev/null)"
        # The thread that parks, and what every other thread is behind. syscall
        # 168 is poll and 240 is futex on ARM (item 52).
        for t in /proc/$ffpid/task/*; do
            [ -r "$t/comm" ] || continue
            say "    tid $(basename "$t") $(cat "$t/comm" 2>/dev/null) \
wchan=$(cat "$t/wchan" 2>/dev/null) syscall=$(awk '{print $1}' "$t/syscall" 2>/dev/null)"
        done
        # KILL, and kill the pair -- see kill_tree(). The first version of this
        # block only broke the loop and fell through to `wait "$pid"`, which blocks
        # until the wrapper's own cap: arm 16 was correctly diagnosed at ~21:04Z
        # and still sat until 22:02:01Z, when it was killed by hand. 9199 s of an
        # 11100 s cap spent on a job whose verdict was already known.
        kill_tree "$ffpid"
        [ "$ffpid" = "$pid" ] || kill -9 "$pid" 2>/dev/null
        break
    done

    wait "$pid"; rc=$?
    secs_run=$(( $(date -u +%s) - start ))

    # The drain signature, straight from the driver's own message, plus the
    # corrupt-frame count so the two classes of full-length file stay comparable.
    drain="$(tr '\r' '\n' < "$log" | grep -ac 'All capture buffers returned to userspace')"
    lastframe="$(tr '\r' '\n' < "$log" | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | tail -1)"
    corrupt="$(grep -ac 'corrupt decoded frame' "$log")"

    if [ -z "$verdict" ]; then
        case "$rc" in
            0)   [ -s "$out" ] && verdict="COMPLETED" || verdict="RC0-NO-ARTIFACT" ;;
            137) verdict="KILLED-AT-CAP" ;;
            *)   verdict="RC$rc" ;;
        esac
    fi

    say "  arm buffers=$B ($FSTAG) : $verdict  rc=$rc  ${secs_run}s"
    say "    lastframe=${lastframe:-none}  drain-msgs=$drain  corrupt=$corrupt"
    say "    artifact: $(stat -c %s "$out" 2>/dev/null || echo none) bytes"
    say "    peak rss ${peak_rss} kB   CmaFree min ${cma_min:-?} kB (now $(cma) kB; CmaTotal $(awk '/^CmaTotal/{print $2}' /proc/meminfo) kB)"
    say "    log tail: $(tr '\r' '\n' < "$log" | grep -av '^$' | tail -2 | tr '\n' ' | ')"

    # THE GATE. The first arm is the worker's own configuration. If it completes,
    # item 52 is not reproducing under today's conditions and no higher arm can
    # be read as evidence about the buffer count, so stop and say exactly that.
    if [ "$first" = "1" ] && [ "$verdict" != "DEADLOCK" ]; then
        say ""
        say "STOPPING: the first arm ($B buffers) returned $verdict, i.e. item 52 did"
        say "NOT reproduce on this full-length source today. A higher arm completing"
        say "would then prove nothing -- it would show only that the failure was"
        say "absent, not that the buffer count removed it. Do not read the remaining"
        say "arms as evidence; re-run when the deadlock is reproducing again."
        break
    fi
    first=0
done

say ""
say "=== done $(date -u +%H:%M:%SZ) — CmaFree $(cma) kB ==="

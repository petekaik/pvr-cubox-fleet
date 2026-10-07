#!/bin/bash
# 13-corruption-survey.sh -- DIAGNOSTIC, runs ON a CuBox. Measures the INPUT only.
#
# IS INPUT CORRUPTION WHAT TRIGGERS item 52's encoder deadlock? Raised by the
# operator 2026-09-25: the DVB-T stick on Storage-NAS runs a driver hacked to work
# under QTS (the shipped kernel has no DVB drivers; these were built from the
# actual kernel source), the SECOND TUNER is currently refusing to record at all,
# and recordings from this stick have probably been garbled before. A garbled
# recording is therefore a live candidate for what the VPU chokes on.
#
# WHAT IS ALREADY MEASURED, and why this script exists rather than a guess:
#
#   - Every deadlocking file's attempt log carries `corrupt decoded frame`, 213-259
#     of them, spread across the whole file with peaks in the FIRST and LAST
#     deciles.
#   - Their containers are INTACT: `Continuity check failed` is 0 and
#     `Packet corrupt` is 0-2. So the TS packets are not being dropped -- the
#     damage is inside the H.264 payload. That is a bit-error signature, which is
#     what a marginal tuner or a mis-built driver would produce, and it is NOT
#     what a network/disk problem produces.
#   - A 180 s HEAD cut of a deadlocking file decoded with 38 corrupt frames AND
#     TRANSCODED TO COMPLETION. So corruption ALONE is not sufficient, and any
#     claim that "garbled input breaks the VPU" has to explain that file.
#
# That last point is the reason for the comparison this script makes: corruption
# has to be measured on files that SUCCEED as well as files that DEADLOCK. If the
# successfully-transcoded sources carry a similar error rate, corruption is not
# the discriminator and the deadlock is about something else. If they are clean,
# corruption is back on the table with the head-cut result as the unexplained one.
#
# WHY SAMPLED AND NOT A FULL DECODE. A full software decode of a 30-minute 1080p
# file on a 1 GHz Cortex-A9 is ~20 minutes per file. The question needs a RATE,
# not a census, and evenly-spaced windows measure that. Windows are reported
# individually so a file that is damaged in ONE region shows it, rather than
# having it averaged into a comfortable-looking total.
#
# Usage: 13-corruption-survey.sh [file ...]
#        (no arguments = every /mnt/recordings/Futurama/*.ts, each labelled with
#         whether a transcoded output exists for it)
set -uo pipefail

FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe}"
WIN="${WIN:-30}"        # seconds per sample window
NWIN="${NWIN:-6}"       # windows per file
THREADS="${THREADS:-2}" # polite: this box may be transcoding
SRCDIR="${SRCDIR:-/mnt/recordings/Futurama}"
OUTDIR="${OUTDIR:-/mnt/transcoded/Futurama}"

if [ "$#" -gt 0 ]; then
    FILES=("$@")
else
    FILES=("$SRCDIR"/*.ts)
fi

printf '%-34s %-8s %8s %8s %8s\n' FILE CLASS WINDOW ERRORS DRAIN
printf '%s\n' "--------------------------------------------------------------------------------"

for src in "${FILES[@]}"; do
    [ -s "$src" ] || { printf '%-34s %s\n' "$(basename "$src")" "MISSING"; continue; }
    base="$(basename "$src" .ts)"

    # The class is DERIVED, not asserted: an output tree file of the same name is
    # what "this source transcoded" means to the worker, so it is what it means
    # here too. No hand-maintained list to go stale.
    if [ -s "$OUTDIR/$base.mp4" ]; then cls="DONE"; else cls="NO-OUT"; fi

    dur="$("$FFPROBE" -v error -show_entries format=duration -of default=nw=1:nk=1 "$src" 2>/dev/null)"
    case "$dur" in ''|*[!0-9.]*) printf '%-34s %-8s %s\n' "$base" "$cls" "no duration"; continue ;; esac

    total_e=0; total_d=0; winline=""
    for i in $(seq 0 $(( NWIN - 1 ))); do
        # Offset by a second so a window never sits exactly on the file's first
        # frame, where a decoder has nothing yet to reference.
        ss="$(awk -v d="$dur" -v i="$i" -v n="$NWIN" 'BEGIN{ printf "%.2f", (d/n)*i + 1 }')"
        log="/tmp/corrupt.$base.$i.log"
        "$FF" -hide_banner -nostdin -threads "$THREADS" -v error \
              -ss "$ss" -t "$WIN" -i "$src" -f null - > "$log" 2>&1
        e="$(grep -ac 'corrupt decoded frame' "$log")"
        d="$(grep -ac 'All capture buffers returned to userspace' "$log")"
        total_e=$(( total_e + e )); total_d=$(( total_d + d ))
        winline="$winline $(printf '%3d' "$e")"
        rm -f "$log"
    done

    # Per-window counts, then the total. A single fat window in an otherwise clean
    # file is the shape that would point at one damaged region rather than a
    # uniformly bad recording.
    printf '%-34s %-8s %8s %8d %8d   [%s ]\n' "$base" "$cls" "$(( WIN * NWIN ))s" "$total_e" "$total_d" "$winline"
done

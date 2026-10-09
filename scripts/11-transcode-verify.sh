#!/bin/bash
# 11-transcode-verify.sh
# Fleet coverage for the offline transcode cluster: is every recording either
# DONE, or owned by exactly one box?
#
# Usage: ./scripts/11-transcode-verify.sh [options] [cubox-id ...]
#
#   (no cubox-id)   every configured device
#   --audio N       sample N done pairs for a source-vs-output audio stream-count
#                   comparison (default 20; 0 disables)
#   --strict        treat dup(a,b) as a failure rather than a warning
#   --help
#
# Exits 0 all answered and covered; 1 a real problem (a GAP, an unmounted path,
# or dup with --strict); 2 the question could not be fully answered. 1 and 2 are
# deliberately distinct -- item 44's rule that "no" and "I could not find out"
# must not share a branch, applied to the whole run rather than to one check.
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS, and it is not "count the files".
#
# The shard is a work-distribution HINT: each box claims files by
# md5(relpath) % TOTAL == its own index. A mis-set TOTAL -- or the right TOTAL on
# the wrong box, or TOTAL raised on cubox-2 before cubox-1 -- can leave a whole
# residue class owned by NOBODY. Both boxes then look healthy and busy, and that
# class is never transcoded. Nothing on either box can see it, because each box
# only ever asks "is this file mine?", and for those files the honest answer on
# both is "no".
#
# So the four answers this reports are:
#
#   done                  the output exists and passes the size floor
#   pending(owner)        not done, and exactly one box claims it
#   dup(a, b)             not done, and more than one box claims it
#   GAP(nobody)           not done, and NO box claims it      <-- HARD ERROR
#
# Two answers would not do. "done 9 / not done 4" reads identically whether those
# four are queued, exhausted, or owned by nobody -- and the last is the state this
# script exists to catch. It is the same defect as the always-true gates of items
# 8/26/28: a report that cannot express the question.
#
# And "no GAP" is itself only meaningful if EVERY source reached some bucket. A
# classifier that dropped files would report the dropped ones nowhere, print a
# smaller sum across the buckets, report no GAP, and read as healthy -- the
# always-true gate one layer down, in the check whose whole job is to not be one.
# So the classification is ASSERTED to partition the source list, right after the
# counts are parsed, and the report is abandoned (exit 2) if it does not. The
# identity is:
#
#   total = done + pending + exhausted + recent + unknown + dup + gap + lag
#
# This is the second half of the Phase A acceptance gate. The first half lives in
# the worker's own pass record -- sources = mine + notmine, and mine = done +
# skipped + deferred + jobs + failed + would -- and the two are NOT the same
# equation, so neither can be derived from the other. See the assertion site for
# the three differences, because conflating them is the obvious mistake.
#
# ---------------------------------------------------------------------------
# THE MOUNT ASSERTIONS COME FIRST, and that is the crux for a reason.
#
# An unmounted OUTPUT root lists as zero files, which reads identically to
# "nothing done yet" -- so the report would say 0 done, N pending, no gap, and the
# operator would conclude the fleet had simply not started. An unmounted SOURCE
# root is the same fault with the sign flipped and it is WORSE: zero sources reads
# as "nothing to do", i.e. as a PASS. An unmounted /mnt/state is the third: the
# claim manifests vanish, which reads as "nobody claims anything" -- a fleet-wide
# false GAP on a healthy fleet, which is the failure mode that gets a gate ignored
# inside a week.
#
# None of those three is a coverage number; each is the ABSENCE of one. So when a
# mount is missing this script refuses to print a coverage table at all and says
# which path is missing. It does not print zeros.
#
# The refusal is scoped to boxes that answered: a box that is simply switched off
# makes the run incomplete (exit 2), not uncovered (exit 1), and does not suppress
# the table for the box that is up.
#
# ---------------------------------------------------------------------------
# OWNERSHIP IS COMPUTED HERE; THE MANIFESTS ARE CORROBORATION.
#
# `claim-<host>.txt` is rewritten every pass and records what actually ran. But it
# describes the LAST pass, so a box that is down, or whose pass aborted early,
# leaves a manifest that under-claims -- and a file nobody claimed because the
# claiming box is switched off must NOT be reported as a GAP.
#
# So ownership is recomputed from each box's own (TOTAL, MY_INDEX), read live off
# the box in the same round trip that reads its mount state, with the residue
# value computed in a shell running on that box. The manifests are then compared
# against it and any disagreement is named `manifest lag` -- not a gap; the next
# pass fixes it.
#
# A box that cannot be reached makes the arithmetic INCOMPLETE, and an incomplete
# arithmetic must not manufacture a GAP. The fallback is that box's config on the
# Backup-NAS state export, with its provenance printed, because an unlabelled
# number from a one-pass-stale source is worse than a labelled one. If that fails
# too, the affected files are reported as `unknown` and NEVER as a GAP.
#
# ---------------------------------------------------------------------------
# Tool paths are absolute, and that is not style. In the environment this runs
# from, `grep` and `find` are SHELL FUNCTIONS, and a function that silently
# returns nothing is indistinguishable from "no match" -- which is how item 48 got
# a 12x error and item 8 shipped a TFTP root with no device tree in it.
# /usr/bin/... cannot be shadowed by a function.

set -uo pipefail
# Deliberately NOT `set -e`: findings are collected and reported, and a fleet with
# one box down is exactly the case this exists to describe.

GREP=/usr/bin/grep
AWK=/usr/bin/awk
SED=/usr/bin/sed
SORT=/usr/bin/sort
HEAD=/usr/bin/head
MKTEMP=/usr/bin/mktemp
SSH=/usr/bin/ssh

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER      "the SSH user on the NASes"
# NAS-side filesystem path over SSH -- the FULL form, correctly spelled. Only the
# NFS export path takes Backup-NAS's short form (item 20).
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"
SRC_ROOT="${SRC_ROOT:-/mnt/recordings}"
AUDIO_SAMPLE="${AUDIO_SAMPLE:-20}"
STRICT=0

# Both deadlines, as in 05-verify-boot.sh: ConnectTimeout bounds the HANDSHAKE
# only, and a session that stalls after ESTABLISHED makes ssh wait forever. The
# watchdog is the only thing that bounds that.
SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o BatchMode=yes
          -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
REMOTE_MAX="${REMOTE_MAX:-60}"

# cubox-id -> address. Role name is the stable handle, address is a .env
# parameter; keep in step with 02, 04, 05, 07, 08 and 16.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

# The worker derives its index from the hostname, so this mirrors it exactly.
index_for() {
    local n="${1#cubox-}"
    case "$n" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo $(( n - 1 )) ;;
    esac
}

# ping -W is MILLISECONDS on macOS and SECONDS on Linux; getting it wrong makes a
# healthy box report as down.
ping_once() {
    case "$(uname -s)" in
        Darwin) ping -c 1 -W 1500 "$1" >/dev/null 2>&1 ;;
        *)      ping -c 1 -W 2    "$1" >/dev/null 2>&1 ;;
    esac
}

# `grep -c` prints 0 and EXITS 1 on an empty file, so a bare `$(... || echo 0)`
# would yield "0\n0". The status is swallowed here and only stdout is captured.
count_lines() { $GREP -c . "$1" 2>/dev/null || true; }
count_class() { $GREP -c "^$1|" "$T/class" 2>/dev/null || true; }

# One <file> <key> reader, defined once, LAST match wins -- the facts file is
# appended to by the NAS fallback, so a value it supplied is the one that counts.
# ONE SIMPLE PATTERN PER READ, which is the discipline the NAS side forced on this
# project after a compound grep reported a present key as absent (item 8).
fv() {
    $AWK -F'=' -v k="$2" '
        $1 == k { v = substr($0, index($0, "=") + 1) }
        END     { print (v == "" ? "" : v) }
    ' "$1" 2>/dev/null
}

T="$($MKTEMP -d /tmp/tverify.XXXXXX)" || exit 2
trap 'rm -rf "$T"' EXIT

FAILURES=0
UNKNOWNS=0
GAPS=0
DUPS=0
AUD_BAD=0
NOCOVERAGE=0
NOCOVERAGE_WHY=""

say()     { printf '%s\n' "$*"; }
head2()   { printf '\n=== %s\n' "$*"; }
bad()     { FAILURES=$((FAILURES + 1)); printf '  [FAIL] %s\n' "$*"; }
warn()    { printf '  [WARN] %s\n' "$*"; }
info()    { printf '  [info] %s\n' "$*"; }
unknown() { UNKNOWNS=$((UNKNOWNS + 1)); printf '  [????] %s\n' "$*"; }
nocoverage() {
    NOCOVERAGE=1
    [ -n "$NOCOVERAGE_WHY" ] || NOCOVERAGE_WHY="$1"
}

usage() {
    cat <<'USAGE'
Usage: ./scripts/11-transcode-verify.sh [options] [cubox-id ...]

  (no cubox-id)   every configured device
  --audio N       sample N done pairs for a source-vs-output audio stream-count
                  comparison (default 20; 0 disables)
  --strict        treat dup(a,b) as a failure rather than a warning
  --help

Reports every source as done / pending(owner) / dup(a,b) / GAP(nobody).
Exit 0 fully covered; 1 a real problem; 2 could not be fully answered.
USAGE
    exit 0
}

# ---------------------------------------------------------------------------
# ssh with a client-side deadline, in one shape.
#
# stdout goes to a FILE and the status is returned separately. That matters more
# than it looks: `x="$(remote ...)"` under a stalled session produces NO OUTPUT,
# and the caller then reads that emptiness as the value -- so a hang becomes a LIE
# as well as a hang. Item 46 found exactly that on the two ExecStop reads in 05.
#
# The remote body arrives on STDIN with values as positional parameters -- the
# `run_remote` shape 02-prepare-pxe.sh already uses. That is what makes a snippet
# carrying a path safe without quoting it into a command line, and these paths can
# contain spaces.
# ---------------------------------------------------------------------------
# remote_run <ip> <localscript> <outfile> <arg>...
#
# THE SCRIPT ITSELF IS STDIN (`bash -s`), so a remote snippet CANNOT read stdin
# and nothing else can be sent that way. Anything the snippet needs travels as an
# ARGUMENT.
#
# There was a fourth parameter here until 2026-09-26 -- `<stdinfile|->` -- and it
# was SILENTLY IGNORED: it was set to /dev/null for `-` and otherwise never read.
# The audio comparison passed its rel list through it, so the list never reached
# the box, the sampler's `while read` consumed the tail of its own script instead,
# its loop ran zero times, and the empty result was reported as "every sampled
# pair kept its audio stream count". A parameter that is accepted and dropped is
# the same defect as a check that cannot fail (items 26/28); the fix is to remove
# it, not to document it.
#
# Rels contain spaces, so callers pass ONE ARGUMENT PER REL and the snippet
# iterates "$@" -- each element arrives whole, where a single space-joined string
# would be split (item 51). THAT RULE IS NOT THE PROTECTION IT READS AS, and
# remote_cmd() below is what actually provides it.
#
# `ssh host CMD a b c` does not exec with argv: it joins the words with spaces
# and hands ONE STRING to the remote shell, which re-splits it AND REPARSES IT AS
# SHELL SYNTAX. So one-argument-per-rel is true locally and false on the wire,
# and a rel holding a metacharacter is parsed as syntax instead of passed as a
# path. Measured 2026-10-09, the first time it bit -- and it bit only because a
# transcode SUCCEEDED:
#
#   * every one of the twelve rels then in the done set is metacharacter-free, so
#     the comparison had always worked and this was invisible;
#   * publishing `Dinofarmi-(S)/Dinofarmi-(S)_-_Pieni-villikko.-Dinof.ts` added
#     the first rel containing `(` and `)`, and sshd answered
#
#         bash: -c: line 1: syntax error near unexpected token `('
#
#     rc=2, so the audio comparison -- which samples EVERY done rel -- reported
#     "did not complete" and the whole run a WARN, on a library where the same
#     13 pairs, run by hand on the box, all compare 1 -> 1.
#
# printf %q is the fix and a bash builtin: this runs under macOS /bin/bash 3.2,
# where it escapes metacharacters, spaces, quotes AND UTF-8. It SUBSUMES the
# one-argument-per-rel rule rather than replacing it, which is the point -- two
# rules for one wire is how the first one came to be trusted on its own (item 81:
# a stub kinder than the real thing is a test that cannot fail).
remote_cmd() {   # <arg>... -> a shell-quoted `bash -s -- ...` command line
    local a out="bash -s --"
    for a in "$@"; do out="$out $(printf '%q' "$a")"; done
    printf '%s' "$out"
}

remote_run() {   # <ip> <localscript> <outfile> <arg>...
    local ip="$1" lf="$2" out="$3"; shift 3
    local rc pid wd
    : > "$out"
    $SSH "${SSH_OPTS[@]}" "root@$ip" "$(remote_cmd "$@")" < "$lf" > "$out" 2>/dev/null &
    pid=$!
    # The watchdog's own stdio is redirected defensively. It is NOT a live fix
    # here: every remote_run call site is a bare `if remote_run ...`, never a
    # $( ... ), so no substitution pipe exists for the orphaned `sleep` to hold
    # open and there is no REMOTE_MAX tax today. The redirect is kept so the
    # idiom does not drift from 05-verify-boot.sh, where the same shape inside a
    # command substitution cost a flat 30s per call (measured: 30s without, 1s
    # with) -- see the comment on remote() there.
    ( sleep "$REMOTE_MAX"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 &
    wd=$!
    # 2>/dev/null on the wait is not decoration: when the watchdog fires, bash
    # prints its own "Terminated: 15 ssh ..." job notice, which reads like the
    # script failing. The redirect suppresses it and leaves the status intact.
    wait "$pid" 2>/dev/null; rc=$?
    kill -TERM "$wd" 2>/dev/null
    wait "$wd" 2>/dev/null
    # 143 is the watchdog's own SIGTERM. Mapping it to 255 keeps "the watchdog
    # fired" in the "could not ask" bucket, not the "the box said no" bucket.
    if (( rc == 143 )); then rc=255; fi
    return "$rc"
}

# The config, read off the Backup-NAS state export, for a box that cannot be
# reached. BusyBox on the NAS: no `find -maxdepth`, no `seq`, no `ls --time-style`
# (item 8). A plain `cat` of a known path needs none of them, and it is ONE simple
# pattern -- a compound grep over two files reported a present key as ABSENT on
# that box, so the discipline is not optional there.
fetch_config_from_nas() {   # <id> <facts-file>
    local id="$1" f="$2" out="$T/nas.$id" k v
    $SSH "${SSH_OPTS[@]}" "$BACKUP_USER@$BACKUP_IP" \
        "cat '$BACKUP_CUBOX_DIR/state/$id/transcode/config'" > "$out" 2>/dev/null || return 1
    [ -s "$out" ] || return 1
    for k in TOTAL RECENT_MIN MIN_BYTES MAX_ATTEMPTS; do
        v="$($SED -n "s/^$k=//p" "$out" | $HEAD -1)"
        [ -n "$v" ] && printf '%s=%s\n' "$k" "$v" >> "$f"
    done
    printf 'config_from=nas\n' >> "$f"
    return 0
}

DEVICES=""
while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h) usage ;;
        --audio)   shift
                   [ $# -gt 0 ] || { say "--audio needs a count"; exit 2; }
                   AUDIO_SAMPLE="$1" ;;
        --strict)  STRICT=1 ;;
        -*)        say "unknown option: $1"; exit 2 ;;
        *)         DEVICES="$DEVICES $1" ;;
    esac
    shift
done
[ -n "$DEVICES" ] || DEVICES=" cubox-1 cubox-2"

# ===========================================================================
# Remote snippet 1 -- the facts. ONE round trip per box.
#
# Every value is resolved by the worker's OWN rules, so this script cannot
# disagree with the worker about where things are.
# ===========================================================================
cat > "$T/facts.sh" <<'FACTS'
set -u
src="$1"

# The same STATE_DIR rule as the worker: a mount test, not a path test.
sd=/mnt/state/transcode
if ! findmnt -n -M /mnt/state >/dev/null 2>&1; then sd=/build/transcode-state; fi

mnt() { if findmnt -n -M "$1" >/dev/null 2>&1; then echo 1; else echo 0; fi; }

cfg="$sd/config"
# ONE SIMPLE PATTERN PER READ; see the note above the NAS fallback.
get() {
    [ -s "$cfg" ] || return 0
    sed -n "s/^$1=//p" "$cfg" | tail -1
}

printf 'host=%s\n' "$(hostname)"
printf 'state_dir=%s\n' "$sd"
printf 'state_mounted=%s\n' "$(mnt /mnt/state)"
printf 'src_mounted=%s\n' "$(mnt "$src")"
printf 'config_present=%s\n' "$([ -s "$cfg" ] && echo 1 || echo 0)"

out="$(get OUT_ROOT)"
if [ -z "$out" ]; then
    if [ -d /mnt/transcoded ]; then out=/mnt/transcoded; else out=/build/out; fi
fi
printf 'out_root=%s\n' "$out"
printf 'out_mounted=%s\n' "$(mnt "$out")"
printf 'ffprobe=%s\n' "$(command -v ffprobe 2>/dev/null || echo /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe)"

for k in TOTAL RECENT_MIN MIN_BYTES MAX_ATTEMPTS; do
    printf '%s=%s\n' "$k" "$(get "$k")"
done
FACTS

# ===========================================================================
# Remote snippet 2 -- one walk, and everything that box can see.
#
# KEY carries the RESIDUE VALUE and the hash, both computed in the same shell the
# worker's own owns() runs in. The residue is precomputed because macOS awk is
# one-true-awk and has no strtonum; recomputing it here from the hash would be a
# second implementation of the shard, which is exactly the drift item 7 warns
# about. The hash is carried because the skiplist is keyed by it.
# ===========================================================================
cat > "$T/walk.sh" <<'WALK'
set -u
src="$1"; out="$2"; recent="$3"

printf 'HOST %s\n' "$(hostname)"

# The universe, with EXACTLY the worker's own filter (type f, name *.ts, not
# dot-prefixed), so the two cannot disagree about what exists.
find "$src" -type f -name '*.ts' ! -name '.*' -printf '%P\n' 2>/dev/null \
    | LC_ALL=C sort | while IFS= read -r r; do
        [ -n "$r" ] || continue
        k="$(printf '%s' "$r" | md5sum 2>/dev/null)"; k="${k%% *}"
        [ -n "$k" ] || continue
        printf 'KEY %s %s %s\n' "$(( 0x${k:0:8} ))" "$k" "$r"
    done

# RECENT_MIN is passed in as the MINIMUM across the boxes, which is both the
# correct threshold and the non-masking one: a file is a deferral only if EVERY
# box excludes it, i.e. it is younger than the smallest RECENT_MIN. Anything
# between the smallest and the largest should have been claimed by somebody, so it
# is reported rather than excused. No clock comparison is involved, which is what
# keeps item 47's skew trap out of this script entirely.
find "$src" -type f -name '*.ts' ! -name '.*' -mmin "-$recent" -printf '%P\n' 2>/dev/null \
    | LC_ALL=C sort | while IFS= read -r r; do printf 'SREC %s\n' "$r"; done

# Every mp4 with its size. An existence-only test would count this tree's 12
# zero-byte mp4s as finished, which is why the size floor exists in the worker at
# all, so the floor is applied here too.
find "$out" -type f -name '*.mp4' -printf '%s %P\n' 2>/dev/null \
    | LC_ALL=C sort -k2 | while IFS= read -r l; do printf 'OUT %s\n' "$l"; done

sd=/mnt/state/transcode
if ! findmnt -n -M /mnt/state >/dev/null 2>&1; then sd=/build/transcode-state; fi

# What the boxes claimed last pass: "<key> <rel>", tagged with the host whose
# manifest it came from. The host is not redundant -- it is what lets a claim be
# compared against the arithmetic for THAT box.
for f in "$sd"/claim-*.txt; do
    case "$f" in *'*'*) continue ;; esac      # no match: the glob stayed literal
    [ -s "$f" ] || continue
    h="$(basename "$f")"; h="${h#claim-}"; h="${h%.txt}"
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        printf 'CLM %s %s\n' "$h" "$l"
    done < "$f"
done

# The skip list, so an exhausted file is visible. "pending forever" and "pending"
# look identical in a coverage count, and an exhausted file is a permanent stall
# that reads as healthy -- GAP's quieter sibling.
if [ -s "$sd/skiplist" ]; then
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        printf 'SKIP %s\n' "$l"
    done < "$sd/skiplist"
fi
WALK

# ===========================================================================
# Remote snippet 3 -- the audio comparison, sampled.
#
# A DVB recording can carry a second audio track and `-map 0:a` is a deliberate
# departure from the measured command precisely so it is not dropped silently.
# Silent loss is what is being checked for, so the counts are compared
# source-vs-output rather than the map being trusted.
# ===========================================================================
cat > "$T/audio.sh" <<'AUDIO'
set -u
src="$1"; out="$2"; ffprobe="$3"; shift 3
# COUNT DISTINCT STREAMS, not enumerated ones, and this is the difference between
# a check that works and one that fails on every file forever.
#
# `stream=index` counts ffprobe's ENUMERATION, and a DVB multiplex makes that
# number meaningless: every recording here is a transport stream declaring FOUR
# programs that all reference the same PIDs, so ffprobe lists the stream table
# once per program. Measured on cubox-1, Futurama_2026-09-25_16-55.ts: ten
# `-show_streams` entries for a five-stream file, and `-select_streams a`
# returning index 2 / mp2 / 48000 / 2ch TWICE with an IDENTICAL start_time
# (49971.262500) -- one stream, counted twice.
#
# ffmpeg does not see it that way, which is the proof that nothing was lost: the
# worker passes `-map 0:a` (worker.sh), which maps EVERY audio stream of the
# input, and the output it produced has exactly one aac track. Had ffmpeg seen
# two, it would have written two. So the old count reported "2 -> 1" for all
# twelve published artifacts, on a fleet that had in fact lost no audio at all.
#
# A permanent false FAIL on the whole library is worse than no check: it is what
# teaches an operator to ignore a gate (this script header own warning). `id` is
# the per-stream identifier -- the PID in a TS, the track id in an MP4 -- and is
# unique per REAL stream, so `sort -u` over it is the count the comparison
# actually means. Verified on the box: src=1 out=1 for both probes, and a
# synthetic genuine two-track file still counts 2, so the check kept its teeth.
n() {
    timeout -s KILL 60 "$ffprobe" -v error -select_streams a \
        -show_entries stream=id -of csv=p=0 "$1" 2>/dev/null | sort -u | grep -c .
}
# THE RELS ARRIVE AS ARGUMENTS, one per element, and NOT on stdin. This snippet
# is fed to `bash -s`, so its stdin is the script text: a `while read` here read
# the remainder of its own source, executed zero times, and printed nothing --
# which the caller then reported as an all-clear. See remote_run.
#
# "$@" and not $@: these paths contain spaces ("Futurama S01E01", "Elokuva_ 007
# No Time to Die (16)"), so an unquoted expansion would split one rel into
# several and probe paths that do not exist (item 51).
#
# The rel path goes LAST and is the last field, so the Mac-side reader picks it up
# whole. Show names contain spaces; a rel in the middle of the line would be
# truncated at the first one and the comparison would silently read the wrong file.
for rel in "$@"; do
    [ -n "$rel" ] || continue
    s="$src/$rel"
    o="$out/$rel"; o="${o%.*}.mp4"
    [ -r "$s" ] || { printf 'AUD ? ? noread %s\n' "$rel"; continue; }
    [ -r "$o" ] || { printf 'AUD ? ? noout %s\n' "$rel"; continue; }
    printf 'AUD %s %s ok %s\n' "$(n "$s")" "$(n "$o")" "$rel"
done
AUDIO

# ===========================================================================
# Phase 1 -- interrogate each box.
# params fields: id|host|index|TOTAL|RECENT_MIN|MIN_BYTES|MAX_ATTEMPTS|out_root|reach
# ===========================================================================
: > "$T/params"
head2 "Fleet"

for id in $DEVICES; do
    ip="$(ip_for "$id")" || { bad "unknown cubox-id: $id"; continue; }

    printf '\n-- %s (%s)\n' "$id" "$ip"
    ping_once "$ip" || warn "$ip does not answer ping"

    f="$T/facts.$id"
    reach=0
    if remote_run "$ip" "$T/facts.sh" "$f" "$SRC_ROOT"; then
        reach=1
    else
        unknown "could not read the facts from $id (ssh failed, or the remote body did not run)"
        # Fall back to the state export, and LABEL it. The ownership arithmetic
        # needs TOTAL; without it a box that is merely switched off would
        # manufacture a GAP out of every file it owns.
        if fetch_config_from_nas "$id" "$f"; then
            info "  TOTAL etc. for $id taken from the Backup-NAS state export"
            info "  (provenance: NAS, last save -- one pass stale is fine for ownership, not for counts)"
        else
            info "  no config for $id from the NAS either -- the shard arithmetic is INCOMPLETE"
        fi
    fi

    host="$(fv "$f" host)"; [ -n "$host" ] || host="$id"
    idx="$(index_for "$host")"
    t_total="$(fv "$f" TOTAL)"; t_recent="$(fv "$f" RECENT_MIN)"
    t_min="$(fv "$f" MIN_BYTES)"; t_max="$(fv "$f" MAX_ATTEMPTS)"
    t_src="$(fv "$f" src_mounted)"; t_out="$(fv "$f" out_mounted)"
    t_state="$(fv "$f" state_mounted)"; t_cfg="$(fv "$f" config_present)"
    t_oroot="$(fv "$f" out_root)"; t_from="$(fv "$f" config_from)"

    printf '  %-14s %s   (index %s)\n' host "$host" "$idx"
    printf '  %-14s %s%s\n' TOTAL "${t_total:-<unset>}" "${t_from:+   <-- from the $t_from}"
    printf '  %-14s %s\n' RECENT_MIN "${t_recent:-<unset>}"
    printf '  %-14s %s\n' MIN_BYTES  "${t_min:-<unset>}"
    printf '  %-14s %s\n' out_root   "${t_oroot:-<unknown>}"

    # --- the mount assertions, BEFORE any counting -------------------------
    if [ "$reach" = "1" ]; then
        case "$t_src" in
            1) info "source $SRC_ROOT is mounted" ;;
            0) bad "source $SRC_ROOT is NOT mounted on $id -- zero sources would read as nothing to do"
               nocoverage "the source is not mounted on $id" ;;
            *) unknown "cannot tell whether $SRC_ROOT is mounted on $id"
               nocoverage "the source mount state on $id is unknown" ;;
        esac
        case "$t_state" in
            1) info "/mnt/state is mounted" ;;
            0) bad "/mnt/state is NOT mounted on $id -- the claim manifests would read as nobody claiming anything"
               nocoverage "/mnt/state is not mounted on $id" ;;
            *) unknown "cannot tell whether /mnt/state is mounted on $id" ;;
        esac
        case "$t_out" in
            1) info "output ${t_oroot:-?} is mounted" ;;
            # An unmounted output is a fault only on a box that is IN the fleet.
            # A box with no readable config has no worker, claims nothing and
            # writes nothing, so an unmounted output is its correct and intended
            # state -- the plan's own Phase A gate asks for exactly that on the
            # peer. Reporting it as bad would make this script exit 1 on every
            # run until that box is enrolled, which is an alarm that carries no
            # information and trains you to walk past the one that does (item
            # 11's FreeSpace guard, whose whole lesson was that shape).
            0) if [ "$t_cfg" = "0" ]; then
                   info "output ${t_oroot:-?} is not mounted on $id, which has no config -- not enrolled, no outputs expected"
               else
                   bad "output ${t_oroot:-?} is NOT mounted on $id -- zero outputs would read as nothing done yet"
               fi ;;
            *) unknown "cannot tell whether the output is mounted on $id" ;;
        esac
    fi

    # A config the worker cannot read is a shard that claims nothing at all
    # (validate_total coerces and logs CONFIG-BAD), and ownership arithmetic from
    # it is worthless in the direction that HIDES gaps. Treat it as unknown.
    if [ "$reach" = "1" ] && [ "$t_cfg" = "0" ]; then
        warn "$id has no readable config at its state dir -- the worker would claim nothing"
        t_total=""
    fi

    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$id" "$host" "$idx" "${t_total:-}" "${t_recent:-}" \
        "${t_min:-}" "${t_max:-}" "${t_oroot:-}" "$reach" >> "$T/params"
done

if [ ! -s "$T/params" ]; then
    say ""
    bad "no device could be interrogated at all"
    say ""
    say "Nothing was verified. That is exit 2 (incomplete), not exit 1."
    exit 2
fi

# Global thresholds. Each is taken over the boxes that SUPPLIED a value, and awk
# with no such row leaves it unset -- so each has a floor default. An empty
# MIN_BYTES would make every output look done, which is the wrong direction.
#
# MIN_BYTES and MIN_RECENT are minimums across boxes, and that is not arbitrary.
# For RECENT_MIN it is the only non-masking choice: a file is a legitimate
# deferral only if EVERY box excludes it, i.e. it is younger than the smallest
# RECENT_MIN. Anything in between should have been claimed by somebody and is
# reported rather than excused. For MIN_BYTES the minimum is the conservative
# reading of "is this output plausible" -- the bar the most permissive box would
# accept, so nothing is called done that some box would have redone.
MIN_BYTES="$($AWK -F'|' '$6 != "" { if (m == "") m = $6+0; else if ($6+0 < m) m = $6+0 } END { print (m == "" ? 1048576 : m) }' "$T/params")"
MIN_RECENT="$($AWK -F'|' '$5 != "" { if (m == "") m = $5+0; else if ($5+0 < m) m = $5+0 } END { print (m == "" ? 15 : m) }' "$T/params")"
MAX_ATTEMPTS="$($AWK -F'|' '$7 != "" { if (m == "" || $7+0 > m) m = $7+0 } END { print (m == "" ? 3 : m) }' "$T/params")"

# Is the ownership arithmetic answerable at all? A box with no TOTAL cannot be
# asked whether it owns anything, and the honest answer for a file that then has
# zero owners is "unknown", never "GAP".
INCOMPLETE="$($AWK -F'|' '$4 == "" { n++ } END { print n+0 }' "$T/params")"

head2 "Shard"
printf '  %-14s %s\n' MIN_BYTES    "$MIN_BYTES"
printf '  %-14s %s\n' RECENT_MIN   "$MIN_RECENT   (smallest across boxes: a deferral must be younger than every box)"
printf '  %-14s %s\n' MAX_ATTEMPTS "$MAX_ATTEMPTS"
$AWK -F'|' '{ printf "  %-14s TOTAL=%-10s index=%s\n", $2, ($4 == "" ? "<unknown>" : $4), $3 }' "$T/params"

if [ "$INCOMPLETE" -gt 0 ]; then
    warn "$INCOMPLETE box(es) have no readable TOTAL -- the ownership arithmetic is INCOMPLETE"
    warn "  a file with zero computed owners will be reported as unknown, NOT as a GAP"
fi

# ===========================================================================
# Phase 2 -- walk. Each box reports what it can see; the Mac merges.
#
# The output tree is one shared export, so it arrives duplicated. It is merged by
# taking the LARGEST size seen rather than by deduplicating per box: a size that
# differs between observers means one read a partially-written file, and the
# done-test must not be decided by whichever box answered first.
# ===========================================================================
: > "$T/key"; : > "$T/recent"; : > "$T/out"; : > "$T/claims"; : > "$T/skiplist"

WALKED=0
N_OUTMOUNT=0
for id in $DEVICES; do
    ip="$(ip_for "$id")" || continue
    reach="$($AWK -F'|' -v i="$id" '$1 == i { print $9 }' "$T/params")"
    oroot="$($AWK -F'|' -v i="$id" '$1 == i { print $8 }' "$T/params")"
    omnt="$( $SED -n 's/^out_mounted=//p' "$T/facts.$id" | $HEAD -1)"

    [ "$reach" = "1" ] || continue
    [ "$omnt" = "1" ] && N_OUTMOUNT=$((N_OUTMOUNT + 1))
    [ -n "$oroot" ] || { unknown "no output root for $id -- cannot walk it"; continue; }

    w="$T/walk.$id"
    if remote_run "$ip" "$T/walk.sh" "$w" "$SRC_ROOT" "$oroot" "$MIN_RECENT"; then
        WALKED=$((WALKED + 1))
    else
        unknown "the walk on $id did not complete -- its sources are not accounted for"
        continue
    fi

    $GREP '^KEY '  "$w" | $SED 's/^KEY  *//'  >> "$T/key"
    $GREP '^SREC ' "$w" | $SED 's/^SREC //'   >> "$T/recent"
    $GREP '^OUT '  "$w" | $SED 's/^OUT //'    >> "$T/out"
    $GREP '^CLM '  "$w" | $SED 's/^CLM //'    >> "$T/claims"
    $GREP '^SKIP ' "$w" | $SED 's/^SKIP //'   >> "$T/skiplist"
done

if [ "$WALKED" -eq 0 ]; then
    say ""
    bad "no box could be walked -- the source listing is unavailable on every one"
    say ""
    say "Nothing was verified. That is exit 2 (incomplete), not exit 1."
    exit 2
fi

# No box that answered has the output mounted: the output column would be empty
# for a reason that has nothing to do with progress, so there is no table to print.
if [ "$N_OUTMOUNT" -eq 0 ]; then
    nocoverage "the output root is not mounted on any box that answered"
fi

# One rel -> one residue value. It is a pure function of the rel path, so every
# box that reported it agreed; sort -u makes that a fact rather than a hope.
$SORT -u "$T/key"      > "$T/key.u"
$SORT -u "$T/recent"   > "$T/recent.u"
$SORT -u "$T/claims"   > "$T/claims.u"
$SORT -u "$T/skiplist" > "$T/skip.u"
# One rel -> the largest size seen for it (the tree is shared, so a box that has
# it mounted lists it, and more than one box may).
#
# The split is on the FIRST space only, and that is load-bearing rather than
# fussy. A rel in this tree CAN contain spaces -- it holds
# "Elokuva_ 007 No Time to Die (16)/Elokuva_ 007 No Time to Die (16)_....mp4"
# and "Futurama/Futurama S01E01.mp4" -- and default-FS field splitting keeps
# only the first token of the path. The dedup key is then wrong AND the value
# written into out.u is a truncated path, which does not merely mislabel an
# orphan: out.u is what the done test reads, so every output whose path contains
# a space would be reported never-done and orphaned forever, however correctly
# it was transcoded. The classify program below already splits this way; this is
# the same rule one stage earlier.
#
# A quoted heredoc, so the program is literal (no expansion, item 25) and the
# test suite can extract it VERBATIM (item 45).
cat > "$T/dedup.awk" <<'DEDUP'
{ p = index($0, " "); if (p == 0) next
  sz = substr($0, 1, p - 1) + 0
  r  = substr($0, p + 1)
  if (r == "") next
  if (!(r in s) || sz > s[r]) s[r] = sz }
END { for (r in s) printf "%d %s\n", s[r], r }
DEDUP
$AWK -f "$T/dedup.awk" "$T/out" | LC_ALL=C $SORT -k1,1n > "$T/out.u"

# ===========================================================================
# Phase 3 -- classify. awk, because the joins are the whole job and bash 3.2 has
# no associative arrays.
# ===========================================================================
cat > "$T/classify.awk" <<'CLA'
BEGIN {
    while ((getline l < keyf) > 0) {
        if (l ~ /^[ \t]*$/) continue
        p = index(l, " "); res = substr(l, 1, p - 1); r1 = substr(l, p + 1)
        p = index(r1, " "); hash = substr(r1, 1, p - 1); rel = substr(r1, p + 1)
        if (rel == "" || hash == "") continue
        resv[rel] = res + 0; hsh[rel] = hash; uni[rel] = 1; total++
        # The join key the done test and the orphan test both use. Built here so
        # that `uni` stays what the ownership loop iterates -- that loop needs
        # the real rel for resv, hsh and the claim lookup, and a stem would be
        # the wrong thing to hand it.
        st = rel; sub(/\.[^.\/]*$/, "", st); ustem[st] = 1
    }
    while ((getline l < outf) > 0) {
        if (l ~ /^[ \t]*$/) continue
        p = index(l, " "); sz = substr(l, 1, p - 1) + 0; rel2 = substr(l, p + 1)
        if (rel2 == "") continue
        # KEYED BY STEM, NOT BY REL, and this was the defect until 2026-09-26.
        #
        # A source and its output NEVER share a rel: the source walk lists
        # `....ts` and the output walk lists `....mp4`. Keying this map by the
        # output rel and then testing a source rel against it (`rel in osz`) is
        # a join on two disjoint key spaces, so it cannot match, and it failed
        # in total silence: `done` was structurally 0, `pending` absorbed every
        # transcoded source, and EVERY output -- 18 of them, including 12 the
        # fleet had published and verified -- was reported orphaned.
        #
        # The script already knew the relation, one screen up: the audio sampler
        # builds the output path as `o="${o%.*}.mp4"` from a source rel. The
        # classifier just never got it.
        #
        # The stem is the rel with its BASENAME's extension removed, which is
        # the part the two sides genuinely have in common. `\.[^./]*$` and not
        # `\..*$`: the latter would strip from a dot in a DIRECTORY component
        # when the basename has none. Both sides here always carry an
        # extension, so this agrees with the bash form above on every rel that
        # can actually occur -- and it is right in the cases where that form
        # is not.
        #
        # oname keeps the real output rel for display, because an orphan is
        # reported BY PATH and the operator has to be able to find it: the stem
        # is a join key, not a filename.
        st = rel2; sub(/\.[^.\/]*$/, "", st)
        if (st == "") continue
        if (!(st in osz) || sz > osz[st]) { osz[st] = sz; oname[st] = rel2 }
    }
    while ((getline l < recf) > 0) { if (l !~ /^[ \t]*$/) recent[l] = 1 }
    while ((getline l < ownf) > 0) {
        n = split(l, a, "|")
        if (n < 4 || a[4] == "") continue      # no TOTAL -> this box cannot be asked
        nb++; bx[nb] = a[2]; bt[nb] = a[4] + 0; bi[nb] = a[3] + 0
    }
    while ((getline l < skipf) > 0) {
        if (l ~ /^[ \t]*$/) continue
        p = index(l, " "); if (p == 0) continue
        at[substr(l, 1, p - 1)] = substr(l, p + 1) + 0
    }
    while ((getline l < clmf) > 0) {
        if (l ~ /^[ \t]*$/) continue
        p = index(l, " "); h = substr(l, 1, p - 1); r1 = substr(l, p + 1)
        p = index(r1, " "); rel3 = substr(r1, p + 1)
        if (rel3 != "") claimed[h, rel3] = 1
    }

    for (rel in uni) {
        # The done test, on the SAME join key the output map is built with.
        # `rel in osz` is the bug this replaces: see the note in the outf reader.
        dst = rel; sub(/\.[^.\/]*$/, "", dst)
        if (dst in osz) {
            if (osz[dst] >= minb) { done++; printf "done|%s|%d\n", rel, osz[dst]; continue }
            tiny++
        }
        nown = 0; who = ""; lag = ""
        for (i = 1; i <= nb; i++) {
            if (resv[rel] % bt[i] == bi[i]) {
                nown++
                who = who (who == "" ? "" : ",") bx[i]
                if (!((bx[i], rel) in claimed)) lag = bx[i]
            }
        }
        if (nown == 0) {
            if (incomplete > 0)  { unk++; printf "unknown|%s|the shard arithmetic is incomplete\n", rel; continue }
            if (rel in recent)   { recc++; printf "recent|%s|younger than %d min\n", rel, minrec; continue }
            gap++; printf "GAP|%s|no box owns it\n", rel; continue
        }
        if (nown > 1) { dup++; printf "dup|%s|claimed by %s\n", rel, who; continue }
        if (lag != "") { lagc++; printf "lag|%s|%s owns it but has not claimed it (manifest lag)\n", rel, who; continue }
        if ((hsh[rel] in at) && at[hsh[rel]] >= maxtry) {
            exh++; printf "exhausted|%s|%s after %d attempts\n", rel, who, at[hsh[rel]]; continue
        }
        pend++; printf "pending|%s|%s\n", rel, who
    }
    # An output with no source: the source was deleted or the tree moved. Not a
    # coverage fault, but it is a fact the operator should see.
    #
    # The other half of the same join, and it was wrong in the mirror-image way:
    # `!(rel in uni)` compared an output rel against a source-rel map, so EVERY
    # output was an orphan. Fixing only the done test would have left this
    # reporting 18 orphans on a fully covered tree. The two must move together,
    # and the stem is what makes them one rule instead of two.
    for (st in osz) if (!(st in ustem)) { orph++; printf "orphan|%s|no source for this output\n", oname[st] }

    printf "%d %d %d %d %d %d %d %d %d %d %d\n", total, done, tiny, pend, exh, dup, gap, recc, unk, lagc, orph \
        > "/dev/stderr"
}
CLA

$AWK -v keyf="$T/key.u" -v outf="$T/out.u" -v recf="$T/recent.u" \
     -v ownf="$T/params" -v skipf="$T/skip.u" -v clmf="$T/claims.u" \
     -v minb="$MIN_BYTES" -v maxtry="$MAX_ATTEMPTS" -v incomplete="$INCOMPLETE" \
     -v minrec="$MIN_RECENT" -f "$T/classify.awk" /dev/null \
     > "$T/class" 2> "$T/counts"

COUNT_VARS="C_TOTAL C_DONE C_TINY C_PEND C_EXH C_DUP C_GAP C_REC C_UNK C_LAG C_ORPH"
for v in $COUNT_VARS; do eval "$v=0"; done

# The counts vector must be exactly eleven integers. awk writes it to stderr, so
# an awk that died on a syntax error or a bad getline leaves its own ERROR MESSAGE
# here instead -- and a `read` that fails would leave every counter at 0, which
# renders as a clean "0 sources, no gap" report. That is a check that cannot fail,
# which is worse than no check, so an unparseable vector is fatal here rather than
# silently zero.
if [ "$($AWK '{ print NF }' "$T/counts" 2>/dev/null)" = "11" ] \
   && $AWK '{ for (i = 1; i <= NF; i++) if ($i !~ /^[0-9]+$/) exit 1 }' "$T/counts" 2>/dev/null; then
    read -r $COUNT_VARS < "$T/counts"
else
    bad "the classification did not produce a readable count vector"
    $HEAD -c 400 "$T/counts" 2>/dev/null | $SED 's/^/      /'
    info "this is a fault in 11-transcode-verify.sh itself, not in the fleet"
    say ""
    say "Nothing was verified. That is exit 2 (incomplete), not exit 1."
    exit 2
fi

# ===========================================================================
# The classification must PARTITION the source list. Asserted, not displayed.
#
# Everything below is read off these counters, and the verdict that matters most
# is the ABSENCE of a GAP -- so if the classifier dropped a source, the dropped
# file would appear in no bucket, no GAP would be reported, and the report would
# read as healthy. That is the always-true gate of items 28 and 50, in the one
# script whose entire purpose is to avoid exactly that. So the identity is
# checked rather than printed.
#
#   total = done + pending + exhausted + recent + unknown + dup + gap + lag
#
# Eight terms, and exactly one bucket per source, by construction: classify.awk
# either `continue`s immediately after done, or falls into the owner loop where
# nown selects exactly one of {unknown, recent, gap} at 0, dup above 1, and
# {lag, exhausted, pending} at 1. A future branch that `continue`s without
# incrementing shows up here on the next run.
#
# TWO COUNTERS ARE DELIBERATELY ABSENT, and both are traps for whoever extends
# this line next, because the natural thing to write is every counter:
#
#   tiny    is an ANNOTATION, not a bucket. An undersized output increments tiny
#           and then FALLS THROUGH to the owner loop, so it is counted twice --
#           once here and once in its real bucket. Including it makes the
#           identity fail on every tree holding one undersized mp4, and this
#           tree holds twelve.
#   orphan  is outside the universe: it is an output with NO source, so it is
#           not in total and cannot take part in a partition OF total.
#
# It is vacuously true when the source root is unmounted (0 = 0). That is not a
# pass -- the mount assertions above refuse to print a coverage table in that
# case and the script exits non-zero regardless -- so the vacuous case is left
# alone rather than given a special branch.
BUCKET_SUM=$(( C_DONE + C_PEND + C_EXH + C_REC + C_UNK + C_DUP + C_GAP + C_LAG ))
if [ "$BUCKET_SUM" != "$C_TOTAL" ]; then
    bad "the classification does not partition the source list: $C_TOTAL sources,"
    bad "but the buckets account for $BUCKET_SUM"
    info "  done=$C_DONE pending=$C_PEND exhausted=$C_EXH recent=$C_REC"
    info "  unknown=$C_UNK dup=$C_DUP gap=$C_GAP lag=$C_LAG"
    info "this is a fault in 11-transcode-verify.sh itself, not in the fleet."
    info "Every verdict below -- including the absence of a GAP -- is unreadable"
    info "until every source is accounted for, so no verdict is printed."
    say ""
    say "Nothing was verified. That is exit 2 (incomplete), not exit 1."
    exit 2
fi

# Note for the two halves of the acceptance gate, because they are NOT the same
# equation and deriving one from the other is the obvious mistake. Three
# differences, all deliberate:
#
#   1. The universes differ. C_TOTAL is EVERY *.ts in the tree. The worker's
#      `sources=` EXCLUDES files younger than RECENT_MIN and counts them
#      separately as `recent=`. So C_TOTAL == worker sources + worker recent.
#   2. The thresholds differ, and must. C_REC uses the MINIMUM RECENT_MIN across
#      the boxes, which is the non-masking choice (a file is a deferral only if
#      EVERY box excludes it). A box with a larger RECENT_MIN legitimately
#      reports more of its own deferrals than C_REC does.
#   3. The questions differ. The worker accounts for a WORK SET it selected;
#      this accounts for the WHOLE TREE, including files no box has reached.
#      A worker pass can be internally consistent while the tree is mostly
#      untouched, and that is the normal state of a draining backlog.
#
# ===========================================================================
# Phase 4 -- the audio sample. Runs on the first box that was walked and that
# can see BOTH trees, because the comparison reads them directly.
# ===========================================================================
if [ "${AUDIO_SAMPLE:-0}" -gt 0 ] 2>/dev/null && [ "$C_DONE" -gt 0 ]; then
    # A deterministic stride, not a random sample: the same library gives the same
    # answer twice, which is what makes a reported number re-derivable.
    #
    # THE FILTER IS `(NR - 1) % s == 0`, and the off-by-one it replaces was the
    # third independent reason this comparison examined nothing. It read
    # `NR % s == 1`, which selects line 1, 1+s, 1+2s -- and NOTHING AT ALL when
    # s == 1, because no integer leaves a remainder of 1 modulo 1. stride is
    # clamped to 1 whenever C_DONE <= AUDIO_SAMPLE, and AUDIO_SAMPLE defaults to
    # 20, so on this fleet (12 done files) s was ALWAYS 1: the list was empty on
    # every run the block was reached at all, and an empty list is
    # indistinguishable from a clean library downstream.
    stride=$(( C_DONE / AUDIO_SAMPLE )); [ "$stride" -lt 1 ] && stride=1
    $SED -n 's/^done|\([^|]*\)|.*/\1/p' "$T/class" \
        | $AWK -v s="$stride" -v n="$AUDIO_SAMPLE" '(NR - 1) % s == 0 && c < n { print; c++ }' \
        > "$T/audio.list"

    AUD_ID=""
    for id in $DEVICES; do
        ip="$(ip_for "$id")" || continue
        r="$($AWK -F'|' -v i="$id" '$1 == i && $9 == 1 { print "y" }' "$T/params")"
        [ "$r" = "y" ] || continue
        [ "$($SED -n 's/^src_mounted=//p' "$T/facts.$id" | $HEAD -1)" = "1" ] || continue
        [ "$($SED -n 's/^out_mounted=//p' "$T/facts.$id" | $HEAD -1)" = "1" ] || continue
        AUD_ID="$id"; break
    done

    if [ -z "$AUD_ID" ]; then
        unknown "no box can see both trees, so the audio comparison could not be run"
    else
        ip="$(ip_for "$AUD_ID")"
        fp="$($SED -n 's/^ffprobe=//p' "$T/facts.$AUD_ID" | $HEAD -1)"
        [ -n "$fp" ] || fp=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe
        oroot="$($AWK -F'|' -v i="$AUD_ID" '$1 == i { print $8 }' "$T/params")"
        # One argv element per rel. An indexed array is bash 3.2-safe, which
        # matters: this runs under macOS /bin/bash 3.2 (no associative arrays).
        AUD_ARGS=()
        while IFS= read -r rel; do
            [ -n "$rel" ] && AUD_ARGS+=("$rel")
        done < "$T/audio.list"
        # ${A[@]+"${A[@]}"} and not "${A[@]}": under `set -u`, bash 3.2 treats an
        # EMPTY array expansion as an unbound variable and aborts the script --
        # so the guard for the empty case would itself be the crash. This is the
        # one place a genuinely empty list can still arrive (an unreadable
        # class file), and it must fall through to the 0-pairs branch below
        # rather than kill the run.
        if remote_run "$ip" "$T/audio.sh" "$T/audio.out" \
                      "$SRC_ROOT" "$oroot" "$fp" ${AUD_ARGS[@]+"${AUD_ARGS[@]}"}; then
            n_sampled="$(count_lines "$T/audio.out")"
            info "audio stream counts compared on $AUD_ID for $n_sampled of $C_DONE done pairs"
            : > "$T/audio.bad"
            while IFS=' ' read -r _tag s o st rel; do
                [ -n "${st:-}" ] || continue
                if [ "$st" != "ok" ]; then
                    printf '  [FAIL] audio unreadable (%s): %s\n' "$st" "$rel" >> "$T/audio.bad"
                elif [ "$s" != "$o" ]; then
                    printf '  [FAIL] audio streams %s -> %s: %s\n' "$s" "$o" "$rel" >> "$T/audio.bad"
                fi
            done < "$T/audio.out"
            if [ -s "$T/audio.bad" ]; then
                cat "$T/audio.bad"
                # Counted once, in the verdict -- a `bad()` here as well would
                # double it, and a failure count that is wrong is a check that
                # cannot express the question (item 26).
                AUD_BAD="$(count_lines "$T/audio.bad")"
            elif [ "$n_sampled" -eq 0 ]; then
                # ZERO PAIRS COMPARED IS NOT AN ALL-CLEAR, and this branch is the
                # bug in miniature: with the rel list silently dropped, audio.out
                # was empty, audio.bad was empty, and the old code printed
                # "every sampled pair kept its audio stream count" -- a true
                # statement about the empty set, reported as a passing check.
                # The pair of conditions is what makes it expressible: a
                # comparison that examined nothing could not ask its question.
                unknown "the audio comparison ran on $AUD_ID but compared no pairs (0 of $C_DONE), so it is not evidence either way"
            else
                info "  every sampled pair kept its audio stream count"
            fi
        else
            unknown "the audio comparison on $AUD_ID did not complete"
        fi
    fi
fi

# ===========================================================================
# Phase 5 -- report.
# ===========================================================================
say ""
if [ "$NOCOVERAGE" = "1" ]; then
    printf '=== Coverage: NOT AVAILABLE\n'
    bad "refusing to print a coverage table: $NOCOVERAGE_WHY"
    info "a missing mount lists as zero, and zero reads as progress or as nothing to do --"
    info "either way it is not a coverage number, so no number is printed."
    info "fix the mount and re-run; the per-box section above says which one."
else
    printf '=== Coverage\n'
    printf '  %-12s %s\n' sources   "$C_TOTAL"
    printf '  %-12s %s\n' done      "$C_DONE"
    printf '  %-12s %s\n' pending   "$C_PEND"
    printf '  %-12s %s\n' exhausted "$C_EXH"
    printf '  %-12s %s\n' recent    "$C_REC"
    printf '  %-12s %s\n' unknown   "$C_UNK"
    printf '  %-12s %s\n' dup       "$C_DUP"
    printf '  %-12s %s\n' GAP       "$C_GAP"
    printf '  %-12s %s\n' lag       "$C_LAG"
    printf '  %-12s %s\n' orphan    "$C_ORPH"
    # Printed as evidence, not as the check: the partition was already asserted
    # fatally above, so this line can only ever read as reconciled. It is here
    # because "no GAP" means nothing without it, and the operator should be able
    # to see that every source landed somewhere without reading the script.
    printf '  %-12s %s source(s), all in exactly one bucket (asserted, not inferred)\n' \
        accounted "$BUCKET_SUM of $C_TOTAL"
    if [ "$C_TINY" -gt 0 ]; then
        printf '  %-12s %s   (present but below MIN_BYTES; the worker re-does them)\n' undersized "$C_TINY"
    fi

    show() {   # <class> <heading> <max>
        local cls="$1" head="$2" max="$3" n
        n="$(count_class "$cls")"
        [ "${n:-0}" -gt 0 ] || return 0
        printf '\n-- %s (%s)\n' "$head" "$n"
        $GREP "^$cls|" "$T/class" | $HEAD -n "$max" \
            | $AWK -F'|' '{ printf "  %s\n      %s\n", $2, $3 }'
        [ "${n:-0}" -gt "$max" ] && printf '  ... and %s more\n' "$(( n - max ))"
        return 0
    }
    show GAP       "GAP -- owned by nobody" 20
    show dup       "duplicated claims" 10
    show exhausted "exhausted after MAX_ATTEMPTS" 10
    show lag       "manifest lag" 3
    show unknown   "unknown" 5
    show orphan    "outputs with no source in the recordings tree (the x86 pool writes this tree too, so some are expected forever)" 5
fi

# ===========================================================================
# Phase 6 -- verdict.
# ===========================================================================
say ""
printf '=== Verdict\n'
if [ "$C_GAP" -gt 0 ]; then
    bad "$C_GAP source(s) are owned by NO box -- they will never be transcoded"
    # What a GAP actually means, derived from the worker's own predicate rather
    # than assumed. owns() is `residue % TOTAL == MY_INDEX`, so TOTAL=1 owns a
    # residue only when MY_INDEX is 0 -- `0 == 1` is false, and cubox-2 sitting at
    # TOTAL=1 therefore owns NOTHING AT ALL. That is the accident this is built to
    # catch: TOTAL raised on cubox-1 first leaves every odd residue owned by
    # nobody, and both boxes look healthy and busy throughout.
    info "the configured TOTALs do not tile the residues. The usual cause is a"
    info "half-finished migration: with TOTAL=1 a box owns a residue only if its"
    info "index is 0, so cubox-2 at TOTAL=1 owns nothing, and raising TOTAL on"
    info "cubox-1 alone strands every residue it no longer claims."
    info "set TOTAL to the same value on every box, then re-run this script."
fi
if [ "$C_DUP" -gt 0 ]; then
    if [ "$STRICT" = "1" ]; then
        bad "$C_DUP source(s) are claimed by more than one box (--strict)"
    else
        warn "$C_DUP source(s) are claimed by more than one box -- wasted work, never corruption"
        info "duplicated claims are the leading indicator of the misconfiguration that causes a GAP"
    fi
fi
if [ "${AUD_BAD:-0}" != "0" ]; then
    bad "$AUD_BAD sampled pair(s) lost or changed their audio streams"
fi
if [ "$C_EXH" -gt 0 ]; then
    warn "$C_EXH source(s) have exhausted MAX_ATTEMPTS and will not be retried"
    info "transcode-ctl clear-skip <path> on the owning box to retry one"
fi
if [ "$INCOMPLETE" -gt 0 ]; then
    warn "$INCOMPLETE box(es) had no readable TOTAL -- the shard arithmetic is INCOMPLETE"
    info "GAP detection is degraded: a zero-owner file is reported as unknown, not as a GAP"
fi
if [ "$UNKNOWNS" -gt 0 ]; then
    warn "$UNKNOWNS question(s) could not be answered"
fi
if [ "$FAILURES" -eq 0 ] && [ "$UNKNOWNS" -eq 0 ] && [ "$INCOMPLETE" -eq 0 ]; then
    printf '  [ ok ] every source is either done or owned by exactly one box\n'
fi

say ""
if [ "$FAILURES" -gt 0 ]; then
    say "FAILED: $FAILURES problem(s)."
    exit 1
fi
if [ "$UNKNOWNS" -gt 0 ] || [ "$INCOMPLETE" -gt 0 ]; then
    say "INCOMPLETE: not every question could be answered. This is not a pass."
    exit 2
fi
say "Coverage is complete."
exit 0

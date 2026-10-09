#!/bin/bash
# Unit harness for configs/transcode/worker.sh -- Mac-side, no box required.
#
# Sources the worker's functions WITHOUT its main/exit tail and exercises the
# pure logic: sharding, the verify gates, the skip list, config parsing. The
# end-to-end path (mount, ffmpeg, atomic rename) is tested on the box, because
# this Mac has no findmnt/flock/timeout and its find is BSD (no -printf), so a
# local end-to-end run would be testing a shim layer rather than the worker.
#
# Usage: ./test-worker.sh
#
# WORKER may be pointed at a MUTATED copy of worker.sh, which is how the guards
# below are themselves checked. It is an override rather than a constant because
# the alternative was measured and is a trap: with a plain assignment here, a
# `WORKER=mutant.sh ./test-worker.sh` run silently tests the REAL file and
# reports a fully green board, so a mutation check reads as "the guard held"
# when nothing was mutated at all. That is item 28's always-true gate wearing a
# test harness. The sibling test-verify-transcode.sh already takes its subject
# this way (VERIFY), and every script in this repo takes env-overrides.

set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORKER="${WORKER:-$REPO/configs/transcode/worker.sh}"
T="$(mktemp -d /tmp/wtest.XXXXXX)"
PASS=0; FAIL=0

# The tally is FILE-BACKED, and that is not belt-and-braces. Half the sections
# below run their checks inside ( ) subshells, because they mutate TOTAL and HOST
# and must not leak that into the next section -- and an in-memory counter
# incremented inside a subshell dies with it. Measured: three checks printed
# [FAIL] while the summary read "0 failed" and the harness exited 0. The failure
# mode is the one this project keeps collecting -- a gate that reports, and
# reports wrong -- inside the tool that exists to catch it. A write to a file
# survives both ( ) and $( ), so the file is the single authority and the printed
# counters are re-derived from it at the end.
RESULTS="$T/results"
: > "$RESULTS"
ok()  { PASS=$((PASS+1)); printf 'ok\n'  >> "$RESULTS"; printf '  [ ok ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf 'bad\n' >> "$RESULTS"; printf '  [FAIL] %s\n' "$*"; }
chk() { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 -- got '$2', want '$3'"; fi; }

# Two shims for tools this Mac lacks and the boxes have. Both are pure
# passthroughs, so they cannot make a failing test pass -- but they DO mean the
# artifact gates below run against the real ffmpeg/ffprobe rather than a stub
# that could only confirm its own expectations (item 26).
#
# EACH IS INSTALLED ONLY WHERE THE REAL TOOL CANNOT DO THE JOB, and that condition
# is not tidiness. This file also runs ON a CuBox -- the item 68 and
# pass-boundary guards below can only run there -- and on GNU coreutils these two
# shims are not pass-throughs, they are SHADOWS. Measured on cubox-1, 2026-10-03:
# `stat -f %m F` means "report on the filesystem" to GNU stat, so the stat shim
# errored, stall_watch's mtime half read EMPTY on every sample, its freeze counter
# could never advance, and the deadlock case spun against a stub that never dies --
# two hours, killed by hand. And the timeout shim DISCARDS the duration, so every
# `timeout N` in this file silently became unbounded, which is an item 80 vacuous
# guard inside the harness that exists to catch them. Handing the box its own
# crippled copy of coreutils is the whole defect.
SHIM="$T/shim"; mkdir -p "$SHIM"
if ! timeout --version >/dev/null 2>&1; then
cat > "$SHIM/timeout" <<'SH'
#!/bin/bash
# macOS has no timeout(1). ENFORCE the duration.
#
# This shim used to drop "-s SIG <duration>" with a bare `shift` and run the command
# UNBOUNDED, which turned every `timeout N` in this harness into an item-80 vacuous
# guard -- a guard inside the harness that exists to catch them, which is item 89's
# "Green names a host" exactly. The comment above it diagnosed that and then offered
# conditional installation as the fix, which repairs the CuBox direction and not this
# one. Worse, PATH="$SHIM:$PATH" sits above the flock/timeout gates that decide whether
# the item-68 and item-87 guards may run: `command -v timeout` was satisfied by this
# file's own shim, so a regression there would have HUNG the harness instead of
# reporting rc=124. A faithful shim is what makes those gates honest, so enforce.
#
# perl is the interpreter macOS guarantees; nothing has to be installed. Exit 124 on
# timeout, 128+N for a signal death, else the child's status -- matching GNU timeout,
# which returns 124 for a timeout regardless of which signal -s named.
sig="TERM"
while [ $# -gt 0 ]; do
    case "$1" in
        -s) sig="$2"; shift 2 ;;
        -k) shift 2 ;;
        -*) shift ;;
        *)  break ;;
    esac
done
dur="$1"; shift
exec perl -e '
    my ($d, $sig, @cmd) = @ARGV;
    my $pid = fork();
    exit 125 unless defined $pid;
    if ($pid == 0) { exec @cmd; exit 127 }
    $SIG{ALRM} = sub { kill $sig, $pid; exit 124 };
    alarm $d;
    waitpid($pid, 0);
    my $st = $?;
    exit(128 + ($st & 127)) if ($st & 127);
    exit($st >> 8);
' "$dur" "$sig" "$@"
SH
chmod +x "$SHIM/timeout"
fi
if ! stat -c %Y / >/dev/null 2>&1; then
cat > "$SHIM/stat" <<'SH'
#!/bin/bash
# macOS stat is BSD: no -c. Translate the formats the worker uses.
# %s = size (is_done, verify_artifact); %Y = mtime as epoch seconds
# (stall_watch's "is ffmpeg still writing reports?" half).
if [ "$1" = "-c" ]; then
    fmt="$2"; shift 2
    case "$fmt" in
        %s) exec /usr/bin/stat -f %z "$@" ;;
        %Y) exec /usr/bin/stat -f %m "$@" ;;
        *)  echo "stat shim: unsupported format '$fmt'" >&2; exit 1 ;;
    esac
fi
exec /usr/bin/stat "$@"
SH
chmod +x "$SHIM/stat"
fi
PATH="$SHIM:$PATH"

# Source the worker minus its trailing main() and the lock/exec block.
sed -n '1,/^main() {/p' "$WORKER" | sed '$d' > "$T/funcs.sh"
grep -q 'verify_artifact()' "$T/funcs.sh" || { echo "FATAL: split failed"; exit 1; }
grep -q '^main() {' "$T/funcs.sh" && { echo "FATAL: main leaked in"; exit 1; }

export STATE_DIR="$T/state" SRC_ROOT="$T/src" OUT_ROOT="$T/out"
# STORAGE_IP and TRANSCODED_PATH are set PLAINLY, not exported, and that is the
# point rather than an oversight. worker.sh calls a variable present in `env` an
# external key and lets it outrank the per-device config -- and the reload case
# below sets STORAGE_IP FROM a config file and expects it to take. Exporting these
# would quietly disable its own subject.
#
# This mirrors the worker exactly: on a real box the same two arrive from
# /etc/cubox-fleet.env, which worker.sh sources plainly for the same reason. The
# worker no longer has a literal default for them, so the fixture must supply
# them the way an image does, or the suite is not modelling a box. Both values are
# fixtures: nothing here mounts, and neither names a real host.
STORAGE_IP=192.0.2.50
TRANSCODED_PATH=/tmp/fixture-transcoded
mkdir -p "$STATE_DIR" "$SRC_ROOT" "$OUT_ROOT"

# shellcheck disable=SC1090
. "$T/funcs.sh"

echo "=== config parsing (environment wins) ==="
printf '# a comment\nTOTAL=2\nMAX_ATTEMPTS=5\n\nBAD KEY=1\n\n' > "$STATE_DIR/config"
( load_config "$STATE_DIR/config"; chk "TOTAL from file" "$TOTAL" "2"; \
  chk "MAX_ATTEMPTS from file" "$MAX_ATTEMPTS" "5" )
# Environment-wins needs BOTH directions checked, because either rule on its own
# satisfies one of them. The mechanism is ENV_SNAPSHOT (worker.sh line 120, taken
# once at process start) plus is_external_key, and a single check cannot tell the
# snapshot rule from the OLD rule it replaced -- "skip the key if it is already
# non-empty" -- because TOTAL=9 is non-empty under both. Measured: reverting
# is_external_key to the old test left a single environment-wins check GREEN.
#
#   (a) NOT in the snapshot -> the FILE wins. This is the case the old rule got
#       wrong: 9 is already non-empty, so the old rule would skip and hold 9,
#       while the correct answer is the file's 2.
#   (b) IN the snapshot -> the ENVIRONMENT wins. `TOTAL=9 ./worker.sh` reaches the
#       script as an EXPORTED variable, which is exactly what `env` shows, so the
#       export is load-bearing; a bare assignment would not appear. Re-taking the
#       snapshot here is not a workaround -- it is the only faithful way to
#       simulate a fresh process, since the real one is taken before any of this.
( TOTAL=9; load_config "$STATE_DIR/config"; \
  chk "a non-external value is overridden by the file" "$TOTAL" "2" )
( export TOTAL=9; ENV_SNAPSHOT="$(env 2>/dev/null)"; load_config "$STATE_DIR/config"; \
  chk "environment wins over the config file" "$TOTAL" "9" )
( TOTAL=1; load_config "$T/nonexistent"; chk "missing config is not fatal" "$TOTAL" "1" )
printf 'TOTAL=$(touch /tmp/wtest-pwned)\n' > "$STATE_DIR/config.pwn"
( load_config "$STATE_DIR/config.pwn"; [ -e /tmp/wtest-pwned ] && bad "config injected a command" || ok "config value is literal, not evaluated" )
rm -f /tmp/wtest-pwned "$STATE_DIR/config.pwn"

echo "=== shard index from hostname ==="
( HOST=cubox-1; compute_index; chk "cubox-1 -> index 0" "$MY_INDEX" "0" )
( HOST=cubox-2; compute_index; chk "cubox-2 -> index 1" "$MY_INDEX" "1" )
( HOST=weirdbox; compute_index; chk "unknown host -> index 0 (safe)" "$MY_INDEX" "0" )

echo "=== TOTAL validation ==="
# A garbage TOTAL is COERCED, not fatal: the box keeps working and claims
# everything (safe -- duplicate consideration is harmless under atomic rename,
# and it surfaces as 'dup' rather than as silent GAP). What must be true is that
# it coerces AND that it says so. An index that cannot exist IS fatal.
( TOTAL=1 MY_INDEX=0; validate_total >/dev/null 2>&1; chk "TOTAL=1 idx=0 ok" "$?" "0" )
# validate_total is called IN THIS SHELL, not inside $( ). It coerces by
# ASSIGNING TOTAL=1, and an assignment made in a command substitution dies with
# it -- which is exactly why both coercion checks used to print [FAIL] against a
# worker that coerces correctly: the harness was reading the parent's unchanged 0.
# Its CONFIG-BAD lines go to stderr (log() writes to >&2), so they are captured
# from a file rather than from a substitution, and rc is read from `$?` rather
# than from the assignment's status.
( TOTAL=0 MY_INDEX=0
  validate_total 2>"$T/err-t0"; rc=$?
  chk "TOTAL=0 still runs (coerced, not fatal)" "$rc" "0"
  chk "TOTAL=0 coerced to 1" "$TOTAL" "1"
  err="$(cat "$T/err-t0")"
  case "$err" in *CONFIG-BAD*) ok "TOTAL=0 said CONFIG-BAD loudly" ;; *) bad "TOTAL=0 coerced SILENTLY: '$err'" ;; esac )
( TOTAL=abc MY_INDEX=0
  validate_total 2>"$T/err-tabc"; rc=$?
  chk "TOTAL=abc still runs (coerced, not fatal)" "$rc" "0"
  chk "TOTAL=abc coerced to 1" "$TOTAL" "1"
  err="$(cat "$T/err-tabc")"
  case "$err" in *CONFIG-BAD*) ok "TOTAL=abc said CONFIG-BAD loudly" ;; *) bad "TOTAL=abc coerced SILENTLY: '$err'" ;; esac )
( TOTAL='1 2' MY_INDEX=0; validate_total >/dev/null 2>&1; chk "TOTAL with a space coerced" "$TOTAL" "1" )
( TOTAL=2 MY_INDEX=2; validate_total >/dev/null 2>&1; chk "index >= TOTAL refused" "$?" "1" )

echo "=== numeric coercion: the crash loop and the unbounded retry cap ==="
# #82. FREE_FACTOR reached `$(( largest * FREE_FACTOR / 1024 ))` (worker.sh:490)
# with no validation anywhere, and under `set -u` a non-numeric value there is a
# FATAL bash error. The unit is Restart=always / RestartSec=60 /
# StartLimitIntervalSec=0, so the box crash-looped once a minute with "unbound
# variable" as its only journal line -- a permanent, self-inflicted outage from
# one edit to a file config.default invites the operator to edit.
#
# MAX_ATTEMPTS failed in the SILENT direction instead, which is worse: garbage
# makes `[ n -ge $MAX_ATTEMPTS ]` return 2, the `if` reads that as false, and the
# retry cap becomes UNBOUNDED -- item 60's reprobed-forever symptom coming back in
# through the config file.
#
# RUN THROUGH THE REAL BINARY, not by calling coerce_numerics() directly. That is
# the whole point here: the defect was an ORDERING property (load_config ->
# coerce_numerics -> the arithmetic), so a test that calls the function itself
# proves the function works and says nothing about whether anything calls it. It
# is also why the assertion is on the RENDERED value rather than on the variable:
# --showconf is documented as "the effective configuration, defaults already
# applied", so if coercion did not run the garbage would print here.
cp "$STATE_DIR/config" "$T/config.bak"
printf 'FREE_FACTOR=two\nMAX_ATTEMPTS=x\n' > "$STATE_DIR/config"
out="$(timeout 20 bash "$WORKER" --showconf 2>&1)"; rc=$?
cp "$T/config.bak" "$STATE_DIR/config"
chk "the worker survives a non-numeric FREE_FACTOR" "$rc" "0"
chk "FREE_FACTOR renders as the default" \
    "$(printf '%s\n' "$out" | awk '$1=="FREE_FACTOR"{print $2}')" "3"
chk "MAX_ATTEMPTS renders as the default (so the cap is bounded)" \
    "$(printf '%s\n' "$out" | awk '$1=="MAX_ATTEMPTS"{print $2}')" "3"
case "$out" in
    *CONFIG-BAD*) ok "and it said CONFIG-BAD rather than coercing silently" ;;
    *) bad "it coerced SILENTLY -- the operator never learns the config was wrong" ;;
esac

echo "=== sharding partition: every file owned exactly once ==="
( TOTAL=1 MY_INDEX=0
  unowned=0
  # 200 synthetic paths; with TOTAL=1 every one must be owned by index 0.
  i=0; while [ $i -lt 200 ]; do
      owns "Show/Recording_$i.ts" || unowned=$((unowned+1)); i=$((i+1))
  done
  chk "TOTAL=1: unowned count" "$unowned" "0" )
# TOTAL=2 is the case that is actually ABOUT partitioning, and it must go through
# owns() itself. The first version never called it: it re-derived the arithmetic
# inline (`m=$(( 0x${key:0:8} % 2 ))`) in a subshell where MY_INDEX was not even set,
# so the worker's own index never entered the test, and `case "$m" in 0|1|*)` made
# "neither" unreachable -- a count that structurally could not be non-zero. That is
# item 72's shape: a fixture that types the rule a second time agrees with any bug in
# the rule. Measured: replacing owns()'s body with `... -eq 0` -- every box claiming
# index 0's class, i.e. both CuBoxes transcoding the same files -- left 153 passed,
# 0 failed.
#
# So assert the property that matters, by asking owns() as BOTH indices: every file
# is owned by exactly one of them. A MY_INDEX-ignoring owns() gives 0 owners for one
# residue class and 2 for the other, and both counters go red.
( TOTAL=2
  gap=0; dup=0; a0=0
  i=0; while [ $i -lt 400 ]; do
      rel="Show/Recording_$i.ts"
      a=0; b=0
      MY_INDEX=0; owns "$rel" && a=1
      MY_INDEX=1; owns "$rel" && b=1
      [ "$a" -eq 1 ] && a0=$(( a0 + 1 ))
      case "$(( a + b ))" in
          1) ;;
          0) gap=$(( gap + 1 )) ;;
          *) dup=$(( dup + 1 )) ;;
      esac
      i=$(( i + 1 ))
  done
  chk "TOTAL=2: files owned by NO index (a GAP)"        "$gap" "0"
  chk "TOTAL=2: files owned by MORE THAN ONE index"     "$dup" "0"
  # The partition must also be non-degenerate. Without this, an owns() that returns
  # false for everything would satisfy gap=0/dup=0 only by also being caught above --
  # but a class split of 400/0 would not, and that is the second way to lose the
  # load-balancing property while every count above stays green.
  chk "TOTAL=2: index 0 owns a proper, non-empty subset" \
      "$([ "$a0" -gt 0 ] && [ "$a0" -lt 400 ] && echo yes)" "yes" )

echo "=== sharding is stable and path-relative ==="
( k1="$(key_of "A/x.ts")"; k2="$(key_of "A/x.ts")"; chk "key is deterministic" "$k1" "$k2" )
( k1="$(key_of "A/x.ts")"; k2="$(key_of "B/x.ts")"; \
  chk "same basename, different dir -> different key" "$([ "$k1" != "$k2" ] && echo diff)" "diff" )

echo "=== bitrate derivation and clamping ==="
( BR=""; chk "3.45 Mb/s -> 4140k" "$(compute_br 3450000)" "4140k" )
( BR=""; chk "5.10 Mb/s -> 6120k" "$(compute_br 5100000)" "6120k" )
( BR=""; chk "tiny source clamps up to 2500k" "$(compute_br 100000)" "2500k" )
( BR=""; chk "huge source clamps down to 12000k" "$(compute_br 99000000)" "12000k" )
( BR=""; chk "missing bitrate -> 8000k" "$(compute_br '')" "8000k" )
( BR=""; chk "N/A bitrate -> 8000k" "$(compute_br 'N/A')" "8000k" )
( BR="6000k"; chk "BR override wins" "$(compute_br 3450000)" "6000k" )

echo "=== skip list keyed by md5, not by path substring ==="
SKIPLIST="$T/skiplist"; : > "$SKIPLIST"
k=abcdef0123456789abcdef0123456789
chk "fresh path has 0 attempts" "$(skip_attempts $k)" "0"
chk "first bump -> 1" "$(skip_bump $k 'Show/a.ts')" "1"
chk "second bump -> 2" "$(skip_bump $k 'Show/a.ts')" "2"
chk "attempts persisted" "$(skip_attempts $k)" "2"
chk "exactly one line for one key" "$(grep -c . "$SKIPLIST")" "1"
# The substring hazard the md5 key exists to avoid: b/a.ts must not inherit a.ts's strikes.
k2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
chk "sibling path is independent" "$(skip_attempts $k2)" "0"
printf 'zzz 7 2026-01-01T00:00:00Z Show/other.ts\n' >> "$SKIPLIST"
chk "other key untouched" "$(skip_attempts zzz)" "7"
chk "bump did not disturb the other key" "$(skip_bump $k 'Show/a.ts')" "3"

echo "=== done-test uses a SIZE FLOOR, not existence ==="
OUT_MOUNT="$OUT_ROOT"
mkdir -p "$OUT_ROOT/Show"
# Fixture names are the OUTPUT names, not the source names: is_done maps
# Show/good.ts -> Show/good.mp4 via ${f%.*}.mp4, matching the pvr pool's
# base="${path%.*}". Naming them good.ts.mp4 tested a path the worker never
# builds. (macOS also has no seq, so the old 2000-byte fixture was 0 bytes and
# the test failed for a second, unrelated reason -- dd is portable.)
: > "$OUT_ROOT/Show/zero.mp4"                          # the 12-byte-class failure
printf 'small' > "$OUT_ROOT/Show/tiny.mp4"
dd if=/dev/zero of="$OUT_ROOT/Show/good.mp4" bs=2048 count=1 2>/dev/null
[ -s "$OUT_ROOT/Show/good.mp4" ] || bad "fixture good.mp4 was not created"
MIN_BYTES=1048576
chk "zero-byte mp4 is NOT done"   "$(is_done 'Show/zero.ts' && echo done || echo todo)" "todo"
chk "5-byte mp4 is NOT done"      "$(is_done 'Show/tiny.ts' && echo done || echo todo)" "todo"
chk "2 KB mp4 is NOT done"        "$(is_done 'Show/good.ts' && echo done || echo todo)" "todo"
chk "missing mp4 is NOT done"     "$(is_done 'Show/none.ts' && echo done || echo todo)" "todo"
MIN_BYTES=1000
chk "2 KB mp4 IS done at floor 1000" "$(is_done 'Show/good.ts' && echo done || echo todo)" "done"
chk "5-byte mp4 still NOT done"      "$(is_done 'Show/tiny.ts' && echo done || echo todo)" "todo"

echo "=== verify_artifact gates (REAL ffmpeg artifacts, REAL ffprobe) ==="
# A stub ffprobe here would only confirm its own expectations -- the exact
# always-true gate this project keeps writing (items 26/28/33/35). So the
# artifacts are real encodes and the instrument is the real ffprobe, which is
# also what proves the worker's three-line parse of a combined
# `-show_entries stream=... -show_entries format=duration` call is even valid.
FF_R="$(command -v ffmpeg 2>/dev/null)"
FP_R="$(command -v ffprobe 2>/dev/null)"
if [ -z "$FF_R" ] || [ -z "$FP_R" ]; then
    # WHICH HOST SKIPS WHAT IS THE OTHER WAY ROUND FROM WHAT YOU WOULD GUESS.
    # Measured 2026-10-03: cubox-1 has no `ffmpeg` on PATH -- the fleet's only
    # build was at /usr/lib/jellyfin-ffmpeg-v4l2/bin/ -- so this section RUNS on
    # the Mac and is SKIPPED on the box, while the item 68 and pass-boundary
    # guards below are SKIPPED on the Mac (no flock) and RUN on the box. Neither
    # host runs the whole file: 153 checks here, 136 there, 0 failed on both.
    #
    # THAT ASYMMETRY IS ENDING (docs/12 task 3): the fleet's FFmpeg moves to
    # /usr/bin/ffmpeg, so the box gains an ffmpeg on PATH and starts running these
    # gates too. The direction is the good one -- more coverage on the box, which
    # is where the fleet is -- but the two counts converge and "136 on the box"
    # stops being a number to hold (item 89: green names a host).
    echo "  [----] no local ffmpeg/ffprobe: artifact gates SKIPPED (not passed)"
else
    # verify_artifact reads $FFPROBE, not $FP_R -- without this it invoked the
    # worker's default (then /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe), which does
    # not exist on the Mac, so every gate failed against a healthy artifact. That is
    # the same class of bug the gates exist to catch, one level up in the harness.
    FF="$FF_R"; FFPROBE="$FP_R"
    export FF FFPROBE
    A="$T/art"; mkdir -p "$A"
    "$FF_R" -v error -y -f lavfi -i "testsrc=size=192x108:rate=25" \
        -f lavfi -i "sine=frequency=440" -t 4 \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -f mpegts "$A/src.ts" 2>/dev/null
    "$FF_R" -v error -y -nostdin -i "$A/src.ts" -vf yadif=0:-1:0 \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -f mp4 "$A/ok.mp4" 2>/dev/null
    "$FF_R" -v error -y -nostdin -i "$A/src.ts" -flags +ilme+ildct \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -f mp4 "$A/ilace.mp4" 2>/dev/null
    "$FF_R" -v error -y -nostdin -i "$A/src.ts" -vf yadif=0:-1:0 \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -an -f mp4 "$A/noaudio.mp4" 2>/dev/null
    "$FF_R" -v error -y -nostdin -i "$A/src.ts" -vf yadif=0:-1:0 \
        -c:v mpeg4 -pix_fmt yuv420p -c:a aac -f mp4 "$A/mpeg4.mp4" 2>/dev/null

    # The artifacts are the authority for their own duration; the `dur` argument
    # is what the worker *claims* the source was, so varying it exercises the
    # ratio gate in both directions against one real file.
    OD="$("$FP_R" -v error -select_streams v:0 -show_entries format=duration \
          -of default=nw=1:nk=1 "$A/ok.mp4" 2>/dev/null | tr -d '\r' | head -1)"
    case "$OD" in ''|*[!0-9.]*)
        echo "  [----] could not read the artifact duration ('$OD'): gates SKIPPED" ;;
    *)
        ok "generated real artifacts; ok.mp4 is ${OD}s"
        ratio_dur() { awk -v o="$OD" -v f="$1" 'BEGIN{printf "%.4f", o*f}'; }
        MIN_BYTES=1000

        chk "healthy transcode output passes" \
            "$(verify_artifact "$A/ok.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "0"
        chk "rc=1 fails"   "$(verify_artifact "$A/ok.mp4" "$OD" transcode 1   >/dev/null 2>&1; echo $?)" "1"
        chk "rc=137 fails" "$(verify_artifact "$A/ok.mp4" "$OD" transcode 137 >/dev/null 2>&1; echo $?)" "1"
        chk "rc=124 fails" "$(verify_artifact "$A/ok.mp4" "$OD" transcode 124 >/dev/null 2>&1; echo $?)" "1"

        # field_order: the gate must fire on the transcode path and be ABSENT on
        # the copy path -- asserting it there would be vacuously true (item 26).
        chk "still-interlaced FAILS on the transcode path" \
            "$(verify_artifact "$A/ilace.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "...but PASSES on the copy path (gate is path-scoped, not vacuous)" \
            "$(verify_artifact "$A/ilace.mp4" "$OD" copy 0 >/dev/null 2>&1; echo $?)" "0"

        chk "non-h264 output fails" \
            "$(verify_artifact "$A/mpeg4.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "no audio stream fails" \
            "$(verify_artifact "$A/noaudio.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"

        chk "duration 97% passes"  "$(verify_artifact "$A/ok.mp4" "$(ratio_dur 1.03)" transcode 0 >/dev/null 2>&1; echo $?)" "0"
        chk "duration 103% passes" "$(verify_artifact "$A/ok.mp4" "$(ratio_dur 0.97)" transcode 0 >/dev/null 2>&1; echo $?)" "0"
        chk "duration 94% fails (truncated)" "$(verify_artifact "$A/ok.mp4" "$(ratio_dur 1.06)" transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "duration 50% fails"   "$(verify_artifact "$A/ok.mp4" "$(ratio_dur 2.0)"  transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "duration 200% fails"  "$(verify_artifact "$A/ok.mp4" "$(ratio_dur 0.5)"  transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "zero source duration fails"     "$(verify_artifact "$A/ok.mp4" 0  transcode 0 >/dev/null 2>&1; echo $?)" "1"
        chk "unreadable source duration fails" "$(verify_artifact "$A/ok.mp4" '' transcode 0 >/dev/null 2>&1; echo $?)" "1"

        MIN_BYTES=104857600
        chk "artifact below the size floor fails" \
            "$(verify_artifact "$A/ok.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"
        MIN_BYTES=1000
        chk "missing artifact fails" \
            "$(verify_artifact "$A/nope.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"

        # The reason the size floor exists: an existence-only test would call the
        # tree's 12 zero-byte mp4s finished forever.
        : > "$A/zero.mp4"
        chk "zero-byte artifact fails" \
            "$(verify_artifact "$A/zero.mp4" "$OD" transcode 0 >/dev/null 2>&1; echo $?)" "1"
        ;;
    esac
fi

echo "=== the copy path preserves ALL audio tracks (0:a, not 0:a:0) ==="
grep -q -- '-map 0:a ' "$WORKER" && ok "transcode uses -map 0:a" || bad "transcode does not use -map 0:a"
grep -q -- '-map 0:a -c:v copy' "$WORKER" && ok "copy path uses -map 0:a" || bad "copy path does not use -map 0:a"

echo "=== structural guards the plan calls mandatory ==="
# Comment lines are stripped first. The worker's header documents the things it
# DELIBERATELY does not do (no -threads cap, no dmesg -c), so a naive grep over
# the whole file reports a violation for a file whose whole point is that it
# contains none. Check the code, not the prose about the code.
CODE="$T/code.sh"; grep -v '^[[:space:]]*#' "$WORKER" > "$CODE"
# -e, not --: `has -- '-threads'` would pass "--" as $1 and grep for a literal
# double hyphen, which matches almost every line. Every guard below would have
# passed for that reason alone.
has() { grep -q -e "$1" "$CODE"; }

has '-f mp4' && ok "-f mp4 present (a .part suffix cannot imply a muxer)" || bad "-f mp4 missing"
has '-movflags +faststart' && ok "+faststart present" || bad "+faststart missing"
has '-vf yadif=0:-1:0' && ok "yadif present" || bad "yadif missing"
has 'h264_v4l2m2m' && ok "VPU encoder selected" || bad "VPU encoder missing"
has '\-threads' && bad "-threads cap present (operator chose unbounded)" || ok "no -threads cap in code"
has 'scale=' && bad "scale filter present (10x CPU, plan forbids)" || ok "no scale filter in code"
has 'dmesg -c' && bad "dmesg -c present in code (item 40)" || ok "no dmesg -c in code"
has '\-\-move' && bad "--move present (klibc trap)" || ok "no klibc --move"
has 'set -euo' && bad "set -e present (one job failure must not kill the pass)" || ok "no set -e"
has 'timeout -s KILL' && ok "timeout -s KILL present" || bad "no timeout -s KILL"
has 'soft,vers=3' && ok "write mount is soft" || bad "write mount is not soft"
has 'flock -w 3600' && ok "flock -w (blocking), not -n" || bad "flock is not blocking"
has 'mv -f "$tmp" "$final"' && ok "publish is a bare mv -f (rename(2))" || bad "publish is not an atomic rename"
has '$HOST.part' && ok "temp carries the host token" || bad "temp does not carry the host token"
# The item-52 deadlock fix, and its PLACEMENT. `-max_interleave_delta` is an OUTPUT
# option (`E` in `ffmpeg -h full`); given before the input it is silently inert and
# the wedge returns with nothing to show for it -- which is how the first attempt at
# this fix was mis-tested. So presence is only half the guard; the second half is the
# order, and it is why this is a range check over run_transcode()'s own argv rather
# than a grep over the file (item 98).
has '\-max_interleave_delta 1' && ok "interleave escape forced (the item-52 fix)" \
    || bad "-max_interleave_delta 1 missing: the item-52 deadlock returns"
awk '/^run_transcode\(\)/,/^}/' "$WORKER" | awk '
    /-i "\$src"/            { i=NR }
    /-max_interleave_delta/ { m=NR }
    /\$tmp" > "\$logf"/     { o=NR }
    END { exit !(m && i && o && m > i && m < o) }' \
    && ok "-max_interleave_delta sits after the input, before the output" \
    || bad "-max_interleave_delta is not an output option here (silently inert)"
# -e is also what makes the NEGATIVE guards meaningful: they were the ones
# silently passing above.
has 'init_hw_device' && bad "init_hw_device present (this build rejects it)" || ok "no init_hw_device"

# ---------------------------------------------------------------------------
# Config reload. The config is read once per PROCESS, so in loop mode an operator
# edit to /mnt/state/transcode/config would be inert until a restart -- while
# `--showconf` reported the new value and the pass used the old one. These four
# guards cover the fix and its load-bearing subtlety.
#
# Note the third one has to match a KEY line, not the word. The unit's comment
# explains at length why there is no EnvironmentFile=, so a plain grep for the
# word matches the explanation and reports the opposite of the truth.
#
# The first one has the same disease one layer in, and it was found by mutation-
# testing these four guards rather than by reading them: `grep -q reload_config`
# over pass()'s body matched the COMMENT inside pass() that explains the reload,
# so deleting the actual call left the guard green. It is anchored to a command
# line now. Both are the false-check shape this project keeps hitting -- and this
# time the check was written, and wrong, in the same sitting.
# ---------------------------------------------------------------------------
# The subject of the first guard is now pass_body(), not pass(): 2026-10-02 moved
# the lock to per-pass and pass() became a two-line wrapper around pass_body()
# (see docs/08 item 87). The scan is anchored to the function that HOLDS the
# body, which is the whole point of anchoring it to a command line in the first
# place -- a guard that names a function has to be re-pointed when the function
# moves, and the failure it produces when that is forgotten is a red check for an
# invariant that still holds. Renamed from pass_body to pass_src so it is not
# mistaken for the worker's own pass_body().
pass_src() { awk '/^pass_body\(\) \{/,/^\}/' "$CODE" 2>/dev/null; }
load_body() { awk '/^load_config\(\) \{/,/^\}/' "$CODE" 2>/dev/null; }

if pass_src | grep -qE '^[[:space:]]*reload_config[[:space:]]*$'; then
    ok "pass() re-reads the config (an operator edit lands on the next pass)"
else
    bad "pass() does not re-read the config -- an edit would be inert until a restart"
fi

if load_body | grep -qF 'CONFIG_KEYS="$CONFIG_KEYS $key"'; then
    ok "load_config records only keys it supplied (an external override survives a reload)"
else
    bad "load_config does not record supplied keys -- reload would unset an operator override"
fi

if grep -qE '^[[:space:]]*EnvironmentFile=' configs/transcode/cubox-transcode.service; then
    bad "unit carries EnvironmentFile= -- it shadows the config file and makes edits inert"
else
    ok "unit carries no EnvironmentFile= key (the worker is the only reader)"
fi

if awk '/^reload_config\(\) \{/,/^\}/' "$CODE" 2>/dev/null | grep -q 'set_defaults'; then
    ok "reload_config re-applies defaults (a key removed from the file reverts)"
else
    bad "reload_config does not re-apply defaults -- a removed key would keep its old value"
fi

# ---------------------------------------------------------------------------
# Config reload, BEHAVIOURALLY -- against the sourced functions, not a re-parse.
#
# The four guards above are structural and they were mutation-tested (each was
# confirmed to go red when its target was removed), but none of them can show
# that a live edit actually lands. Behaviour is where the two real bugs were, and
# both were invisible to every structural check:
#
#   - clearing CONFIG_KEYS alone does not work, because set_defaults has already
#     populated every key with a default and the old "already non-empty" test for
#     environment-wins read a DEFAULT as an override. Measured: an edit to TOTAL
#     took effect once, then a later edit reverted to 1 and stuck there.
#   - OUT_EXPORT is DERIVED from STORAGE_IP/TRANSCODED_PATH, so `:-` froze the
#     first computation and the worker would mount the old export while
#     show-config printed the new inputs.
#
# STATE_DIR is pointed at a scratch dir (reload_config reads $STATE_DIR/config)
# and restored afterwards.
# ---------------------------------------------------------------------------
SAVE_STATE_DIR="$STATE_DIR"
STATE_DIR="$T/cfgtest"; mkdir -p "$STATE_DIR"
cfg="$STATE_DIR/config"

printf 'TOTAL=2\n' > "$cfg"
load_config "$cfg"; set_defaults; compute_index
chk "config reload: a fresh read honours the file"      "$TOTAL" "2"

printf 'TOTAL=3\n' > "$cfg"; reload_config
chk "config reload: a live edit lands on the next pass" "$TOTAL" "3"

printf '# TOTAL removed\n' > "$cfg"; reload_config
chk "config reload: removing a key reverts to default"  "$TOTAL" "1"

printf 'TOTAL=4\n' > "$cfg"; reload_config
chk "config reload: re-adding a key works (was stuck before)" "$TOTAL" "4"

printf 'STORAGE_IP=10.9.9.9\nTRANSCODED_PATH=/zzz\n' > "$cfg"; reload_config
chk "config reload: OUT_EXPORT recomputed from its inputs" "$OUT_EXPORT" "10.9.9.9:/zzz"

printf 'TOTAL=2\n' > "$cfg"; reload_config
chk "config reload: back to a file value after derived"  "$TOTAL" "2"

printf 'IFS=,\nPATH=/nonexistent\nLD_PRELOAD=/evil.so\nENV_SNAPSHOT=x\nTOTAL=5\n' > "$cfg"
load_config "$cfg" 2>/dev/null
case "$PATH" in
    /nonexistent*) bad "config deny-list: PATH was taken from the config file" ;;
    *)             ok  "config deny-list: PATH/IFS/LD_PRELOAD refused" ;;
esac
chk "config deny-list: a good key beside refusals still applies" "$TOTAL" "5"
command -v grep >/dev/null \
    && ok "config deny-list: the shell still works after parsing them" \
    || bad "config deny-list: the shell was broken by the config parse"

rm -rf "$STATE_DIR"; STATE_DIR="$SAVE_STATE_DIR"

# Every check in this section was mutation-tested: each of the seven bugs below
# was reintroduced one at a time and the harness confirmed to go RED for it --
# load_config back to the old "already non-empty" env test, OUT_EXPORT frozen
# with :- instead of recomputed, reload_config without set_defaults, without the
# unset loop, pass() without the reload call, load_config not recording supplied
# keys, and the unit regaining an EnvironmentFile= KEY. Removing set_defaults is
# detected twice over: the structural guard fires and the harness then dies on an
# unbound TOTAL, which is the loud end of the range rather than a wrong value.
#
# The mutation harness itself hit this project's oldest trap while being written.
# Its predicate was the bare string "load_config", which is a SUBSTRING of
# "reload_config" -- so the green line "reload_config re-applies defaults" counted
# as a hit and the check reported CANNOT FAIL against a mutation that had in fact
# been caught. Item 26's rule, in the tool that exists to enforce item 26's rule.
# Predicates here must be anchored to the check they mean.

# ---------------------------------------------------------------------------
# The last-run record must say WHICH MODE produced it, and status() must not
# report a dry run as a pass.
#
# The defect this guards: pass() writes $STATE_DIR/run/$HOST.last, --dry-run
# routes into pass(), and status() printed that file under a CONSTANT "last
# pass:" label. So a diagnostic the tool documents as claiming nothing caused the
# box to report a completed pass that had done no work -- when no pass had run at
# all. Measured on cubox-1, 2026-09-24: a dry run left
# `...|mode=dry|sources=13 done=0 ... would=13 ...` on disk and `--status` then
# printed it as a pass.
#
# It is the probe.log defect's sibling and the worse of the two, because that
# mark is a file a human might read while this record is MACHINE-READ: the
# misrepresentation is handed straight back to the operator as an authoritative
# readout, by the one command that answers "what has this box actually done".
#
# BEHAVIOURAL, deliberately, and not a grep for "mode=dry" inside status(). That
# guard is satisfied by the COMMENT that explains the branch -- the always-true
# shape the delivery section below was rewritten to remove, and the shape this
# project has now written by accident often enough to have a name for it. The
# question is what status() PRINTS for a given record, so the test writes records
# and reads the output.
#
# Both directions, because either rule alone passes on one of them: a reader that
# labelled everything dry would pass the first pair, and one that labelled
# nothing dry would pass the second.
# ---------------------------------------------------------------------------
mkdir -p "$STATE_DIR/run"
LAST="$STATE_DIR/run/$HOST.last"

printf '%s|mode=dry|sources=13 done=0 mine=13 jobs=0 would=13\n' \
    '2026-01-01T00:00:00Z' > "$LAST"
out="$(status 2>/dev/null)"
case "$out" in
    *'last run : '*) ok "last-run record: a mode=dry record is labelled last-run" ;;
    *)               bad "last-run record: a mode=dry record is NOT labelled last-run" ;;
esac
case "$out" in
    *'DRY RUN'*) ok "last-run record: a dry run says it did no work" ;;
    *)           bad "last-run record: a dry run does not say it did no work" ;;
esac
case "$out" in
    *'last pass:'*) bad "last-run record: a dry run was reported as a PASS" ;;
    *)              ok "last-run record: a dry run is not reported as a pass" ;;
esac

# The control, and the half that guards BACKWARD COMPATIBILITY rather than the
# defect. Every record written before the mode field existed has no mode=, so the
# reader must fall through and call those passes -- which is correct for all of
# them, since only pass() writes this file and --dry-run is the only non-live way
# in. A reader that keyed on anything fuzzier would relabel the fleet's history.
printf '%s|sources=13 done=4 mine=9 jobs=4 would=9\n' \
    '2026-01-01T00:00:00Z' > "$LAST"
out="$(status 2>/dev/null)"
case "$out" in
    *'last pass: '*) ok "last-run record: a record with no mode= still reads as a pass" ;;
    *)               bad "last-run record: a record with no mode= lost its pass label" ;;
esac
case "$out" in
    *'DRY RUN'*) bad "last-run record: a live record was flagged as a dry run" ;;
    *)           ok "last-run record: a live record is not flagged as a dry run" ;;
esac
rm -f "$LAST"

# ---------------------------------------------------------------------------
# Delivery artefacts: tasks #80 and #81 own these files and these lines in 03.
#
# The first version of this section was six `grep -q` calls for bare words, and
# EVERY one of those words appears in a COMMENT in the file it was checked
# against: `multi-user.target.wants` is named in four comments in 03, the drop-in
# is named in a fifth, and `StartLimitIntervalSec` is named in the unit's own
# explanation of why it is a [Unit] key and not a [Service] key. So deleting the
# line each check was written to protect left the check green -- the always-true
# gate this project has now written four times, in the harness whose whole
# purpose is to catch that (item 26).
#
# Three changes, and the third is the one that mattered most:
#
#   - Every pattern is ANCHORED to the start of a line, optionally after
#     whitespace. A comment cannot satisfy `^ln -sf ../cubox-transcode.service`.
#   - Metacharacters are written as character classes -- `[$]`, `[.]` -- rather
#     than backslash-escaped. ERE's backslash-escaping of an ordinary character
#     is not portable, and a pattern that silently matches nothing reports
#     exactly like a missing line.
#   - Paths go through $REPO rather than being relative to the cwd. A relative
#     path here makes the answer depend on where the harness was invoked from,
#     which is a third way to report the wrong thing.
#
# They are FAILURES, not "open". #80 and #81 have landed, so there is no
# not-yet-started work to exempt: an open item counted toward neither PASS nor
# FAIL and the harness still exited 0, which meant a regression that removed the
# whole delivery would have printed "0 failed" and passed.
# ---------------------------------------------------------------------------
chk_line() {   # <desc> <file> <anchored-ERE that must match>
    if [ ! -f "$2" ]; then
        bad "$1 -- file does not exist: $2"
    elif grep -qE "$3" "$2"; then
        ok "$1"
    else
        bad "$1 -- no line matches /$3/ in $2"
    fi
}

chk_noline() { # <desc> <file> <anchored-ERE that must NOT match>
    if [ ! -f "$2" ]; then
        bad "$1 -- file does not exist: $2"
    elif grep -qE "$3" "$2"; then
        bad "$1 -- line present in $2 (matches /$3/)"
    else
        ok "$1"
    fi
}

UNIT="$REPO/configs/transcode/cubox-transcode.service"
CONF="$REPO/configs/transcode/config.default"
DROP="$REPO/configs/transcode/cubox-state-save.service.d/transcode-start.conf"
# B03 is overridable for the same reason WORKER is: the #81 section below is
# asserted as COMMANDS, so the way to show it can fail is to run it against a
# mutated copy rather than to reason about it. That needs the subject to be
# pointable somewhere other than the live file.
B03="${B03:-$REPO/scripts/03-build-state.sh}"

# --- #80: the unit, against the keys that carry its behaviour ---------------
chk_line "unit disables the start rate limiter"   "$UNIT" '^StartLimitIntervalSec=0$'
chk_line "unit sets a soft memory throttle"       "$UNIT" '^MemoryHigh=512M$'
chk_line "unit sets a hard memory ceiling"        "$UNIT" '^MemoryMax=1G$'
chk_line "unit makes itself the first OOM victim" "$UNIT" '^OOMScoreAdjust=500$'
chk_line "unit yields CPU to playback"            "$UNIT" '^Nice=19$'
chk_line "unit execs the worker via /bin/bash"    "$UNIT" '^ExecStart=/bin/bash /etc/cubox-transcode/worker[.]sh loop$'
chk_line "unit is WantedBy multi-user.target"     "$UNIT" '^WantedBy=multi-user[.]target$'

# A restart storm is only visible if the worker keeps running: with the limiter
# armed, a unit that cannot start lands in start-limit-hit -- inactive (dead),
# is-enabled still saying enabled, nothing looking wrong (item 36).
chk_line "unit restarts unconditionally"          "$UNIT" '^Restart=always$'

# --- #80: the config seed --------------------------------------------------
# TOTAL=2, not 1. This guard asserted ^TOTAL=1$ and had been FAILING since the
# seed was deliberately raised to 2 when cubox-2 was enrolled (2026-09-25, and
# the seed says so in a dated comment three lines above it). It is item 56's shape
# exactly: the guard went stale when the artifact changed on purpose, and its
# failure message named the ARTIFACT, so the repair it invited was to put the seed
# back to 1 -- which would have made a newly enrolled box duplicate cubox-1's
# entire workload while looking healthy. The seed is the authority; repair THIS
# line when the fleet's shard count changes.
chk_line   "config.default seeds shard TOTAL=2 (fleet of two)" "$CONF" '^TOTAL=2$'
chk_line   "config.default seeds MAX_ATTEMPTS"    "$CONF" '^MAX_ATTEMPTS=3$'
chk_line   "config.default seeds MIN_BYTES"       "$CONF" '^MIN_BYTES=1048576$'
chk_line   "config.default seeds STALL_POLL"      "$CONF" '^STALL_POLL=15$'
chk_line   "config.default seeds STALL_SAMPLES"   "$CONF" '^STALL_SAMPLES=20$'

# The watchdog's PRODUCT must clear the ~180 s `-movflags +faststart` tail, or a
# healthy job's frozen output reads as a stall and the encode is SIGKILLed at the
# finish line after ninety minutes. 240 s is the floor -- 1.3x the measured
# window. This guards the DANGEROUS direction: raising the threshold is merely
# slow, lowering it past this point is silently destructive.
_sp="$(sed -n 's/^STALL_POLL=//p'     "$CONF" | tail -1)"
_ss="$(sed -n 's/^STALL_SAMPLES=//p'  "$CONF" | tail -1)"
_prod=$(( ${_sp:-0} * ${_ss:-0} ))
if [ "$_prod" -ge 240 ]; then
    ok "config.default stall product ${_prod}s clears the 180s faststart floor"
else
    bad "config.default stall product is ${_prod}s -- BELOW the ~180s faststart window; healthy encodes would be killed at the finish line"
fi

# Both of these must stay COMMENTED OUT. Setting either one freezes a value the
# worker is supposed to derive -- one bitrate for every file, or an output root
# whose mount nothing else maintains -- and neither failure is loud.
chk_noline "config.default leaves BR unset"       "$CONF" '^BR='
chk_noline "config.default leaves OUT_ROOT unset" "$CONF" '^OUT_ROOT='

# --- #80: the activation drop-in -------------------------------------------
# This is the half that actually starts the unit on an already-booted box: a
# wants symlink lands after systemd built multi-user.target's job set, and
# daemon-reload does not enqueue start jobs for it. --no-block matters too, or
# cubox-state-save blocks on the worker's startup before it can finish saving.
#
# THE PATTERN IS THE GATED FORM, and this check is the one that caught itself
# going stale. It used to assert the ungated line
# (`^ExecStartPost=/bin/systemctl start --no-block ...$`), which was correct
# until item 54's fix wrapped that call in a /run-marker test -- and that fix
# updated the drop-in without updating this guard. Measured 2026-09-24 against a
# drop-in that was RIGHT: 121 passed, 1 failed, the failure naming a line that no
# longer exists.
#
# That direction is the dangerous one, and it is why this is a numbered defect
# rather than a typo. A stale guard fails LOUDLY, which is survivable -- but what
# it says reads as "the drop-in is wrong", so the tempting repair is to revert
# the drop-in to the form the guard wants, which silently restores the
# resurrection bug the fix was written for. Most false checks this project has
# collected report the wrong answer; this one misdirects the repair.
#
# No trailing $ anchor, because the line ends in a quote and this file's rule is
# character classes over escaping. The ^ExecStartPost= anchor is what carries the
# weight here: a comment cannot satisfy it, which is this section's whole point.
chk_line "drop-in starts the worker with --no-block" "$DROP" \
    '^ExecStartPost=/bin/sh -c .*test -e /run/cubox-transcode[.]started [|][|] exec /bin/systemctl start --no-block cubox-transcode[.]service'

# The gate is a PAIR -- the drop-in tests a marker the unit writes -- so a guard
# on one half cannot see the two drift apart, and either half missing alone
# re-opens the bug: without the unit's touch the marker never exists and the
# worker is started on every save, which is the original defect verbatim.
chk_line "unit sets the /run marker the gate tests" "$UNIT" \
    '^ExecStartPost=/bin/touch /run/cubox-transcode[.]started$'

# The rejected alternative, as a negative. A marker on the state export would
# survive a reboot, so an operator's stop would outlive the boot it was meant
# for -- and that failure is invisible, because it looks like the gate working.
chk_noline "the gate marker is not on the state export" "$DROP" \
    'test -e /mnt/state/.*cubox-transcode'

# --- #81: 03's role, asserted in BOTH directions ---------------------------
#
# THIS BLOCK USED TO ASSERT THAT 03 DELIVERS THE WORKER, and every one of those
# checks is now a guard for a contract that was deliberately removed. That is the
# pattern the #80 note above describes happening a second time in the same file,
# and it arrived the same way: the migration that moved the worker to T1/T2
# changed 03 without changing these guards, and nine of them failed together
# against a file that was RIGHT.
#
# The misdirection is identical, and it is the reason this is a rewrite rather
# than nine deletions. What each failure said was "03 is missing the delivery",
# and the tempting repair -- put the scp calls back -- silently restores the
# two-writers defect the migration exists to remove (provision-rootfs.sh used to
# warn that the image and the state export both wrote worker.sh and that the
# export won every boot, so an image-side fix appeared not to take effect).
#
# So the contract is asserted in both directions, and the negatives are not
# decoration: "one writer per fact" is a claim about ABSENCE, and a
# presence-only guard cannot see a second writer reappear. A guard that cannot
# fail is not a guard; a guard that can only fail by inviting a regression is
# worse than none.
#
# The checked-in file 03 still reads, and still guards. It is the config seed and
# nothing else now -- the worker, the unit, the drop-in and the ctl are not 03's
# to deliver.
chk_line "03 guards the checked-in file it still reads"      "$B03" \
    '^if \[ ! -s "[$]TRANSCODE_SRC/config[.]default" \]; then'

# THE GUARANTEE IS A REBUILD, NOT A REMOVAL PASS -- and the four guards that
# used to sit here asserted the removal pass. They were written, mutation-tested
# twelve-for-twelve red, and then DELETED, because the code they guarded could
# never execute: `rm -rf "$STATE_DIR"` is unconditional and runs before the tree
# is rebuilt, so by the time the removal loop ran there was nothing left to
# remove. It iterated zero times, printed "0 retired path(s) removed", and its
# own absence-verification could not fail.
#
# The mutation tests did not catch that, and the reason is worth keeping: every
# one of them mutated the removal code, and every one went red, because the guard
# under test WAS reading that line. What none of them asked was whether the line
# could ever be reached. Removing it took a behavioural test that planted both a
# retired path and an unrelated file and required both to be gone -- which the
# wipe satisfies and a targeted removal would not.
#
# So what is asserted here is the invariant that actually holds: 03 must not
# CREATE any of the four. That is the whole reason they cannot be in the export,
# and it is a claim about absence, so the negatives below are the guard.

# THE NEGATIVES. Each names a line that existed and whose return would restore
# the two-writers defect silently -- the box would keep running, the export would
# win the boot again, and no check on the fleet would say so (item 64's family).
chk_noline "03 no longer copies the worker"                  "$B03" \
    'scp -q "[$]TRANSCODE_SRC/worker[.]sh"'
chk_noline "03 no longer copies transcode-ctl"               "$B03" \
    'scp -q "[$]TRANSCODE_SRC/transcode-ctl"'
chk_noline "03 no longer copies the unit into systemd"       "$B03" \
    'scp -q "[$]TRANSCODE_SRC/cubox-transcode[.]service"'
chk_noline "03 no longer copies the activation drop-in"      "$B03" \
    'scp -q "[$]TRANSCODE_SRC/cubox-state-save[.]service[.]d/transcode-start[.]conf"'
chk_noline "03 no longer writes the wants symlink"           "$B03" \
    '^ln -sf [.][.]/cubox-transcode[.]service'
chk_noline "03 no longer creates etc/cubox-transcode"        "$B03" \
    '^ *"[$]STATE_DIR"/etc/cubox-transcode \\'

# Still true, and still worth guarding: the wants DIRECTORY stays. It is not
# worker content -- it is where a per-device wants symlink would go if a device
# ever needed one -- and on a correct export it is empty.
chk_line "03 creates the wants directory"                    "$B03" \
    '^ *"[$]STATE_DIR"/etc/systemd/system/multi-user[.]target[.]wants$'
# This used to assert the guard line that decided the seed -- `if [ -s
# "$STATE_DIR/transcode/config" ]` inside the report heredoc. That heredoc no
# longer reports the config (the Mac-side probe does, three-valued), so the guard
# is now the ARM PAIR: a `present` arm that keeps what is there and an `absent`
# arm that seeds. Both are asserted individually below; asserting the pair is
# what makes "only when absent" checkable without the report.
chk_line "03 has a 'present' arm that keeps the config"      "$B03" \
    '^    present[)]$'

# The seed decision is now THREE-VALUED, and these three guards are one check
# split where it can fail: the NAS is asked for an ANSWER (`present`/`absent`),
# the answer has its own arm, and the refusal has its own branch. Collapsing any
# two of them puts "the export has no config" and "I could not ask the NAS" in
# one branch -- items 46/62, this project's most-repeated defect -- and the
# collapse is silent, because the wrong branch here writes a config over an
# operator's values.
chk_line "03 asks the NAS for an answer, not a status"       "$B03" \
    '^CFG_STATE="[$][(]ssh '
chk_line "03 seeds from the repo's config.default"           "$B03" \
    '^        if scp -q "[$]TRANSCODE_SRC/config[.]default" \\'
chk_line "03 treats 'absent' as its own arm"                 "$B03" \
    '^    absent[)]$'
chk_line "03 refuses instead of guessing when it cannot ask" "$B03" \
    'could not ask the NAS whether a transcode config exists'

# The preserve pair is the one that destroys data silently when it regresses:
# rm -rf "$STATE_DIR" is the last word, so without the copy-back a re-run of 03
# resets every file's retry budget and reverts the operator's config, while the
# box keeps running and reports nothing (item 3's family).
chk_line "03 preserves transcode state across a re-run"      "$B03" \
    '^ *cp -a "[$]STATE_DIR/transcode" "[$]PRESERVE/"'
chk_line "03 restores it next to the rm, not after it"       "$B03" \
    '^ *cp -a "[$]PRESERVE/transcode/[.]" "[$]STATE_DIR/transcode/"'

# Mutation-tested. Each mutation reintroduces one real defect and the harness is
# confirmed RED for it. The earlier set, still valid: the unit's
# StartLimitIntervalSec and OOMScoreAdjust commented out, transcode/ dropped from
# the PRESERVE copy-back, BR uncommented in config.default, the drop-in's
# ExecStartPost commented out, the config-seed guard disabled, plus the three
# repaired checks below (is_external_key reverted, and validate_total's two
# coercion arms removed).
#
# THREE of those were delivery guards and their mutations are now inverted rather
# than dropped -- `ln -sf` commented out, the symlink target made absolute, and
# the worker.sh scp commented out all asserted a line that must now be ABSENT, so
# the mutation that shows the guard can fail is to put the line back. Re-measured
# 2026-09-29, twelve for twelve red, as twelve separate runs of this suite against
# a mutated copy of 03: the seven above (re-add the worker scp; drop -L from each
# of the removal test and the verification; stop removing; merge the absent arm
# into present; guess instead of asking the NAS; lose the absence-failure message)
# and the five negatives (re-add each of the transcode-ctl, unit and drop-in scp
# calls, the wants symlink, and the mkdir line).
#
# The three inversions are why `B03` is environment-overridable at the top of this
# file: a guard whose mutation is "reintroduce the retired line" cannot be tested
# against the live file.
#
# The staleness that produced this rewrite is itself worth recording, because it
# is the #80 pattern a second time in one file. The migration that moved the
# worker to T1/T2 changed 03 and did not change these guards, so NINE of them
# failed at once against a file that was correct, and every message read as "03 is
# missing the delivery". The tempting repair -- put the scp calls back -- is the
# two-writers defect the migration removes. A stale guard that fails loudly is
# survivable; one whose failure message misdirects the repair is not.
#
# FOUR of the older mutations left the OLD unanchored predicate still matching the
# mutated file, which is the measurement that the old gate could not fail:
# `StartLimitIntervalSec`, `OOMScoreAdjust`, `multi-user.target.wants` and
# `start --no-block cubox-transcode` all survive in a COMMENT while the line they
# name is commented out. That is the same defect as a check that is always true,
# and it is worse than no check because it reports.
#
# The new #81 guards are anchored where the anchor does work -- measured, a
# commented-out `# rm -rf "$target"` does NOT satisfy `^ *rm -rf`, and the same
# for the mkdir line. But THREE of them cannot be anchored and the reason is worth
# stating rather than leaving as a surprise: the two message checks and the six
# negatives match on text that appears mid-line (`scp -q "$TRANSCODE_SRC/...`), so
# a comment in 03 that QUOTES a retired line would satisfy them -- and quoting one
# is the natural thing to write while explaining the retirement. Measured
# 2026-09-29: 03's header describes the retirement in prose without quoting a
# command, so nothing matches today. If a comment ever does, the negatives fail
# permanently and read as "03 is still delivering", which is the same misdirection
# as the staleness above, pointed the other way.

# --- #82: item 68 -- the read-only modes must not wait on the pass lock -------
#
# BEHAVIOURAL, and it has to be. A check for the carve-out in the source is
# satisfied by the COMMENT that explains it -- the always-true shape this suite
# has already been caught by four times, per the mutation note above. So this
# holds a real exclusive lock on a THROWAWAY path (LOCK is environment-
# overridable for exactly this reason) and requires --status to return anyway.
#
# The pre-fix worker was run as the negative control and blocks (rc=124), which
# is the measurement that this check can fail. Re-confirm it by mutation: move
# the pre-lock gate back below the lock and this must go red.
#
# NEEDS flock AND timeout, so it cannot run on this Mac -- see the note at the
# top of this file. It reports [----] SKIPPED and never ok: a check that cannot
# run must not read as a pass, and on the CuBox it is a real gate.
if command -v flock >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    L68="$T/guard68.lock"
    rm -f "$L68"
    flock -x "$L68" -c 'sleep 20' &
    H68=$!
    sleep 1
    LOCK="$L68" timeout 8 bash "$WORKER" --status >/dev/null 2>&1
    rc68=$?
    kill "$H68" 2>/dev/null
    wait "$H68" 2>/dev/null
    if [ "$rc68" -eq 0 ]; then
        ok "--status answers while the pass lock is held"
    else
        bad "--status BLOCKS on the pass lock (rc=$rc68) -- item 68 has regressed"
    fi
else
    echo "  [----] no local flock/timeout: item 68 guard SKIPPED (not passed)"
fi

# --- #87: the pass lock must be released BETWEEN passes ----------------------
#
# BEHAVIOURAL, and it has to be, for the reason the block above gives about
# itself: the defect was a COMMENT asserting a contract the code did not
# implement ("for the whole pass"), so any check that read the source would have
# been satisfied by the comment.
#
# The property is NOT "the lock is free once the worker exits" -- that is true of
# the broken worker and the fixed one alike. It is "the lock is free while the
# worker is STILL RUNNING, in the gap between two passes", and only loop mode can
# show that, so loop mode is what this runs. The broken worker held fd 9 from
# process start until exit, so its negative control is every sample reading HELD.
#
# Measured on cubox-1, 2026-10-02, both workers run side by side in isolation:
#   before   free=0   held=15   over 11 passes
#   after    free=13  held=2    over 1 pass (its logging was being suppressed;
#                               see the note below -- the count is not a stall)
# Re-confirm by mutation: move the lock back to the top of the script, above
# `main`, and this must go red.
#
# STATE_DIR and SRC_ROOT are redirected into the throwaway tree, and SRC_ROOT is
# deliberately absent so passes fail fast and touch no real state. The subject
# here is the lock's lifetime, not the pass.
#
# NEEDS flock AND timeout, so it cannot run on this Mac -- it reports [----]
# SKIPPED and never ok, like the item 68 guard above. On the CuBox it is a gate.
if command -v flock >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    L87="$T/guard87.lock"
    rm -f "$L87"
    mkdir -p "$T/guard87-state"
    ( STATE_DIR="$T/guard87-state" SRC_ROOT="$T/guard87-absent" LOCK="$L87" \
          IDLE_EMPTY=1 IDLE_JOBS=1 timeout 12 bash "$WORKER" loop ) >/dev/null 2>&1 &
    W87=$!
    sleep 3
    seen_free=0
    seen_held=0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        if flock -n "$L87" true 2>/dev/null; then
            seen_free=$((seen_free + 1))
        else
            seen_held=$((seen_held + 1))
        fi
        sleep 0.2
    done
    kill "$W87" 2>/dev/null
    wait "$W87" 2>/dev/null
    if [ "$seen_free" -gt 0 ]; then
        ok "the pass lock is released between passes (free $seen_free/15 while the worker looped)"
    else
        bad "the pass lock was HELD for all 15 samples while the worker looped -- it is per-process again, so cubox-shared-apply can never restart the worker"
    fi
else
    echo "  [----] no local flock/timeout: pass-boundary lock guard SKIPPED (not passed)"
fi

# ---------------------------------------------------------------------------
# The stall watchdog (item 52), against the REAL stall_watch(), driven by a stub
# that emits a controlled ffmpeg stderr log.
#
# This is the section whose failure mode is a FALSE POSITIVE, which is why it is
# worth four cases rather than one. A HEALTHY job ALSO freezes its .part at the
# end: `-movflags +faststart` rewrites the file to move the moov atom, measured at
# ~180 s on a 1 GiB artifact, and the stderr log goes SILENT during that second
# pass because ffmpeg is in the muxer rather than in the transcode loop. A
# watchdog keyed on the artifact alone would SIGKILL healthy encodes at the finish
# line, after ninety minutes of work -- rarely enough to look like the
# intermittent fault it was meant to cure. The `faststart` case below is the guard
# for exactly that, and it is the one that must never pass by accident.
#
# What this section does NOT cover: the reaping path. stall_watch() reads
# /proc/<pid>/task/<pid>/children to kill the ffmpeg CHILD before the `timeout`
# wrapper, and macOS has no /proc. Here the loop finds no children and kills the
# stub itself -- correct for a process that has none, so the pid-targeting logic is
# exercised on the box, not here. The DECISION (trip or not, and at which frame
# number) is fully covered.
# ---------------------------------------------------------------------------
echo "=== stall watchdog: trips on a deadlock, NEVER on a healthy finalize ==="
cat > "$T/fakeff" <<'SH'
#!/bin/bash
# $1 = mode; $LOG = the stderr log to write. Emits the record shape the real VPU
# encoder's stderr carries -- \r-separated -- which is what stall_watch parses.
log="$LOG"
case "$1" in
    deadlock)
        # frozen frame counter, log STILL ADVANCING: the item 52 signature
        while :; do
            printf 'frame=44987 fps=8.5 q=-0.0 size=  997120KiB time=N/A bitrate=N/A speed=N/A    \r' >> "$log"
            sleep 0.2
        done ;;
    healthy)
        # frame counter ADVANCING: ordinary progress
        i=0
        while [ "$i" -lt 20 ]; do
            i=$(( i + 1 ))
            printf 'frame=%s fps=8.5 q=-0.0 size=  %sKiB time=00:00:0%s speed=0.342x    \r' \
                "$i" "$(( i * 100 ))" "$i" >> "$log"
            sleep 0.2
        done ;;
    faststart)
        # frozen counter, then SILENT -- a HEALTHY job while +faststart rewrites.
        i=0
        while [ "$i" -lt 5 ]; do
            i=$(( i + 1 ))
            printf 'frame=44987 fps=8.5 q=-0.0 size=  997120KiB time=N/A bitrate=N/A speed=N/A    \r' >> "$log"
            sleep 0.1
        done
        sleep 5 ;;
    quiet)
        # "Talking, but no frame record yet" -- which is NOT the same as silent, and
        # the difference is the whole `[ -n "$frame" ]` half of the guard at
        # worker.sh:850. Real ffmpeg writes its banner and stream mapping to the same
        # log before the first `frame=` record, so mtime advances while `frame` is
        # still empty. The first version of this stub wrote NOTHING at all for five
        # seconds, so mtime did not advance either and the case could not tell the two
        # states apart. Measured: with that stub, deleting `[ -n "$frame" ]` left 153
        # passed / 0 failed; with this one that mutation goes red.
        #
        # The write interval is 0.1s and NOT 0.4s, which was the first value tried and
        # which made this case FLAKY -- measured, not theorised: the same mutation was
        # caught on one run and missed on the next. `stat -c %Y` is whole SECONDS and
        # STALL_POLL here is 1, so a single stretched `sleep` leaves two consecutive
        # polls reading the same second; that resets the watchdog's counter to 0, and
        # if the stub then exits the case passes without the guard ever being
        # exercised. 0.1s gaps survive a 10x stretch, and 60 of them leave ~6s of
        # window against a kill that lands at ~3s -- so a reset is recoverable rather
        # than fatal. A mutation check that is right half the time is worse than none.
        i=0
        while [ "$i" -lt 60 ]; do
            i=$(( i + 1 ))
            printf '  libavutil      56. 70.100 / 56. 70.100\n' >> "$log"
            sleep 0.1
        done ;;
esac
SH
chmod +x "$T/fakeff"

# STALL_POLL/STALL_SAMPLES are prefix-assigned on the CALL, not exported, so the
# fast test values cannot leak into any other section's view of the config.
stall_case() {
    local name="$1" mode="$2" want_mark="$3" want_killed="$4"
    local d="$T/stall-$name" pid rc mark
    mkdir -p "$d"; : > "$d/ff.log"; rm -f "$d/ff.stall"
    LOG="$d/ff.log" "$T/fakeff" "$mode" &
    pid=$!
    STALL_POLL=1 STALL_SAMPLES=3 stall_watch "$pid" "$d/ff.log" "$d/ff.stall"
    wait "$pid" 2>/dev/null; rc=$?
    mark="$(cat "$d/ff.stall" 2>/dev/null)"
    if [ "$want_killed" = yes ]; then
        # 137 == SIGKILL, which is what the watchdog does. A stub that ran to
        # completion exits 0, so this separates "killed" from "finished" without
        # leaning on kill -0, which cannot tell the two apart.
        chk "stall/$name: killed by the watchdog" "$rc" "137"
    else
        chk "stall/$name: not killed -- ran to completion" "$rc" "0"
    fi
    chk "stall/$name: marker content (the frozen frame)" "$mark" "$want_mark"
}
stall_case deadlock  deadlock  44987 yes
stall_case healthy   healthy   ""    no
stall_case faststart faststart ""    no
stall_case quiet     quiet     ""    no

# The coercion guard, tested directly rather than through a stall. These two keys
# are operator-settable through the per-device config, and STALL_POLL=0 would make
# `sleep 0` return at once and spin the loop at 100% on the box that is
# simultaneously running the encode. The coercion runs BEFORE the `while kill -0`,
# so pointing stall_watch at a DEAD pid exercises it and returns without ever
# reaching the sleep -- which is the only reason this case is affordable: a real
# stall at the coerced 15 x 20 would take 300 s to fire.
#
# The pid must be one we have REAPED, not merely an implausible number. If it were
# alive, stall_watch would sleep the full product and then SIGKILL it -- 300 s of
# test hang and one unrelated process killed. A reaped child cannot be either.
sleep 0 & _dead=$!; wait "$_dead" 2>/dev/null
chk "stall/coerce harness: the probe pid is dead" \
    "$(kill -0 "$_dead" 2>/dev/null && echo alive || echo dead)" "dead"

# EXPLICIT assignment, NOT the `VAR=x func` prefix form the cases above use. Bash
# scopes a prefix assignment to the function as TEMPORARY, so the function's own
# mutation is discarded on return and cannot be read back. Measured 2026-09-25:
# written with the prefix form, the bad-value rows below passed by ACCIDENT --
# the restored global already held 15/20 from an earlier case, so they agreed
# with the expectation while testing nothing. Only the valid-7 row, which expects
# a value different from the stale global, exposed it. Keep the values here
# explicit and restore them at the end.
for _bad in 0 "" "abc" "1x"; do
    STALL_POLL="$_bad"; STALL_SAMPLES="$_bad"
    stall_watch "$_dead" /dev/null "$T/coerce.mark" >/dev/null 2>&1
    chk "stall/coerce STALL_POLL='${_bad:-<empty>}' -> 15"    "$STALL_POLL"    "15"
    chk "stall/coerce STALL_SAMPLES='${_bad:-<empty>}' -> 20" "$STALL_SAMPLES" "20"
done
# A legitimate non-default value must SURVIVE the guard -- a coercion that clamps
# everything is indistinguishable from no config support at all.
STALL_POLL=7; STALL_SAMPLES=9
stall_watch "$_dead" /dev/null "$T/coerce.mark" >/dev/null 2>&1
chk "stall/coerce a valid 7 survives"  "$STALL_POLL"    "7"
chk "stall/coerce a valid 9 survives"  "$STALL_SAMPLES" "9"
STALL_POLL=15; STALL_SAMPLES=20   # restore, so no later section sees the probe


# ---------------------------------------------------------------------------
# #97. Sourcing worker.sh must be INERT; executing it must still work.
# ---------------------------------------------------------------------------
# `main` was called unconditionally, so a diagnostic doing
# `. /etc/cubox-transcode/worker.sh` over ssh did not return from the `.`: it
# entered the pass loop, and when the session ended it was orphaned and kept
# running passes on cubox-1 for 2d15h. Both halves are asserted, because a guard
# that makes sourcing inert and ALSO stops the unit running is not a fix -- the
# unit is `ExecStart=/bin/bash /etc/cubox-transcode/worker.sh loop`, and that is
# the one caller that must still reach main.
#
# THE MODE IS LOAD-BEARING, and both alternatives were measured rather than
# reasoned. Sourcing with NO argument -- the faithful reproduction, since that is
# what the stray ran -- does not turn the mutant RED, it HANGS: main falls to its
# `loop` arm and the harness waits forever, on this Mac and on a box, where it
# would start a real pass (item 89). `--help` is no better: the read-only gate
# above the guard runs even when sourced, so it exits having printed the header.
# `--showconf` is a real read-only mode that returns, so the mutant exits without
# a pass and the fixed file still reaches the guard. `tail -1` because the fixed
# file legitimately prints config first -- the assertion is that control RETURNS,
# not that nothing was printed.
chk "sourcing worker.sh is inert" \
    "$(bash -c ". \"$WORKER\" --showconf 2>/dev/null; echo RETURNED" | tail -1)" "RETURNED"
chk "executing worker.sh still runs main" \
    "$(bash "$WORKER" --help 2>&1 | grep -c 'offline batch transcode worker')" "1"


# ---------------------------------------------------------------------------
# The FFmpeg path (docs/12 task 2). T2, and the ONLY place the binary's location
# is configured -- there is no FF= in any config file.
#
# Why a candidate list rather than a bare path: the path lives in the IMAGE (T1)
# and this default lives in the WORKER (T2), and the two deploy on different
# clocks. On the old image /usr/bin/ffmpeg is absent, so a bare rename would make
# every job fail from the reboot until the T2 timer converged (6-15 min per boot,
# every boot). The fallback makes the ordering stop mattering.
#
# Extraction-verbatim (item 84): the function is graded as SHIPPED, and the
# control arm breaks that same shipped text rather than trusting that it can fail
# (item 45).
# ---------------------------------------------------------------------------
FFPAIR="$(awk '/^_ff_pair\(\) \{/,/^\}/' "$WORKER" 2>/dev/null)"
SD="$(awk '/^set_defaults\(\) \{/,/^\}/' "$WORKER" 2>/dev/null)"

# BOTH lines are graded, and each is graded by RESOLUTION rather than by text.
#
# Two rounds of measurement got this here. The first version grepped set_defaults
# for the substring `_ff_pair` and passed against every mutant, including one that
# dropped the fallback argument and one that called a renamed function -- a
# substring match cannot see either (and a retyping would be no better, item 58).
# The second version graded the shipped expression resolved against a controlled
# filesystem, which caught both of those -- and still passed a mutant that removed
# FFPROBE's fallback, because it only ever looked at FF. The worker calls both;
# one graded line is half a guard.
i=0
for re in 'FF="\${FF:-[^}]*}"' 'FFPROBE="\${FFPROBE:-[^}]*}"'; do
    i=$((i+1))
    expr="$(printf '%s\n' "$SD" | grep -o "$re" | head -1)"
    if [ -z "$FFPAIR" ] || [ -z "$expr" ]; then
        bad "FF[$i]: no _ff_pair and/or no candidate expression in worker.sh"
        continue
    fi
    # Everything below is derived FROM the shipped line -- the variable it assigns
    # and the two candidates it passes -- so it holds for both lines and keeps
    # holding if either's paths change. Hardcoding 'FF' and the ffmpeg paths made
    # the second line resolve nothing and its control vacuous, which is how this
    # was found rather than argued about.
    vn="${expr%%=*}"
    pair="$(printf '%s\n' "$expr" | sed 's/.*_ff_pair //; s/)}"$//')"
    prim="${pair%% *}"; fall="${pair#* }"
    if [ "$prim" = "$pair" ] || [ -z "$fall" ]; then
        bad "FF[$i]: could not read two candidates from the shipped line: $expr"
        continue
    fi
    pn="$(basename "$prim")"; fn="$(basename "$fall")"
    d="$T/ffpair$i"; rm -rf "$d"; mkdir -p "$d/new" "$d/old"
    : > "$d/new/$pn"; chmod +x "$d/new/$pn"
    : > "$d/old/$fn"; chmod +x "$d/old/$fn"

    # Run the SHIPPED expression with its two candidates redirected into the scratch
    # tree, so the arms control which of them exist. Expected stderr is discarded.
    resolve() (
        eval "$FFPAIR"; unset "$vn"
        eval "$(printf '%s\n' "$1" | sed \
            -e "s|$prim|$2/new/$pn|" -e "s|$fall|$2/old/$fn|")" 2>/dev/null
        printf '%s\n' "${!vn}"
    )

    chk "FF[$i]: the packaging path present -> it wins" \
        "$(resolve "$expr" "$d")" "$d/new/$pn"
    rm -f "$d/new/$pn"
    chk "FF[$i]: absent on an old image -> the fallback wins" \
        "$(resolve "$expr" "$d")" "$d/old/$fn"
    rm -f "$d/old/$fn"
    chk "FF[$i]: neither present -> the fallback NAME is what gets reported" \
        "$(resolve "$expr" "$d")" "$d/old/$fn"

    # Can this go red? Drop the fallback argument and require the old-image arm to
    # have nothing left to resolve. A suite that cannot fail its own subject is item
    # 45's shape, and this is the mutant that defeated the first attempt.
    #
    # The sed keeps the `)` closing the command substitution. Stripping it too gives
    # `"${FF:-$(_ff_pair x}"` -- a PARSE error, which goes red for a reason that has
    # nothing to do with the fallback, i.e. a vacuous control that looks green
    # (item 95: a diagnostic's own failure misread as the finding).
    noca="$(printf '%s\n' "$expr" | sed "s| $fall)}|)}|")"
    if [ "$noca" = "$expr" ]; then
        bad "FF[$i] control: could not strip the fallback -- control is vacuous"
    else
        # One argument, so the call trips set -u on $2 or yields the empty string.
        # Both are the point: the fallback ARGUMENT is what makes the old-image arm
        # resolve anything.
        chk "FF[$i] control: without its fallback argument the old-image arm has nothing to resolve" \
            "$(resolve "$noca" "$d")" ""
    fi
done

# An explicit FF= (environment or per-device config) must still WIN. The operator
# escape hatch cannot be re-taken by the code that supplies the default.
if printf '%s\n' "$SD" | grep -qE '^ *FF="\$\{FF:-'; then
    ok "FF: keeps its \${FF:-...} override"
else
    bad "FF: lost its \${FF:-...} override -- an explicit FF= would be ignored"
fi


# Re-derive from the file: the in-memory counters structurally cannot see a check
# that ran in a subshell, and this is the line the exit code depends on. awk rather
# than grep -c because grep exits 1 on no-match, which would need its own guard and
# would then be one more place to get the arithmetic wrong.
PASS="$(awk '/^ok$/  {n++} END {print n+0}' "$RESULTS")"
FAIL="$(awk '/^bad$/ {n++} END {print n+0}' "$RESULTS")"
echo
echo "Summary: $PASS passed, $FAIL failed"
rm -rf "$T"
[ "$FAIL" -eq 0 ]

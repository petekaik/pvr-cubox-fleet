#!/bin/bash
# Mutation harness for the "Offline batch transcode worker" decision block in
# scripts/05-verify-boot.sh.
#
#   Usage: ./scripts/test-verify-transcode.sh [--help]
#          ./scripts/test-verify-transcode.sh --mutate
#
# --mutate IS THE HALF THAT MATTERS. Running this harness against the real file
# can only ever show it passing; the only way to show it CAN fail is to break the
# file on purpose and watch a named case go red. --mutate does exactly that, on
# throwaway copies, and it is what caught this harness's own blind spot: the
# original over-run guard asked "is the Jellyfin banner absent from the block",
# which is satisfied VACUOUSLY when the terminator has been deleted -- the exact
# case it existed for. Deleting the terminator made extraction stop at the
# `# --- Main` banner instead, every guard passed, and the fault surfaced much
# later as `the assembled harness does not parse`. Item 44's rule: a gate never
# seen to produce its bad answer has not been tested.
#
# WHAT THIS PROTECTS. That block answers four different questions about the
# worker -- does the installed file parse, has the unit started THIS boot, does
# the unit on disk match the unit running, and what did the last pass do -- and
# every one of them can be answered wrongly in the two directions CLAUDE.md
# keeps recording: a dropped ssh read as "the worker is absent" (item 46's
# collapse, false FAIL) and a truncated probe read as "the file does not parse"
# (the same collapse, also false FAIL). Item 47's clock check is the standing
# example of what a false FAIL costs: a healthy box reported broken, and the
# report believed because the project wrote it on purpose.
#
# WHY IT EXISTS IN THE REPO RATHER THAN IN /tmp. It was written as a throwaway
# under /tmp/gate and validated there, and item 39's rule is that a harness meant
# to be re-runnable belongs in the repo -- /tmp is tmpfs on the CuBox and gets
# cleared on the Mac at the next reboot. The block it guards is the newest
# section of the fleet's gating checkpoint, which is the checkpoint the whole
# project is judged on.
#
# HOW THE BLOCK IS OBTAINED: EXTRACTED, NEVER RETYPED (items 45 and 58), and
# bounded by a MARKER rather than by a line range (item 57: `sed -n 'A,Bp'` is a
# claim about a length and cannot notice that the length changed -- five of the
# eight `--help` pages in this repo were silently wrong that way). The extraction
# runs from the block's own banner to the NEXT banner line, and is then asserted
# in BOTH directions: a required end-anchor must be present (so an early banner
# added inside the block cannot silently truncate it) and the following section's
# banner must be absent (so a missing terminator cannot silently over-run).
#
# THE CENSUS IS A CLAIM TOO, and it is the same shape of claim as a line range:
# it says "this input produces that many ok/bad/info/unknown verdicts", which is
# true of the block as it stands and is invalidated by any change to its
# branching. It is therefore re-derived by READING the block whenever the block
# changes -- every expected figure below was read off the block's own source, not
# remembered from a previous run. A case that produces a different census is a
# FAIL, and each case prints its verdict text so the discrepancy can be read
# rather than guessed at.
#
# The last case is a CONTROL with a deliberately wrong expectation. A harness
# that cannot report a failure has not been tested (item 45: an always-true check
# is worse than no check, because it reports).
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
# Overridable so the harness can be mutation-tested against a MUTATED COPY rather
# than against the live file. Mutation testing is the only thing that shows a
# harness can fail; running it against the real file can only ever show it pass,
# and item 44's rule is that a gate never seen to produce its bad answer has not
# been tested.
VERIFY="${VERIFY:-$REPO/scripts/05-verify-boot.sh}"

# Item 48: in some shells on this project bare `grep` is a function that silently
# returns nothing -- against a file whose content demonstrably matches. Prefer the
# real binaries, and fall back rather than hardcode a path that may not exist.
GREP="${GREP:-/usr/bin/grep}"; [ -x "$GREP" ] || GREP=grep
AWK="${AWK:-/usr/bin/awk}";    [ -x "$AWK" ]  || AWK=awk

# Item 57's house idiom: print the header until the first line that is neither a
# comment nor blank. A count cannot go stale; a terminator cannot be wrong.
help() {
    $AWK 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"
    exit 0
}
# Mutation mode. Each mutation is a targeted edit to a COPY of the subject, and
# each is paired with the name of the case it must turn red -- a harness that
# goes red for an unstated reason is as uninformative as one that never goes red.
# Every mutation is also shown to have changed the file, because a mutation that
# silently did nothing would make the harness look correctly green.
#
# BSD `sed -i ''` is deliberate: like every other harness in this repo this runs
# on the Mac, which is where the subject is edited.
mutate() {
    # MT is deliberately NOT a `local`, and the trap is EXIT rather than RETURN.
    # mutate() ends in `exit`, so a RETURN trap never fires and every run leaked
    # its temp dir -- measured, one per invocation. A `local` would be the other
    # half of the same trap: the EXIT trap expands its string at fire time, by
    # which point the function frame may be gone.
    MT="$(mktemp -d)"
    trap 'rm -rf "$MT"' EXIT
    local mp=0 mf=0

    # <name> <expected-red-substring> <sed-program|-> <inserted-line|->
    mrun() {
        local name="$1" expect="$2" prog="$3" ins="$4" copy="$MT/$1.sh"
        /bin/cp "$VERIFY" "$copy"
        [ "$prog" = "-" ] || /usr/bin/sed -i '' "$prog" "$copy"
        if [ "$ins" != "-" ]; then
            /usr/bin/awk -v ins="$ins" '{ print } /echo "Offline transcode worker"/ && !d { print ins; d = 1 }' \
                "$copy" > "$copy.2" && /bin/mv "$copy.2" "$copy"
        fi
        if /usr/bin/cmp -s "$VERIFY" "$copy"; then
            echo "[FAIL] $name: the mutation changed nothing"; mf=$((mf+1)); return
        fi
        local out rc
        out="$(VERIFY="$copy" bash "$0" 2>&1)"; rc=$?
        if [ "$rc" -ne 0 ] && printf '%s' "$out" | $GREP -qF -- "$expect"; then
            mp=$((mp+1))
            printf '[ ok ] %-20s rc=%s  red=%s\n' "$name" "$rc" "$(printf '%s' "$out" | $GREP -c '^\[FAIL\]')"
        else
            mf=$((mf+1))
            printf '[FAIL] %-20s rc=%s missing[%s]\n' "$name" "$rc" "$expect"
            printf '%s\n' "$out" | /usr/bin/head -20
        fi
    }

    echo "=== control: the UNMUTATED subject must be fully green ==="
    local out rc
    out="$(bash "$0" 2>&1)"; rc=$?
    # Asserts exit 0 -- which IS the suite's own verdict, since it exits non-zero
    # iff a case failed -- and REPORTS the count rather than asserting it. The
    # literal that used to live here (`Summary: 20/20 cases`) went stale the moment
    # the CONTROL case was retired from the tally, and a control that fails for its
    # own reason cannot tell "the subject is green" from "this harness is broken",
    # which is the one job it has. Same rule as the --help header: a count cannot go
    # stale, a literal can.
    #
    # It must NOT also grep the output for `[FAIL]`: the suite prints one by design,
    # from the CONTROL case that proves this harness can fail, so that assertion
    # would make the control red exactly when the harness is working.
    if [ "$rc" -eq 0 ]; then
        echo "[ ok ] unmutated            rc=0  $(printf '%s' "$out" | $GREP -o 'Summary: [0-9]*/[0-9]* cases')"
        mp=$((mp+1))
    else
        echo "[FAIL] unmutated            rc=$rc"; mf=$((mf+1))
        printf '%s\n' "$out" | /usr/bin/tail -15
    fi
    echo ""

    # The collapse the block's own comment names: an `if ok else bad` reads a
    # truncated probe as "the file does not parse" -- item 46.
    mrun syn-collapse      '[FAIL] truncated-after-PRESENT' \
        's|unknown "whether /etc/cubox-transcode/worker.sh parses|bad "whether /etc/cubox-transcode/worker.sh parses|' '-'
    mrun active-collapse   '[FAIL] active-unreadable' \
        's|unknown "whether cubox-transcode.service is running|bad "whether cubox-transcode.service is running|' '-'
    # The LENIENT direction, which is worse than the strict one: it reports success.
    mrun nreload-lenient   '[FAIL] nreload-unreadable' \
        's|unknown "whether cubox-transcode.service needs a reload|ok "whether cubox-transcode.service needs a reload|' '-'
    # Same LENIENT direction on the stop-timeout arm. This is the mutation that
    # matters most in this block: `unknown` and `ok` differ only in who is
    # claiming what, so a probe that returns nothing would be graded as a bounded
    # stop timeout -- the best verdict for the worst evidence, which is item 28's
    # always-true gate and the direction that reports success.
    mrun stopto-lenient    '[FAIL] stopto-unreadable' \
        's|unknown "whether the stop timeout is bounded could not be read|ok "whether the stop timeout is bounded could not be read|' '-'
    # The bound weakened to an exact match on the value item 61 happened to be
    # fixed with. `stopto-at-bound` stays green either way; `stopto-slow` (5min)
    # is what goes red, which is why that row exists rather than a second row
    # asserting 20s. Item 56: a guard pinned to a value goes stale on the next
    # deliberate change to that value.
    mrun stopto-nobound    '[FAIL] stopto-slow' \
        's|(( T_STOPTO_S <= 60 ))|(( T_STOPTO_S != 90 ))|' '-'
    # Drop the item-37 fresh-boot carve-out: a box five minutes into a boot is
    # then reported broken.
    mrun no-fresh-carveout '[FAIL] fresh-boot-carve-out' \
        's|&& (( T_FRESH )); then|\&\& (( 0 )); then|' '-'
    # Truncation: a banner inside the block. The quiet direction.
    mrun sub-banner        'EXTRACTION FAILED' '-' '    # --- sneaky sub-banner ---'
    # Over-run: the terminator gone. The direction the end-anchor cannot see,
    # because the block gets LONGER rather than shorter.
    #
    # The `d` pattern must name whatever banner CURRENTLY terminates the block --
    # it is not decoration, it is the mutation's subject. When the Jellyfin
    # retirement removed that section from 05-verify-boot.sh (2026-09-25) the
    # terminator became the VPU FFmpeg banner, and had this pattern not been
    # repointed the mutation would have DELETED NOTHING and gone on reporting
    # `[ ok ] no-terminator` while exercising nothing at all. That is item 56's
    # direction exactly: a guard whose subject changed underneath it, failing
    # green. The assertion below it went red at the same moment, which is the
    # only reason this was noticed -- a mutation is silent, an assertion is not.
    mrun no-terminator     'EXTRACTION FAILED' '/--- VPU FFmpeg (the encoder the transcode worker drives)/d' '-'

    # --- remote_check -------------------------------------------------------
    # The retry removed, so a single dropped handshake becomes a verdict again.
    # The address is anchored to the WHOLE LINE deliberately: the same condition
    # text appears twice in the function -- once as the retry guard, once as the
    # `then return 2; fi` arm -- and an unanchored `s|||` would rewrite both, so
    # the mutation would prove something other than what it claims (item 94: a
    # control is only a control if it differs in exactly the variable under test).
    mrun rc-noretry        '[FAIL] retry absorbs one' \
        's|^    if (( rc == 255 )); then$|    if (( 0 )); then|' '-'
    # The unknown arm collapsed into "no", which is item 46 in one character and
    # the direction that reports a healthy box as broken.
    mrun rc-collapse       '[FAIL] could-not-ask twice' \
        's|if (( rc == 255 )); then return 2; fi|if (( rc == 255 )); then return 1; fi|' '-'

    # --- the VPU verdict's message ------------------------------------------
    # THE ORIGINAL BUG, restored verbatim: `0` is a non-empty string, so `:+`
    # fires and the suffix prints whatever log supplied the probe. This is the
    # mutation that matters, because it was live on the fleet for the whole life
    # of the check and nothing went red -- the verdict it appends to was correct
    # every time, which is why no census in this file could see it.
    mrun vpu-suffix-always '[FAIL] dmesg-holds-it' \
        's|^        local from_journal=""$|        local from_journal=0|' '-'
    # The LENIENT direction on the journal arm: a box whose ring has wrapped is
    # then told the probe came from a buffer that actually lacks it, so the one
    # case where the sentence carries real information says nothing.
    mrun vpu-suffix-never  '[FAIL] journal-only' \
        's|^            from_journal=1$|            from_journal=""|' '-'

    # --- the ldd gate's arms (2026-10-09 branch review) ----------------------
    # The reviewer's exact finding: this gate's guard was the token `could not
    # ask`, which the encoder arm above also carries, so the 255 arm could be
    # DELETED with the suite 23/23 green. Both directions now go red against the
    # anchored guard -- the delete, and the one that matters more.
    mrun ldd-255-gone      '[FAIL] 05 ldd gate' \
        '/255) unknown "could not ask/d' '-'
    # The LENIENT direction: `unknown` becoming `info`, i.e. "could not ask" read
    # as "everything resolves, with no RPATH". Item 28's always-true gate, in the
    # direction that reports success rather than an alarm.
    mrun ldd-255-lenient   '[FAIL] 05 ldd gate' \
        's|255) unknown "could not ask|255) info "could not ask|' '-'

    echo ""
    echo "Summary: $mp passed, $mf failed"
    exit $(( mf > 0 ? 1 : 0 ))
}

[ -s "$VERIFY" ] || { echo "no such file: $VERIFY" >&2; exit 2; }

case "${1:-}" in
    -h|--help) help ;;
    --mutate)  mutate ;;
esac

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------- extraction --
BLOCK="$T/block.sh"
# The terminator is captured SEPARATELY, and that is the whole of the over-run
# guard. Asserting "the terminator banner is not in the block" -- the obvious way
# to write it -- is satisfied VACUOUSLY when the terminator has been deleted or
# renamed, which is precisely the case it exists to catch. Measured: deleting the
# terminator line made the extraction stop at the `# --- Main` banner instead, so
# the block carried exactly one banner and every guard below it passed; the fault
# surfaced later as `the assembled harness does not parse`, which names the
# assembly rather than the extraction. Naming what the extraction actually
# stopped on is the difference between a gate that reports and one that explains.
TERMF="$T/term"
$AWK -v termf="$TERMF" '
    /^ *# --- Offline batch transcode worker/ { on = 1 }
    on && /^ *# --- / && !/Offline batch transcode worker/ { print > termf; exit }
    on { print }
' "$VERIFY" > "$BLOCK"

fail_extract() { echo "EXTRACTION FAILED: $1" >&2; exit 2; }

[ -s "$BLOCK" ] || fail_extract "the block is empty -- the banner is gone or renamed"
[ -s "$TERMF" ] || fail_extract "the extraction ran to EOF -- the terminator is gone, so the block over-runs"
$GREP -qF 'Offline transcode worker' "$BLOCK"    || fail_extract "no start anchor"
# End-anchor: a line that must be near the END of the block. Without this, a
# banner added inside the block would truncate it and every case below would
# still "pass" against a fragment -- a silent truncation, which is the failure
# direction item 57 records as the quiet one.
$GREP -qF 'a freshly booted box legitimately has none' "$BLOCK" \
    || fail_extract "the end-anchor is missing -- the block is truncated"
# The block must stop at the section that FOLLOWS it, not merely stop somewhere.
#
# THIS NAME IS COUPLED TO THE SECTION ORDER IN 05-verify-boot.sh AND MUST BE
# REPOINTED WHENEVER A SECTION IS ADDED OR REMOVED AROUND THE WORKER BLOCK. It
# read `--- Jellyfin (optional until Phase 6)` until 2026-09-25, when the
# retirement deleted that section; the block itself was unaffected (its content,
# length and single banner were all exactly as before -- measured, not assumed),
# because the successor banner simply moved up to fill the gap. Only the NAME
# went stale, which is why this is a guard repair and not an artifact repair:
# the removal was deliberate and correct, and the check was asserting a fact
# about a file that has since changed on purpose. Repairing the artifact to
# satisfy this line would mean putting the Jellyfin section back.
$GREP -qF -- '--- VPU FFmpeg (the encoder the transcode worker drives)' "$TERMF" \
    || fail_extract "the block was terminated by the wrong banner: $(/usr/bin/head -1 "$TERMF")"

# The structural backstop: a correctly extracted block carries its own banner and
# no other. An early stop is already caught above; this catches a sub-banner added
# inside the block even if the prose is rewritten.
NBANNER=$($GREP -c '^ *# --- ' "$BLOCK")
[ "$NBANNER" = "1" ] || fail_extract "the block carries $NBANNER banner lines, expected exactly 1"

BLINES=$(wc -l < "$BLOCK" | tr -d ' ')
[ "$BLINES" -ge 60 ] || fail_extract "only $BLINES lines -- implausibly short"

# ------------------------------------------------------------------ preamble --
# The stubs and the opening of the function the block will run inside. The
# verdict helpers COUNT instead of printing, so each case can assert a census.
cat > "$T/pre.sh" <<'PRE'
CUBOX_IP=192.0.2.66
V_ok=0; V_bad=0; V_info=0; V_unknown=0; V_txt=""
ok()      { V_ok=$((V_ok+1));           V_txt="$V_txt"$'\n'"  ok: $1"; }
bad()     { V_bad=$((V_bad+1));         V_txt="$V_txt"$'\n'"  bad: $1"; }
info()    { V_info=$((V_info+1));       V_txt="$V_txt"$'\n'"  info: $1"; }
unknown() { V_unknown=$((V_unknown+1)); V_txt="$V_txt"$'\n'"  unknown: $1"; }

# THE CASE'S INPUT IS RETURNED BY THE STUB, NOT PRE-SET IN T_OUT, and getting
# that wrong makes every case below report "nothing usable" against a block that
# is working. The block does not read a T_OUT it is handed -- it fetches the
# probe itself:
#
#     T_OUT="$(remote "$CUBOX_IP" '...probe...')"
#     T_RC=$?
#
# so a harness that sets T_OUT before calling under_test has its value
# overwritten by whatever the stub prints, one line later. T_IN and T_IN_RC are
# the probe body and the exit status ssh would have produced for it, and remote()
# returns them exactly as the real one would -- which is also what makes this
# harness off-network without special-casing the call sites.
#
# remote() is called twice by the block: the one big probe, and a journal tail on
# the never-started branch whose output only ever lands in an info message.
T_IN=""; T_IN_RC=0
remote() { printf '%s\n' "$T_IN"; return "$T_IN_RC"; }
under_test() {
PRE

# -------------------------------------------------------------------- footer --
cat > "$T/post.sh" <<'POST'
}

CASES=0; FAILS=0
run_case() {
    local name="$1" w_ok="$2" w_bad="$3" w_info="$4" w_unk="$5" needle="$6" input="$7" rc="${8:-0}"
    CASES=$((CASES+1))
    V_ok=0; V_bad=0; V_info=0; V_unknown=0; V_txt=""
    T_IN="$input"; T_IN_RC="$rc"
    under_test >/dev/null
    local why=""
    [ "$V_ok"      = "$w_ok"  ] || why="$why ok=$V_ok(want $w_ok)"
    [ "$V_bad"     = "$w_bad" ] || why="$why bad=$V_bad(want $w_bad)"
    [ "$V_info"    = "$w_info" ] || why="$why info=$V_info(want $w_info)"
    [ "$V_unknown" = "$w_unk" ] || why="$why unk=$V_unknown(want $w_unk)"
    if [ -n "$needle" ] && ! printf '%s' "$V_txt" | grep -qF -- "$needle"; then
        why="$why missing-needle[$needle]"
    fi
    if [ -z "$why" ]; then
        printf '[ ok ] %-26s ok=%s bad=%s info=%s unk=%s\n' "$name" "$V_ok" "$V_bad" "$V_info" "$V_unknown"
    else
        FAILS=$((FAILS+1))
        printf '[FAIL] %-26s%s\n%s\n' "$name" "$why" "$V_txt"
    fi
}

H="PRESENT=1"
AET="AET=Thu 2026-09-24 09:43:47 UTC"
# Every PRESENT=1 body carries a bounded stop timeout, and the reason is that the
# block gained a check: a fixture written before it has no STOPTO= line, reads as
# "could not be read", and turns eleven green cases red. The tempting repair at
# that point is to loosen the block rather than to fix the fixtures, which is
# item 56's trap from the other end. One variable, used by every body below.
STO="STOPTO=20s"

# --- the census, read off the block's own branching --------------------------
# rc != 0: one unknown, nothing else. The whole point of separating rc is that a
# dropped ssh must not be read as "the worker is absent".
run_case "rc255"                   0 0 0 1 "could not be determined" "" 255
# rc == 0 but no probe body: the parse finds no key at all.
run_case "empty-probe"             0 0 0 1 "nothing usable"          "" 0
# PRESENT=0 short-circuits the block after two info lines: not enrolled.
run_case "not-enrolled"            0 0 2 0 "not enrolled" \
    "$(printf 'PRESENT=0\nSYNTAX=\nACTIVE=inactive\nAET=\nNRELOAD=\nNRESTARTS=\nUPTIME=5000\nOUTDIR=none\nSUMLINE=\n')"
# Healthy: parses + active + no reload + bounded stop = 4 ok; output root and the
# last-pass summary = 2 info.
run_case "healthy-with-summary"    4 0 2 0 "pass summary [live]" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/mnt/transcoded\nSUMLINE=2026-09-24T09:43:48Z pass summary [live]: sources=13 done=0 mine=13 jobs=1\n' "$H" "$AET" "$STO")"
# The summary is a wall of key=value pairs, so it must survive the parse whole.
# A default-IFS split would truncate it at the first space (item 51's corruption).
run_case "summary-not-truncated"   4 0 2 0 "jobs=1 failed=0 skipped=0 deferred=0" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/mnt/transcoded\nSUMLINE=2026-09-24T09:43:48Z pass summary [live]: sources=13 done=0 mine=13 not-mine=0 jobs=1 failed=0 skipped=0 deferred=0 recent=0 would=13 env-fail=0\n' "$H" "$AET" "$STO")"
# A worker that does not parse: 1 bad, and the other three checks still answer.
run_case "syntax-bad"              3 1 2 0 "does not parse" \
    "$(printf '%s\nSYNTAX=bad\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=s\n' "$H" "$AET" "$STO")"
# The item-37 carve-out: inside 15 min of a boot the worker legitimately has not
# started (the drop-in is OnBootSec=10min), so this is info, not bad.
run_case "fresh-boot-carve-out"    3 0 6 0 "has not started yet" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=inactive\nAET=\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=300\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$STO")"
# Past 15 min with no ActiveEnterTimestamp: the wants-symlink/drop-in half failed.
run_case "never-started-past-15m"  3 1 4 0 "has never started" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=inactive\nAET=\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=2000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$STO")"
# An empty is-active reading is "could not ask", not "the unit is down".
run_case "active-unreadable"       3 0 3 1 "could not be read" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=\nAET=\nNRELOAD=no\nNRESTARTS=\n%s\nUPTIME=2000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$STO")"
# RestartSec=60 + StartLimitIntervalSec=0 makes this the visible failure shape.
run_case "restarting"              3 1 5 0 "NRestarts=7" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=activating\n%s\nNRELOAD=no\nNRESTARTS=7\n%s\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET" "$STO")"
# Item 27: the unit on disk is not the unit running until daemon-reload.
run_case "needs-daemon-reload"     3 1 4 0 "daemon-reload" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=yes\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET" "$STO")"
run_case "nreload-unreadable"      3 0 3 1 "reload could not be read" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET" "$STO")"
run_case "outdir-none"             4 0 3 0 "output root on this box: none" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=none\nSUMLINE=\n' "$H" "$AET" "$STO")"

# --- the stop timeout (item 61) ----------------------------------------------
# Five rows for one arm, because this is the only check in the block that PARSES
# a value rather than classifying a token it was handed -- the parse is the thing
# under test, and no census of a token can see it. The two bound rows pin the
# DIRECTION of the comparison: 1min passes, 5min does not, so a parse that
# clamped everything to 0 and a comparison written the other way round each turn
# a named case red rather than all of them green together.
run_case "stopto-at-bound"         4 0 3 0 "stop timeout is bounded at 60s" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\nSTOPTO=1min\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET")"
# The state the unit ships in when TimeoutStopSec is absent, and the reading the
# live fleet was in when item 61 was filed. Two words, so it also proves the parse
# accumulates across a space rather than stopping at the first word.
run_case "stopto-default"          3 1 4 0 "stop timeout is 90s" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\nSTOPTO=1min 30s\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET")"
# A timeout that is merely NOT 90s is still bad. An exact match on 20s -- the
# tempting way to write this arm -- passes this row; that is why it is a bound.
run_case "stopto-slow"             3 1 4 0 "stop timeout is 300s" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\nSTOPTO=5min\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET")"
# The probe answered and the value is not a duration. [infinity] is the real one
# on this systemd: a unit that opts out of a stop timeout entirely must read as
# UNKNOWN and never as bounded, because unbounded is the worst answer available
# and 0 is the best -- folding it to 0 would invert the meaning of the check.
run_case "stopto-garbage"          3 0 3 1 "could not be parsed from [infinity]" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\nSTOPTO=infinity\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET")"
# No STOPTO= line at all -- an older probe body, or a truncated one. Distinct from
# the row above: nothing was answered here, rather than something unusable.
run_case "stopto-unreadable"       3 0 3 1 "stop timeout is bounded could not be read" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\nSTOPTO=\nUPTIME=5000\nOUTDIR=/build/out\nSUMLINE=\n' "$H" "$AET")"

# PRESENT=1 delivered and the rest of the probe lost. This is the case the block
# comments name explicitly: an `if ok else bad` would call this "does not parse".
# Note the stop-timeout arm contributes a FOURTH unknown here rather than a
# verdict -- nothing was answered, so nothing is claimed.
run_case "truncated-after-PRESENT" 0 0 3 4 "parses could not be read" "PRESENT=1"

# --- the FFmpeg block names the path the image actually ships (docs/12 task 4) ---
# EXTRACTED, not retyped (item 84). The private prefix is gone (docs/11) and the
# fleet's own build installs at the packaging location, so a check that still
# named the old path would pass on no box at all -- and one that lost a branch
# would hand three different failures the same remedy (items 46/62). Neither
# direction is visible from the transcode block below, which is why this needed
# its own assertions rather than another run_case.
VB="$(awk '/local ff=\/usr\/bin\/ffmpeg/,0' "$VERIFY" | head -60)"
CASES=$((CASES+1))
if [ -n "$VB" ]; then
    printf '[ ok ] %-26s %s\n' "05 ffmpeg path" "checks /usr/bin/ffmpeg"
else
    printf '[FAIL] %-26s %s\n' "05 ffmpeg path" \
        "does not check /usr/bin/ffmpeg -- it still names the retired prefix"
    FAILS=$((FAILS+1))
fi
# Whole-block properties, each anchored on text that appears in ONE branch and
# nowhere else in the file -- so its absence really does mean that branch is
# gone. The third row used to read `could not ask` on its own, and that token
# appears in the encoder arm AND in the ldd gate below: it could not tell them
# apart, which is the defect the ldd section below records and repairs. Naming
# the encoder arm's own wording removes the ambiguity without losing the row.
for want in 'does not RUN' 'h264_v4l2m2m' 'could not ask: ssh to $CUBOX_IP failed (rc=255)'; do
    CASES=$((CASES+1))
    if [ -z "$VB" ]; then
        printf '[FAIL] %-26s %s\n' "05 ffmpeg branch" \
            "not checked -- the block was not extracted at all"
        FAILS=$((FAILS+1))
    elif printf '%s\n' "$VB" | grep -qF -- "$want"; then
        printf '[ ok ] %-26s %s\n' "05 ffmpeg branch" "$want"
    else
        printf '[FAIL] %-26s %s\n' "05 ffmpeg branch" \
            "lost the '$want' branch -- two failures now share one remedy"
        FAILS=$((FAILS+1))
    fi
done

# --- the ldd gate is THREE-VALUED, and asserted by SHAPE ---------------------
# Item 58: a `grep -qF "could not ask"` over the whole 60-line window cannot
# tell one branch from another, and the encoder arm above carries the same
# words -- so DELETING this gate's 255 arm left the suite green while the branch
# the arm exists for was gone. Item 56's shape exactly, and the 2026-10-09
# branch review found it here: the check whose whole job is catching the
# item-46/62 collapse had itself collapsed into a token that appears twice.
#
# So the gate is EXTRACTED as its own span and each arm is asserted on its own
# terms, anchored to the ARM rather than to the file. A guard that re-runs the
# code it checks agrees with any bug in that code (item 84); this one reads the
# live arms. `local ldd_out lrc=0` ... `esac` is the span, and the terminator is
# a marker rather than a line count (item 57).
LDD="$(awk '/^ *local ldd_out lrc=0$/,/^ *esac$/' "$VERIFY")"
CASES=$((CASES+1))
if [ -n "$LDD" ]; then
    printf '[ ok ] %-26s %s\n' "05 ldd gate" \
        "extracted, $(printf '%s\n' "$LDD" | wc -l | tr -d ' ') lines"
else
    printf '[FAIL] %-26s %s\n' "05 ldd gate" \
        "not found -- the three-valued loader check is gone from $VERIFY"
    FAILS=$((FAILS+1))
fi
# <literal that must appear in the span> <what its absence means>
ldd_need() {
    CASES=$((CASES+1))
    if printf '%s\n' "$LDD" | grep -qF -- "$1"; then
        printf '[ ok ] %-26s %s\n' "05 ldd gate" "$2"
    else
        printf '[FAIL] %-26s %s\n' "05 ldd gate" "$2"
        FAILS=$((FAILS+1))
    fi
}
ldd_need '255) unknown "could not ask'                  'the 255 arm exists and resolves to unknown'
ldd_need 'bad "$ff resolves a library'                  'the not-found arm resolves to bad'
ldd_need 'info "ldd: every shared library'              'the clean arm resolves to info'
ldd_need 'unknown "ldd on $ff printed no library list'  'an ungradable ldd resolves to unknown'

# --- the control -------------------------------------------------------------
# Wrong on purpose -- and now THROUGH run_case, which is the only thing that makes it
# a control.
#
# The first version called under_test and then did its own inline comparison, so it
# never touched the reporting path it was supposed to prove: with run_case's
# comparison defeated so it could never report a failure, that version still printed
# [ ok ] CONTROL, 20/20 cases, exit 0 -- every case vacuous and the control green. A
# control that cannot fail, in the suite whose whole job is catching checks that
# cannot fail. That is the same retyping defect as item 84, one level up: the control
# re-implemented the assertion instead of exercising the assertor.
#
# So hand run_case a body whose right answer is known (a healthy probe: 4 ok, 0 bad,
# 2 info, 0 unknown) and demand 7 unknown. It must print [FAIL], which is proof that
# the machinery can say no. Its own failure is then retired from the tally -- it is a
# deliberate one -- and the summary stays a statement about the real cases.
_c_fails="$FAILS"; _c_cases="$CASES"
run_case "CONTROL (impossible expectation)" 4 0 2 7 "pass summary [live]" \
    "$(printf '%s\nSYNTAX=ok\nACTIVE=active\n%s\nNRELOAD=no\nNRESTARTS=0\n%s\nUPTIME=5000\nOUTDIR=/mnt/transcoded\nSUMLINE=2026-09-24T09:43:48Z pass summary [live]: sources=13 done=0 mine=13 jobs=1\n' "$H" "$AET" "$STO")"
if [ "$FAILS" -gt "$_c_fails" ]; then
    FAILS="$_c_fails"; CASES="$_c_cases"
    echo "[ ok ] CONTROL (impossible expectation)  the harness CAN report a failure"
else
    CASES="$_c_cases"
    FAILS=$(( FAILS + 1 ))
    echo "[FAIL] CONTROL -- a deliberately wrong expectation PASSED. This harness proves nothing."
fi

echo ""
echo "Summary: $((CASES-FAILS))/$CASES cases  ($BLINES-line block extracted from 05-verify-boot.sh)"
exit $(( FAILS > 0 ? 1 : 0 ))
POST

cat "$T/pre.sh" "$BLOCK" "$T/post.sh" > "$T/run.sh"
bash -n "$T/run.sh" || { echo "the assembled harness does not parse" >&2; exit 2; }

# BLINES is passed in the environment rather than interpolated into post.sh: that
# heredoc is QUOTED, so a $BLINES inside it is written literally into the assembled
# harness and resolved by a process that never set it -- which reads as an empty
# line count in the summary rather than as an error. (The quoted heredoc is right
# for every other line there, because they must reach the block unexpanded.)
# VERIFY travels the same way as BLINES, and for the same reason: the assembled
# harness is a separate bash process, and post.sh's own FFmpeg block re-reads the
# subject to assert the path it names (item 84). Without this it would extract
# from an empty filename and report four failures against a correct file.
BLINES="$BLINES" VERIFY="$VERIFY" bash "$T/run.sh" || STATUS=1

# ---------------------------------------------------------------------------
# remote_check -- the three-valued predicate, and the retry around it
# ---------------------------------------------------------------------------
#
# The harness above reaches exactly ONE block of 05-verify-boot.sh: the transcode
# decision, 193 lines into the file. remote_check() sits ~850 lines earlier and is
# the predicate behind the entry gate, the hostname check and the VPU checkpoint --
# which is where the flagship assertion lives, and which is what item 83 repaired.
# Until 2026-10-06 NOTHING in this repo exercised it, so the repair had no test
# that could go red: item 80's shape, where a safety net nobody tests reads as a
# guarantee. Adding the mutation rows below is what makes this a test rather than
# a restatement.
#
# EXTRACTED BY MARKER, NEVER RETYPED (items 45/58). A copy of the predicate here
# would agree with any bug in the predicate -- item 84, and the reason the block
# above is assembled rather than pasted.
RCBLOCK="$T/remote_check.sh"
$AWK '/^remote_check\(\) \{/ { f = 1 } f { print } f && /^\}$/ { exit }' "$VERIFY" > "$RCBLOCK"
# These guards check the SHAPE of the extraction, not its content. Anything that
# asserts what the function SAYS is a retyping of the subject (item 58) and would
# go off on a mutation instead of letting the mutation reach the cases -- which is
# the difference between a test and a restatement. The cases below are the semantic
# check; these two only catch "the awk grabbed the wrong span".
[ -s "$RCBLOCK" ] || { echo "EXTRACTION FAILED: remote_check() is gone from $VERIFY" >&2; exit 2; }
[ "$(printf '%s\n' "$(head -1 "$RCBLOCK")")" = 'remote_check() {' ] \
    || { echo "EXTRACTION FAILED: the block does not start at the function head" >&2; exit 2; }
RCLINES=$(wc -l < "$RCBLOCK" | tr -d ' ')
[ "$RCLINES" -le 20 ] || { echo "EXTRACTION FAILED: $RCLINES lines -- the extraction over-ran" >&2; exit 2; }

cat "$RCBLOCK" > "$T/rcrun.sh"
cat >> "$T/rcrun.sh" <<'RC'
# The stub REPLAYS A SEQUENCE, because the whole subject is what happens on the
# SECOND call. A stub that always returned the same status would make the retry
# invisible: "255 then 0 -> 0" and "no retry at all" would look identical, which
# is the mutation this exists to catch.
RCS=(); RC_I=0; CALLS=0
remote() { CALLS=$((CALLS+1)); local r="${RCS[$RC_I]:-0}"; RC_I=$((RC_I+1)); return "$r"; }

RCPASS=0; RCFAIL=0
rc_case() { # <name> <want-rc> <want-calls> <rc-sequence...>
    local name="$1" want="$2" wcalls="$3"; shift 3
    RCS=("$@"); RC_I=0; CALLS=0
    local got=0
    remote_check 192.0.2.66 true || got=$?       # `|| got=$?` so a non-zero
                                                  # return cannot kill the harness
                                                  # under set -e -- the same trap
                                                  # 05-verify-boot.sh:112 warns of.
    local why=""
    [ "$got"   = "$want"   ] || why="$why rc=$got(want $want)"
    [ "$CALLS" = "$wcalls" ] || why="$why calls=$CALLS(want $wcalls)"
    if [ -z "$why" ]; then
        RCPASS=$((RCPASS+1)); printf '[ ok ] %-22s rc=%s calls=%s\n' "$name" "$got" "$CALLS"
    else
        RCFAIL=$((RCFAIL+1)); printf '[FAIL] %-22s%s\n' "$name" "$why"
    fi
}

# 255 is ssh's own "I could not ask". Believed only after a retry, then reported
# as UNKNOWN (2) -- never as "the answer is no" (item 46).
rc_case "could-not-ask twice"  2 2 255 255
# ...and the retry is the whole point: one dropped handshake is a transient, not a
# verdict. Without it the flagship check is a hard red on a healthy box.
rc_case "retry absorbs one"    0 2 255 0
# A remote command's own "no" is NOT unknown, and must NOT be retried -- retrying
# it would just cost a second handshake and answer the same.
rc_case "a plain no"           1 1 1
rc_case "yes"                  0 1 0
# Any other status is the remote's answer too (grep's 2, a shell's 127). Only 255
# means "I could not ask"; treating these as unknown would hide real failures.
rc_case "other non-zero"       1 1 127

printf '\nSummary: %s/%s remote_check cases\n' "$RCPASS" "$((RCPASS+RCFAIL))"
[ "$RCFAIL" -eq 0 ] || exit 1
RC

bash "$T/rcrun.sh" || STATUS=1

# ---------------------------------------------------------------------------
# the VPU verdict's MESSAGE -- what it claims about which log it read
# ---------------------------------------------------------------------------
#
# The verdict branch is chosen by three greps and was always right; the sentence
# appended to it was not, and on 2026-10-09 it cost an operator a reboot. The
# suffix is gated with ${from_journal:+word}, and `:+` tests for UNSET OR EMPTY,
# so `local from_journal=0` made it permanently true: 05 reported "recovered from
# the journal of this boot; the live dmesg buffer no longer holds it" on every
# run, on every box, while `dmesg` in hand returned the init line in 544ms --
# four runs out of four, with `bash -x` showing `from_journal=0`. That reading is
# what sent us looking for a log-eviction mechanism that was never there, so the
# defect is not cosmetic in cost even though the verdict was unaffected.
#
# It is item 40's item, and item 40's own conclusion was WRONG in the same way
# this was: it recorded the suffix as "a real signal" distinguishing the two
# boxes. It never distinguished anything -- it printed unconditionally. A message
# is a claim, and a claim the code did not establish is the class CLAUDE.md files
# eight times (items 46, 56, 58, 62, 75, 84, 92). So it gets its own cases.
#
# EXTRACTED BY MARKER, NEVER RETYPED (items 45/58), like the two sections above:
# a copy of the span here would agree with any bug in the span, which is precisely
# how the suffix survived four live runs.
VPUBLOCK="$T/vpu_verdict.sh"
$AWK '
    /coda_dmesg="\$\(grep -i coda/            { on = 1 }
    on                                        { print }
    on && /only .firmware request failed. is fatal/ { fin = 1 }
    fin && /^        fi$/                     { exit }
' "$VERIFY" > "$VPUBLOCK"
# SHAPE guards only -- what the span SAYS is the cases' job. These catch "the awk
# grabbed the wrong span", which is item 57's quiet direction: an early stop or an
# over-run still yields a file that assembles and still runs.
[ -s "$VPUBLOCK" ] || { echo "EXTRACTION FAILED: the VPU verdict span is gone from $VERIFY" >&2; exit 2; }
$GREP -qF 'from_journal' "$VPUBLOCK" \
    || { echo "EXTRACTION FAILED: the span does not reach the from_journal logic" >&2; exit 2; }
[ "$(/usr/bin/tail -1 "$VPUBLOCK" | tr -d ' ')" = "fi" ] \
    || { echo "EXTRACTION FAILED: the span does not end on its closing fi -- it over-ran or stopped short" >&2; exit 2; }

{
    cat <<'VPRE'
set -uo pipefail
dmesg_all=""; coda_journal=""
V_ok=0; V_bad=0; V_info=0; V_txt=""
ok()   { V_ok=$((V_ok+1));   V_txt="$V_txt"$'\n'"  ok: $1"; }
bad()  { V_bad=$((V_bad+1)); V_txt="$V_txt"$'\n'"  bad: $1"; }
info() { V_info=$((V_info+1)); V_txt="$V_txt"$'\n'"  info: $1"; }
# The span declares `local`, so it needs a function frame; the two inputs above
# stay global because the span reads them and never assigns them.
vpu_block() {
VPRE
    cat "$VPUBLOCK"
    cat <<'VPOST'
}

VPASS=0; VPFAIL=0
vpu_case() { # <name> <dmesg> <journal> <want-ok> <want-bad> <want-info> <needle|-> <forbidden|->
    local name="$1" d="$2" j="$3" w_ok="$4" w_bad="$5" w_info="$6" needle="$7" forbid="$8"
    V_ok=0; V_bad=0; V_info=0; V_txt=""; dmesg_all="$d"; coda_journal="$j"
    vpu_block
    local why=""
    [ "$V_ok"   = "$w_ok"   ] || why="$why ok=$V_ok(want $w_ok)"
    [ "$V_bad"  = "$w_bad"  ] || why="$why bad=$V_bad(want $w_bad)"
    [ "$V_info" = "$w_info" ] || why="$why info=$V_info(want $w_info)"
    if [ "$needle" != "-" ] && ! printf '%s' "$V_txt" | grep -qF -- "$needle"; then
        why="$why missing-needle[$needle]"
    fi
    # The forbidden half is the point of this section: a census cannot see a
    # sentence, and an extra one is invisible to every count in this repo.
    if [ "$forbid" != "-" ] && printf '%s' "$V_txt" | grep -qF -- "$forbid"; then
        why="$why forbids[$forbid]"
    fi
    if [ -z "$why" ]; then
        VPASS=$((VPASS+1)); printf '[ ok ] %-18s ok=%s bad=%s info=%s\n' "$name" "$V_ok" "$V_bad" "$V_info"
    else
        VPFAIL=$((VPFAIL+1)); printf '[FAIL] %-18s%s\n%s\n' "$name" "$why" "$V_txt"
    fi
}

INIT='coda 2040000.vpu: Initialized CODA960.'
FW='coda 2040000.vpu: Firmware version: 3.1.1'
# The regression case. `dmesg` holds the probe, so the suffix must be ABSENT --
# and this is the exact input the live fleet produced while the suffix printed.
vpu_case "dmesg-holds-it" "$INIT
$FW" "$INIT
$FW" 1 0 1 "CODA960 VPU initialized" "recovered from the journal"
# The other direction, which the fix must not break: the ring has wrapped (item
# 40's 19h measurement) and only the journal holds it, so the suffix is TRUE and
# says why. Deleting the gate outright would pass the case above and fail this one.
vpu_case "journal-only" "coda 2040000.vpu: decode failed
coda 2040000.vpu: decode failed" "$INIT
$FW" 1 0 1 "recovered from the journal" "-"
# Both logs hold coda lines but no probe: still a bad, and NOT "no coda lines" --
# the check says which of the two situations it is in.
vpu_case "neither-holds-probe" "coda 2040000.vpu: decode failed" "coda 2040000.vpu: decode failed" \
    0 1 3 "state unclear" "-"
vpu_case "no-coda-anywhere" "" "" 0 1 2 "no coda lines" "-"

printf '\nSummary: %s/%s VPU message cases\n' "$VPASS" "$((VPASS+VPFAIL))"
[ "$VPFAIL" -eq 0 ] || exit 1
VPOST
} > "$T/vpurun.sh"

bash -n "$T/vpurun.sh" || { echo "the assembled VPU harness does not parse" >&2; exit 2; }
VERIFY="$VERIFY" bash "$T/vpurun.sh" || STATUS=1

exit "${STATUS:-0}"

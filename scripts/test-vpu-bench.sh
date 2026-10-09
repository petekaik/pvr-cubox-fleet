#!/bin/bash
# Offline regression test for frames() in scripts/09-vpu-bench.sh.
#
#   Usage: ./scripts/test-vpu-bench.sh [--help]
#
# Runs on the Mac (or anywhere), touches no box, and builds no FFmpeg.
#
# WHY. $CAP kills the VPU-decode rows on this library BY DESIGN (docs/08 item
# 49), so the expected log for those rows carries no `frame=` line at all.
# frames() used to end in `echo "$n"` with n empty in exactly that case, and
# par() consumes the value inside $(( )) --
#
#     ftot=$((ftot + $(frames "$LOGDIR/par.$i.log")))
#
# -- where an empty operand is not "no frames" but a SYNTAX ERROR that kills the
# whole script. Measured on cubox-1, 2026-10-09: the matrix block died at its
# first killed stream and the split and deint blocks below it never ran, so the
# run said nothing about the rows that DID produce frames. Commit 49accb0 fixed
# it with `echo "${n:-0}"`; this file is the gate that fix shipped without.
# Item 56's shape exactly: a fix whose bad answer nobody has seen go red is a
# fix with no guard, and the next revert of `:-0` re-ships the crash in silence.
#
# It EXTRACTS the function rather than retyping it (items 58/84): a copy written
# here would agree with any bug in the original and prove nothing. The mutant
# half is not optional either -- "green" has to be shown reachable-close to
# "red" (item 44), which is what the reverted-guard cases at the end are for.

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BENCH="${BENCH:-$REPO/scripts/09-vpu-bench.sh}"
AWK="${AWK:-/usr/bin/awk}";    [ -x "$AWK" ]    || AWK=awk
GREP="${GREP:-/usr/bin/grep}"; [ -x "$GREP" ]   || GREP=grep

# Item 57's house idiom: print the header until the first line that is neither a
# comment nor blank. A count cannot go stale; a terminator cannot be wrong.
[ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] && {
    $AWK 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"
    exit 0
}

CASES=0; FAILS=0
ok()  { printf '[ ok ] %-22s %s\n' "$1" "$2"; }
bad() { printf '[FAIL] %-22s %s\n' "$1" "$2"; FAILS=$((FAILS+1)); }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

[ -r "$BENCH" ] || { echo "no such file: $BENCH" >&2; exit 2; }

# --------------------------------------------------------------- extraction --
# Bounded by the NEXT function's marker, not by a line count: frames() closes
# with `}` at the END of its second line, so there is no closing-brace-at-column-
# zero to anchor on, and a count would go stale on the next edit (item 57).
FR="$($AWK '/^frames\(\) \{/{f=1} /^cpusec\(\) \{/{f=0} f{print}' "$BENCH")"
CASES=$((CASES+1))
if [ -n "$FR" ] && printf '%s\n' "$FR" | $GREP -qE '^frames\(\) \{'; then
    ok "frames() extracted" "from $BENCH"
    printf '%s\n' "$FR" > "$T/real.sh"
else
    bad "frames() extracted" "not found in $BENCH -- the anchor moved"
    FR=""
    : > "$T/real.sh"
fi

# The mutant: the guard reverted to what it was before 49accb0. Asserted to have
# CHANGED the file, because a mutation that silently did nothing would make the
# two cases below look correctly red for the wrong reason.
MU="$T/mut.sh"
printf '%s\n' "$FR" | /usr/bin/sed 's|echo "${n:-0}"|echo "$n"|' > "$MU"
CASES=$((CASES+1))
if [ -z "$FR" ]; then
    bad "mutant differs" "not checked -- nothing was extracted"
elif ! /usr/bin/cmp -s "$T/real.sh" "$MU"; then
    ok "mutant differs" 'the ${n:-0} guard was there to remove'
else
    bad "mutant differs" "the mutation changed nothing -- the guard is already gone"
fi

# ---------------------------------------------------------------- fixtures --
# A real ffmpeg progress line, \r-separated and space-padded, exactly as the
# regex in frames() expects to find it.
printf 'frame=  100 fps= 12 q=28.0 size=    2048kB time=00:00:04.08 bitrate= 4100.0kbits/s\rframe=  977 fps= 12 q=28.0 size=   16384kB\rframe= 1234 fps= 12 q=28.0 size=   20480kB\r' > "$T/many.log"
printf 'frame=   42 fps= 12 q=28.0 size=     512kB\r' > "$T/single.log"
# The killed-stream shape: progress output, no frame count anywhere.
printf 'size=     512kB time=00:00:01.00 bitrate= 4194.3kbits/s speed=0.94x\r' > "$T/killed.log"
: > "$T/empty.log"
# $T/absent.log is deliberately never created -- a missing log is a third case.

# <name> <log> <want>. stderr is discarded because the `missing` case prints
# bash's own "<file>: No such file or directory" from the failed `< "$1"` --
# noise in production too, but unreachable there (par() creates the log with its
# own redirect). The case still asserts the VALUE, which is the contract.
fcase() {
    CASES=$((CASES+1))
    local got; got="$( . "$T/real.sh"; frames "$2" )" 2>/dev/null
    if [ "$got" = "$3" ]; then
        ok "frames $1" "-> '$got'"
    else
        bad "frames $1" "wanted '$3', got '$got'"
    fi
}
fcase many    "$T/many.log"   1234   # the HIGHEST frame, not the first or last line
fcase single  "$T/single.log" 42
fcase killed  "$T/killed.log" 0      # the case that killed the suite
fcase empty   "$T/empty.log"  0
fcase missing "$T/absent.log" 0      # tr's 2>/dev/null, then the guard

# ------------------------------------------------- the crash the guard prevents --
# par()'s exact consumption, on the exact input that broke it. Not a restatement
# of the code: this drives the REVERTED function through the real call shape.
if [ -n "$FR" ]; then
    CASES=$((CASES+1))
    if ( . "$T/mut.sh"; ftot=$((0 + $(frames "$T/killed.log"))) ) 2>/dev/null; then
        bad "mutant \$(( )) " "an empty frames() summed cleanly -- the crash is NOT reproduced"
    else
        ok "mutant \$(( )) " 'empty operand kills the arithmetic, as measured'
    fi
    CASES=$((CASES+1))
    if [ "$( . "$T/mut.sh"; frames "$T/killed.log" )" = "" ]; then
        ok "mutant output" "the unguarded frames() prints nothing at all"
    else
        bad "mutant output" "the mutant is not the pre-fix behaviour -- this is not 49accb0's bug"
    fi
else
    CASES=$((CASES+2))
    bad "mutant \$(( )) " "not run -- the extraction above failed"
    bad "mutant output" "not run -- the extraction above failed"
fi

echo
echo "Summary: $((CASES-FAILS))/$CASES cases"
exit $(( FAILS > 0 ? 1 : 0 ))

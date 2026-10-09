#!/bin/bash
# Offline test suite for scripts/11-transcode-verify.sh.
#
# WHY THIS EXISTS AND WHY IT IS HERE. `11` is a read-only reporting tool, so the
# expensive way to test it is to point it at a fleet and read the output -- which
# proves only the branches the fleet happens to be in. Two of its pieces carry
# real logic whose wrong answers are *silent*, and both can be exercised with no
# network at all:
#
#   1. the classify awk, which produces the four answers (done / pending(owner) /
#      dup(a,b) / GAP(nobody)) the operator acts on. Tested by an INDEPENDENT
#      Python reimplementation -- scripts/test-transcode-verify.py -- over a
#      fixture fleet.
#   2. the dedup awk, which builds the out.u that classifier's done test reads.
#      It splits on the FIRST space only, because a rel in this tree can contain
#      spaces; getting that wrong silently made every such output read as
#      never-done. Tested in the same Python file, with the collapsing case as
#      the regression guard.
#   3. the verdict block, whose exit code carries the policy "0 clean / 1 real
#      problem / 2 could not fully answer". Tested here by extracting the block
#      VERBATIM from the shipped script and driving it with each combination.
#   4. the PARTITION ASSERTION, which is the gate that makes every other verdict
#      in `11` readable -- "no GAP" means nothing unless every source is provably
#      in exactly one bucket. Tested exactly like (3), but driven with counter
#      vectors rather than inputs: its question is about the arithmetic, not
#      about the fleet.
#
# All of them extract rather than restate, which is item 45's rule: what is
# tested is what ships. A refactor that renames the heredoc tag, the verdict
# marker or the BUCKET_SUM line breaks the extraction, and every section guards
# against silently testing nothing.
#
# In the repo rather than /tmp because /tmp is tmpfs (item 24) and every earlier
# harness on this project was lost that way (item 39).
#
# Usage: ./scripts/test-transcode-verify.sh
# Exits non-zero if any case fails. No network, no fleet, no root.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SUBJECT="$HERE/11-transcode-verify.sh"
CLASSIFY="$HERE/test-transcode-verify.py"

AWK=/usr/bin/awk
GREP=/usr/bin/grep
SED=/usr/bin/sed
BAD=0

if [ ! -f "$SUBJECT" ]; then
    echo "!! $SUBJECT not found" >&2
    exit 2
fi

# ===========================================================================
# Part 1 -- the classify awk, via the independent Python model.
# ===========================================================================
echo "=== Classifier fixtures (independent reimplementation)"
echo
if [ ! -f "$CLASSIFY" ]; then
    echo "!! $CLASSIFY not found" >&2
    exit 2
fi
if python3 "$CLASSIFY"; then
    :
else
    BAD=$((BAD + 1))
fi

# ===========================================================================
# Part 2 -- the verdict block and its exit-code policy.
#
# `bad()` is stubbed to increment FAILURES, which is exactly what the shipped
# `bad()` does. Stubbing it as a no-op was the first version's bug: it reported
# three false REDs against a correct script, because a GAP, a --strict dup and a
# lost-audio finding each reach the verdict only through `bad()` and so could
# never raise FAILURES. The harness was wrong, not the subject -- item 26's rule
# applied to the harness itself.
# ===========================================================================
echo
echo "=== Verdict and exit-code policy (block extracted verbatim)"
echo

BODY="$($AWK '/^printf .=== Verdict/{f=1} f{print} f && /^exit 0$/{exit}' "$SUBJECT")"
if [ -z "$BODY" ]; then
    echo "  RED  could not extract the verdict block from 11-transcode-verify.sh"
    echo "       (did the '=== Verdict' marker move?)"
    BAD=$((BAD + 1))
    BODY=":"
else
    # Prove the extraction is the whole block, not a prefix that happens to be
    # non-empty. Each of the three terminal branches must be present, and the
    # all-clear text, or this suite is grading a fragment.
    for marker in 'INCOMPLETE:' 'exit 1' 'exit 2' 'exit 0' 'every source is either done'; do
        if ! printf '%s\n' "$BODY" | $GREP -qF "$marker"; then
            echo "  RED  the extracted verdict block has no '$marker'"
            BAD=$((BAD + 1))
        fi
    done
    printf 'extracted %s non-blank lines\n\n' \
        "$(printf '%s\n' "$BODY" | $GREP -c .)"
fi

vt_run() {   # <FAILURES> <UNKNOWNS> <INCOMPLETE> <gap> <dup> <exh> <aud> <strict>
    (
        say()  { printf '%s\n' "$*"; }
        info() { printf '  [info] %s\n' "$*"; }
        warn() { printf '  [WARN] %s\n' "$*"; }
        bad()  { FAILURES=$((FAILURES + 1)); printf '  [FAIL] %s\n' "$*"; }
        FAILURES="$1" UNKNOWNS="$2" INCOMPLETE="$3"
        C_GAP="$4" C_DUP="$5" C_EXH="$6" AUD_BAD="$7" STRICT="$8"
        eval "$BODY"
    ) >/tmp/tv-verdict.out 2>&1
    echo $?
}

vt_chk() {   # <description> <expected rc> <actual rc>
    if [ "$2" = "$3" ]; then
        printf '  ok   %-52s exit=%s\n' "$1" "$3"
    else
        printf '  RED  %-52s exit=%s (want %s)\n' "$1" "$3" "$2"
        BAD=$((BAD + 1))
    fi
}

echo "a known-bad beats an unknown; incompleteness alone is 2"
echo "-------------------------------------------------------------------------"
vt_chk "clean fleet"                              0 "$(vt_run 0 0 0 0 0 0 0 0)"
vt_chk "one real FAIL"                            1 "$(vt_run 1 0 0 0 0 0 0 0)"
vt_chk "one UNKNOWN only"                         2 "$(vt_run 0 1 0 0 0 0 0 0)"
vt_chk "INCOMPLETE only (no readable TOTAL)"      2 "$(vt_run 0 0 2 0 0 0 0 0)"
vt_chk "FAIL beats INCOMPLETE"                    1 "$(vt_run 3 0 2 0 0 0 0 0)"
vt_chk "FAIL beats UNKNOWN"                       1 "$(vt_run 1 4 0 0 0 0 0 0)"
vt_chk "UNKNOWN plus INCOMPLETE"                  2 "$(vt_run 0 1 2 0 0 0 0 0)"
echo
echo "-- findings that reach the verdict only through bad() --"
vt_chk "a GAP is a FAIL"                          1 "$(vt_run 0 0 0 2 0 0 0 0)"
vt_chk "a dup alone is only a warn"               0 "$(vt_run 0 0 0 0 3 0 0 0)"
vt_chk "a dup under --strict is a FAIL"           1 "$(vt_run 0 0 0 0 3 0 0 1)"
vt_chk "lost audio is a FAIL"                     1 "$(vt_run 0 0 0 0 0 0 1 0)"
echo
echo "-- findings that must never change the exit code --"
vt_chk "exhausted-attempts alone is only a warn"  0 "$(vt_run 0 0 0 0 0 2 0 0)"
vt_chk "a warn does not become a FAIL"            0 "$(vt_run 0 0 0 0 0 0 0 0)"
echo
echo "-- the all-clear line --"
vt_run 0 0 0 0 0 0 0 0 >/dev/null
if $GREP -qF 'every source is either done' /tmp/tv-verdict.out; then
    echo "  ok   a clean run prints it"
else
    echo "  RED  a clean run does not print the all-clear line"
    BAD=$((BAD + 1))
fi
vt_run 0 0 1 0 0 0 0 0 >/dev/null
if $GREP -qF 'every source is either done' /tmp/tv-verdict.out; then
    echo "  RED  an incomplete run prints the all-clear line"
    BAD=$((BAD + 1))
else
    echo "  ok   an incomplete run suppresses it"
fi
vt_run 0 0 0 2 0 0 0 0 >/dev/null
if $GREP -qF 'every source is either done' /tmp/tv-verdict.out; then
    echo "  RED  a run with a GAP prints the all-clear line"
    BAD=$((BAD + 1))
else
    echo "  ok   a run with a GAP suppresses it"
fi

# ===========================================================================
# Part 3 -- the partition assertion.
#
# WHY THIS ONE MATTERS MORE THAN IT LOOKS. `11` prints four answers and the
# operator acts on all of them, and the most load-bearing is the ABSENCE of a
# GAP. That absence means nothing unless the classifier accounted for every
# source: a classifier that silently dropped one prints no GAP and reads
# perfectly healthy. So `11` asserts its own partition BEFORE printing any
# verdict, and exits 2 -- "incomplete", a fault in the script rather than in the
# fleet -- if the buckets do not sum to the source count. This part proves the
# assertion can fire, and that it stays quiet on a real partition.
#
# TWO COUNTERS THAT MUST STAY OUT OF THE SUM, and both are the natural thing to
# add when extending that line:
#
#   tiny  is an ANNOTATION, not a bucket. An undersized output increments it and
#         then FALLS THROUGH to the owner loop, so it is already counted once.
#         This tree holds twelve undersized mp4s, so folding it in would fire
#         the assertion on every single run.
#   orph  is outside the universe entirely: outputs with no source. The
#         partition is over the SOURCE list, and those are not in it.
#
# The "tiny folded in" and "orph folded in" vectors are the discriminating ones:
# each reads rc=0 under a naive implementation that sums every counter, and rc=2
# under the shipped one. Vector 1 proves the block still IGNORES them when they
# are present and large.
#
# The extraction is bounded by MARKERS, not by a line range. A line range is a
# claim about a length and cannot notice that the length changed (item 57) --
# the scratch version of this harness carried a stale `sed -n '761,773p'` beside
# a hardcoded 13-line refusal, which is exactly that defect.
# ===========================================================================
echo
echo "=== Partition assertion (block extracted verbatim)"
echo

PART="$($AWK '/^BUCKET_SUM=/{f=1} f{print} f && /^fi$/{exit}' "$SUBJECT")"
if [ -z "$PART" ]; then
    echo "  RED  could not extract the partition assertion from 11-transcode-verify.sh"
    echo "       (did the BUCKET_SUM line move, or stop starting at column 0?)"
    BAD=$((BAD + 1))
    PART=":"
else
    # Same discipline as Part 2: prove the extraction is the WHOLE block rather
    # than a non-empty prefix. A truncated extraction would grade a fragment and
    # report green, which is the failure this whole family of items is about.
    for marker in 'BUCKET_SUM=' 'does not partition' 'exit 2'; do
        if ! printf '%s\n' "$PART" | $GREP -qF "$marker"; then
            echo "  RED  the extracted partition block has no '$marker'"
            BAD=$((BAD + 1))
        fi
    done
    printf 'extracted %s non-blank lines\n\n' \
        "$(printf '%s\n' "$PART" | $GREP -c .)"
fi

# <total> <done> <pend> <exh> <recent> <unknown> <dup> <gap> <lag> <tiny> <orph>
#
# The redirection shares its line with the closing paren, and that is not
# cosmetic. A NEWLINE between them detaches the redirection into its own null
# command, which then becomes the last command in the substitution -- and a bare
# redirection exits 0. Measured on bash 3.2.57: this is what made the first
# version of this harness report rc=0 for every vector, i.e. an always-true
# reader of a correct block.
pt_run() {
    (
        say()  { printf '%s\n' "$*"; }
        info() { printf '  [info] %s\n' "$*"; }
        bad()  { printf '  [FAIL] %s\n' "$*"; }
        C_TOTAL="$1"   C_DONE="$2" C_PEND="$3" C_EXH="$4" C_REC="$5"
        C_UNK="$6"     C_DUP="$7"  C_GAP="$8"  C_LAG="$9"
        C_TINY="${10}" C_ORPH="${11}"
        eval "$PART"
    ) >/tmp/tv-partition.out 2>&1
    echo $?
}

pt_chk() {   # <description> <expected rc> <actual rc>
    if [ "$2" = "$3" ]; then
        printf '  ok   %-56s exit=%s\n' "$1" "$3"
    else
        printf '  RED  %-56s exit=%s (want %s)\n' "$1" "$3" "$2"
        printf '       %s\n' "$(head -2 /tmp/tv-partition.out | tr '\n' ' ')"
        BAD=$((BAD + 1))
    fi
}

echo "must stay SILENT -- a real partition of the source list"
echo "-------------------------------------------------------------------------"
pt_chk "balanced, tiny/orph present and ignored"  0 "$(pt_run 13 10 1 1 0 0 0 1 0 2 5)"
pt_chk "empty universe (vacuously 0 = 0)"          0 "$(pt_run  0  0 0 0 0 0 0 0 0 0 0)"
pt_chk "every source in one bucket"                0 "$(pt_run  4  0 4 0 0 0 0 0 0 0 0)"
pt_chk "balanced, tiny/orph as large as the list"  0 "$(pt_run 13  9 4 0 0 0 0 0 0 9 9)"
echo
echo "must FIRE, exit 2 -- the classification does not partition"
echo "-------------------------------------------------------------------------"
pt_chk "one source dropped"                        2 "$(pt_run 13  9 1 1 0 0 0 1 0 0 0)"
pt_chk "sum EXCEEDS the source count"              2 "$(pt_run 12 10 1 1 0 0 0 1 0 0 0)"
pt_chk "tiny folded in would reconcile -- must not" 2 "$(pt_run 13 10 1 0 0 0 0 0 0 2 0)"
pt_chk "orph folded in would reconcile -- must not" 2 "$(pt_run 13 10 1 0 0 0 0 0 0 0 2)"
pt_chk "all zero against a non-empty universe"     2 "$(pt_run 13  0 0 0 0 0 0 0 0 0 0)"
echo
echo "-- the harness's own control --"
# pt_chk is driven with a KNOWINGLY WRONG expectation -- 2 against a balanced
# vector, which really exits 0 -- and must report RED. Without this, a pt_chk
# that printed 'ok' unconditionally would make every 'ok' above unreadable, and
# the suite would still report ALL CASES PASS (item 26, on the harness itself).
# Run in a subshell so its BAD increment cannot escape into the real count.
#
# Its vector carries tiny=0 AND orph=0, and that is deliberate rather than
# tidy. The first version of this control reused the arguments of the first
# "must stay silent" case, which carries tiny=2 orph=5 -- so a mutation folding
# tiny or orph into the sum made the control's vector FIRE, the expectation of 2
# became satisfied, pt_chk printed 'ok', and the control tripped its own
# else-branch. It went red under those mutations, but for the wrong reason: the
# control is supposed to prove pt_chk CAN report RED, and a control that
# re-tests the subject's inputs is not an independent probe of the reporter.
# With tiny and orph at zero the control still goes red under any mutation that
# changes its own verdict (M3, M4), while leaving M1 and M2 to be caught by the
# genuine tiny/orph vectors -- which is where that question belongs.
PTCTL="$( ( pt_chk "CONTROL, a wrong expectation" 2 \
                    "$(pt_run 13 10 2 1 0 0 0 0 0 0 0)" ) 2>&1 )"
case "$PTCTL" in
    *RED*)
        echo "  ok   CONTROL (false expectation) went RED as required" ;;
    *)
        echo "  RED  CONTROL -- a deliberately wrong expectation did NOT go red;"
        echo "       nothing above this line proves anything about the block"
        BAD=$((BAD + 1)) ;;
esac

# ===========================================================================
# Part 4 -- the audio sampler, and the two further ways it compared nothing.
#
# The comparison examined ZERO pairs for three independent reasons, none of which
# was visible: it reported "0 of 12 done pairs" and then "every sampled pair kept
# its audio stream count", which is a true statement about the empty set printed
# as a passing check.
#
#   1. the done test could not match a real output, so C_DONE was 0 and the block
#      was skipped entirely. Covered by Part 1's fixtures now that they write
#      their outputs in output form.
#   2. the rel list travelled through a parameter remote_run accepted and NEVER
#      USED, so the sampler iterated nothing. Guarded here.
#   3. the stride filter `NR % s == 1` selects NOTHING when s == 1 -- and s is
#      clamped to 1 whenever C_DONE <= AUDIO_SAMPLE, which is this fleet's state
#      (12 done against a default of 20). Guarded here.
#
# Both extract from the shipped script, so what is tested is what ships (item 45).
# ===========================================================================
echo
echo "=== Audio sampler (extracted verbatim)"
echo

AUDIO_BODY="$($AWK '/^cat > "\$T\/audio\.sh" <<.AUDIO.$/{f=1;next} f && /^AUDIO$/{f=0} f' "$SUBJECT")"
if [ -z "$AUDIO_BODY" ]; then
    echo "  RED  could not extract the audio sampler (did the AUDIO tag move?)"
    BAD=$((BAD + 1))
else
    # `--` before the pattern: '-show_entries stream=id' begins with a dash, and
    # without it grep reads the marker as a bundle of options, prints its usage
    # and exits non-zero -- which this loop would have scored as "marker missing"
    # and reported as a defect in the subject. The right answer from the wrong
    # reason is still the wrong answer.
    for marker in 'for rel in "$@"' '"${o%.*}.mp4"' 'noread' \
                  '-show_entries stream=id' 'sort -u'; do
        if ! printf '%s\n' "$AUDIO_BODY" | $GREP -qF -- "$marker"; then
            echo "  RED  the extracted sampler has no '$marker'"
            BAD=$((BAD + 1))
        fi
    done
    # THE NEGATIVE MARKER, which is the one that matters, because the defect was
    # a plausible-looking count rather than a missing one. Every recording on this
    # fleet is a transport stream declaring four programs that share one PID set,
    # so ffprobe lists its stream table four times: `stream=index` reported "2
    # audio streams" for a one-track source and made the comparison FAIL on all
    # twelve published artifacts. Distinct `id` is the same question asked
    # correctly. A revert here must go red, not quietly reintroduce a gate that
    # cries wolf on the whole library.
    if printf '%s\n' "$AUDIO_BODY" | $GREP -qF -- '-show_entries stream=index'; then
        echo "  RED  the sampler counts stream=index, which a multiplexed .ts"
        echo "       duplicates once per program; use stream=id with sort -u"
        BAD=$((BAD + 1))
    fi
fi

atmp="$(mktemp -d)"
mkdir -p "$atmp/src/Show" "$atmp/out/Show" "$atmp/src/Futurama" "$atmp/out/Futurama"
: > "$atmp/src/Show/ep1.ts";               : > "$atmp/out/Show/ep1.mp4"
: > "$atmp/src/Futurama/Futurama S01E01.ts"; : > "$atmp/out/Futurama/Futurama S01E01.mp4"
: > "$atmp/src/Show/ep3.ts"        # deliberately no output

# The DECOY LINES ON STDIN are the whole point of this harness. The sampler used
# to read stdin, and its caller believed it had fed the list that way; it had
# not. So every case pipes a plausible rel list in and passes the real rels as
# ARGUMENTS: correct output proves the arguments are the channel, and case 3
# proves the decoy is ignored.
aud_run() {   # <rel>...
    printf 'DECOY/ep9.ts\n' \
        | bash -c "$AUDIO_BODY" aud "$atmp/src" "$atmp/out" /nonexistent-ffprobe "$@"
}

aud_chk() {   # <description> <expected stdout> <rel>...
    local desc="$1" want="$2"; shift 2
    local got; got="$(aud_run "$@")"
    if [ "$got" = "$want" ]; then
        printf '  ok   %-52s %s line(s)\n' "$desc" "$(printf '%s\n' "$got" | $GREP -c .)"
    else
        printf '  RED  %-52s got:\n' "$desc"
        printf '%s\n' "$got" | $SED 's/^/         /'
        printf '       want:\n'
        printf '%s\n' "$want" | $SED 's/^/         /'
        BAD=$((BAD + 1))
    fi
}

# ffprobe is deliberately a path that does not exist, so n() yields 0 for both
# sides -- the stream COUNTS are not what this harness grades, and a fixture that
# needed a real ffmpeg would not run on a Mac. What it grades is that the right
# rels are probed and that they survive whole.
aud_chk "the rels come from ARGUMENTS, spaces intact" \
    'AUD 0 0 ok Show/ep1.ts
AUD 0 0 ok Futurama/Futurama S01E01.ts' \
    "Show/ep1.ts" "Futurama/Futurama S01E01.ts"
aud_chk "a rel with no output is reported, not skipped" \
    'AUD ? ? noout Show/ep3.ts' \
    "Show/ep3.ts"
aud_chk "the decoy list on stdin is NOT read" ""

echo
echo "=== Audio sample stride (extracted verbatim)"
echo

STRIDE_AWK="$($SED -n "s/.*-v n=\"\$AUDIO_SAMPLE\" '\(.*\)'.*/\1/p" "$SUBJECT")"
if [ -z "$STRIDE_AWK" ]; then
    echo "  RED  could not extract the stride filter (did the AUDIO_SAMPLE line move?)"
    BAD=$((BAD + 1))
else
    for marker in '(NR - 1) % s == 0' 'c < n'; do
        if ! printf '%s\n' "$STRIDE_AWK" | $GREP -qF "$marker"; then
            echo "  RED  the extracted stride filter has no '$marker'"
            echo "       'NR % s == 1' selects NOTHING at s == 1, which is the"
            echo "       only value this fleet can reach (C_DONE=12 < 20)."
            BAD=$((BAD + 1))
        fi
    done
fi

# Twelve done files, the count on this fleet. stride = C_DONE / AUDIO_SAMPLE.
stride_run() {   # <stride> <n>  -> how many of 12 lines the filter selects
    local i=0
    while [ "$i" -lt 12 ]; do i=$((i + 1)); printf 'r%s\n' "$i"; done \
        | $AWK -v s="$1" -v n="$2" "$STRIDE_AWK" | $GREP -c .
}

st_chk() {   # <description> <expected> <actual>
    if [ "$2" = "$3" ]; then
        printf '  ok   %-52s %s of 12\n' "$1" "$3"
    else
        printf '  RED  %-52s %s of 12 (want %s)\n' "$1" "$3" "$2"
        BAD=$((BAD + 1))
    fi
}

st_chk "stride 1 (C_DONE=12, AUDIO_SAMPLE=20) samples all" 12 "$(stride_run 1 20)"
st_chk "stride 2 samples every other one"                   6 "$(stride_run 2 20)"
st_chk "stride 4 samples every fourth"                      3 "$(stride_run 4 20)"
st_chk "the n cap still holds at stride 1"                  5 "$(stride_run 1 5)"
rm -rf "$atmp"

# ===========================================================================
# Part 5 -- the remote argument transport.
#
# `remote_run` hands its rel list to ssh, and ssh does NOT exec with argv: it
# joins the words with spaces and lets the REMOTE SHELL re-split and REPARSE
# them. Quoting therefore has to survive that, and the only honest way to test
# it is to reproduce it -- `eval "reargs=(...)"` is precisely what the remote
# shell does, and it is the same trick test-state-build.sh's ssh stub uses
# (item 81). A stub that passed argv through untouched would hide this the way
# it hid 03's four-line argument for an hour.
#
# THE FAILURE THIS GUARDS WAS INVISIBLE FOR THE LIFE OF THE CHECK, which is why
# it is a separate part rather than a line in Part 4: every rel in the library
# was metacharacter-free until a transcode SUCCEEDED and published the first one
# containing parentheses. Overnight, a clean library started reporting
# "the audio comparison did not complete" and a WARN verdict.
#
# The control at the end is the point of the part: it drives the OLD transport
# and requires it to BREAK, so this cannot silently become a test that passes
# against the bug it was written for (item 45).
# ===========================================================================
echo
echo "=== Remote argument transport (function extracted verbatim)"
echo

RQ="$($AWK '/^remote_cmd\(\)/{f=1} f{print} f && /^}/{exit}' "$SUBJECT")"
if [ -z "$RQ" ]; then
    echo "  RED  could not extract remote_cmd from 11-transcode-verify.sh"
    echo "       (was it inlined back into remote_run?)"
    BAD=$((BAD + 1))
else
    # Guard the extraction: a fragment that happens to be non-empty is not the
    # function. All three of these are load-bearing.
    for marker in 'printf' "'%q'" 'bash -s --'; do
        if ! printf '%s\n' "$RQ" | $GREP -qF "$marker"; then
            echo "  RED  the extracted remote_cmd has no $marker"
            BAD=$((BAD + 1))
        fi
    done

    # THE FUNCTION BEING CORRECT IS NOT THE TRANSPORT BEING FIXED. Everything
    # below drives remote_cmd directly, so a remote_run that stopped calling it
    # -- the likeliest regression, since inlining is how this bug arrived --
    # would leave every case here green while the fleet went back to breaking on
    # `(`. A guard that does not read the call site is item 84's shape: it
    # re-runs a piece of the code and agrees with any bug outside that piece.
    RR="$($AWK '/^remote_run\(\)/{f=1} f{print} f && /^}/{exit}' "$SUBJECT")"
    if printf '%s\n' "$RR" | $GREP -qF 'remote_cmd'; then
        printf '  ok   %-46s %s\n' "remote_run passes its argv through remote_cmd" \
               "yes"
    else
        echo "  RED  remote_run does NOT use remote_cmd -- the quoting is computed"
        echo "       and then thrown away, which is the bug this part exists for"
        BAD=$((BAD + 1))
    fi

    rtmp="$(mktemp -d)"
    printf '%s\n' "$RQ" > "$rtmp/rc.sh"
    # shellcheck disable=SC1090
    . "$rtmp/rc.sh"

    # Names chosen to be hostile in the three ways that actually occur here:
    # parentheses (published 2026-10-09), an apostrophe, spaces, and a UTF-8
    # title. The last is not decoration -- it is what the first rel to break
    # this check looked like.
    RT_ARGS=(
        "Dinofarmi-(S)/Dinofarmi-(S)_-_Pieni-villikko.-Dinof.ts"
        "Fry's file (1).ts"
        "Elokuva_ 007 No Time to Die (16).ts"
        "Futurama_-_Amy-tuo-poikaystävä.ts"
    )
    # Tolerate a non-parseable result rather than dying on it: under `set -u` a
    # failed eval leaves reargs unbound and the shell exits with "unbound
    # variable", which reports ONE failure where a dozen sub-checks never ran --
    # the wrong message for the right red (item 62).
    reargs=()
    if ! eval "reargs=($(remote_cmd "${RT_ARGS[@]}"))" 2>/dev/null; then
        echo "  RED  remote_cmd's output is not a parseable argv -- the shell on"
        echo "       the far side cannot read what it was handed"
        BAD=$((BAD + 1))
        reargs=()
    fi
    rt_chk() {   # <description> <expected> <actual>
        if [ "$2" = "$3" ]; then
            printf '  ok   %-46s %s\n' "$1" "$3"
        else
            printf '  RED  %-46s [%s] want [%s]\n' "$1" "$3" "$2"
            BAD=$((BAD + 1))
        fi
    }
    rt_chk "the re-split yields every argument, and only those" \
           "${#RT_ARGS[@]}" "$(( ${#reargs[@]} - 3 ))"
    rti=0
    while [ "$rti" -lt "${#RT_ARGS[@]}" ]; do
        rt_chk "argv[$rti] arrives whole" "${RT_ARGS[$rti]}" "${reargs[$((rti + 3))]:-}"
        rti=$((rti + 1))
    done

    # THE CONTROL -- the old transport must fail here. `bash -s -- "$@"` was
    # right locally and wrong on the wire; if this arm ever passes, the guard
    # above is agreeing with the bug and cannot be trusted (item 56).
    if ( eval "reargs=(bash -s -- ${RT_ARGS[*]})" ) 2>/dev/null; then
        echo "  RED  control: the UNQUOTED transport survived a parenthesised rel,"
        echo "       so the check above cannot fail and is not a guard"
        BAD=$((BAD + 1))
    else
        printf '  ok   %-46s breaks on (S)\n' "control: the unquoted transport"
    fi
    rm -rf "$rtmp"
fi

echo
echo "========================================================================="
if [ "$BAD" = "0" ]; then
    echo "ALL CASES PASS"
    exit 0
fi
echo "$BAD case(s) failed"
exit 1

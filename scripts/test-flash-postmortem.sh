#!/bin/bash
# test-flash-postmortem.sh -- OFFLINE tests for the failure post-mortem in
# scripts/04-flash-cubox.sh
#
# Nothing here touches a card, and nothing here runs the flasher. The classifier
# is EXTRACTED from the script rather than retyped: a verification that re-types
# the code it checks agrees with any bug in that code (docs/08-forensic-lessons.md
# items 58/84).
#
# The bug this exists for. The post-mortem used to assert a single cause. When
# the write failed because sudo could not obtain root, `lsof` -- which also runs
# under sudo -- printed nothing, that silence was read as "no userland holder",
# the silence was attributed to the kernel, and the operator was told to eject a
# card that had never been busy. Measured 2026-10-05; the actual message, "sudo: a
# terminal is required to read the password", was on the terminal the whole time.
# A permanent wrong remedy is worse than no diagnosis (item 72).
#
# Usage: ./scripts/test-flash-postmortem.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
UNDER_TEST="$REPO_DIR/scripts/04-flash-cubox.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"
        if [ $# -gt 1 ]; then printf '       %s\n' "$2"; fi
        return 0; }

# ---------------------------------------------------------------------------
# Extract the real function. If it is renamed or deleted, fail loudly rather
# than pass vacuously.
# ---------------------------------------------------------------------------
FN_SRC="$(sed -n '/^dd_failure_cause() {/,/^}/p' "$UNDER_TEST")"
if [ -z "$FN_SRC" ]; then
    echo "FAIL: dd_failure_cause() not found in $UNDER_TEST" >&2
    exit 1
fi
eval "$FN_SRC"

# The script must also still record the error it classified, and the post-mortem
# must still consult the classifier -- otherwise the good cases below describe
# code that is no longer wired to anything.
for needle in 'LAST_DD_ERR="$err"' 'dd_failure_cause "${LAST_DD_ERR:-}"'; do
    if grep -qF "$needle" "$UNDER_TEST"; then
        ok "still wired: $needle"
    else
        bad "no longer wired: $needle" "the classification is computed but unused"
    fi
done

expect() {  # expect <want> <description> <error text>
    local want="$1" desc="$2" got
    got="$(dd_failure_cause "$3")"
    if [ "$got" = "$want" ]; then
        ok "$desc"
    else
        bad "$desc" "wanted '$want', got '$got' for: $3"
    fi
}

echo "== the failure that was actually measured =="
expect sudo "the exact message from the 2026-10-05 run" \
    "sudo: a terminal is required to read the password"

echo "== the other ways sudo fails, all of which are NOT a busy device =="
expect sudo "no tty and no askpass" \
    "sudo: no tty present and no askpass program specified"
expect sudo "cached credential expired" \
    "sudo: a password is required"
expect sudo "wrong password" \
    "Sorry, try again."
expect sudo "not permitted to run it at all" \
    "petekaik is not in the sudoers file.  This incident will be reported."

echo "== a genuinely claimed device =="
expect claimed "the EBUSY the block was originally written for" \
    "dd: /dev/rdisk4: Resource busy"
expect claimed "the same errno spelled the other way" \
    "dd: /dev/rdisk4: Device or resource busy"

echo "== neither: say so rather than pick a remedy =="
expect unknown "an empty capture is not a verdict (item 76)" ""
expect other "the EINVAL that the sync fix addressed" \
    "dd: /dev/rdisk9: Invalid argument"
expect other "something nobody has seen yet" \
    "dd: /dev/rdisk9: whatever this is"

echo "== the regression guard: a sudo failure is never a claim =="
for msg in \
    "sudo: a terminal is required to read the password" \
    "sudo: no tty present and no askpass program specified" \
    "sudo: a password is required" \
    "Sorry, try again." \
    "sudo: unable to resolve host cubox" ; do
    if [ "$(dd_failure_cause "$msg")" = claimed ]; then
        bad "a sudo failure was read as a device claim" "$msg"
    else
        ok "not read as a claim: ${msg}"
    fi
done

echo "== every outcome is a known cause, so a typo cannot invent one =="
for msg in "" "x" "Resource busy" "sudo: a password is required" \
           "a terminal is required" "Device busy"; do
    got="$(dd_failure_cause "$msg")"
    case "$got" in
        sudo|claimed|unknown|other) ok "known cause '$got' for: ${msg:-<empty>}" ;;
        *) bad "unrecognised cause '$got'" "for: ${msg:-<empty>}" ;;
    esac
done

echo
printf '  Summary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

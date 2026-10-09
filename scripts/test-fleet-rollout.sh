#!/bin/bash
# test-fleet-rollout.sh -- OFFLINE tests for scripts/16-fleet-rollout.sh
#
# Nothing here touches the fleet. The NAS and both boxes are stubbed, and the
# stub is deliberately FAITHFUL rather than convenient: ssh joins its command
# argv with spaces and the remote shell re-splits it, so this stub does the same
# (`eval "$*"`) instead of calling the command with "$@". A stub kinder than the
# real thing cannot fail (docs/08-forensic-lessons.md item 81 -- a faithful stub
# there is what exposed a defect that had been hidden behind another defect).
#
# The absolute-path prefixes are rewritten into the fixture roots, which is the
# only liberty taken: everything else -- the option parsing, the argv flattening,
# the stdin passthrough, the exit status -- behaves as ssh does.
#
# Usage: ./scripts/test-fleet-rollout.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
UNDER_TEST="$REPO_DIR/scripts/16-fleet-rollout.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"
         if [ $# -gt 1 ]; then printf '       %s\n' "$2"; fi
         return 0; }

# ---------------------------------------------------------------------------
# The fixture: one fake NAS tree, two fake boxes
# ---------------------------------------------------------------------------

NAS="$WORK/nas"
# The NAS tree mirrors the real absolute layout, so the stub rewrites a path
# into a path of the same shape rather than into a special case.
#
# 16 takes this path from .env, and this suite runs 16 under `env -i` -- so the
# suite has to supply it, and the stub's rewrite table has to use the SAME
# string. Written independently they drift silently: a .env naming a different
# volume leaves every path un-rewritten and 16 goes looking for generations on
# the real filesystem, with the failures surfacing 16 cases away from the cause.
# NASX is built from the same variable so the two cannot disagree.
# The volume name is synthetic, not the docs' <BACKUP_VOLUME>: < and > are
# REDIRECTION OPERATORS, so an unquoted placeholder here is not a string.
CUBOX_DIR_AS_SEEN=/share/fixture-nas-vol/cubpxe
NASX="$NAS$CUBOX_DIR_AS_SEEN"
BOX1="$WORK/cubox-1"
BOX2="$WORK/cubox-2"
BIN="$WORK/bin"

seed_fixture() {
    rm -rf "$NAS" "$BOX1" "$BOX2"
    mkdir -p "$NASX/shared/generations/0001/etc/cubox-shared-layer"
    mkdir -p "$BOX1/mnt/state/etc" "$BOX2/mnt/state/etc" \
             "$BOX1/mnt/shared" "$BOX2/mnt/shared"
    mkdir -p "$BOX1/mnt/state/fleet" "$BOX2/mnt/state/fleet"
    # The boxes' LIVE /etc, which is a separate tree from /mnt/state. --clean
    # deletes from both, so a fixture without this would let a regression that
    # stopped touching /etc pass every test.
    mkdir -p "$BOX1/etc" "$BOX2/etc"

    # The candidate generation's payload. `README` is the path every test below
    # collides or does not collide on.
    : > "$NASX/shared/generations/0001/etc/cubox-shared-layer/README"
    printf '0001' > "$NASX/shared/current"
    # The boxes see `current` through their own mount of the same tree.
    printf '0001' > "$BOX1/mnt/shared/current"
    printf '0001' > "$BOX2/mnt/shared/current"

    # Both boxes are on generation 0000 already, so `applied` exists and is not
    # the confounder in any of these tests.
    printf '0000' > "$BOX1/mnt/state/fleet/applied"
    printf '0000' > "$BOX2/mnt/state/fleet/applied"
    printf '2026-09-29T00:00:00Z' > "$BOX1/mnt/state/fleet/applied.at"
    printf '2026-09-29T00:00:00Z' > "$BOX2/mnt/state/fleet/applied.at"
    printf 'cubox-1' > "$BOX1/mnt/state/fleet/applied.writer"
    printf 'cubox-1' > "$BOX2/mnt/state/fleet/applied.writer"
    # ONE designated author. A fixture with both designated would let find_author
    # appear to work while actually returning whichever box came first.
    printf 'cubox-1' > "$BOX1/mnt/state/fleet/author"
    : > "$BOX2/mnt/state/fleet/author"

    write_manifest "$NASX/shared/generations/0001"
}

# The applier's own rule: hex, TWO spaces, path, sorted by path. Retyped here for
# the fixture only -- and the space test below is what proves the retyping and
# 16's parser agree.
write_manifest() { # write_manifest <root>
    local root="$1"
    ( cd "$root" && find etc -type f -print0 | LC_ALL=C sort -z | xargs -0 -r md5sum ) \
        > "$root/MANIFEST"
}

install_stubs() {
    mkdir -p "$BIN"

    cat > "$BIN/ssh" <<'STUB'
#!/bin/bash
# fake ssh. Parses the option block, then user@host, then joins the rest with
# spaces and re-splits it -- which is what the real ssh does.
while [ $# -gt 0 ]; do
    case "$1" in
        -o) shift 2 ;;
        -*) shift ;;
        *)  break ;;
    esac
done
target="$1"; shift
cmd="$*"

bx=""
case "$target" in
    root@*)  case "$target" in
                 *66) bx="$FAKE_BOX1" ;;
                 *67) bx="$FAKE_BOX2" ;;
             esac ;;
    admin@*) bx="$FAKE_NAS" ;;
esac
[ -n "$bx" ] && [ -d "$bx" ] || exit 255

# The prefixes are rewritten into the fixture roots. The pattern goes in a
# VARIABLE rather than being escaped inline: bash 3.2 keeps a backslash that
# precedes the delimiter in the REPLACEMENT, so `.../$bx\/mnt\/state` produces
# the literal path `/tmp/x\/mnt\/state` -- a stub that rewrites nothing and
# reports every box as empty. Which is the failure mode this whole suite exists
# to be able to see, so it is worth the two lines.
FAKE_BOX="$bx"
# /etc is in this list because --clean deletes from the box's LIVE /etc as well
# as its state export. Without it the rewrite would leave those paths absolute
# and the rm would land on the machine RUNNING THE SUITE. A stub that does not
# model the path is a stub that cannot fail safely.
for p in /mnt/state /mnt/shared "${FAKE_CUBOX_DIR:-/share/fixture-nas-vol/cubpxe}" /etc; do
    cmd="${cmd//$p/$bx$p}"
done

export FAKE_BOX
eval "$cmd"
STUB
    chmod +x "$BIN/ssh"

    # `hostname` answers with the box the stub is addressing, because cubox-app's
    # need_author() compares the designation against exactly that.
    cat > "$BIN/hostname" <<'STUB'
#!/bin/bash
case "$FAKE_BOX" in
    */cubox-1) echo cubox-1 ;;
    */cubox-2) echo cubox-2 ;;
    *)         echo unknown ;;
esac
STUB
    chmod +x "$BIN/hostname"

    cat > "$BIN/mountpoint" <<'STUB'
#!/bin/bash
[ -d "$2" ] || exit 1
exit 0
STUB
    chmod +x "$BIN/mountpoint"

    # The timer state is read from a FILE rather than the environment, so a test
    # can change it between runs without run16's `env -i` list changing shape.
    cat > "$BIN/systemctl" <<'STUB'
#!/bin/bash
case "$1" in
    is-active) cat "$FAKE_TIMER_FILE" 2>/dev/null || echo active ;;
    show)      echo success ;;
    *)         exit 1 ;;
esac
STUB
    chmod +x "$BIN/systemctl"

    # The author-side tool. Records every invocation so the gate tests can prove
    # it was NOT reached, which is the property that matters: a gate that runs
    # the thing it gates has gated nothing.
    cat > "$BIN/cubox-app" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_APP_LOG"
STUB
    chmod +x "$BIN/cubox-app"
}

# Run 16 with the stubs in front, a clean environment, and no real network.
run16() { # run16 <args...> ; stdout+stderr in $OUT, status in $RC
    local log="$WORK/app.log"; : > "$log"
    set +e
    # The site values 16 reads out of .env, supplied here because `env -i` does
    # not stop it reading one: fleet-env.sh resolves .env from the SCRIPT's
    # location, not from the environment. A published clone has no .env at all,
    # and a developer's real one must not change what this suite tests.
    #
    # Keep the .66/.67 suffixes: the ssh stub picks which fake box to address
    # from them. That is also the only reason a documentation-range address
    # works here -- the rewrite depends on the LAST OCTET, not the subnet.
    OUT="$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$WORK" \
              FAKE_NAS="$NAS" FAKE_BOX1="$BOX1" FAKE_BOX2="$BOX2" \
              FAKE_APP_LOG="$log" FAKE_TIMER_FILE="$WORK/timer" \
              FAKE_CUBOX_DIR="$CUBOX_DIR_AS_SEEN" \
              BACKUP_IP=192.0.2.60 BACKUP_USER=admin \
              BACKUP_CUBOX_DIR="$CUBOX_DIR_AS_SEEN" \
              CUBOX_1_IP=192.0.2.66 CUBOX_2_IP=192.0.2.67 \
              /bin/bash "$UNDER_TEST" "$@" 2>&1)"
    RC=$?
    set -e
    APP_LOG="$(cat "$log")"
}

install_stubs
printf 'active' > "$WORK/timer"

# ---------------------------------------------------------------------------
echo "--- argument surface ---"
# ---------------------------------------------------------------------------

seed_fixture
run16 --help
[ "$RC" -eq 0 ] && ok "--help exits 0" || bad "--help exits 0" "rc=$RC"
case "$OUT" in *"Usage:"*) ok "--help prints the usage block" ;;
    *) bad "--help prints the usage block" ;; esac
# The anchored range, not a line count: the header must stop AT `set -euo
# pipefail`, so the body is never printed (item 57).
#
# `grep -x`, and deliberately not a substring case-match: the header's own last
# line is the COMMENT "# set -euo pipefail; macOS /bin/bash 3.2 ...", so a
# substring test reports a leak on correct output. A check that cannot tell the
# rule from a mention of the rule is item 58's family, and it is exactly the
# kind of thing that gets "fixed" by weakening the script instead.
if printf '%s\n' "$OUT" | grep -qx 'set -euo pipefail'; then
    bad "--help stops at the set line (item 57)" "the body leaked"
else
    ok "--help stops at the set line (item 57)"
fi
case "$OUT" in *"cmd_status"*) bad "--help does not print the body" "function body leaked" ;;
    *) ok "--help does not print the body" ;; esac

run16
[ "$RC" -eq 2 ] && ok "no arguments exits 2" || bad "no arguments exits 2" "rc=$RC"

run16 --nonsense
[ "$RC" -eq 1 ] && ok "an unknown argument exits 1" || bad "an unknown argument exits 1" "rc=$RC"

# ---------------------------------------------------------------------------
echo
echo "--- --diff: the reason this script exists ---"
# ---------------------------------------------------------------------------

seed_fixture
run16 --diff 0001
[ "$RC" -eq 0 ] && ok "a disjoint generation passes" || bad "a disjoint generation passes" "rc=$RC: $OUT"
# Matched on the LINE, not on the word: "Fleet-wide disjointness" contains
# "disjoint", so a substring test passes on a run that never checked a box --
# which is how a suite goes green over a script that does nothing.
case "$OUT" in *"disjoint (1 path(s) checked)"*) ok "both boxes report disjoint" ;;
    *) bad "both boxes report disjoint" "$OUT" ;; esac

# The core case: the collision is on cubox-2, which is NOT the box that would
# run `cubox-app activate`. Checking only the author's T3 -- which is what
# cubox-app itself does, and says so -- would report this generation clean.
seed_fixture
mkdir -p "$BOX2/mnt/state/etc/cubox-shared-layer"
: > "$BOX2/mnt/state/etc/cubox-shared-layer/README"
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "a collision on the NON-author box is caught" || bad "a collision on the NON-author box is caught" "rc=$RC: $OUT"
case "$OUT" in *"COLLISION"*) ok "the collision is named" ;;
    *) bad "the collision is named" "$OUT" ;; esac
case "$OUT" in *"etc/cubox-shared-layer/README"*) ok "the colliding path is printed" ;;
    *) bad "the colliding path is printed" "$OUT" ;; esac
case "$OUT" in *cubox-1*"disjoint"*) ok "the non-colliding box is still reported disjoint" ;;
    *) bad "the non-colliding box is still reported disjoint" "$OUT" ;; esac

# A box that cannot be asked is NOT a box that is fine (item 46). The failure
# shape to avoid is "cubox-2 unreachable -- cubox-1 disjoint -- all clear".
seed_fixture
rm -rf "$BOX2"
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "an unreachable box fails the check" || bad "an unreachable box fails the check" "rc=$RC: $OUT"
case "$OUT" in *"INCOMPLETE"*) ok "an unreachable box is reported INCOMPLETE" ;;
    *) bad "an unreachable box is reported INCOMPLETE" "$OUT" ;; esac
case "$OUT" in *"every box is disjoint"*) bad "an unreachable box does not read as disjoint" "$OUT" ;;
    *) ok "an unreachable box does not read as disjoint" ;; esac

# A box whose /mnt/state is not MOUNTED is not a box that is fine either, and this
# is not the same case as the one above -- the box answers, so nothing looks
# unreachable. /mnt/state is a BAKED DIRECTORY on the read-only root, so the
# existence test runs against the image's empty mountpoint rather than the box's
# real export, finds nothing, and reports DISJOINT. That is a false green on the
# only box that could be mid-promotion, and it is the strongest possible answer
# rather than the weakest (items 46/76).
#
# The fixture plants a REAL collision and then breaks only the mount, so the guard
# is the one thing standing between this run and a green. Written this way on
# purpose: an assertion that the box is merely UNKNOWN passes just as well when
# there was nothing to find.
seed_fixture
mkdir -p "$BOX2/mnt/state/etc/cubox-shared-layer"
: > "$BOX2/mnt/state/etc/cubox-shared-layer/README"
rm -rf "$BOX2/mnt/state"
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "an unmounted /mnt/state fails the check" \
    || bad "an unmounted /mnt/state fails the check" "rc=$RC: $OUT"
# `%-8s` pads "cubox-2" to eight, so the column separator is TWO spaces here and
# THREE for the eight-character case -- the sibling tests above match on a wildcard
# between the two words and so never noticed the difference.
case "$OUT" in *"cubox-2  UNKNOWN"*) ok "an unmounted /mnt/state is reported UNKNOWN" ;;
    *) bad "an unmounted /mnt/state is reported UNKNOWN" "$OUT" ;; esac
case "$OUT" in *"cubox-2  disjoint"*) bad "an unmounted /mnt/state does not read as disjoint" "$OUT" ;;
    *) ok "an unmounted /mnt/state does not read as disjoint" ;; esac

# Item 51: a path containing a space must survive the round trip through ssh,
# the NAS sed, and the two-space MANIFEST split. Truncation here is silent.
seed_fixture
mkdir -p "$NASX/shared/generations/0001/etc/dir with space"
: > "$NASX/shared/generations/0001/etc/dir with space/file with space.conf"
write_manifest "$NASX/shared/generations/0001"
mkdir -p "$BOX2/mnt/state/etc/dir with space"
: > "$BOX2/mnt/state/etc/dir with space/file with space.conf"
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "a path with a space is not truncated (item 51)" \
    || bad "a path with a space is not truncated (item 51)" "rc=$RC: $OUT"
case "$OUT" in *"etc/dir with space/file with space.conf"*) ok "the spaced path is reported whole" ;;
    *) bad "the spaced path is reported whole" "$OUT" ;; esac

# A generation delivers symlinks too -- a wants symlink, or a mask -- and the box's
# own applier checks MANIFEST and LINKS both. This gate read only MANIFEST until
# 2026-09-30, so a symlink collision was invisible to it: --diff reported every box
# disjoint, --activate flipped `current`, and the other box then refused alone.
# That is the fleet split the gate exists to prevent, and it was found on the real
# fleet with a wants symlink, not in a fixture.
#
# write_manifest() lists `find -type f` only, so a symlink is never in MANIFEST --
# which is what makes this a LINKS-only case rather than a duplicate of the above.
seed_fixture
mkdir -p "$NASX/shared/generations/0001/etc/systemd/system/multi-user.target.wants"
ln -s ../thing.service "$NASX/shared/generations/0001/etc/systemd/system/multi-user.target.wants/thing.service"
printf '../thing.service  etc/systemd/system/multi-user.target.wants/thing.service\n' \
    > "$NASX/shared/generations/0001/LINKS"
mkdir -p "$BOX2/mnt/state/etc/systemd/system/multi-user.target.wants"
ln -s ../thing.service "$BOX2/mnt/state/etc/systemd/system/multi-user.target.wants/thing.service"
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "a LINKS-only collision is caught" \
    || bad "a LINKS-only collision is caught" "rc=$RC: $OUT"
case "$OUT" in *"multi-user.target.wants/thing.service"*) ok "the colliding symlink is named" ;;
    *) bad "the colliding symlink is named" "$OUT" ;; esac

# ---------------------------------------------------------------------------
echo
echo "--- --clean: the repair must remove BOTH copies ---"
# ---------------------------------------------------------------------------

# The export copy is what makes the applier refuse, so removing it is what lets
# a generation apply at all. The LIVE copy is what the next save re-promotes the
# export FROM. Removing only the export leaves a box that reads clean for up to
# fifteen minutes and then collides again -- measured on the real fleet
# 2026-09-30, where cubox-1 read disjoint at 12:56 and COLLISION at 13:0x with
# nothing having touched it but its own save timer.
#
# The third assertion is the load-bearing one: it is the only one that fails if
# the live deletion is ever dropped as redundant.
seed_fixture
mkdir -p "$BOX2/mnt/state/etc/cubox-shared-layer" "$BOX2/etc/cubox-shared-layer"
: > "$BOX2/mnt/state/etc/cubox-shared-layer/README"   # T3 copy: makes --diff refuse
: > "$BOX2/etc/cubox-shared-layer/README"             # live copy: re-promotes it
run16 --diff 0001
[ "$RC" -eq 1 ] && ok "the collision is present before cleaning" \
    || bad "the collision is present before cleaning" "rc=$RC: $OUT"

run16 --clean cubox-2 0001
[ "$RC" -eq 0 ] && ok "--clean succeeds on a colliding box" \
    || bad "--clean succeeds on a colliding box" "rc=$RC: $OUT"
[ ! -e "$BOX2/mnt/state/etc/cubox-shared-layer/README" ] \
    && ok "--clean removed the export copy" \
    || bad "--clean removed the export copy" "still present"
[ ! -e "$BOX2/etc/cubox-shared-layer/README" ] \
    && ok "--clean removed the LIVE copy (else the save re-promotes it)" \
    || bad "--clean removed the LIVE copy (else the save re-promotes it)" "still present"

run16 --diff 0001
[ "$RC" -eq 0 ] && ok "the fleet is disjoint after cleaning" \
    || bad "the fleet is disjoint after cleaning" "rc=$RC: $OUT"

# Cleaning an already-clean box is a no-op, not an error: it is the natural thing
# to re-run after an interrupted rollout.
seed_fixture
run16 --clean cubox-2 0001
[ "$RC" -eq 0 ] && ok "--clean on a disjoint box exits 0" \
    || bad "--clean on a disjoint box exits 0" "rc=$RC: $OUT"
case "$OUT" in *"already disjoint"*) ok "--clean says there was nothing to do" ;;
    *) bad "--clean says there was nothing to do" "$OUT" ;; esac

# A box that cannot be asked must NOT be reported as clean, and must not have
# anything deleted on a guess (item 46).
seed_fixture
rm -rf "$BOX2"
run16 --clean cubox-2 0001
[ "$RC" -ne 0 ] && ok "--clean refuses when the box cannot be read" \
    || bad "--clean refuses when the box cannot be read" "rc=$RC: $OUT"

# ---------------------------------------------------------------------------
echo
echo "--- --activate: the gate must run BEFORE the flip ---"
# ---------------------------------------------------------------------------

# The load-bearing test of the whole script. With a collision present, activate
# must refuse AND must not have invoked cubox-app -- a gate that fires after the
# pointer has moved is not a gate.
seed_fixture
mkdir -p "$BOX2/mnt/state/etc/cubox-shared-layer"
: > "$BOX2/mnt/state/etc/cubox-shared-layer/README"
run16 --activate 0001
[ "$RC" -ne 0 ] && ok "activate refuses a colliding generation" || bad "activate refuses a colliding generation" "rc=$RC: $OUT"
case "$APP_LOG" in *activate*) bad "activate does NOT reach cubox-app when the gate fails" "cubox-app was invoked: $APP_LOG" ;;
    *) ok "activate does NOT reach cubox-app when the gate fails" ;; esac

# The positive control. Without this, the test above passes for a script that
# never calls cubox-app at all.
seed_fixture
run16 --activate 0001
case "$APP_LOG" in *"activate 0001"*) ok "activate DOES reach cubox-app when disjoint" ;;
    *) bad "activate DOES reach cubox-app when disjoint" "log: '$APP_LOG'" ;; esac

# And it must fail loudly rather than quietly when a box cannot be asked, for the
# same reason --diff does.
seed_fixture
rm -rf "$BOX2"
run16 --activate 0001
[ "$RC" -ne 0 ] && ok "activate refuses when a box cannot be asked" || bad "activate refuses when a box cannot be asked" "rc=$RC"
case "$APP_LOG" in *activate*) bad "activate does not run when a box cannot be asked" "$APP_LOG" ;;
    *) ok "activate does not run when a box cannot be asked" ;; esac

# ---------------------------------------------------------------------------
echo
echo "--- --status: three-valued, and no permanent alarm ---"
# ---------------------------------------------------------------------------

seed_fixture
run16 --status
[ "$RC" -eq 0 ] && ok "--status exits 0" || bad "--status exits 0" "rc=$RC: $OUT"
case "$OUT" in *"BEHIND -- applied 0000, fleet on 0001"*) ok "--status reports a box behind the layer" ;;
    *) bad "--status reports a box behind the layer" "$OUT" ;; esac

seed_fixture
rm -f "$BOX1/mnt/state/fleet/applied"
run16 --status
case "$OUT" in *"UNKNOWN -- no applied record"*) ok "a missing applied record is UNKNOWN, not FAIL" ;;
    *) bad "a missing applied record is UNKNOWN, not FAIL" "$OUT" ;; esac
[ "$RC" -eq 0 ] && ok "an unreadable record does not fail the command" || bad "an unreadable record does not fail the command" "rc=$RC"

# The pre-migration gate. On an image without /mnt/shared the timer is absent by
# definition, so warning about it on every run would be a permanent alarm on a
# healthy fleet -- item 72's rule applied to the operator surface.
seed_fixture
rm -rf "$BOX1/mnt/shared" "$BOX2/mnt/shared"
printf 'inactive' > "$WORK/timer"
run16 --status
case "$OUT" in *"pre-migration"*) ok "a pre-migration box is reported as such" ;;
    *) bad "a pre-migration box is reported as such" "$OUT" ;; esac
case "$OUT" in *"timer is NOT active"*) bad "a pre-migration box raises no timer alarm" "$OUT" ;;
    *) ok "a pre-migration box raises no timer alarm" ;; esac

# The positive control for the line above. Without it, "no alarm" is also what a
# script that never alarms produces -- and the timer IS the convergence
# guarantee, so losing the alarm on a migrated box would be the expensive kind
# of quiet.
seed_fixture
printf 'inactive' > "$WORK/timer"
run16 --status
case "$OUT" in *"timer is NOT active"*) ok "a migrated box with no timer DOES alarm" ;;
    *) bad "a migrated box with no timer DOES alarm" "$OUT" ;; esac
printf 'active' > "$WORK/timer"

# ---------------------------------------------------------------------------
echo
printf 'Summary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1

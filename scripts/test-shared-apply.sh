#!/bin/bash
# Offline harness for configs/shared/cubox-shared-apply.
#
# Runs ON A CUBOX, not on the Mac. That is a correctness requirement rather than
# a preference: the applier uses `stat -c%s` (BSD stat has no -c) and `flock`
# (absent on macOS), so a Mac-side run would be exercising a shim layer instead
# of the artifact. The install target is redirected to a fixture tree with
# CUBOX_ETC_DIR, so nothing lands in the machine's real /etc -- but the suite is NOT
# root-free: section 8 injects a write failure by mounting a read-only tmpfs, and
# without root it reports that arm FAILED-and-untested rather than passing it
# (correctly -- untested is not the same as passing, item 72). This header claimed
# "needs no root" until 2026-10-06; the failure message was honest and the guarantee
# was not.
#
# It is nevertheless safe to run on a live box, and that property is itself
# tested: post_systemd() refuses to touch systemd unless it delivered into the
# real /etc, so no fixture unit name can reach `systemctl` and restart the
# fleet's actual transcode worker. The last check in this file asserts that by
# comparing NRestarts across the whole run -- a guard that is claimed is worth
# less than one that is measured.
#
# Usage:  scp scripts/test-shared-apply.sh cubox-1:/build/
#         ssh cubox-1 'chmod +x /build/test-shared-apply.sh && /build/test-shared-apply.sh'
#
# APPLY may be pointed at a MUTATED copy, which is how the guards below are
# themselves checked. It is an override rather than a constant because the
# alternative was measured and is a trap: with a plain assignment, a
# `APPLY=mutant.sh ./test-shared-apply.sh` run silently tests the REAL file and
# reports a fully green board -- so a mutation check reads as "the guard held"
# when nothing was mutated. That is item 28's always-true gate. Every sibling
# harness in this repo (test-worker.sh, test-verify-transcode.sh) takes its
# subject the same way, for the same measured reason.

set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
APPLY="${APPLY:-$REPO/configs/shared/cubox-shared-apply}"
# The authoring tool is tested here too, and against the SAME applier: cubox-app
# shells out to it for mounting and validation, so pointing it anywhere else
# would test one artifact against another's contract.
APP="${APP:-$REPO/configs/shared/cubox-app}"
T="$(mktemp -d /tmp/shared-apply-test.XXXXXX)"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0

# File-backed tally, matching test-worker.sh. Sections here run inside subshells
# that redirect the environment; an in-memory counter incremented in a subshell
# dies with it and the summary then reports "0 failed" over printed failures.
RESULTS="$T/results"
: > "$RESULTS"
ok()  { PASS=$((PASS+1)); printf 'ok\n'  >> "$RESULTS"; printf '  [ ok ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf 'bad\n' >> "$RESULTS"; printf '  [FAIL] %s\n' "$*"; }
chk() { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 -- got '$2', want '$3'"; fi; }

[ -r "$APPLY" ] || { echo "no applier at $APPLY" >&2; exit 2; }
[ -r "$APP" ]   || { echo "no cubox-app at $APP" >&2; exit 2; }

# ---------------------------------------------------------------------------
# This suite runs ON A CUBOX, and it says so rather than reporting failures
# ---------------------------------------------------------------------------
# Both tools are box-side: they use `mountpoint` (util-linux) and `stat -c`
# (GNU coreutils), neither of which exists on macOS. On this Mac the suite
# reported 34 FAILURES -- "mountpoint: command not found", "stat: illegal option
# -- c" -- every one of which was the harness being unable to ask, dressed as the
# artifact being wrong. That is item 46's collapse, and item 72's rule that a
# permanent false FAIL is worse than no check: the first reading of that output
# is "the applier is broken", and the repair it invites is to edit a file that
# was never at fault.
#
# So: a distinct exit code and a message that names the missing tool. exit 2 is
# already this file's "cannot run" code, matching the two checks above; exit 1 is
# reserved for a real failure. Run it as:
#     scp scripts/test-shared-apply.sh cubox-1:/build/
#     ssh cubox-1 'bash /build/test-shared-apply.sh'
# One tool, so no loop -- shellcheck SC2043 is right that a one-item `for` is a
# glob in disguise, and a list here would invite the next person to add a name to
# it and assume that was enough.
MISSING=""
command -v mountpoint >/dev/null 2>&1 || MISSING="$MISSING mountpoint"
if ! stat -c%s /dev/null >/dev/null 2>&1; then MISSING="$MISSING stat(GNU)"; fi
if [ -n "$MISSING" ]; then
    echo "SKIP: this suite needs a Linux box; missing:$MISSING" >&2
    echo "      It tests tools that only ever run on a CuBox, so run it there:" >&2
    echo "        scp scripts/test-shared-apply.sh cubox-1:/build/" >&2
    echo "        ssh cubox-1 'bash /build/test-shared-apply.sh'" >&2
    exit 2
fi

# Stage both as EXECUTABLE copies and invoke them as COMMANDS from here on.
#
# That is fidelity, not convenience. In production the systemd unit's ExecStart
# is /usr/local/sbin/cubox-shared-apply and cubox-app shells out to it -- a
# script that only works when invoked as `bash script` is not the artifact we
# ship, and a missing +x would take the whole tier down on every boot.
#
# The repo carries them 0644, like every other file under configs/, because the
# mode is set at INSTALL time (provision-rootfs.sh uses `install -D -m 0755`).
# So the mode cannot be asserted here. It is asserted by check_exec in
# scripts/08-publish-rootfs.sh, which reads a second `tar tvzf` mode listing of
# the built tarball -- the last gate before the image reaches the fleet.
#
# That comment named verify-built-rootfs.sh for a while, and it was wrong:
# checked, and that script asserts ORDER entries and unit contents but nothing
# about modes at all. A comment naming the wrong gate is worse than no comment --
# it is the reason nobody looked. (This file's sibling claim, that the repo's
# 0644 is fine, IS true and is asserted below by copying to 0755.)
# Copying
# preserves whatever $APPLY pointed at, so the mutation usage in the header still
# works: APPLY=mutant.sh ./test-shared-apply.sh tests the mutant.
BIN="$T/bin"; mkdir -p "$BIN"
cp "$APPLY" "$BIN/cubox-shared-apply"; chmod 0755 "$BIN/cubox-shared-apply"
cp "$APP"   "$BIN/cubox-app";          chmod 0755 "$BIN/cubox-app"
APPLY="$BIN/cubox-shared-apply"
APP="$BIN/cubox-app"

# Captured BEFORE anything runs, so section 11 compares against a real baseline.
# Written as a plain assignment read at the top rather than inside the check:
# the first draft of this file did `[ "$nr" = "${NR_BEFORE:-$nr}" ]`, which is
# true for every possible value -- item 28's always-true gate, inside the harness
# that exists to catch that class of bug. Caught by reading it back, not by
# running it: an always-true check passes exactly as loudly as a real one.
NR_BEFORE=""
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    NR_BEFORE="$(systemctl show -p NRestarts --value cubox-transcode.service 2>/dev/null || echo '?')"
fi

# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

newbox() { # newbox <name> -> sets SH STATE ETC, all fresh
    SH="$T/$1/shared"; STATE="$T/$1/state"; ETC="$T/$1/etc"
    rm -rf "${T:?}/$1"; mkdir -p "$SH/generations" "$STATE/etc" "$ETC"
    printf '0000\n' > "$SH/current"
    # The image's build-time record of its site, exactly as provision-rootfs.sh
    # generates it. A real box has one and the applier refuses to run without
    # SHARED_EXPORT, so a fixture that lacks it is not modelling a box. The
    # address is the documentation range: this fixture never mounts anything
    # (CUBOX_SHARED_SKIP_MOUNT=1 below), and it must not come to name a real host.
    printf 'SHARED_EXPORT=%s\n' "192.0.2.60:/cubpxe/shared" > "$ETC/cubox-fleet.env"
}

mkgen() { # mkgen <gen>
    mkdir -p "$SH/generations/$1/etc"
}

# Regenerate MANIFEST (md5sum format, LC_ALL=C sorted) and LINKS from the tree.
# Built with -print0 throughout: a path with a space in it is a case this suite
# deliberately covers, and default-IFS handling would quietly drop it (item 51).
seal() { # seal <gen>
    local root="$SH/generations/$1"
    ( cd "$root" && find etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum ) > "$root/MANIFEST"
    : > "$root/LINKS"
    local l
    # Sorted by PATH, matching the canonical form the applier validates: sort the
    # find output, not the finished lines. Sorting the finished lines would order
    # by target string and be rejected -- which is the exact bug this fixture was
    # written to be able to catch.
    # readlink on "$root/$l", because the `cd` above happens in the PROCESS
    # SUBSTITUTION subshell, not in this one -- so a bare `readlink "$l"` runs
    # against the harness's own cwd, fails, and writes an EMPTY target. The
    # resulting LINKS line then fails the applier's target validation and the
    # whole generation is refused -- which reads as "the mask feature is broken"
    # when in fact the artifact was right and the fixture was wrong. Second time
    # in this file: verify the fixture before doubting the artifact.
    while IFS= read -r -d '' l; do
        printf '%s  %s\n' "$(readlink "$root/$l")" "$l" >> "$root/LINKS"
    done < <(cd "$root" && find etc -type l -print0 | LC_ALL=C sort -z)
    [ -s "$root/LINKS" ] || rm -f "$root/LINKS"
}

run() { # run <args...> -- the applier against this fixture, never the real paths
    CUBOX_SHARED_DIR="$SH" CUBOX_STATE_DIR="$STATE" CUBOX_ETC_DIR="$ETC" \
    CUBOX_SHARED_SKIP_MOUNT=1 CUBOX_STATE_SKIP_MOUNT=1 TRANSCODE_LOCK="$T/nolock" \
    "$APPLY" "$@"
}

# A structural hash of a whole tree, symlinks included. Used to prove /etc was
# left COMPLETELY untouched by a refused apply -- "no file changed" is the claim,
# so the check has to cover every file rather than the one we happened to think
# about.
tree_hash() {
    ( cd "$1" 2>/dev/null || return 0
      find . -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' p; do
          printf '%s ' "$p"
          if   [ -L "$p" ]; then readlink "$p"
          elif [ -f "$p" ]; then md5sum < "$p" | cut -d' ' -f1
          elif [ -d "$p" ]; then echo dir
          else echo other
          fi
      done ) | md5sum | cut -d' ' -f1
}

stdgen() { # stdgen <gen> <worker-body> -- the common two-file generation
    mkgen "$1"
    printf '%s\n' "$2" > "$SH/generations/$1/etc/cubox-transcode-worker.sh"
    mkdir -p "$SH/generations/$1/etc/systemd/system"
    # A unit systemd-analyze verify will accept. The first fixture was
    # `[Unit]` + Description with no [Service], which verify correctly rejects
    # for having no ExecStart -- the validator was right and the fixture was
    # wrong, which is worth distinguishing before "softening" the validator.
    printf '[Unit]\nDescription=fixture\n\n[Service]\nType=oneshot\nExecStart=/bin/true\n' \
        > "$SH/generations/$1/etc/systemd/system/fixture.service"
    # THE REAL SHAPE: two fields, hostname then authored-at, separated by two
    # spaces -- exactly what cubox-app writes. This fixture used to write
    # `box-a` alone, so the assertion below ("author recorded") passed against a
    # value the live fleet never produces, and the applier's habit of recording
    # the WHOLE line (timestamp included) went unnoticed while the test read
    # green. Measured on the live layer: `cubox-1  2026-10-03T00:46:37Z`.
    # A stub kinder than the real thing agrees with the bug -- item 81.
    printf '%s  %s\n' 'box-a' '2026-10-03T00:46:37Z' > "$SH/generations/$1/AUTHOR"
    seal "$1"
}

echo "=== cubox-shared-apply: $APPLY ==="
echo "=== fixture: $T ==="
echo

# ---------------------------------------------------------------------------
echo "--- 1. a generation that is fine validates ---"
newbox v1
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
if run --check >"$T/o1" 2>&1; then ok "clean generation validates"; else bad "clean generation rejected: $(cat "$T/o1")"; fi

# ---------------------------------------------------------------------------
echo "--- 2. validation refuses, and refuses for the RIGHT reason ---"
# Each case asserts BOTH the refusal and the message, because a validator that
# rejects everything for one bogus reason would pass a refusal-only test.

# Mutations are FUNCTIONS, not strings. A quoted multi-word string passed to
# `"$2"` is executed as a command NAME rather than parsed as shell, so the first
# draft failed every case with "No such file or directory" naming the whole
# string -- and reported each as "refused for the wrong reason", which read like
# a validator problem rather than a harness one.
resign() { ( cd "$SH/generations/0001" && find etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum ) > "$SH/generations/0001/MANIFEST"; }
mangle() { # mangle <line> -- append and re-sort
    printf '%s\n' "$1" >> "$SH/generations/0001/MANIFEST"
    LC_ALL=C sort -o "$SH/generations/0001/MANIFEST" "$SH/generations/0001/MANIFEST"
}
mut_corrupt_md5() { printf '00000000000000000000000000000000  etc/cubox-transcode-worker.sh\n%s\n' \
                        "$(grep -v cubox-transcode-worker.sh "$SH/generations/0001/MANIFEST")" \
                        > "$SH/generations/0001/MANIFEST"; }
mut_unsorted()    { LC_ALL=C sort -r -o "$SH/generations/0001/MANIFEST" "$SH/generations/0001/MANIFEST"; }
mut_escape()      { mangle "d41d8cd98f00b204e9800998ecf8427e  etc/../../escape"; }
mut_absolute()    { mangle "d41d8cd98f00b204e9800998ecf8427e  /etc/passwd"; }
mut_outside_etc() { cp "$SH/generations/0001/etc/cubox-transcode-worker.sh" "$SH/generations/0001/rogue"
                    mangle "d41d8cd98f00b204e9800998ecf8427e  rogue"; }
mut_unlisted()    { printf 'echo smuggled\n' > "$SH/generations/0001/etc/smuggled.sh"; }
mut_bad_syntax()  { printf 'if [ 1 -eq 1 ]; then\n' > "$SH/generations/0001/etc/broken.sh"; resign; }
mut_oversize()    { head -c 9000000 /dev/zero | tr '\0' 'x' > "$SH/generations/0001/etc/big.bin"; resign; }
mut_no_manifest() { rm -f "$SH/generations/0001/MANIFEST"; }

vcase() { # vcase <name> <mutate-fn> <expected-substring>
    newbox "v_$1"
    stdgen 0001 'echo one'
    printf '0001\n' > "$SH/current"
    # PRECONDITION: the unmutated generation must validate. Without this a
    # mutation test passes whenever the harness is broken -- which is precisely
    # what happened on the first run, where all nine "refused for the wrong
    # reason" reports were the fixture unit failing systemd-analyze, not the
    # mutation being caught.
    if ! run --check >/dev/null 2>&1; then bad "$1: PRECONDITION failed -- the clean generation does not validate"; return; fi
    "$2"
    run --check >"$T/o_$1" 2>&1
    local rc=$?
    if [ "$rc" -eq 0 ]; then bad "$1: expected refusal, got exit 0"; return; fi
    if grep -qF "$3" "$T/o_$1"; then ok "$1 refused with the right reason"; else
        bad "$1: refused, but not for '$3' -- got: $(head -3 "$T/o_$1" | tr '\n' ' ')"
    fi
}

vcase corrupt_md5 mut_corrupt_md5 'md5 mismatch'
vcase unsorted    mut_unsorted    'not sorted'
vcase escape      mut_escape      'unsafe path'
vcase absolute    mut_absolute    'unsafe path'
vcase outside_etc mut_outside_etc 'outside etc/'
vcase unlisted    mut_unlisted    'not in MANIFEST'
vcase bad_syntax  mut_bad_syntax  'syntax error'
vcase oversize    mut_oversize    'above the'
vcase no_manifest mut_no_manifest 'no MANIFEST'

# ---------------------------------------------------------------------------
echo "--- 3. DISJOINTNESS: a T2/T3 collision is refused with /etc untouched ---"
newbox coll
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
printf 'pre-existing /etc content\n' > "$ETC/cubox-transcode-worker.sh"
printf 'this device owns this path\n' > "$STATE/etc/cubox-transcode-worker.sh"
before="$(tree_hash "$ETC")"
run >"$T/o_coll" 2>&1
rc=$?
after="$(tree_hash "$ETC")"
chk "collision refused (exit)" "$rc" "1"
# The /etc-unchanged assertion is gated on the collision ACTUALLY being detected.
# On the first run it passed while nothing had been applied at all -- true for
# the wrong reason, which is indistinguishable from true for the right one in a
# summary line. A vacuous pass is worse than no check (item 72).
if grep -qF 'COLLISION' "$T/o_coll"; then
    ok "collision named as such"
    chk "refused apply left /etc byte-identical" "$after" "$before"
else
    bad "collision NOT detected -- the /etc-unchanged check would be vacuous: $(head -3 "$T/o_coll")"
fi

# The rule this enforces is the one that removes the ordering problem: if T2 and
# T3 could name the same path, the winner would depend on whether the applier ran
# before or after the state restore, and that order is not achievable.

# ---------------------------------------------------------------------------
echo "--- 4. a clean apply lands files and records what it owns ---"
newbox ap
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
if run >"$T/o_ap" 2>&1; then ok "apply exits 0"; else bad "apply failed: $(cat "$T/o_ap")"; fi
chk "file delivered"        "$(cat "$ETC/cubox-transcode-worker.sh" 2>/dev/null)" "echo one"
chk "unit delivered"        "$(cat "$ETC/systemd/system/fixture.service" 2>/dev/null | head -1)" "[Unit]"
chk "applied record"        "$(cat "$STATE/fleet/applied" 2>/dev/null)" "0001"
chk "author recorded (not the applier)" "$(cat "$STATE/fleet/applied.writer" 2>/dev/null)" "box-a"
if grep -qxF 'etc/cubox-transcode-worker.sh' "$STATE/fleet/applied.files" 2>/dev/null; then
    ok "applied.files lists the delivered path"
else bad "applied.files does not list the delivered path"; fi

# ---------------------------------------------------------------------------
echo "--- 5. idempotency ---"
run >"$T/o_idem" 2>&1
chk "second apply exits 0" "$?" "0"
if grep -qF 'already on generation' "$T/o_idem"; then ok "second apply is a no-op"; else bad "second apply did work: $(cat "$T/o_idem")"; fi

# ---------------------------------------------------------------------------
echo "--- 5b. the skip is scoped to THIS BOOT (the layer must survive a reboot) ---"
# /etc is tmpfs, so a reboot wipes everything the layer placed while the record
# -- which lives in the persistent per-device export -- survives and still names
# the generation. A skip that tests the generation alone therefore skips on every
# boot after the first and the shared layer silently stops existing, while
# `applied` and `current` agree and every check that compares them reads green.
# Measured on cubox-1 2026-09-30 with the delivery target redirected to an empty
# directory -- exactly the post-reboot state: rc=0, "already applied", 0 files.
#
# A new boot is simulated by writing a bogus value into the RECORD rather than by
# faking /proc: the applier compares the record against the real boot_id, so a
# wrong record is indistinguishable from a reboot and needs no test hook.
chk "a clean apply records the boot it landed in" \
    "$(cat "$STATE/fleet/applied.boot" 2>/dev/null)" "$(cat /proc/sys/kernel/random/boot_id)"

printf '00000000-0000-0000-0000-000000000000\n' > "$STATE/fleet/applied.boot"
rm -rf "$ETC"; mkdir -p "$ETC"          # /etc as a reboot leaves it: an empty tmpfs
run >"$T/o_reboot" 2>&1
chk "a new boot re-applies and exits 0" "$?" "0"
if grep -qF 'already on generation' "$T/o_reboot"; then
    bad "a new boot took the skip path -- the layer would not exist after a reboot" \
        "$(cat "$T/o_reboot")"
else
    ok "a new boot does not take the skip path"
fi
chk "the layer was RE-delivered after the reboot" \
    "$(cat "$ETC/cubox-transcode-worker.sh" 2>/dev/null)" "echo one"
chk "the boot record is refreshed" \
    "$(cat "$STATE/fleet/applied.boot" 2>/dev/null)" "$(cat /proc/sys/kernel/random/boot_id)"

# The positive control for the pair. A "fix" that simply disabled the skip would
# pass every assertion above while re-copying the layer and restarting units on
# every 15-minute tick -- so the same-boot skip has to be asserted right here,
# next to the case that must not take it.
run >"$T/o_sameboot" 2>&1
if grep -qF 'already on generation' "$T/o_sameboot"; then
    ok "within one boot the skip still fires"
else
    bad "the skip never fires -- the timer would re-apply on every tick" \
        "$(cat "$T/o_sameboot")"
fi

# ---------------------------------------------------------------------------
echo "--- 6. a path dropped from the newer generation IS removed ---"
# "Stop delivering" is not "is not present" (item 69): the file has to be
# deleted, or it stays on the box forever while the layer says it is gone.
newbox del
stdgen 0001 'echo one'
printf 'gone\n' > "$SH/generations/0001/etc/retired.conf"
seal 0001
printf '0001\n' > "$SH/current"
run >/dev/null 2>&1
chk "gen 0001 delivered retired.conf" "$(cat "$ETC/retired.conf" 2>/dev/null)" "gone"
stdgen 0002 'echo two'
printf '0002\n' > "$SH/current"
run >"$T/o_del" 2>&1
if [ -e "$ETC/retired.conf" ]; then bad "retired.conf survived a generation that dropped it"; else ok "dropped path removed"; fi
chk "applied record advanced" "$(cat "$STATE/fleet/applied")" "0002"

# ---------------------------------------------------------------------------
echo "--- 7. a mask is a symlink to /dev/null, and is reported as a mask ---"
newbox mask
stdgen 0001 'echo one'
mkdir -p "$SH/generations/0001/etc/systemd/system"
ln -sf /dev/null "$SH/generations/0001/etc/systemd/system/old.service"
seal 0001
printf '0001\n' > "$SH/current"
run >"$T/o_mask" 2>&1
if [ -L "$ETC/systemd/system/old.service" ] && [ "$(readlink "$ETC/systemd/system/old.service")" = "/dev/null" ]; then
    ok "mask installed as a /dev/null symlink"
else bad "mask not installed (got: $(readlink "$ETC/systemd/system/old.service" 2>/dev/null || echo absent))"; fi
if grep -qxF 'etc/systemd/system/old.service' "$STATE/fleet/applied.files" 2>/dev/null; then
    ok "mask recorded in applied.files (so it is excluded from the state save)"
else bad "mask missing from applied.files -- it would be promoted into per-device state"; fi

# ---------------------------------------------------------------------------
echo "--- 7b. a wants-symlink is deliverable; an escaping one is not ---"
# THE REGRESSION THIS SECTION EXISTS FOR. A wants-symlink is
# `multi-user.target.wants/X -> ../X`, systemd's own documented form, and the
# applier's validator originally refused it: rel_safe rejects any `..`, and the
# target check reused rel_safe. Nothing caught that until it was tried for real
# while moving the transcode worker to the layer.
#
# The consequence is not cosmetic. post_systemd() starts a newly-delivered unit
# only if something wants it -- `compgen -G .../*.target.wants/$name`. A layer
# that cannot deliver a wants-symlink can therefore deliver a brand-new
# application and NEVER start it, on this boot or any later one, because the
# tmpfs /etc is reseeded from the image at every boot. That is precisely the
# operator's "install it on one box, reboot to roll out", so the failure mode is
# the feature being absent.
newbox wants
stdgen 0001 'echo one'
mkdir -p "$SH/generations/0001/etc/systemd/system/multi-user.target.wants"
ln -sf ../fixture.service \
    "$SH/generations/0001/etc/systemd/system/multi-user.target.wants/fixture.service"
seal 0001
printf '0001\n' > "$SH/current"
if run --check >"$T/o_w1" 2>&1; then
    ok "a wants-symlink generation validates (../ target accepted)"
else
    bad "a wants-symlink generation was REFUSED -- new units could never be started: $(head -3 "$T/o_w1" | tr '\n' ' ')"
fi

if run >"$T/o_w2" 2>&1; then ok "it applies"; else bad "apply failed: $(head -3 "$T/o_w2" | tr '\n' ' ')"; fi
if [ -L "$ETC/systemd/system/multi-user.target.wants/fixture.service" ] \
   && [ "$(readlink "$ETC/systemd/system/multi-user.target.wants/fixture.service")" = "../fixture.service" ]; then
    ok "the wants-symlink landed as a symlink, with its target intact"
else
    bad "the wants-symlink did not land (got: $(readlink "$ETC/systemd/system/multi-user.target.wants/fixture.service" 2>/dev/null || echo absent))"
fi

# The coupling to post_systemd: this is the exact glob that decides whether the
# applier starts a newly-delivered unit. Asserting the symlink exists is not the
# same claim, and the difference is the whole feature -- so assert the glob.
if compgen -G "$ETC/systemd/system/*.target.wants/fixture.service" >/dev/null 2>&1; then
    ok "the glob post_systemd() uses to decide 'something wants it' matches"
else
    bad "post_systemd() would not start the unit: no *.target.wants/ entry matches"
fi

# And it must be recorded as OURS. An unrecorded delivered path is promoted into
# per-device state by save_etc() within 15 minutes, silently, after which it stops
# tracking the layer -- trap A1, and a symlink is no exception.
if grep -qxF 'etc/systemd/system/multi-user.target.wants/fixture.service' "$STATE/fleet/applied.files" 2>/dev/null; then
    ok "the wants-symlink is recorded in applied.files (so it is not promoted to T3)"
else
    bad "the wants-symlink is missing from applied.files -- it would become per-device state"
fi

# The escape that matters: a layer reaching into per-device state. Four levels of
# `..` from this link climb above the etc root, so the target lands in /mnt/state.
# (Three do NOT -- they resolve to the harmless /etc/mnt/state/... -- so this case
# is four, which is measured rather than reasoned.)
newbox escape
mkgen 0001
printf 'echo one\n' > "$SH/generations/0001/etc/keep.sh"
mkdir -p "$SH/generations/0001/etc/systemd/system/multi-user.target.wants"
ln -sf ../../../../mnt/state/etc/hostname \
    "$SH/generations/0001/etc/systemd/system/multi-user.target.wants/evil.service"
seal 0001
printf '0001\n' > "$SH/current"
run --check >"$T/o_w3" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    bad "an escaping symlink target was ACCEPTED -- a layer could point at /mnt/state"
elif grep -qF 'resolves outside etc/' "$T/o_w3"; then
    ok "an escaping symlink target is refused, for the right reason"
else
    bad "refused, but not for the escape -- got: $(head -3 "$T/o_w3" | tr '\n' ' ')"
fi

# An absolute target other than the mask is refused too, and separately: this is
# the case that would let a layer overwrite /etc/passwd's meaning by pointing a
# delivered path at it.
newbox abslink
mkgen 0001
printf 'echo one\n' > "$SH/generations/0001/etc/keep.sh"
mkdir -p "$SH/generations/0001/etc/systemd/system"
ln -sf /etc/passwd "$SH/generations/0001/etc/systemd/system/evil.service"
seal 0001
printf '0001\n' > "$SH/current"
run --check >"$T/o_w4" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then bad "an absolute symlink target was ACCEPTED"; else ok "an absolute symlink target is refused"; fi

# ---------------------------------------------------------------------------
echo "--- 8. a post-copy failure rolls back to the previous generation ---"
newbox roll
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
run >/dev/null 2>&1
chk "baseline applied" "$(cat "$STATE/fleet/applied" 2>/dev/null)" "0001"
stdgen 0002 'echo two'
printf '0002\n' > "$SH/current"

# Injection: mount a READ-ONLY tmpfs over the destination directory, so the copy
# genuinely fails.
#
# Three attempts, because the first two injected NOTHING and this section still
# reported two green checks: a same-named DIRECTORY (rsync replaces it with the
# file, rc=0) and a regular FILE where a directory must go (rsync replaces that
# too, rc=0) -- both measured on cubox-1 before rewriting. A chmod does not work
# either, because the suite runs as root and root ignores the permission bits.
# rsync will overwrite almost anything it can open; the one thing it cannot
# defeat is the filesystem refusing the write.
#
# The earlier versions also "passed" their rollback assertion while the tool had
# exited 0 for an unrelated reason -- the checks were ordered so that a
# precondition failure was reported as a rollback success. Hence the explicit
# baseline assertion above and the log-grep below.
#
# Targeting ONE subdirectory rather than the whole fixture /etc is deliberate: it
# exercises the interesting shape, a copy that partly succeeds, rather than a
# blanket failure.
RODIR="$ETC/systemd/system"
if [ "$(id -u)" -ne 0 ] || ! mount -t tmpfs -o ro tmpfs "$RODIR" 2>/dev/null; then
    bad "cannot inject a write failure (not root, or mount refused) -- the rollback path is UNTESTED here, and untested is not the same as passing (item 72)"
else
    if run >"$T/o_roll" 2>&1; then rc=0; else rc=$?; fi
    umount "$RODIR" 2>/dev/null || umount -l "$RODIR" 2>/dev/null || true
    chk "post-copy failure exits 1" "$rc" "1"
    chk "rolled back to the previous generation" "$(cat "$STATE/fleet/applied" 2>/dev/null)" "0001"
    if grep -q 'back to generation 0001' "$T/o_roll"; then
        ok "the rollback was named in the log"
    else
        bad "exited 1 without naming a rollback: $(head -3 "$T/o_roll" | tr '\n' ' ')"
    fi
fi

# ---------------------------------------------------------------------------
echo "--- 9. an unavailable layer is NOT a boot failure, but is still an answer ---"
newbox unavail
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
rm -f "$SH/current"                     # layer present but has no pointer
run >"$T/o_un" 2>&1
chk "apply path exits 0 when the layer cannot answer" "$?" "0"
if [ -s "$STATE/fleet/shared-unavailable" ]; then ok "unavailability recorded, not silent"; else bad "unavailable state not recorded"; fi
run --check >"$T/o_un2" 2>&1
chk "--check exits 1 when the layer cannot answer" "$?" "1"

# ---------------------------------------------------------------------------
echo "--- 10. --status tells the four states apart ---"
newbox st
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
run --status >"$T/s_never" 2>&1
chk "never applied" "$(sed -n 's/^  state *//p' "$T/s_never")" "never-applied"
run >/dev/null 2>&1
run --status >"$T/s_sync" 2>&1
chk "in sync" "$(sed -n 's/^  state *//p' "$T/s_sync")" "in-sync"
printf '0002\n' > "$SH/current"
run --status >"$T/s_behind" 2>&1
chk "behind" "$(sed -n 's/^  state *//p' "$T/s_behind")" "behind"
rm -f "$SH/current"
run --status >"$T/s_unread" 2>&1
chk "layer unreadable is NOT reported as behind" "$(sed -n 's/^  state *//p' "$T/s_unread")" "layer-unreadable"

# ---------------------------------------------------------------------------
echo "--- 11. an unmounted T3 blocks the apply rather than half-applying ---"
# Without the guard the failure mode is not benign: /mnt/state is a baked
# DIRECTORY on the read-only root, so the ownership record cannot be written,
# `set -e` kills the tool after rsync has already delivered the files, and the
# box is left with content nothing recorded as the layer's. Exercised by pointing
# CUBOX_STATE_DIR at a path that is not a mountpoint while ETC_DIR IS the real
# sentinel -- so `offline` is false and the guard is live.
newbox t3
stdgen 0001 'echo one'
printf '0001\n' > "$SH/current"
NOTMOUNT="$T/t3/not-a-mount"
mkdir -p "$NOTMOUNT/etc"
if CUBOX_SHARED_DIR="$SH" CUBOX_STATE_DIR="$NOTMOUNT" CUBOX_ETC_DIR="$ETC" \
   CUBOX_SHARED_SKIP_MOUNT=1 TRANSCODE_LOCK="$T/nolock" \
   bash "$APPLY" >"$T/o_t3" 2>&1; then rc=0; else rc=$?; fi
chk "refuses, and does not fail the boot" "$rc" "0"
if grep -q 'is not mounted -- refusing to apply' "$T/o_t3"; then
    ok "refusal names the reason"
else
    bad "did not refuse for the T3 reason: $(head -2 "$T/o_t3" | tr '\n' ' ')"
fi
if [ -e "$NOTMOUNT/fleet/applied" ]; then bad "wrote a record despite refusing"; else ok "no record written on refusal"; fi

# ---------------------------------------------------------------------------
echo "--- 12. cubox-app: staging, activating and rolling back ---"
# The authoring half, against the same fixture layer. CUBOX_APPLY is pointed at
# the applier under test so the two artifacts cannot be exercised against
# different code -- and so a mutation of the applier is visible here too.
runapp() {
    CUBOX_SHARED_DIR="$SH" CUBOX_STATE_DIR="$STATE" CUBOX_ETC_DIR="$ETC" \
    CUBOX_SHARED_SKIP_MOUNT=1 CUBOX_STATE_SKIP_MOUNT=1 TRANSCODE_LOCK="$T/nolock" \
    CUBOX_APPLY="$APPLY" "$APP" "$@"
}

newbox app
mkgen 0000
printf 'old\n'  > "$SH/generations/0000/etc/old.conf"
printf 'keep\n' > "$SH/generations/0000/etc/keep.conf"
mkdir -p "$SH/generations/0000/etc/systemd/system"
printf '[Unit]\nDescription=fixture\n\n[Service]\nType=oneshot\nExecStart=/bin/true\n' \
    > "$SH/generations/0000/etc/systemd/system/fixture.service"
seal 0000
run apply >/dev/null 2>&1 || true
if [ -f "$ETC/old.conf" ]; then ok "baseline: generation 0000 applied"; else bad "baseline apply did not land"; fi

# The change to publish: a new file, an explicit removal, and a mask. The mask
# is the case that matters most -- it is the ONLY way to remove a path the T1
# image also carries, because the applier copies into the tmpfs /etc the image
# seed created.
mkdir -p "$T/src/etc/systemd/system"
printf 'new\n' > "$T/src/etc/newapp.conf"
printf 'etc/old.conf\n'                        > "$T/src/DROP"
printf 'etc/systemd/system/fixture.service\n'  > "$T/src/MASK"

# --- the author gate, both of its two distinct answers ---
rm -f "$STATE/fleet/author"
if runapp stage cand "$T/src" >"$T/o_noauth" 2>&1; then rc=0; else rc=$?; fi
chk "stage refuses with no author designated" "$rc" "1"
if grep -q 'no author is designated' "$T/o_noauth"; then ok "refusal names the missing designation"; else bad "refusal did not name the reason: $(head -1 "$T/o_noauth")"; fi

mkdir -p "$STATE/fleet"
printf 'some-other-box\n' > "$STATE/fleet/author"
if runapp activate cand >"$T/o_wrongauth" 2>&1; then rc=0; else rc=$?; fi
chk "activate refuses when another box is the designated author" "$rc" "1"
if grep -q 'the designated author is' "$T/o_wrongauth"; then ok "refusal names the actual author"; else bad "refusal did not name the author: $(head -1 "$T/o_wrongauth")"; fi
printf '%s\n' "$(hostname)" > "$STATE/fleet/author"

# --- stage ---
if runapp stage cand "$T/src" >"$T/o_stage" 2>&1; then rc=0; else rc=$?; fi
chk "stage succeeds" "$rc" "0"
CAND="$SH/.staging/cand"
if [ -f "$CAND/etc/newapp.conf" ]; then ok "overlay file is in the candidate"; else bad "overlay file missing"; fi
if [ -f "$CAND/etc/keep.conf" ]; then ok "untouched base file carried forward (a generation is a SNAPSHOT, not a delta)"; else bad "base file was not carried forward"; fi
if [ -e "$CAND/etc/old.conf" ]; then bad "DROP did not remove the path from the candidate"; else ok "DROP removed the path from the candidate"; fi
if [ -L "$CAND/etc/systemd/system/fixture.service" ]; then
    chk "MASK produced a /dev/null symlink" "$(readlink "$CAND/etc/systemd/system/fixture.service")" "/dev/null"
else
    bad "MASK did not produce a symlink"
fi
if grep -q 'etc/systemd/system/fixture.service' "$CAND/LINKS" 2>/dev/null; then ok "LINKS regenerated and records the mask"; else bad "LINKS does not record the mask"; fi
if [ -s "$CAND/MANIFEST" ]; then ok "MANIFEST regenerated"; else bad "MANIFEST is empty"; fi
# The fixture seal() must agree with what stage() generates, or one of the two
# is wrong. If stage sorted by line instead of by path this is where it shows.
if diff -q "$CAND/MANIFEST" <( ( cd "$CAND" && find etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum ) ) >/dev/null 2>&1; then
    ok "the generated MANIFEST is reproducible from the tree"
else
    bad "the generated MANIFEST does not match a fresh computation from the tree"
fi

# --- --dry-run must write NOTHING (item 55: a mode whose whole contract is
#     "claims nothing" wrote the record that --status read) ---
if runapp activate cand --dry-run >"$T/o_dry" 2>&1; then rc=0; else rc=$?; fi
chk "activate --dry-run succeeds" "$rc" "0"
chk "dry-run left current alone" "$(cat "$SH/current")" "0000"
if [ -e "$SH/generations/0001" ]; then bad "dry-run created a generation"; else ok "dry-run consumed no generation number"; fi
if [ -d "$CAND" ]; then ok "dry-run left the candidate staged"; else bad "dry-run moved the candidate"; fi

# --- activate ---
if runapp activate cand >"$T/o_act" 2>&1; then rc=0; else rc=$?; fi
chk "activate succeeds" "$rc" "0"
chk "current moved to the new generation" "$(cat "$SH/current")" "0001"
if [ -d "$CAND" ]; then bad "the staged candidate was not moved to generations/0001"; else ok "the candidate became generation 0001"; fi
if [ -f "$ETC/newapp.conf" ]; then ok "the authoring box applied it immediately"; else bad "activate did not apply locally"; fi
if [ -f "$ETC/keep.conf" ]; then ok "carried-forward file is live"; else bad "carried-forward file is missing from /etc"; fi
if [ -e "$ETC/old.conf" ]; then bad "a dropped path survived the activate"; else ok "the dropped path was deleted from /etc"; fi
if [ -L "$ETC/systemd/system/fixture.service" ]; then
    chk "the mask is live in /etc" "$(readlink "$ETC/systemd/system/fixture.service")" "/dev/null"
else
    bad "the mask did not reach /etc"
fi
# The record file holds the generation NUMBER and nothing else (record() writes
# the value, not a key=value line). The first draft grepped for a line starting
# "applied" and so failed against a file that was written perfectly -- a check
# that could not pass, which is worth as much as one that cannot fail.
chk "the ownership record names the applied generation" "$(cat "$STATE/fleet/applied" 2>/dev/null)" "0001"

# --- numbered generations are immutable ---
mkdir -p "$T/src2/etc"
printf 'second\n' > "$T/src2/etc/second.conf"
runapp stage cand2 "$T/src2" >/dev/null 2>&1 || true
runapp activate cand2 >/dev/null 2>&1 || true
chk "the next activation takes the NEXT number, not a reused one" "$(cat "$SH/current")" "0002"
if run --check 0001 >/dev/null 2>&1; then ok "generation 0001 is untouched and still validates"; else bad "generation 0001 no longer validates -- a number was reused"; fi

# --- rollback: three distinct refusals/successes, and they must not be confused.
#     "already current" and "that is forwards" are different answers, and the
#     first draft tested the second with a target that was already current --
#     so it passed the exit-code check for the wrong reason and the message check
#     caught it. Keep them apart.
if runapp rollback 0002 >"$T/o_cur" 2>&1; then rc=0; else rc=$?; fi
chk "rollback refuses when the target is already current" "$rc" "1"
if grep -q 'is already current' "$T/o_cur"; then ok "already-current refusal says so"; else bad "wrong refusal: $(head -1 "$T/o_cur")"; fi

# Get BELOW 0002 first, so the next attempt is genuinely forwards.
runapp activate 0001 >/dev/null 2>&1 || true
chk "activate re-pointed down to 0001" "$(cat "$SH/current")" "0001"
if runapp rollback 0002 >"$T/o_fwd" 2>&1; then rc=0; else rc=$?; fi
chk "rollback refuses to roll forward" "$rc" "1"
if grep -q 'is NEWER than current' "$T/o_fwd"; then ok "the forward refusal names the command to use instead"; else bad "forward refusal did not explain: $(head -1 "$T/o_fwd")"; fi

# Forwards again, so the rollback below is a real backwards move that has
# something to delete.
runapp activate 0002 >/dev/null 2>&1 || true
if [ -f "$ETC/second.conf" ]; then ok "0002 is live again before the rollback"; else bad "activate 0002 did not restore its file"; fi
if runapp rollback 0001 >"$T/o_rb" 2>&1; then rc=0; else rc=$?; fi
chk "rollback succeeds" "$rc" "0"
chk "current went back to 0001" "$(cat "$SH/current")" "0001"
if [ -f "$ETC/second.conf" ]; then bad "the rolled-back-from file survived"; else ok "the rolled-back-from file was deleted"; fi

# --- activate <gen> re-points; it does not mint a number ---
if runapp activate 0000 >/dev/null 2>&1; then rc=0; else rc=$?; fi
chk "activate <gen> succeeds" "$rc" "0"
chk "activate <gen> re-pointed current" "$(cat "$SH/current")" "0000"
if [ -e "$SH/generations/0003" ]; then bad "activate <gen> minted a generation"; else ok "activate <gen> minted nothing"; fi

# --- unstage ---
runapp stage cand3 "$T/src2" >/dev/null 2>&1 || true
runapp unstage cand3 >/dev/null 2>&1 || true
if [ -d "$SH/.staging/cand3" ]; then bad "unstage left the candidate"; else ok "unstage removed the candidate"; fi

# ---------------------------------------------------------------------------
echo "--- 13. start_allowed(): the applier must not resurrect a stopped worker ---"
# post_systemd() returns before its own branches unless ETC_DIR is the REAL /etc --
# deliberately, so that this suite can never restart the fleet's live worker. The
# price is that the branch this predicate guards is unreachable from any test that
# is allowed to run, so the decision was EXTRACTED purely in order to be gradable at
# all. Asserting the marker path from out here would be a retyping of the rule, and
# a retyping agrees with any bug in the rule (item 84).
#
# The marker's meaning is "the worker has already been started during THIS boot": it
# is written by cubox-transcode.service's own ExecStartPost and cleared at boot,
# because /run is tmpfs. That is exactly what makes a bare `systemctl stop` durable
# for the rest of the boot -- measured 2026-09-24, when a worker stopped at 06:23:03
# was resurrected mid-experiment and invalidated the run it was measuring.
#
# The call below is `|| rc=$?` and NOT bare: the function returns 1 by design, and
# sourcing the applier enables errexit in this subshell, so a bare call ends it. That
# trap is not hypothetical -- it killed the first draft of this section.
MARK="$T/run-marker"   # under $T so the suite's own trap reaps it
sap() { # sap <unit> -- start_allowed's rc with $MARK set as the marker
    local rc=0
    ( . "$APPLY"; RUN_MARKER="$MARK"; start_allowed "$1" ) || rc=$?
    printf '%s' "$rc"
}
: > "$MARK"
chk "a stopped worker is NOT restarted when the marker is set" "$(sap cubox-transcode.service)" "1"
chk "an unrelated unit is unaffected by the marker"             "$(sap fixture.service)"         "0"
rm -f "$MARK"
chk "the worker IS started on a boot with no marker"            "$(sap cubox-transcode.service)" "0"

# ---------------------------------------------------------------------------
echo "--- 14. the suite did not disturb the live fleet ---"
# The claim in this file's header is that a fixture run cannot reach the real
# worker. Measured rather than asserted: NRestarts across the whole suite.
if [ -n "$NR_BEFORE" ]; then
    nr="$(systemctl show -p NRestarts --value cubox-transcode.service 2>/dev/null || echo '?')"
    if [ "$nr" = "$NR_BEFORE" ]; then
        ok "cubox-transcode NRestarts unchanged across the suite ($nr)"
    else
        bad "the suite disturbed the live worker: NRestarts $NR_BEFORE -> $nr"
    fi
else
    # [----] and NOT ok: a check that cannot run must not read as a pass. That is the
    # house rule, and test-worker.sh:857 states it in as many words. This suite counted
    # the skip as a pass, which is the more embarrassing for being the one suite whose
    # header claims the live fleet cannot be disturbed by a fixture run -- the claim
    # the skipped check exists to measure.
    echo "  [----] no local systemd: the live-fleet guard SKIPPED (not passed)"
fi

# ---------------------------------------------------------------------------
echo
# `grep -c` prints 0 AND exits 1 when there are no matches, so a `|| echo 0`
# fallback appends a second 0 and the counters become the two-line string "0\n0"
# -- which then blows up the final integer test. Item 26's family: a producer
# feeding a check whose exit status was read as the answer. The captured value
# here is grep's own output, and `|| true` keeps errexit quiet about the status.
PASS="$(grep -c '^ok$'  "$RESULTS" || true)"
FAIL="$(grep -c '^bad$' "$RESULTS" || true)"
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]

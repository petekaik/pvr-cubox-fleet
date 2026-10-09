#!/bin/bash
# Offline behavioural test for scripts/03-build-state.sh.
#
# WHY THIS EXISTS, AND WHY IT IS NOT PART OF test-worker.sh
#
# test-worker.sh asserts 03's behaviour by grepping COMMANDS out of the file -- an
# anchored pattern per line, which is item 58's shape: a verification grep is a
# retyping of the code it searches for, and it agreed with the code right up until
# the code changed under it (nine of those guards failed at once during the
# shared-layer migration, against a file that was correct).
#
# Those text guards are still there and still worth having -- they catch a line
# being quietly deleted, which a behavioural test cannot see. But they cannot
# catch the two things that matter most in this script:
#
#   * the order of the destructive sequence (the `rm -rf "$STATE_DIR"` is the last
#     word on that directory, so a preservation block placed after it is dead code
#     that reads exactly like a working one -- three instances of that shape are
#     recorded in the script itself), and
#   * what the script does to a BOOT-CRITICAL file on the branches where it should
#     do nothing.
#
# So this file runs the REAL script against a FAKE NAS built from a temp
# directory, by stubbing ssh and scp. The real NAS is never contacted, which is
# the point: 03's remote block deletes a live device's persistent state, and its
# fstab block edits a file whose loss would stop a box booting. Neither can be
# exercised on the failure paths anywhere else.
#
# THE STUB REPRODUCES ssh's ARGUMENT FLATTENING, including the disappearance of a
# trailing empty argument -- the trap 03's `${4:-}` note records. A stub that
# passed argv faithfully would hide the bug it exists to test for.
#
# Run: bash scripts/test-state-build.sh        (exit 0 iff all checks pass)
#
# The scripts under test are overridable, so a MUTATED copy can be graded from a
# scratch path instead of being written over the real one:
#   B03=/path/to/mutated-03.sh   B02=/path/to/mutated-02.sh   bash scripts/test-state-build.sh
#
# MUTATION-TESTED, six for six red plus a green control. Measured 2026-09-29,
# each as a separate run against a mutated copy in scripts/ (a copy in the repo
# root resolves REPO_DIR one level too high and 03's own preflight refuses, which
# made four different mutations look identical until that was noticed):
#
#   skip the `rm -rf "$STATE_DIR"`            -> the total-wipe case goes red
#   unquote the fstab line over ssh           -> "the line is there" goes red,
#                                                which is what proves the
#                                                embedded-quote trick is needed
#                                                rather than decorative
#   drop the already-present check            -> "still exactly once" red (2 copies)
#   append even without the flag              -> "it did NOT touch the fstab" red
#   create an fstab on a fresh device         -> "it did NOT create an fstab" red
#   edit a COMMENT only (control)             -> 27 passed, 0 failed
#
# Added 2026-10-06, separately measured, same rule:
#
#   restore the silent `2>/dev/null || true`  -> FOUR red in the preserve-failure
#   on the etc/ssh copy                          section, control still green
#
# The control matters as much as the mutations: without it, a suite that is red
# for an unrelated reason looks like a suite that catches things. That last
# mutation is the one that proves this file's newest section can fail at all, and
# the control staying green beside it is what proves it fails for THAT reason.

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ROOT=$(mktemp -d /tmp/sttest.XXXXXX)
BIN="$ROOT/bin"
NAS="$ROOT/nas"
mkdir -p "$BIN" "$NAS/state/cubox-1"

export STTEST_NAS="$NAS"

# --- the ssh stub -----------------------------------------------------------
# FAITHFUL TO ssh, and that is the whole point of it. ssh concatenates its
# command argv with single spaces and hands the result to the remote shell, which
# re-splits it -- so an argument containing whitespace arrives SPLIT and a
# trailing empty argument disappears. Both are real traps this script has been
# bitten by, and a stub that passed argv through untouched would hide them.
#
# It hid one for an hour today: 03 passed a FOUR-LINE list of paths as a single
# argument, which arrives as four separate arguments, so `$2` was one path and
# the other three were `$3 $4 $5`. Every check still passed, because the code
# that consumed that argument could never run anyway (see the retired-paths case
# below). A stub that is kinder than the real thing is a test that cannot fail.
#
# The eval is re-splitting OUR OWN script's arguments, which is exactly what the
# remote shell does with them; there is no external input here.
cat > "$BIN/ssh" <<'STUB'
#!/bin/bash
set -uo pipefail
A=("$@"); A=("${A[@]:1}")               # drop the user@host ssh always gets
joined=""
for a in "${A[@]}"; do joined="$joined $a"; done
eval "reargs=($joined)"
if [ "${reargs[0]:-}" = "bash" ] && [ "${reargs[1]:-}" = "-s" ]; then
    exec bash -s -- "${reargs[@]:3}"
fi
exec bash -c "$joined"
STUB
chmod +x "$BIN/ssh"

# --- the scp stub -----------------------------------------------------------
# Used only for the config seed, whose destination is `user@host:path`.
cat > "$BIN/scp" <<'STUB'
#!/bin/bash
set -uo pipefail
a=()
for x in "$@"; do [ "$x" = "-q" ] || a+=("$x"); done
cp "${a[0]}" "${a[1]#*:}"
STUB
chmod +x "$BIN/scp"

# Every site value 03 reads, set explicitly. The suite must not need a .env --
# a published repo's tests have to run on a fresh clone, which has none -- and it
# must not carry a real address either. 03's SHARED_LINE is built from
# $SHARED_EXPORT, so the assertion at LINE below has to come from the same place
# or it is testing this file's spelling rather than 03's behaviour.
FIX_BACKUP=192.0.2.60
FIX_STORAGE=192.0.2.50
# Synthetic volume name for the same reason test-fleet-rollout.sh gives: an
# unquoted <BACKUP_VOLUME> would be a redirection, not a path.
FIX_RECPATH=/share/fixture-media-vol/Programs/pvr/media/recordings
run03() { PATH="$BIN:$PATH" \
    BACKUP_IP="$FIX_BACKUP" BACKUP_USER=admin BACKUP_CUBOX_DIR="$NAS" \
    STORAGE_IP="$FIX_STORAGE" RECORDINGS_PATH="$FIX_RECPATH" \
    SHARED_EXPORT="$FIX_BACKUP:/cubpxe/shared" \
    CUBOX_1_IP=192.0.2.66 CUBOX_2_IP=192.0.2.67 \
    bash "${B03:-$REPO/scripts/03-build-state.sh}" cubox-1 192.0.2.66 "$@"; }

# A plausible per-device export as the two-writers defect left it: identity, a
# stored fstab WITHOUT the shared-layer line, worker state, and all four retired
# paths present.
seed_export() {
    rm -rf "$NAS/state/cubox-1"
    mkdir -p "$NAS/state/cubox-1/etc/ssh" \
             "$NAS/state/cubox-1/etc/systemd/system/multi-user.target.wants" \
             "$NAS/state/cubox-1/etc/systemd/system/cubox-state-save.service.d" \
             "$NAS/state/cubox-1/etc/cubox-transcode" \
             "$NAS/state/cubox-1/transcode"
    echo cubox-1 > "$NAS/state/cubox-1/etc/hostname"
    echo stored-key > "$NAS/state/cubox-1/etc/ssh/ssh_host_ed25519_key"
    echo "worker ledger" > "$NAS/state/cubox-1/transcode/skiplist"
    printf '%s\n' \
        '# /etc/fstab' \
        "$FIX_STORAGE:$FIX_RECPATH /mnt/recordings nfs vers=3,tcp,ro,nolock,noauto,x-systemd.automount 0 0" \
        > "$NAS/state/cubox-1/etc/fstab"
    echo retired > "$NAS/state/cubox-1/etc/cubox-transcode/worker.sh"
    echo retired > "$NAS/state/cubox-1/etc/systemd/system/cubox-transcode.service"
    echo retired > "$NAS/state/cubox-1/etc/systemd/system/cubox-state-save.service.d/transcode-start.conf"
    ln -sf ../cubox-transcode.service \
        "$NAS/state/cubox-1/etc/systemd/system/multi-user.target.wants/cubox-transcode.service"
}

PASS=0; FAIL=0
ok()   { echo "  [ ok ] $1"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
chk()  { if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1: expected [$2] got [$3]"; fi; }
has()  { if grep -qF "$3" "$2" 2>/dev/null; then ok "$1"
         else bad "$1: $2 does not contain [$3]"; fi; }
gone() { if [ -e "$2" ] || [ -L "$2" ]; then bad "$1: $2 still exists"; else ok "$1"; fi; }
says() { case "$1" in *"$2"*) ok "$3";; *) bad "$3 -- output did not contain [$2]";; esac; }

FSTAB="$NAS/state/cubox-1/etc/fstab"
LINE="$FIX_BACKUP:/cubpxe/shared /mnt/shared nfs vers=3,tcp,rw,soft,timeo=50,retrans=2,nolock,noauto 0 0"

# --- the /mnt/shared fstab line --------------------------------------------
#
# This line is the ONE mount the shared image cannot deliver: /etc/fstab is
# delivered WHOLE by the state export and wins over the image every boot, so
# editing the image changes nothing on a box that has already saved an fstab --
# and nothing anywhere reports that. That silence is what these cases exist for.

echo "== the /mnt/shared line, on a device that has already saved an fstab =="
seed_export
before=$(md5 -q "$FSTAB" 2>/dev/null || md5sum "$FSTAB" | cut -d' ' -f1)
out=$(run03 2>&1); rc=$?
chk "a missing line is not 03's failure to report" 0 "$rc"
says "$out" "WARNING: this export's /etc/fstab has NO /mnt/shared line" \
     "it says so, loudly"
chk "and it did NOT touch the fstab" "$before" \
    "$(md5 -q "$FSTAB" 2>/dev/null || md5sum "$FSTAB" | cut -d' ' -f1)"
says "$out" "--add-shared-mount" "and it names the exact fix"

echo "== --add-shared-mount appends it, once, verbatim =="
seed_export
out=$(run03 --add-shared-mount 2>&1); rc=$?
chk "exit 0" 0 "$rc"
has "the line is there" "$FSTAB" "$LINE"
chk "exactly once" 1 "$(grep -cF "$LINE" "$FSTAB")"
has "the existing recordings line survived" "$FSTAB" "/mnt/recordings"
chk "no other line was disturbed" 3 "$(wc -l < "$FSTAB" | tr -d ' ')"

echo "== and a second run is a no-op =="
out=$(run03 --add-shared-mount 2>&1); rc=$?
chk "exit 0" 0 "$rc"
chk "still exactly once" 1 "$(grep -cF "$LINE" "$FSTAB")"
says "$out" "carries the /mnt/shared line" "it reports the line as present"
case "$out" in *"was ADDED"*) bad "it claims to have added it a second time";;
                 *) ok "it does not claim a second add";; esac

echo "== --force discards the stored fstab, so there is nothing to append to =="
seed_export
out=$(run03 --force --add-shared-mount 2>&1); rc=$?
chk "exit 0 (the flag composes with --force)" 0 "$rc"
says "$out" "no export copy" "it says the image's fstab is the authority instead"
chk "the stored host key was replaced, not kept" "changed" \
    "$([ "$(cat "$NAS/state/cubox-1/etc/ssh/ssh_host_ed25519_key")" = "stored-key" ] \
        && echo unchanged || echo changed)"

echo "== a fresh device: no export fstab, and 03 must not create one =="
rm -rf "$NAS/state/cubox-1"; mkdir -p "$NAS/state/cubox-1"
out=$(run03 --add-shared-mount 2>&1); rc=$?
chk "exit 0" 0 "$rc"
says "$out" "no export copy" "it says the image's fstab is the authority"
# Creating one here would make this script a second writer of the WHOLE file,
# which is the defect the rest of the shared-layer change removes.
gone "it did NOT create an fstab" "$FSTAB"

# --- the retired Phase A paths ---------------------------------------------
#
# WHAT GUARANTEES THEIR ABSENCE IS THE REBUILD, NOT A REMOVAL PASS. This case
# used to plant the four paths and assert they were gone, and it passed -- for
# the wrong reason. 03 has an unconditional `rm -rf "$STATE_DIR"` before it
# rebuilds, so the wipe removed them and a targeted removal loop running
# afterwards found nothing, iterated zero times, and printed "0 removed".
#
# The case below therefore proves the wipe is TOTAL rather than targeted: it
# plants the four retired paths AND an unrelated file that no removal list
# mentions, and requires all five to be gone. A targeted removal would leave the
# unrelated file and fail here; the wipe passes. That is the difference this case
# exists to measure, and it is why the unrelated file is not decoration.

echo "== the rebuild wipes the export, so no retired path can survive it =="
seed_export
mkdir -p "$NAS/state/cubox-1/etc/some-other-thing"
echo planted > "$NAS/state/cubox-1/etc/some-other-thing/unrelated-file"
out=$(run03 2>&1); rc=$?
chk "exit 0" 0 "$rc"
gone "etc/cubox-transcode/"      "$NAS/state/cubox-1/etc/cubox-transcode"
gone "the unit"                  "$NAS/state/cubox-1/etc/systemd/system/cubox-transcode.service"
gone "the activation drop-in"    "$NAS/state/cubox-1/etc/systemd/system/cubox-state-save.service.d/transcode-start.conf"
# A DANGLING symlink is false to `[ -e ]`, which is the state of a wants symlink
# whose unit has already been deleted -- the half-removed tree. Nothing here
# needs to handle that case explicitly, and this line is what says so.
gone "the DANGLING wants symlink" \
     "$NAS/state/cubox-1/etc/systemd/system/multi-user.target.wants/cubox-transcode.service"
gone "AND an unrelated file no removal list mentions" \
     "$NAS/state/cubox-1/etc/some-other-thing"

# 03 used to write the item-27 shutdown drop-ins itself. It must not any more:
# they are T1 (the image bakes them and the boot hook rewrites them into the
# seeded /etc every boot), so a copy here was a third writer of one fact, and the
# three copies had measurably drifted. The `rm -rf` above means a file that is
# present afterwards can only have been written by this run.
gone "03 no longer writes the ifup@eth0 stop override" \
     "$NAS/state/cubox-1/etc/systemd/system/ifup@eth0.service.d/override.conf"
gone "03 no longer writes the networking stop override" \
     "$NAS/state/cubox-1/etc/systemd/system/networking.service.d/override.conf"
# …and it must not CLAIM to, either. The `echo "writing …"` line that announced
# this outlived the write by however long it took someone to read it, which is
# item 91/92's shape for the third time in this change alone: a stale claim is
# not a smaller version of the thing it describes, it is a separate defect.
if [ "$(run03 2>&1 | grep -c 'ifup@eth0 / networking stop overrides')" = "0" ]; then
    ok "03 no longer ANNOUNCES writing them either"
else
    bad "REGRESSION: 03 still announces writing the item-27 overrides"
fi

echo "== identity and worker state survive the re-run =="
has "the skip list survived" "$NAS/state/cubox-1/transcode/skiplist" "worker ledger"
has "the hostname survived"  "$NAS/state/cubox-1/etc/hostname" "cubox-1"

echo "== a preserve that FAILS aborts, and does not touch the export =="
# The section above this one proves the preserve WORKS. This proves the opposite
# half: that a preserve which CANNOT work stops the script rather than proceeding,
# which is the defect #81 repaired and which nothing tested until 2026-10-06.
#
# The block used to be three `cp ... 2>/dev/null || true`s sitting under an
# unconditional "preserving existing SSH host keys, transcode worker state and
# fstab" line, with the confirmations inside each restore branch's own
# `[ -d "$PRESERVE/..." ]` test. So a failed copy printed the announcement and
# then said NOTHING, and the `rm -rf` below went ahead anyway. The loss is
# scheduled rather than immediate: the box keeps running and the host keys, the
# mounts and the worker ledger vanish at the NEXT REBOOT. A guard that cannot
# report its own failure is item 80's shape, and this is the case that would have
# caught it.
#
# THE FAILURE IS INJECTED THROUGH cp ITSELF rather than by chmod'ing the source,
# so the case behaves the same whatever uid the suite runs as -- a `chmod 000`
# source is a no-op for root, which would make the test pass by not testing.
# The stub fails ONLY for the ssh path, so the other two copies still succeed and
# the case stays a test of the ssh branch specifically.
seed_export
cat > "$BIN/cp" <<'CPSTUB'
#!/bin/bash
for a in "$@"; do
    case "$a" in */etc/ssh) echo "cp: injected failure for the test" >&2; exit 1 ;; esac
done
exec /bin/cp "$@"
CPSTUB
chmod +x "$BIN/cp"
out="$(run03 2>&1)"; rc=$?
rm -f "$BIN/cp"
chk "03 exits non-zero"            "1" "$rc"
says "$out" "Refusing to continue" "03 says it refused rather than proceeding"
says "$out" "could not preserve"   "and it names what it could not preserve"
# THE DISCRIMINATOR IS THE HOST KEY, not the hostname. 03 recreates the whole tree
# on the way through, so "the export still exists" is true on BOTH branches and
# proves nothing -- it passed under the mutation, which is how that was noticed.
# The ssh host key is different: seed_export plants `stored-key`, 03 GENERATES a
# new one when the preserve did not deliver it, and on the abort path it is never
# touched at all. So `stored-key` surviving is evidence the rm -rf did not run.
has "the stored host key is UNTOUCHED (the rm -rf never ran)" \
    "$NAS/state/cubox-1/etc/ssh/ssh_host_ed25519_key" "stored-key"

# The control for the case above: identical fixture, no injected failure, so the
# script must succeed. Without it, a run that aborts for an unrelated reason --
# a syntax error, a missing stub -- would look like the guard working. This is
# the same run the "survive the re-run" section makes, repeated here so the pair
# sits together and a future reader can see both branches of the same input.
seed_export
out="$(run03 2>&1)"; rc=$?
chk "CONTROL: the same run without the injected failure succeeds" "0" "$rc"
has  "and it did recreate the export" "$NAS/state/cubox-1/etc/hostname" "cubox-1"

echo "== cubox-state: the T1/T2/T3 split under /etc/systemd/system =="
# WHY THIS RUNS HERE. save_systemd() DELETES, and on a box it is unreachable
# without a real mountpoint at /mnt/state -- the script exits before it gets
# there. So the function is driven directly against fixture trees, which is what
# the BASH_SOURCE guard at the bottom of cubox-state exists for. A deletion loop
# that only ever runs in production is items 80/84's shape.
#
# THE FIXTURE IS BUILT IN THE PRE-FIX STATE ON PURPOSE: every T1 and T2 path is
# already sitting in the export, which is exactly what a promoted box looks like.
# A fixture seeded from a clean export would pass against a no-op, because the
# save would have nothing to delete and nothing to re-add.
SETC="$ROOT/etc"          # stands in for the live /etc
SSTATE="$ROOT/state"      # stands in for /mnt/state
SLIST="$ROOT/etc.list"    # T1's inventory of what the image owns

there()  { if [ -e "$2" ] || [ -L "$2" ]; then ok "$1"; else bad "$1: $2 is missing"; fi; }
islink() { if [ -L "$2" ]; then ok "$1"; else bad "$1: $2 is not a symlink"; fi; }

drive_save() {
    CUBOX_STATE_SRC="$REPO/configs/state/cubox-state" \
    CUBOX_STATE_DIR="$SSTATE" CUBOX_ETC_DIR="$SETC" CUBOX_T1_ETC_LIST="$SLIST" \
    bash -c 'set -euo pipefail; source "$CUBOX_STATE_SRC"; save_systemd' 2>&1
}

# Build the live /etc, then promote ALL of it into the export exactly as the old
# recursive rsync did.
seed_split() {
    rm -rf "$SETC" "$SSTATE" "$SLIST"
    mkdir -p "$SETC/systemd/system/multi-user.target.wants" \
             "$SETC/systemd/system/cubox-state-save.service.d" \
             "$SETC/systemd/system/hand-made.service.d"
    # --- T1: the image's own content -----------------------------------
    echo u > "$SETC/systemd/system/cubox-state-save.timer"
    echo d > "$SETC/systemd/system/cubox-state-save.service.d/transcode-start.conf"
    ln -sf /dev/null "$SETC/systemd/system/apt-daily.timer"          # a baked mask
    ln -sf ../cubox-transcode.service \
        "$SETC/systemd/system/multi-user.target.wants/cubox-transcode.service"
    # --- T2: what the shared layer delivers ----------------------------
    echo a > "$SETC/systemd/system/cubox-shared-apply.service"
    # --- T3: what the BOX made, and the only thing that may be saved ---
    echo h > "$SETC/systemd/system/hand-made.service"
    echo o > "$SETC/systemd/system/hand-made.service.d/override.conf"
    ln -sf ../hand-made.service \
        "$SETC/systemd/system/multi-user.target.wants/hand-made.service"

    # T1's inventory -- paths relative to /etc, as the hook writes them.
    printf '%s\n' \
        'systemd/system/cubox-state-save.timer' \
        'systemd/system/cubox-state-save.service.d/transcode-start.conf' \
        'systemd/system/apt-daily.timer' \
        'systemd/system/multi-user.target.wants' \
        'systemd/system/multi-user.target.wants/cubox-transcode.service' \
        > "$SLIST"

    # The promoted export, plus T2's ownership record.
    mkdir -p "$SSTATE/fleet" "$SSTATE/etc/systemd/system"
    echo 'etc/systemd/system/cubox-shared-apply.service' > "$SSTATE/fleet/applied.files"
    ( cd "$SETC" && rsync -a --no-owner --no-group systemd "$SSTATE/etc/" )
}

seed_split
out=$(drive_save); rc=$?
chk "the split runs" 0 "$rc"

# The T1 paths, one per SHAPE the old rsync promoted: a regular file, a drop-in,
# a mask symlink, and a wants symlink. All four must go, and a fix that handled
# only regular files would pass on the first and fail on the last two.
gone "T1 regular unit is out of the export" \
     "$SSTATE/etc/systemd/system/cubox-state-save.timer"
gone "T1 drop-in is out of the export" \
     "$SSTATE/etc/systemd/system/cubox-state-save.service.d/transcode-start.conf"
gone "T1 MASK symlink is out of the export" \
     "$SSTATE/etc/systemd/system/apt-daily.timer"
gone "T1 wants symlink is out of the export" \
     "$SSTATE/etc/systemd/system/multi-user.target.wants/cubox-transcode.service"
gone "T2-delivered path is out of the export" \
     "$SSTATE/etc/systemd/system/cubox-shared-apply.service"

there "a T3 unit IS saved"        "$SSTATE/etc/systemd/system/hand-made.service"
there "a T3 drop-in IS saved"     "$SSTATE/etc/systemd/system/hand-made.service.d/override.conf"
there "a T3 wants symlink IS saved" \
      "$SSTATE/etc/systemd/system/multi-user.target.wants/hand-made.service"
islink "…and as a SYMLINK, not a copy of its target" \
      "$SSTATE/etc/systemd/system/multi-user.target.wants/hand-made.service"
says "$out" "de-promoted" "it says how much it de-promoted"

# The image-owned wants DIRECTORY legitimately survives: it is T1, but a T3
# symlink lives inside it, and a directory carries no content to shadow with.
# Asserted so that a future tightening of the rule does not delete a box's own
# enable links along with the image's.
there "the shared wants DIR remains, holding the T3 link" \
      "$SSTATE/etc/systemd/system/multi-user.target.wants"

# THE SECOND RUN IS THE ONE THAT CATCHES `cp -a`. cp -a onto a destination
# directory that already exists copies the source INTO it, producing
# hand-made.service.d/hand-made.service.d -- and that only happens once the
# directory is already there, i.e. on the second save. A single-run test calls it
# green, which is why this drives it twice.
drive_save >/dev/null 2>&1
gone "no nested copy after a second save" \
     "$SSTATE/etc/systemd/system/hand-made.service.d/hand-made.service.d"
there "…and the drop-in is still correct" \
      "$SSTATE/etc/systemd/system/hand-made.service.d/override.conf"

echo
echo "== B02: 02's boot-artifact backup =="
# The three in-place cp's in 02's setup mode overwrite zImage/initrd/dtb with no
# backup, so a rootfs rollback would pair nfsroot.old with a newer kernel than it
# was built against. The block these cases grade is EXTRACTED from 02 rather than
# retyped (item 84: a verification that re-types the code it checks agrees with
# any bug in that code).
#
# Two arms, and they fail in opposite directions on purpose. Arm 1 goes red if
# the `-e "$BOOTBACKUP"` guard is dropped (an existing backup gets clobbered).
# Arm 2 goes red if the capture is dropped (a fresh tree never gets one). A
# single arm would be green against the other arm's bug.
B02SRC="${B02:-$REPO/scripts/02-prepare-pxe.sh}"
BODY="$(awk '/boot-artifact backup \(docs\/11/{f=1} f{print} f&&/^    fi$/{exit}' "$B02SRC")"

# Vacuity guard (items 45/56): if the anchors drift, BODY is empty and every
# case below would pass against nothing at all. That is the failure mode this
# line exists to convert into a red.
case "$BODY" in
    *'BOOTBACKUP='*) ok "the block was extracted from 02 (not empty)" ;;
    *) bad "B02 extraction found no BOOTBACKUP assignment -- anchors have drifted" ;;
esac
case "$BODY" in
    *'cp -a "$TFTP_ROOT/$bf"'*) ok "…and it is the capture arm, not a stub" ;;
    *) bad "B02 extraction is missing the capture line" ;;
esac

run_b02() {   # run the extracted block with a fixture TFTP_ROOT
    ( PATH="$BIN:$PATH" TFTP_ROOT="$1" DTB="$1/imx6q-cubox-i.dtb" \
      bash -c "$BODY" ) 2>&1
}

# --- arm 1: an existing backup is NOT overwritten ---------------------------
rm -rf "$ROOT/b02"; mkdir -p "$ROOT/b02/tftp" "$ROOT/b02/cubpxe-boot-backup"
echo "NEW-KERNEL"   > "$ROOT/b02/tftp/zImage"
echo "ORIGINAL-KERNEL" > "$ROOT/b02/cubpxe-boot-backup/zImage"
out="$(run_b02 "$ROOT/b02/tftp")"
chk "arm 1: the saved kernel is untouched" "ORIGINAL-KERNEL" \
    "$(cat "$ROOT/b02/cubpxe-boot-backup/zImage")"
gone "arm 1: nothing was added to the existing backup" \
     "$ROOT/b02/cubpxe-boot-backup/initrd.img"
says "$out" "NOT overwritten" "arm 1: and it says it skipped the backup"

# --- arm 2 (CONTROL): a fresh tree MUST capture all three --------------------
rm -rf "$ROOT/b02"; mkdir -p "$ROOT/b02/tftp"
for bf in zImage initrd.img imx6q-cubox-i.dtb; do echo "boot-$bf" > "$ROOT/b02/tftp/$bf"; done
out="$(run_b02 "$ROOT/b02/tftp")"
for bf in zImage initrd.img imx6q-cubox-i.dtb; do
    chk "arm 2: $bf was captured, byte for byte" \
        "$(cat "$ROOT/b02/tftp/$bf")" "$(cat "$ROOT/b02/cubpxe-boot-backup/$bf" 2>/dev/null)"
done

# --- arm 3: an EMPTY tftp root leaves no marker ------------------------------
# The marker must not be created where there was nothing to save, or the next
# run -- the one really about to overwrite a previous boot set -- would skip the
# capture for good.
rm -rf "$ROOT/b02"; mkdir -p "$ROOT/b02/tftp"
out="$(run_b02 "$ROOT/b02/tftp")"
gone "arm 3: no empty backup marker was left behind" "$ROOT/b02/cubpxe-boot-backup"

echo
echo "Summary: $PASS passed, $FAIL failed"
rm -rf "$ROOT"
[ "$FAIL" -eq 0 ]

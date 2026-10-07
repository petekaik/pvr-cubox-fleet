#!/bin/bash
# 03-build-state.sh
# Create or refresh the per-device state export for one CuBox.
#
# Usage: ./scripts/03-build-state.sh <cubox-id> <ip-address> [--force]
#
#   ./scripts/03-build-state.sh cubox-1 192.0.2.66
#
# The shared rootfs is exported read-only and every writable path on the device
# is tmpfs, so a device cannot configure itself durably at runtime. Per-device
# identity and the transcode worker's state therefore live in a per-device NFS
# export:
#
#   <BACKUP_CUBOX_DIR>/state/<cubox-id>/
#
# mounted read-write at /mnt/state by the initramfs hook and restored at boot by
# cubox-state-restore.service. See configs/state/cubox-state.
#
# Re-running this replaces the device's configuration but PRESERVES transcode/
# (the worker's strike ledger, per-device config, claim files and logs) and the
# SSH host keys, unless --force is given. It used to preserve var/lib/jellyfin
# as well; that went with the Jellyfin server on 2026-09-25.
#
# This script only WRITES THE EXPORT. It does not touch the running box, and it
# cannot: the box reads the export at boot. So a run of this is followed by either
# a restore on the device (configs/state/cubox-state restore, idempotent) or a
# reboot. Re-running it against a box that is currently UP silently invalidates
# that box's /mnt/state mount -- every failure of which is silent, including
# disabling every cubox-state unit, because they are gated on
# ConditionPathIsMountPoint and a false condition is not a failure. See CLAUDE.md
# item 3; the box-side fix is a reboot or a mount cycle.
#
# WHAT THIS SCRIPT DELIVERS NOW: per-device state, and only per-device state.
# In the fleet's layering (T0 SD / T1 image / T2 shared dynamic / T3 per-device)
# this is the T3 tool. Its contents are things that are DIFFERENT ON EACH BOX or
# are written BY a box: identity, ssh host keys, /etc/fstab, the transcode
# worker's own config and its ledger/skip-list/log state.
#
# It used to deliver the transcode worker as well -- worker.sh, transcode-ctl,
# config.default, the unit, the activation drop-in and the wants symlink -- and
# that is why this header used to say the worker was "re-delivered from this
# export at EVERY boot". It is not any more, and the reason is the two-writers
# defect that made the image and the NAS disagree about the same file: the state
# tree is rsynced over /etc at boot, so a copy here was the authority and an
# image-side fix could appear not to take effect. Measured on this fleet as two
# paths holding byte-identical copies of one fact.
#
# Those paths are now ABSENT from any export this script rebuilds, not merely
# not re-uploaded -- docs/08-forensic-lessons.md item 69 for why "stopped
# delivering" is not "is no longer present". What guarantees the absence is the
# unconditional `rm -rf "$STATE_DIR"` and the rebuild that follows it, NOT a
# removal pass; see the note beside that line, because a removal pass was written
# there first and could never execute.
#
# Everything under /etc arrives on the box as tmpfs (the boot hook seeds /etc
# from a cpio archive, item 24), so what this script writes is re-delivered at
# every boot -- which is why a per-device change means editing the export and
# re-running this, not editing the box.
#
# Environment overrides: BACKUP_IP, BACKUP_USER, BACKUP_CUBOX_DIR, SHARED_EXPORT,
# CUBOX_1_IP, CUBOX_2_IP. (STORAGE_IP and RECORDINGS_PATH were listed here until
# 2026-10-07; this script stopped writing an fstab long ago -- see the NOTE below
# -- and has read neither since.)

set -euo pipefail

CUBOX_ID="${1:-}"
CUBOX_IP="${2:-}"
FORCE="${3:-}"

# Scanned across every argument rather than taken from a fourth position, so it
# composes with --force in either order. FORCE stays at $3 because the remote
# heredoc's positional contract is load-bearing (see the ${4:-} note below).
ADD_SHARED_MOUNT=""
for _arg in "$@"; do
    case "$_arg" in
        --add-shared-mount) ADD_SHARED_MOUNT=1 ;;
    esac
done

if [[ -z "$CUBOX_ID" || -z "$CUBOX_IP" ]]; then
    cat >&2 <<EOF
Usage: $0 <cubox-id> <ip-address> [--force] [--add-shared-mount]

  cubox-id    e.g. cubox-1
  ip-address  e.g. 192.0.2.66

  --force     also discard the stored transcode worker state and SSH keys

  --add-shared-mount
              append the /mnt/shared line to this export's /etc/fstab if it is
              absent. Per-device fstab is the ONE mount the shared image cannot
              deliver -- the export's whole-file copy wins every boot -- so a
              box that has already saved an fstab needs it added here. It is
              never created by this script, only appended to, and only when the
              line is genuinely missing. Append it to the box's LIVE /etc/fstab
              as well: this copy alone can be overwritten at shutdown by the
              save that snapshots the live file. See the block above SHARED_LINE.
EOF
    exit 1
fi

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
#
# Loaded ABOVE the address check below, which reads two of them. Until 2026-10-07
# that check was a regex naming the addresses literally, which is the shape a
# string scrubber walks straight past -- the dots are escaped, so a search for
# the plain address finds nothing and the check looks already-clean.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER      "the SSH user on the NASes"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require SHARED_EXPORT    "the T2 shared layer's NFS source"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"

# A WARNING and not a gate: CUBOX_IP is the one address this script is GIVEN on
# the command line rather than reading, so the check can only ever be advice.
#
# Compared against the .env pair rather than a regex, so the advice and the
# fleet-role table cannot drift apart -- the two used to be hand-synced copies of
# the same fact, one of them in a form no search would find.
if [[ "$CUBOX_IP" != "$CUBOX_1_IP" && "$CUBOX_IP" != "$CUBOX_2_IP" ]]; then
    echo "WARNING: $CUBOX_IP is not one of the reserved CuBox addresses" >&2
    echo "($CUBOX_1_IP cubox-1, $CUBOX_2_IP cubox-2). Continuing anyway." >&2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TRANSCODE_SRC="$REPO_DIR/configs/transcode"
STATE_PATH="$BACKUP_CUBOX_DIR/state/$CUBOX_ID"

# THIS SCRIPT NO LONGER DELIVERS THE TRANSCODE WORKER. It used to: worker.sh,
# transcode-ctl, config.default, the unit, the activation drop-in and the
# multi-user.target.wants symlink all arrived here and were rsynced over /etc at
# boot. That made the state export the authority on the worker, and it is why an
# image-side worker fix could appear not to take effect -- measured on this fleet
# as two paths holding byte-identical copies of one fact, with the NAS's copy
# silently winning every boot.
#
# The worker is now T1 (baked into the image, which is what puts it in systemd's
# initial dependency graph) and is on its way to T2 (the shared dynamic layer,
# where a change needs no rebuild). Both are delivered by machinery that has one
# writer, and neither is this script.
#
# What this script still owns is the PER-DEVICE config seed, and only that. The
# files below are read from the same checked-in configs/transcode/ as the image
# build reads, so the preflight asserts what the SEED needs rather than what this
# script ships.
#
# Item 7's rule still governs: one home per definition. The worker is ~900 lines
# with a `$` on most of them, and a copy here would be worse than any of this.
# One file, so no loop -- shellcheck SC2043 is right that a one-item `for` is a
# glob in disguise, and a list here would invite the next person to add a name to
# it and assume that was all the seed needed. Note this file is NOT uploaded by
# this script any more; it is read to prove the template exists, because the
# image carries it and a box whose state export failed to mount reads it there.
if [ ! -s "$TRANSCODE_SRC/config.default" ]; then
    echo "ERROR: missing or empty $TRANSCODE_SRC/config.default" >&2
    echo "  The per-device transcode config is seeded from this checked-in file," >&2
    echo "  and the image carries it as the template a box with no state export" >&2
    echo "  reads. A zero-byte file leaves the worker with a config it cannot" >&2
    echo "  read -- see docs/08-forensic-lessons.md item 6." >&2
    exit 1
fi

# THE RETIRED PATHS ARE REMOVED BY THE REBUILD, NOT BY A REMOVAL STEP -- and the
# difference matters, because a removal step was written here first and it was
# dead code that reported success.
#
# The four paths the Phase A delivery used to leave in the export are
# etc/cubox-transcode/, the cubox-transcode.service unit, the
# cubox-state-save.service.d/transcode-start.conf drop-in, and the
# multi-user.target.wants symlink. "Stop delivering" is not "is not present"
# (item 69), so each has to be genuinely gone: restore_etc() rsyncs this tree over
# /etc at every boot, so a leftover would overwrite the image's worker and the
# migration would appear done while the box ran whatever the NAS was holding.
#
# The guarantee is the `rm -rf "$STATE_DIR"` below, which is UNCONDITIONAL and
# runs before the tree is rebuilt from nothing. It cannot fail to remove them
# because it removes everything.
#
# A separate removal block used to run afterwards -- iterate the four paths,
# `rm -rf` each, count them, then verify their absence and refuse if any
# survived. It was written to be careful and it was unreachable: by the time it
# ran, the `rm -rf` had already wiped the directory, so the loop body executed
# zero times, the count printed "0 retired path(s) removed", and its verification
# could not fail. A test that planted those four paths and asserted they were
# gone PASSED against it, because the wipe removed them -- the test could not
# distinguish the mechanism it named from the one that was doing the work.
#
# So the invariant to hold is not "something removes them" but "nothing creates
# them", and that is asserted where it can fail: the mkdir block below omits both
# directories (an empty etc/cubox-transcode/ would still SAY the worker is
# delivered from here), and scripts/test-worker.sh asserts the negatives -- that
# this script creates none of the four -- while scripts/test-state-build.sh
# proves the wipe is TOTAL rather than targeted, by planting both a retired path
# and an unrelated file and requiring both to be gone.

echo "==> Building state for $CUBOX_ID ($CUBOX_IP)"
echo "    Backup-NAS: $BACKUP_USER@$BACKUP_IP:$STATE_PATH"

ssh "$BACKUP_USER@$BACKUP_IP" bash -s -- \
    "$BACKUP_CUBOX_DIR" "$CUBOX_ID" "$CUBOX_IP" "$FORCE" <<'REMOTE'
set -euo pipefail

# ${4:-} rather than $4: without --force the caller passes an EMPTY fourth
# argument, and ssh flattens its remote command into a single string -- so the
# trailing empty argument disappears in transit and the remote bash, running
# under set -u, aborts with "$4: unbound variable". The failure is in the
# default path, not the --force path.
BACKUP_CUBOX_DIR="$1"; CUBOX_ID="$2"; CUBOX_IP="$3"; FORCE="${4:-}"

STATE_DIR="$BACKUP_CUBOX_DIR/state/$CUBOX_ID"

echo "  state dir: $STATE_DIR"

# Preserve the SSH host keys and the transcode worker's own state across re-runs.
#
# The host keys are cheap to regenerate but worse to lose quietly: a regenerated
# key makes every ssh client warn about a changed host, and a warning that
# appears on every run is one you learn to walk past. This block also has to run
# BEFORE the `rm -rf "$STATE_DIR"` below, which is why it exists at all -- an
# earlier revision tested for the keys *after* that line, so the test was always
# true and the "keeping existing SSH host keys" branch was dead code that could
# never run.
#
# The Jellyfin library database and its config were preserved here too until
# 2026-09-25, as two halves of one fact. They went with the server; the pairing
# note is preserved further down, next to the branch that was its third bug.
PRESERVE=""
if [ "$FORCE" != "--force" ] && { [ -d "$STATE_DIR/etc/ssh" ] || [ -d "$STATE_DIR/transcode" ] || [ -e "$STATE_DIR/etc/fstab" ]; }; then
    # QTS ships BusyBox mktemp, which requires an explicit XXXXXX template and
    # fails outright without one.
    PRESERVE=$(mktemp -d /tmp/cubpxe-state.XXXXXX)
    # Each copy below is CHECKED, and a failure ABORTS before the `rm -rf` further
    # down rather than being swallowed. This block used to be three
    # `cp ... 2>/dev/null || true`s sitting under an unconditional "preserving
    # existing SSH host keys, transcode worker state and fstab" line -- so a copy
    # that failed printed the announcement and then said nothing else, because the
    # confirmations live inside the restore branches' own `[ -d "$PRESERVE/..." ]`
    # tests, and the `rm -rf` went ahead regardless.
    #
    # The loss is SCHEDULED rather than immediate: the box keeps running, and the
    # mounts, host keys and worker state vanish at the NEXT REBOOT. That is the
    # failure the comment below describes in as many words, guarded until now by
    # code that could not report its own failure.
    preserve_failed() {
        echo "ERROR: could not preserve $1 into $PRESERVE." >&2
        echo "       Refusing to continue: the rm -rf below is the last word on" >&2
        echo "       $STATE_DIR, and the loss would not appear until the next reboot." >&2
        echo "       Nothing has been changed. Re-run with --force to discard it on purpose." >&2
        exit 1
    }
    echo "  preserving existing per-device state"
    if [ -d "$STATE_DIR/etc/ssh" ]; then
        cp -a "$STATE_DIR/etc/ssh" "$PRESERVE/" || preserve_failed "etc/ssh"
    fi
    # /etc/fstab is delivered by the state export so that a mount-point change is
    # an edit plus a reboot rather than a rootfs rebuild (see save_etc() in
    # configs/state/cubox-state). It needs preserving for the reason stated three
    # paragraphs down about the worker config: the `rm -rf` below is the last word
    # on this directory, so without this branch a re-run of this script silently
    # reverts every mount the operator has added to the baked image defaults --
    # and it reverts them at the NEXT REBOOT, so the box keeps working while the
    # change is already scheduled to vanish.
    if [ -e "$STATE_DIR/etc/fstab" ]; then
        cp -a "$STATE_DIR/etc/fstab" "$PRESERVE/" || preserve_failed "etc/fstab"
    fi
    # The transcode worker's durable state: the per-device config, the skip list,
    # and the pass logs. Without this the `rm -rf` below is the last word and a
    # re-run of this script silently resets every file's retry budget and reverts
    # the operator's config -- while the box keeps running and reports nothing.
    # It also holds claim-<host>.txt, which scripts/11-transcode-verify.sh unions
    # against the source listing to detect a shard GAP.
    if [ -d "$STATE_DIR/transcode" ]; then
        cp -a "$STATE_DIR/transcode" "$PRESERVE/" || preserve_failed "transcode"
    fi
fi

rm -rf "$STATE_DIR"
# etc/cubox-transcode and etc/systemd/system/cubox-state-save.service.d were
# created here until this script stopped delivering the worker. They are
# deliberately absent now: creating them would mean the export's SHAPE still
# claims the worker is delivered from here, and the removal block below exists
# precisely to make that untrue. An empty directory is not a harmless leftover --
# it is the difference between "this box gets its worker from the image" and
# "this box used to", and the next person reading the tree cannot tell which.
#
# The multi-user.target.wants directory STAYS: it is where a per-device wants
# symlink would go if one were ever needed, and it is empty on a correct export.
# The ifup@eth0.service.d and networking.service.d directories are no longer
# created here, and neither are their override.conf files (the `cat >` blocks
# that lived further down are gone with them). Those two paths are T1: the image
# bakes them AND the boot hook rewrites them into the seeded /etc on every boot,
# so a copy here was a third writer of one fact -- and by 2026-10-04 the three
# had drifted, with the export's comments no longer matching the image's.
#
# Verified before removing rather than assumed: the deployed nfsroot carries both
# directories, and the seed archive contains them (`grep -c` on etc.cubox). The
# comment that used to justify the copy here said the durable home "lands with the
# next rootfs rebuild" -- that rebuild happened, so the sentence was stale, which
# is item 91/92's lesson for the third time this week.
mkdir -p "$STATE_DIR"/etc/{network,ssh} \
         "$STATE_DIR"/transcode \
         "$STATE_DIR"/etc/systemd/system/multi-user.target.wants

if [ -n "$PRESERVE" ]; then
    if [ -d "$PRESERVE/ssh" ]; then
        cp -a "$PRESERVE/ssh/." "$STATE_DIR/etc/ssh/"
        echo "  SSH host keys preserved"
    fi

    # Transcode worker state, consumed HERE for the same reason the Jellyfin
    # config used to be: the `rm -rf` above is the last word on that directory,
    # so a consume placed further down would read a path that no longer exists,
    # take its else-branch every time, and look exactly like a branch that works.
    if [ -d "$PRESERVE/transcode" ]; then
        cp -a "$PRESERVE/transcode/." "$STATE_DIR/transcode/"
        echo "  transcode worker state preserved (config, skip list, logs)"
    fi

    # /etc/fstab, consumed here for that same reason. The mkdir block above does
    # not create an fstab and nothing below writes one, so this file exists in the
    # export ONLY because a box saved it -- which means it is the operator's copy
    # and the image's baked version is the fallback, not the authority.
    if [ -e "$PRESERVE/fstab" ]; then
        cp -a "$PRESERVE/fstab" "$STATE_DIR/etc/fstab"
        echo "  /etc/fstab preserved (mount edits survive a re-run of this script)"
    fi

    # THE JELLYFIN CONFIG CONSUME BLOCK LIVED HERE. It was retired on 2026-09-25
    # with the server, but what it taught outlives it, so it is recorded rather
    # than deleted.
    #
    # The copy had to happen HERE, in the block that consumes $PRESERVE, because
    # the `rm -rf` above is the last word on that directory. An earlier revision
    # did it ~250 lines further down, at the point that writes system.xml -- by
    # which time the staged copy had already been deleted. The test there was
    # therefore always false, every re-run took the fresh-config branch, and the
    # script handed a configured box a freshly written "wizard not completed",
    # which is exactly the bug the preservation had been added to fix. It looked
    # like it worked because the box it was tested on had a library and re-ran
    # the wizard anyway.
    #
    # That was the THIRD instance of one shape in this script: a branch that can
    # never be taken reads exactly like a branch that always works. The
    # SSH-host-key test above was the first (it ran after the rm -rf); a BusyBox
    # `grep -o` was the second -- QTS's grep has no -o
    # (docs/08-forensic-lessons.md item 8), which is why every wizard-flag read in
    # this repo used parameter expansion instead. All three were found by asking
    # what the code does on its SECOND run rather than its first. Ask that of any
    # preservation block you add here.
    #
    # The other half of the lesson: /etc/jellyfin/system.xml and
    # /var/lib/jellyfin were two halves of ONE fact. Preserving the library while
    # regenerating the config is what let a re-run tell a configured box it had
    # never been configured. Whatever pairing replaces it -- today, the
    # /etc/cubox-transcode config and the transcode/ directory -- must be
    # preserved together or not at all.
    rm -rf "$PRESERVE"
fi

echo "  writing hostname / hosts"
printf '%s\n' "$CUBOX_ID" > "$STATE_DIR/etc/hostname"
cat > "$STATE_DIR/etc/hosts" <<EOF
127.0.0.1   localhost
127.0.1.1   $CUBOX_ID
::1         localhost ip6-localhost ip6-loopback
ff02::1     ip6-allnodes
ff02::2     ip6-allrouters
EOF

echo "  writing network config"
# There is deliberately NO eth0 stanza here, and that absence is load-bearing.
# docs/08-forensic-lessons.md items 21 and 27. ifupdown reads this file at RUNTIME, so this is the
# one fix for the shutdown hang that needs no daemon-reload and no rootfs
# rebuild -- see the drop-ins below for why that matters.
#
# The address, netmask, gateway and DNS all arrive on the KERNEL COMMAND LINE:
# boot.scr sets
#   ip=<addr>:<server>:<gw>:<mask>::eth0:off:<dns>
# and the initramfs applies it before it switches into the root, so by the time
# systemd starts, the address is already on the interface. ifupdown has nothing
# to do for eth0 in either direction, and every stanza form gets that wrong:
#
#   `static`  duplicates the cmdline address, so `ifup eth0` fails with
#             RTNETLINK answers: File exists, and because ifup@.service is
#             ExecStart=/bin/sh -ec 'ifup --allow=hotplug %I; ifquery --state %I'
#             the ifquery after it fails too and the unit lands in `failed`.
#   `manual`  is harmless at boot but puts eth0 in /run/network/ifstate, and
#             that is the entry `ifdown -a` walks at shutdown -- which flushes
#             the address carrying the NFS root and hangs the box (item 27).
#
# What an absent stanza does instead, all measured on cubox-1 2026-09-18:
#
#   ifquery --allow hotplug -l eth0            -> empty
#     This is the gate at the top of net_ifup() in udev's ifupdown-hotplug:
#         TARGET_IFACE=$(ifquery --allow hotplug -l "$INTERFACE" || true)
#         [ -z "$TARGET_IFACE" ] && exit 0
#     so with no stanza the helper exits BEFORE starting the unit. This is what
#     reverses item 21's "with no stanza at all gives Unknown interface eth0" --
#     that message needs the unit to run, and the unit never starts. Nothing
#     fails, and eth0 never reaches ifstate in the first place.
#   ifdown eth0 --no-act                       -> ignoring unknown interface
#   ifdown -a --read-environment --exclude=lo  -> ignoring unknown interface
#     (both rc=0, and ZERO `ip -4 addr flush dev eth0` lines)
#   the same with ifstate emptied, as at a fresh boot -> nothing to do, rc=0
#
# The drop-ins below are kept as defence in depth: they hold even if a stanza is
# ever added back for some other reason. But they need a reload to take effect
# and this file does not, so THIS is the fix that works on an already-booted box.
#
# Coupling to know about: cubox-state's save_etc rsyncs the live /etc/network
# back into this export on a 15-minute timer. So a hand-edit of the live file on
# a running box must match what is written here, or the next save reverts it.
#
# The address is NOT set here at all; it is used only for PublishedServerUrl in
# system.xml. Changing it here will not move the box -- that lives in boot.scr
# (scripts/04-flash-cubox.sh).
cat > "$STATE_DIR/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback
EOF

# NOTE: this script does not WRITE an /etc/fstab. The tmpfs mounts and the data
# automounts are identical on every CuBox and are baked into the shared rootfs by
# scripts/01-build-rootfs.sh; that baked copy is the default a first boot uses.
# What this script does is PRESERVE and re-deliver an existing /etc/fstab (see the
# preserve block near the top), which is what makes a mount-point change an edit
# plus a reboot. The "one boot too late" claim that used to sit here was wrong for
# the data mounts -- they are noauto automounts, so they are not part of
# local-fs.target, which is the target the restore runs after. Measured
# 2026-09-25; see the MEASURED note above save_etc() in configs/state/cubox-state.

# The ifup@eth0 / networking ExecStop= overrides used to be written right here.
# The REASONING below is kept in full, because the hook and provision-rootfs.sh
# now carry that fix and a future reader of either needs it -- and because the
# last line is the trap this script fell into: an override that is on disk but
# not reloaded does nothing, which is how item 27 was once misdiagnosed as fixed.
#
# docs/08-forensic-lessons.md item 27. TWO units call ifdown at shutdown and either one ends the
# boot in a hang, because / is NFS:
#
#   ifup@eth0.service   ExecStop=/sbin/ifdown eth0
#   networking.service  ExecStop=/sbin/ifdown -a --read-environment --exclude=lo
#
# Measured on cubox-1 with --no-act, what those actually run is
#
#   ifdown eth0   ip -4 addr flush dev eth0 ; ip link set dev eth0 down
#   ifdown -a     ip -4 addr flush dev eth0
#
# -- and the ADDRESS flush is the fatal part. Removing the address that carries
# the NFS root means every RPC afterwards blocks in D state forever, so PID1
# never reaches systemd-shutdown, the hardware watchdog is never armed, and the
# box hangs until it is power cycled or SysRq-B'd. Reproduced twice on cubox-1;
# the second time the override was already in place for ifup@eth0, and the stall
# simply moved to networking.service.
#
# `ifdown -a` including eth0 is the easy part to get wrong: --all walks the
# interfaces in /run/network/ifstate, NOT just the `auto` class, and
# ifup@eth0.service puts eth0 there at boot by running `ifup --allow=hotplug
# eth0`. The `manual` stanza above therefore does NOT exempt eth0 from -a.
#
# Emptying ExecStop is safe because ifupdown did not configure this interface:
# the address, netmask, gateway and DNS all arrive on the kernel command line
# (see the `manual` stanza above), so there is nothing for ifdown to undo
# legitimately. Stopping either unit becomes instantaneous, and ExecStopPost
# (which only touches /run/network/restart-hotplug) still runs.
#
# These drop-ins are DEFENCE IN DEPTH, not the primary fix. The primary fix is
# the absent eth0 stanza in /etc/network/interfaces above, which makes both
# callers skip eth0 without needing systemd to reload anything -- and they do
# need a reload: configs/state/cubox-state runs `systemctl daemon-reload` after
# its restore precisely because units restored from /mnt/state are otherwise
# cached and unread. On a box that has not yet picked that up, the drop-ins sit
# on disk doing nothing, which is exactly how item 27 was misdiagnosed as fixed
# once already.
#
# The ifup@eth0 / networking ExecStop= drop-ins were WRITTEN HERE and are not any
# more. They are T1: provision-rootfs.sh bakes them and the initramfs hook
# rewrites them into the seeded /etc at every boot, where the hook can derive the
# real interface name from /sys/class/net instead of baking the literal. A copy
# in this export made a third writer of one fact, and the copies had measurably
# drifted. See the mkdir note above.
#
# What is worth keeping from that block is the asymmetry it recorded, because the
# hook still depends on it: on a renamed box an `ifup@eth0.service` drop-in
# matches no unit and is INERT, while the hook's `ifup@<newname>.service` covers
# the interface that actually carries the NFS root. An unmatched drop-in costs
# nothing; a missing one is item 27's permanent hang.


# ---------------------------------------------------------------------------
# THE JELLYFIN SERVER CONFIG WAS WRITTEN HERE. Retired 2026-09-25 with the
# server itself -- see the note in configs/rootfs/provision-rootfs.sh.
#
# Four findings from that block are kept, because each cost real time to
# establish and each would be re-discovered the hard way if Jellyfin ever came
# back to these boxes. They are recorded rather than deleted:
#
#   1. encoding.xml DOES carry <EncoderPath>, and Jellyfin REWRITES THE FILE on
#      first start, dropping EncoderPath and EncoderProbePath while leaving
#      HardwareAccelerationType=v4l2m2m intact. The result is a server
#      configured for hardware acceleration and pointed at the stock
#      /usr/lib/jellyfin-ffmpeg/ffmpeg, which is built WITHOUT --enable-v4l2-m2m
#      -- so every transcode silently falls back to libx264 on a 1 GHz
#      Cortex-A9, while every surface check says acceleration is on. Measured on
#      cubox-1 2026-09-19 from the process cmdline. Pin the FFmpeg path where
#      Jellyfin cannot rewrite it: ExecStart= in a unit override.
#
#   2. IsStartupWizardCompleted=true is an ASSERTION, not a preference. Writing
#      it against an empty data directory makes Jellyfin take the upgrade path
#      and die with 'no such table: ActivityLog' -- on every boot, forever,
#      because Restart=always turns it into a crash loop. /var/lib/jellyfin must
#      be tmpfs (Jellyfin refuses an NFS data directory), so the data directory
#      IS empty at every boot and only the state export can carry it. Hence:
#      system.xml and var/lib/jellyfin ship TOGETHER or not at all.
#
#   3. IF ANYTHING ON THIS FLEET EVER BURNS SUBTITLES, it needs a WRITABLE font
#      cache, and /var/cache is on the read-only NFS root -- fontconfig then logs
#      'No writable cache directories' and has no fonts to work from. The fix is
#      Environment="XDG_CACHE_HOME=<a writable tmpfs>", because fontconfig checks
#      XDG_CACHE_HOME before falling back to /var/cache/fontconfig.
#      CHECKED 2026-09-25: the transcode worker does NOT burn subtitles -- its
#      only filter is yadif=0:-1:0 -- so this is LATENT, not live. It becomes
#      live the day a subtitle filter is added to configs/transcode/worker.sh.
#
#   4. /etc/jellyfin and /var/lib/jellyfin are rsynced by the state restore with
#      --no-owner --no-group, so every file lands root:root 644 even though the
#      DIRECTORY itself is jellyfin's. A non-recursive chown cannot fix that.
#      Jellyfin rewrites migrations.xml during PRE-STARTUP migrations, so it
#      aborted with UnauthorizedAccessException before it could serve anything.
#      The lesson generalises to any service here whose config arrives by rsync:
#      it needs a recursive chown -- and note that `touch` in such a directory
#      reports SUCCESS, because directory-write and file-overwrite are different
#      questions and only the second is the one the service asks.
# ---------------------------------------------------------------------------

# Per-device SSH host keys, so the two CuBoxes are distinguishable in
# known_hosts. Only generated when absent, to avoid churning known_hosts.
if [ ! -f "$STATE_DIR/etc/ssh/ssh_host_ed25519_key" ]; then
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "  ERROR: ssh-keygen is not available on Backup-NAS." >&2
        echo "  It normally ships with QTS's OpenSSH. Without it the CuBoxes" >&2
        echo "  would regenerate a host key on every boot and every ssh client" >&2
        echo "  would warn about a changed key. Generate the keys elsewhere and" >&2
        echo "  place them in $STATE_DIR/etc/ssh/ by hand." >&2
        exit 1
    fi
    echo "  generating per-device SSH host keys"
    ssh-keygen -t ed25519 -f "$STATE_DIR/etc/ssh/ssh_host_ed25519_key" -N "" -q
    ssh-keygen -t rsa -b 3072 -f "$STATE_DIR/etc/ssh/ssh_host_rsa_key" -N "" -q
    chmod 600 "$STATE_DIR"/etc/ssh/ssh_host_*_key
    chmod 644 "$STATE_DIR"/etc/ssh/ssh_host_*.pub
else
    echo "  keeping existing SSH host keys"
fi

REMOTE

# ---------------------------------------------------------------------------
# Report the built tree
# ---------------------------------------------------------------------------
# The last thing that touches the export, and it only READS. It used to remove
# the retired Phase A paths and then verify their absence; both went, because the
# `rm -rf "$STATE_DIR"` above had already made them unreachable -- a removal loop
# that ran zero times, counted zero, and could not fail. See the note beside the
# `rm -rf` for what holds that invariant instead.
#
# It no longer reports the transcode config either: the Mac-side probe further
# down asks the same question of the same file and does it three-valued, so two
# reporters would have differed exactly where it matters (an unreachable NAS).
#
# BusyBox-only (item 8): `find`, `sed` and `du` in the QTS-safe forms already used
# elsewhere in this script.
echo
ssh "$BACKUP_USER@$BACKUP_IP" bash -s -- "$STATE_PATH" <<'REMOTE2'
set -euo pipefail
STATE_DIR="$1"

echo "  State tree:"
find "$STATE_DIR" -type f | sed "s|$STATE_DIR|    .|" | sort
echo
echo "  Size: $(du -sh "$STATE_DIR" | cut -f1)"
REMOTE2

# ---------------------------------------------------------------------------
# The /mnt/shared line: the one mount the image CANNOT deliver
# ---------------------------------------------------------------------------
# /etc/fstab is in the state export (see cubox-state's MEASURED note), and the
# delivered file is the WHOLE of /etc/fstab -- so once a box has saved one, the
# export is the authority and the image's baked copy is only the fallback a
# first boot uses. Adding a line to the image therefore changes NOTHING on a box
# that has already saved an fstab: no error, no warning, the mount simply never
# appears. That is trap A3 of the shared-layer migration, and it is why this
# block exists -- the fact that it has to be added here is invisible from the
# image side.
#
# The export is not the write target on its own, though, and the first spelling
# of this block said it was. The export's fstab is a SNAPSHOT OF THE BOX'S LIVE
# fstab: save_etc() copies /etc/fstab over the export unconditionally and
# cubox-state-save-shutdown.service runs on every reboot. What works is to make
# BOTH copies carry the line and then reboot --
#
#   1. on the BOX: append the line to the live /etc/fstab
#   2. here:       --add-shared-mount appends it to the export
#   3. reboot
#
# -- which covers both branches of a race you cannot win by picking one. If the
# shutdown save RUNS, it overwrites this file with the live fstab that step 1
# already fixed. If it does NOT -- `rm -rf "$STATE_DIR"` below frees the inodes
# the box has mounted, so the write fails ESTALE, and every cubox-state unit is
# gated on ConditionPathIsMountPoint=/mnt/state where a false condition is not a
# failure -- then step 2's copy is the one that survives. Whichever wins has the
# line, which is the only property that matters.
#
# SHARED_LINE is the image's line verbatim (provision-rootfs.sh's fstab heredoc):
# vers=3 (never 2 -- item 20), and deliberately NO x-systemd.automount, so no
# automount unit is created and remote-fs.target cannot be made to depend on the
# shared layer. A box whose NAS is unreachable must still boot.
#
# "$SHARED_EXPORT" and not a spelling of the same address: this string is only
# ever used for an exact-match test against what provision-rootfs.sh wrote, and
# while the two were written differently they agreed only because the values
# happened to. An operator who moved the export in .env would have had 03 report
# the line MISSING and offer to append a second, differently-sourced one to a
# boot-critical file. The mount options above are the other half of that match,
# so they must change with the heredoc or not at all.
SHARED_LINE="$SHARED_EXPORT /mnt/shared nfs vers=3,tcp,rw,soft,timeo=50,retrans=2,nolock,noauto 0 0"

# The line is shipped to the NAS as a single QUOTED argument. ssh flattens its
# remote command into one string and the remote shell re-splits it, so an
# unquoted `$SHARED_LINE` would arrive as its first word and the append would
# write a corrupt fstab line -- on a boot-critical file. Asserted rather than
# assumed: the quoting below is only safe while the line contains no single
# quote, and a future edit that adds one must fail here rather than on a box.
case "$SHARED_LINE" in
    *"'"*)
        echo "ERROR: SHARED_LINE contains a single quote, which breaks the" >&2
        echo "  quoting this script uses to pass it over ssh." >&2
        exit 1
        ;;
esac

# FOUR answers, not two. "the export has no fstab" (none), "the line is there"
# (present), "the line is not there" (missing) and "I could not ask" (the `||`
# arm) are four different situations with four different fixes, and the obvious
# two-answer spelling collapses at least two of them -- items 46/62/72.
FSTAB_ANSWER="$(ssh "$BACKUP_USER@$BACKUP_IP" bash -s -- \
    "$STATE_PATH/etc/fstab" "'$SHARED_LINE'" "${ADD_SHARED_MOUNT:-}" <<'REMOTE3'
set -euo pipefail
FSTAB="$1"; LINE="$2"; ADD="${3:-}"
if [ ! -e "$FSTAB" ]; then
    echo none
elif grep -qF "$LINE" "$FSTAB"; then
    echo present
elif [ -n "$ADD" ]; then
    # Appended only to a file a BOX has already written -- never created here.
    # Creating one would make this script a second writer of the whole file,
    # which is the defect the rest of this change removes.
    printf '%s\n' "$LINE" >> "$FSTAB"
    if grep -qF "$LINE" "$FSTAB"; then echo added; else echo add-failed; fi
else
    echo missing
fi
REMOTE3
)" || { echo "ERROR: could not ask the NAS about $CUBOX_ID's /etc/fstab." >&2
       echo "  Nothing is assumed: the export is left as it is." >&2
       exit 1; }

case "$FSTAB_ANSWER" in
    none)
        # Reached on a fresh device, and also after --force (which discards the
        # stored fstab along with everything else). The image's baked fstab is the
        # authority here, so there is nothing for --add-shared-mount to append to
        # -- and creating one would make this script a second writer of the whole
        # file. Whether the box then gets /mnt/shared depends on the IMAGE, which
        # is why this says where the line comes from rather than promising it.
        echo "  /etc/fstab: no export copy -- the image's baked fstab is the authority."
        echo "              This box gets /mnt/shared from the image, which carries the"
        echo "              line as of the shared-layer rebuild (provision-rootfs.sh)."
        echo "              Nothing to add here; --add-shared-mount only appends to an"
        echo "              fstab a box has already saved."
        ;;
    present)
        echo "  /etc/fstab: carries the /mnt/shared line (the image cannot deliver it)"
        ;;
    added)
        echo "  /etc/fstab: the /mnt/shared line was ADDED to this export."
        echo "              It reaches $CUBOX_ID on 'cubox-state restore', no reboot needed."
        echo "              A reboot alone may NOT deliver it -- the shutdown save"
        echo "              overwrites this file with the box's live fstab first -- so"
        echo "              append the line to the live /etc/fstab too before rebooting."
        ;;
    missing)
        # Deliberately a WARNING and not a failure. The line is not needed for the
        # box to work: cubox-shared-apply records shared-unavailable and exits 0,
        # and the worker runs from the image's T1 copy. Gating 03 on it would make
        # 03 fail for a reason that is not about the state export, and the hard
        # assertion belongs where the live mount can actually be observed --
        # 05-verify-boot.sh. Do not add a second gate here.
        echo "  WARNING: this export's /etc/fstab has NO /mnt/shared line, and the" >&2
        echo "  image cannot add it (the export's whole-file fstab wins every boot)." >&2
        echo "  $CUBOX_ID will boot without the shared layer until this line exists:" >&2
        echo >&2
        echo "      $SHARED_LINE" >&2
        echo >&2
        echo "  Add it with:  $0 $CUBOX_ID $CUBOX_IP --add-shared-mount" >&2
        echo "  ...and, if the box is to be REBOOTED, append the same line to its" >&2
        echo "  live /etc/fstab first: the shutdown save snapshots the live file over" >&2
        echo "  this one. Without a reboot, 'ssh $CUBOX_ID cubox-state restore'" >&2
        echo "  delivers it on its own." >&2
        ;;
    *)
        echo "ERROR: the NAS answered '$FSTAB_ANSWER' to the fstab question." >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Seed the per-device transcode config if the export has none
# ---------------------------------------------------------------------------
# ONLY when absent, so a re-run never clobbers values an operator tuned on the
# box. This is genuine T3 content: per-device by definition (a box's queue
# position, its capture buffers, its output root), which is why it is not in the
# image and never will be. The image carries the same file as a TEMPLATE at
# /etc/cubox-transcode/config.default, which is what a box whose state export
# failed to mount falls back to reading -- but the export's copy is the one an
# operator edits and the one the worker actually loads.
#
# THREE-VALUED, because "the export has no config" and "I could not ask the NAS"
# must not share a branch (items 46/62/72). The obvious spelling --
# `if ssh ... test -s ...; then keep; else seed; fi` -- collapses them: an
# unreachable NAS makes the test return non-zero, the else runs, the scp fails,
# and the operator is told the export had no config. It did not; nobody asked it.
#
# So the question is asked as a question with two ANSWERS, and a failure to ask is
# its own outcome. `|| die` is reachable only when ssh itself fails, because the
# remote command always exits 0 and prints one of the two words.
CFG_STATE="$(ssh "$BACKUP_USER@$BACKUP_IP" \
    "test -s '$STATE_PATH/transcode/config' && echo present || echo absent")" \
    || { echo "ERROR: could not ask the NAS whether a transcode config exists." >&2
         echo "  Nothing is assumed: the export is left as it is." >&2
         exit 1; }

case "$CFG_STATE" in
    present)
        echo "  transcode config: kept (an operator's values are never clobbered)"
        ;;
    absent)
        if scp -q "$TRANSCODE_SRC/config.default" \
                "$BACKUP_USER@$BACKUP_IP:$STATE_PATH/transcode/config"; then
            echo "  transcode config seeded from configs/transcode/config.default"
        else
            echo "ERROR: the export has no transcode config and seeding it failed." >&2
            echo "  The worker would run on its built-in defaults while the export" >&2
            echo "  looked complete. Re-run once the NAS is reachable." >&2
            exit 1
        fi
        ;;
    *)
        echo "ERROR: the NAS answered '$CFG_STATE' to a yes/no question." >&2
        exit 1
        ;;
esac

echo
echo "==> State built for $CUBOX_ID"
echo
echo "What this export carries is PER-DEVICE state only: identity, ssh host keys,"
echo "/etc/fstab, and the transcode worker's own config and ledger. The worker"
echo "itself, its unit and its activation drop-in come from the shared image (and"
echo "will come from the shared dynamic layer once the worker migrates)."
echo
echo "The device only sees this at boot. To apply it to a box that is already up:"
echo "    ssh $CUBOX_ID /usr/local/sbin/cubox-state restore"
echo
echo "Two lines used to be printed here -- 'systemctl show -p DropInPaths"
echo "cubox-state-save.service' and 'systemctl start cubox-state-save.service'."
echo "They validated that the activation drop-in had landed, which was how the"
echo "worker got started on a box whose /etc had just been rewritten. The drop-in"
echo "is T1 content now, the worker starts from the image's own wants-symlink, and"
echo "restarting the state-save service no longer has anything to do with it."
echo
echo "NOTE: re-running this script against a box that is CURRENTLY UP invalidates"
echo "its /mnt/state mount, and every failure of that is silent -- see the header."
echo
echo "Fresh device: ./scripts/04-flash-cubox.sh $CUBOX_ID"

#!/bin/bash
# 08-publish-rootfs.sh
# Take the rootfs built natively on a CuBox (07-build-native.sh), bring it back
# to the Mac, and deploy it to Backup-NAS with the normal atomic swap.
#
# Usage:
#   ./scripts/08-publish-rootfs.sh cubox-1
#   ./scripts/08-publish-rootfs.sh cubox-1 --tar-only    # just pull, do not deploy
#   ./scripts/08-publish-rootfs.sh cubox-1 --no-setup    # deploy but skip TFTP republish
#
# Why the tarball comes back through the Mac rather than going CuBox -> NAS
# directly: the Mac is the only host holding credentials for both ends. Teaching
# the CuBox to log into Backup-NAS would mean distributing an admin key onto a
# device whose rootfs is a shared, network-mounted image -- and the Mac-side
# tarball is worth keeping anyway, as the exact artifact that was deployed.
#
# The stream is tarred on the fly over SSH rather than written to the SD first:
# the scratch partition has to hold the build tree AND a copy of it otherwise,
# and SD writes are the slowest part of this box.
#
# Environment overrides: BACKUP_IP, BACKUP_USER, BUILD_DIR, CUBOX_USER, SSH_KEY

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
# This script publishes the rootfs every box then netboots, so a defaulted
# BACKUP_IP here is an image served from the wrong host.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP         "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER       "the SSH user on the NASes"
# Read only for the closing instructions, which tell the operator where
# nfsroot.old is. Under `set -u` an unset value would abort a publish that had
# already succeeded, so it is required up here with the others.
fleet_require BACKUP_CUBOX_DIR  "the cubpxe tree on Backup-NAS"
fleet_require CUBOX_1_IP  "cubox-1's address"
fleet_require CUBOX_2_IP  "cubox-2's address"
BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"
CUBOX_USER="${CUBOX_USER:-root}"
SSH_KEY="${SSH_KEY:-}"
TARBALL_NAME="cubox-rootfs-trixie-armhf.tar.gz"
TARBALL="$BUILD_DIR/$TARBALL_NAME"
# Must match TARGET in configs/rootfs/native-build-worker.sh. It is under /build
# because / is a read-only NFS root and /mnt cannot be written to -- see the note
# on MOUNTPOINT in the worker.
TARGET=/build/scratch/rootfs

# cubox-id -> address. Role name is the stable handle, address is a .env
# parameter; keep in step with 02, 04, 05, 07, 11 and 16.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

CUBOX_ID=""
TAR_ONLY=0
DO_SETUP=1
while (( $# )); do
    case "$1" in
        cubox-1|cubox-2) CUBOX_ID="$1" ;;
        --tar-only) TAR_ONLY=1 ;;
        --no-setup) DO_SETUP=0 ;;
        # Printed up to the header's own terminator, not by a line count -- the old
        # range stopped 2 lines early and withheld the Environment overrides line.
        # See docs/08-forensic-lessons.md item 57.
        -h|--help) awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

[[ -n "$CUBOX_ID" ]] || { echo "ERROR: no cubox-id given." >&2; exit 2; }
CUBOX_IP="$(ip_for "$CUBOX_ID")" || { echo "ERROR: unknown cubox-id: $CUBOX_ID" >&2; exit 2; }

[[ -n "$SSH_KEY" ]] || for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    [[ -f "$k" ]] && { SSH_KEY="$k"; break; }
done
SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes)
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")

remote() { ssh "${SSH_OPTS[@]}" "$CUBOX_USER@$CUBOX_IP" "$@"; }

# ---------------------------------------------------------------------------
echo "==> Pulling the native build from $CUBOX_ID ($CUBOX_IP)"
# ---------------------------------------------------------------------------

# A previous run that failed partway can leave bind mounts inside the target
# tree. Tarring through them would try to archive /proc and /dev, which either
# produces a multi-gigabyte garbage archive or fails on unreadable device nodes.
MOUNTED="$(remote "awk -v t='$TARGET' '\$2 ~ \"^\"t\"/\" {print \$2}' /proc/mounts" || true)"
if [[ -n "$MOUNTED" ]]; then
    echo "ERROR: the target tree still has bind mounts inside it:" >&2
    echo "$MOUNTED" | sed 's/^/         /' >&2
    echo "       A previous build likely died early. Clean up with:" >&2
    echo "         ssh $CUBOX_USER@$CUBOX_IP 'for m in build dev proc sys; do umount $TARGET/\$m; done'" >&2
    exit 1
fi

if ! remote "test -e $TARGET/etc/debian_version"; then
    echo "ERROR: $TARGET on $CUBOX_ID does not hold a built rootfs." >&2
    echo "Run ./scripts/07-build-native.sh $CUBOX_ID first." >&2
    exit 1
fi

# Refuse to publish a tree that is missing the things the whole exercise exists
# to install. Catching it here costs seconds; catching it after a reboot costs a
# netbooted box with no console and no working encoder.
echo "    verifying the tree before we ship it"
MISSING=""
for f in /usr/bin/apt \
         /usr/bin/ffmpeg \
         /usr/local/sbin/cubox-state \
         /etc/modules-load.d/cubox-vpu.conf \
         /mnt/transcoded; do
    # chroot, not a host-side `test -e`, because a path inside the tree can
    # resolve differently from outside it. The worked example was
    # usr/bin/jellyfin, an absolute symlink to /usr/lib/jellyfin/bin/jellyfin
    # that dangled when resolved from the host -- so a file that was present got
    # called "missing". Jellyfin itself is gone (retired 2026-09-25) but the
    # reason to ask the question from inside the tree is not. This gate refuses
    # to publish on MISSING, so a bug here blocks every good tree rather than
    # letting a bad one through: the safe direction, but still a build that
    # cannot be shipped.
    remote "chroot $TARGET /bin/sh -c 'test -e $f'" || MISSING="$MISSING $f"
done
if [[ -n "$MISSING" ]]; then
    echo "ERROR: the built tree is incomplete, missing:$MISSING" >&2
    echo "Do not deploy. Re-run ./scripts/07-build-native.sh $CUBOX_ID." >&2
    exit 1
fi

# Refuse to publish a tree that still carries the retired Jellyfin server.
#
# This is the last gate before the fleet, and the only one that sees the bytes
# that actually ship. Both build paths check their own trees, but what is on the
# box is not necessarily what the build produced: it can be edited after the
# build finishes. On 2026-09-25 exactly that happened -- an incompletely removed
# server, 60 MB of web assets, jellyfin-web and jellyfin-server still installed,
# an apt source and keyring -- and it was a scan of this shape, run by hand,
# that caught it.
#
# ALLOW-list, not block-list, for the same reason as the two build-path copies --
# except that as of 2026-10-09 the allow-list is EMPTY. It used to spare the VPU
# FFmpeg prefix, which was the only
# jellyfin-named path the fleet kept; FFmpeg is now the fleet's own mainline
# build at the packaging locations, so nothing jellyfin-named is allowed and the
# scan is total.
#
# That exception was the weakness, not the safety: it said "one of these may
# live here", and this gate is a RETYPING of the same rule provision-rootfs.sh
# and native-build-worker.sh carry (item 84 -- a verification that retypes the
# code it checks agrees with any bug in it, so a rule change has to land in all
# three). It moves here in the same change as theirs for exactly that reason.
#
# Three answers, not two, exactly like the policy-rc.d check below: `if remote
# ...` would read a dead ssh as "no remnants", which is the direction that ships
# a bad tree.
JREMNANTS=""
JRC=0
JREMNANTS="$(remote "chroot $TARGET /bin/sh -c 'find / -xdev -iname \"*jellyfin*\" -not -path \"/build/*\" 2>/dev/null'")" || JRC=$?
case "$JRC" in
    0) if [[ -n "$JREMNANTS" ]]; then
           echo "ERROR: the tree still carries the retired Jellyfin server:" >&2
           echo "$JREMNANTS" | sed 's/^/         /' >&2
           echo "No jellyfin-named path may remain. Do not deploy." >&2
           echo "Fix configs/rootfs/provision-rootfs.sh and rebuild, or clean the tree and re-verify." >&2
           exit 1
       fi ;;
    *) echo "ERROR: cannot reach $CUBOX_ID to scan for Jellyfin remnants (ssh rc=$JRC)." >&2
       echo "Refusing to publish a tree that has not been checked." >&2
       exit 1 ;;
esac

# Three answers, not two. `if remote ...; then` reads a dead ssh as "the file is
# not there", which is the one direction that ships a bad tree: policy-rc.d exits
# 101 for every service start, so a tree carrying it boots with nothing running.
# That is a netbooted box with no console, discovered only at 05-verify-boot.
# Refusing to publish an unchecked tree is the cheap half of that trade.
RC=0; remote "chroot $TARGET /bin/sh -c 'test -e /usr/sbin/policy-rc.d'" || RC=$?
case "$RC" in
    0) echo "ERROR: policy-rc.d is still present in the tree." >&2
       echo "Deploying it would silently stop every service on the CuBox from starting." >&2
       exit 1 ;;
    1) : ;;
    *) echo "ERROR: cannot reach $CUBOX_ID to check for policy-rc.d (ssh rc=$RC)." >&2
       echo "Refusing to publish a tree that has not been checked." >&2
       exit 1 ;;
esac
echo "    ok"

KVER="$(remote "ls $TARGET/lib/modules | tail -1")"
echo "    kernel:   $KVER"
echo "    size:     $(remote "du -sh $TARGET | cut -f1")"
echo "    initrd:   $(remote "wc -c < $TARGET/boot/initrd.img-$KVER") bytes"

mkdir -p "$BUILD_DIR"

# The scratch partition is mounted read-write and holds the build; the previous
# tarball on the Mac is kept until the new one is complete, so a failed pull
# never leaves nothing behind.
echo ""
echo "==> Streaming the tree to $TARBALL"
echo "    (this takes a few minutes; the tree is large and the CuBox is a 1GHz A9)"
TMP_TARBALL="$TARBALL.part"
# The archive's member list, written once and grepped as a file -- see the note
# at the membership checks below for why this is not a pipe.
LISTING="$TARBALL.members"
# A SECOND listing, carrying modes. `tar tzf` prints names and no modes at all, so
# it cannot answer "is this executable" -- see check_exec below for why that
# question is worth a second pass over the archive.
MODES="$TARBALL.modes"
rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
# Exclude the two kernel filesystems the build chroot leaves bind-mounted.
#
# The worker DOES unmount them at step 10 -- but that umount is guarded with
# `|| true`, so a silent failure there leaves the worker reporting success with
# /proc and /sys still live inside the tree. Tarring that would ship a rootfs
# containing /proc/kcore (huge, and sparse), the build host's own device nodes
# and dangling fd symlinks -- and it would look like a good build until the box
# booted. Measured on the 2026-09-20 build: both were already unmounted, so this
# changes nothing today and only covers the failure path.
#
# Only the CONTENTS are excluded, so the image keeps empty /proc and /sys
# directories for the initramfs to mount over.
remote "tar czf - -C $TARGET --exclude=./proc/* --exclude=./sys/* ." > "$TMP_TARBALL"

if [[ ! -s "$TMP_TARBALL" ]]; then
    echo "ERROR: the transfer produced an empty file." >&2
    rm -f "$TMP_TARBALL"
    exit 1
fi

# Verify the archive is readable, shaped the way 02-prepare-pxe.sh expects, and
# actually carries the things whose absence would only surface after a reboot on
# the fleet.
#
# One listing, then grep the FILE. Never `tar tzf ... | grep -q`: under
# `set -o pipefail` grep exits the instant it matches, tar dies of SIGPIPE, and
# the 141 becomes the pipeline's status -- so the guard fires on SUCCESS against
# a perfectly good archive. docs/08-forensic-lessons.md item 26, which cost a whole rootfs build.
if ! tar tzf "$TMP_TARBALL" > "$LISTING" 2>/dev/null; then
    echo "ERROR: the archive is not readable; it is truncated or wrong." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi
# From the same read of the archive, so the two listings cannot describe different
# trees. Item 26's rule again: write to a FILE and grep the file, never
# `tar tvzf ... | grep -q`.
if ! tar tvzf "$TMP_TARBALL" > "$MODES" 2>/dev/null; then
    echo "ERROR: the archive's verbose listing failed; it is truncated or wrong." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi

# Each of these is a thing that has already gone wrong once on this project, and
# each fails SILENTLY at boot: the box comes up, serves Jellyfin, and is simply
# not what it was supposed to be. Provisioning guards all three at build time
# (provision-rootfs.sh asserts the two blobs are non-empty), so this is the
# second line rather than the first -- but it is the LAST gate before the shared
# image reaches the fleet, and the cheapest place to catch a tree that was built
# from an older provisioning copy.
check_member() {
    if grep -qxF "$1" "$LISTING"; then
        echo "    ok  $1"
    else
        echo "ERROR: the archive is missing $1" >&2
        echo "       $2" >&2
        rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
        exit 1
    fi
}

# check_exec <path> <why> -- the archive carries the path AND its execute bit.
#
# WHY THIS IS NOT A check_member. Presence and executability are the same fact
# everywhere except here, and here they differ in the direction that boots:
# `install -m 0644` on a file systemd execs gives a unit that fails 203/EXEC on
# every boot of every box, and the same mistake in the /etc cpio seed gives a
# command that exists on PATH and cannot be run. check_member prints `ok` for both,
# because `tar tzf` carries names and no modes. So the assertion is against a
# second listing, and the mode is read from it rather than retyped here (item 58).
#
# `-??x` and not `-rwxr-xr-x`: the install mode is 0755 today, and a future 0700
# would be equally correct. Asserting the literal today's mode would be a
# restatement rather than a check.
check_exec() {
    local path="$1" why="$2" mode
    # Tail-match rather than field-split: the mode is the first field but the PATH
    # is everything after the timestamp, so a path containing a space would be
    # truncated by a default-FS awk (item 51) -- and a truncated path silently
    # matches the wrong line, which is a data-corruption class of bug and not a
    # display one.
    mode="$(awk -v want="$1" \
        'substr($0, length($0) - length(want) + 1) == want { print $1; exit }' "$MODES")"
    if [[ -z "$mode" ]]; then
        # Absent and non-executable are separate diagnoses with separate fixes.
        # Sharing a branch is item 46's shape, and it would send the operator to
        # look for a mode problem in a file that is not in the archive at all.
        echo "ERROR: $path is not in the archive, so its mode cannot be checked." >&2
        echo "       $why" >&2
        rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
        exit 1
    fi
    case "$mode" in
        -??x*) echo "    ok  $path ($mode)" ;;
        *)  echo "ERROR: $path is in the archive as $mode -- not executable." >&2
            echo "       $why" >&2
            echo "       Every check that only looks for the name would call this" >&2
            echo "       present. Do not deploy." >&2
            rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
            exit 1 ;;
    esac
}

check_member "./usr/bin/apt" \
    "the archive is truncated or not a rootfs"
check_member "./usr/lib/firmware/vpu/vpu_fw_imx6q.bin" \
    "the VPU would boot with no firmware and register no video node (docs/08-forensic-lessons.md item 35)"
check_member "./usr/lib/firmware/imx/sdma/sdma-imx6q.bin" \
    "imx-sdma would fail to load its firmware"

# The writable-layer machinery, which fails in the direction that looks healthiest:
# the box boots, serves Jellyfin and simply never writes anything. Every one of
# these is checked here rather than at boot because at boot there is nothing left
# to report it -- the hook falls back to the read-only image and stays quiet.
#
# ./usr/lib/cubox/etc.cpio is the one that matters most. Without the seed archive
# the /etc tmpfs has nothing to extract, the hook's sentinel fails, and /etc stays
# on the read-only NFS root -- taking the state restore, the cpufreq mask and the
# ifup drop-ins with it (docs/08-forensic-lessons.md items 19, 24, 27).
check_member "./usr/lib/cubox/etc.cpio" \
    "the /etc seed would be missing and every writable path would silently stay read-only"
check_member "./etc/modprobe.d/cubox-cpufreq.conf" \
    "the item-19 cpufreq mask is the only thing between this board and a hanging CPU driver"
check_member "./etc/systemd/system/ifup@eth0.service.d/override.conf" \
    "ifdown would flush the address carrying the NFS root and hang every shutdown (item 27)"
check_member "./etc/systemd/system/networking.service.d/override.conf" \
    "the second ifdown caller; fixing only the first just moves the hang (item 27)"

# The offline batch transcode worker (Phase B). Three of the four files and the
# mountpoint it writes to, and the omitted two are deliberate rather than
# forgotten: transcode-ctl and config.default are operator conveniences whose
# absence is immediately visible (command not found) and which break nothing at
# boot. Checking what does not matter is how a gate list stops meaning anything.
check_member "./etc/cubox-transcode/worker.sh" \
    "cubox-transcode.service would start a file that does not exist"
# The wants symlink is the one worth having, and it is item 27's exact shape: on
# a Phase A box it lands via the state export at sysinit.target, AFTER systemd
# built multi-user.target's job set, so the unit sits on disk, reads as enabled,
# and never starts. In Phase B the image puts it there before systemd looks, and
# this member is what proves the image did.
check_member "./etc/systemd/system/cubox-transcode.service" \
    "the worker would have no unit and would never run on a Phase B box"
check_member "./etc/systemd/system/multi-user.target.wants/cubox-transcode.service" \
    "the unit would be on disk and never started, silently (item 27)"
# These three are DIRECTORIES and carry a trailing slash in the listing. Measured on
# this Mac against a probe archive: bsdtar emits ./build/ and ./var/lib/systemd/,
# never ./build and ./var/lib/systemd -- and grep -qxF is an exact match, so the
# unslashed form fails against EVERY archive. That is a check that is always false,
# which blocks good builds and says nothing while doing it. The mountpoints must
# exist in the image because the root is read-only when the hook runs and the hook
# cannot create the directory it is about to mount over (item 24).
check_member "./build/" \
    "the native build would have nowhere to stage and 05-verify-boot would fail"
check_member "./var/lib/systemd/" \
    "logind and timesyncd would fail with 238/STATE_DIRECTORY and the clock would never sync (item 36)"
check_member "./mnt/transcoded/" \
    "the output mountpoint would be missing, the automount would have no target, and the worker would refuse to run"
# The shared dynamic layer's own machinery (T2), which is T1 content because it is
# the bootstrap: it is the thing that delivers everything else, so it cannot be
# delivered by the thing it delivers. These five names are the whole mechanism --
# two tools, two units, and the directory they mount onto.
check_member "./mnt/shared/" \
    "the layer's mountpoint would be missing; a read-only root cannot create it and no unit can mount over a directory that is not there (item 24)"
check_member "./usr/local/sbin/cubox-shared-apply" \
    "the applier is what delivers every T2 file; without it a box boots, runs, and silently never converges"
check_member "./usr/local/sbin/cubox-app" \
    "the authoring tool is installed on every box because the author DESIGNATION is per-device state and can move without a rebuild"
check_member "./etc/systemd/system/cubox-shared-apply.service" \
    "the applier would have no unit, so nothing would ever apply the layer"
check_member "./etc/systemd/system/cubox-shared-apply.timer" \
    "the timer is the convergence guarantee -- without it a change lands only on a box somebody logs into"
# Item 27's shape, one level up. A unit that is on disk and enabled by name but
# whose wants-symlink arrives later (via the state export, at sysinit) never
# starts, and nothing reports it: the box boots, runs, and simply never applies.
check_member "./etc/systemd/system/sysinit.target.wants/cubox-shared-apply.service" \
    "the applier would sit on disk, read as enabled, and never be started before sysinit (item 27)"
check_member "./etc/systemd/system/timers.target.wants/cubox-shared-apply.timer" \
    "the convergence timer would never be armed, and a fleet change would reach only the box it was authored on"
# transcode-ctl is TWO files now, and the split is deliberate: the BODY lives in
# /etc because that is the only path T2 can deliver to, and the shim in
# /usr/local/sbin keeps the command an operator types from moving. Before, two
# scripts installed the same body at both paths and one silently won at boot.
check_member "./etc/cubox-transcode/transcode-ctl" \
    "the control surface's body is T2 content and must exist in the image as the fallback for a box whose layer is unavailable"
check_member "./usr/local/sbin/transcode-ctl" \
    "the stable entry point would be gone and the body would be unreachable under the name operators use"

# The four things systemd or a shell will EXEC. Presence is asserted above; these
# are the assertions that say the archive's copy can actually run -- the failure
# they catch is `install -m 0644`, which every name-based check calls perfect.
check_exec "./usr/local/sbin/cubox-shared-apply" \
    "the applier's ExecStart would fail 203/EXEC on every boot, and the unit would read as failed rather than absent"
check_exec "./usr/local/sbin/cubox-app" \
    "authoring a generation is the documented way a fleet change is made; the tool must be runnable on the box it lands on"
check_exec "./usr/local/sbin/transcode-ctl" \
    "a shim that exists and cannot be exec'd is indistinguishable from one that works, until someone types the command"
check_exec "./etc/cubox-transcode/transcode-ctl" \
    "the shim execs this path; the layer delivers it later, but the image's copy is the fallback"

# ---------------------------------------------------------------------------
# The tree's ssh authorization, checked by CONTENT and not by presence
# ---------------------------------------------------------------------------
# WHY THIS IS NOT A check_member. `./root/.ssh/authorized_keys` EXISTING proves
# nothing about what it authorises. A tree carrying only the operator's key is a
# perfectly valid file that refuses the monitor on every poll -- so every
# box-side check reports UNKNOWN, which is grey, honest, and completely silent
# about the cause, and it surfaces on a dashboard after a reboot rather than in
# a build log. That is item 69's shape applied to a credential: the build's
# INTENT is not the artifact's CONTENT. `native-build-worker.sh` asserts the
# SOURCE file /build/monitor_id.pub is non-empty, which is a statement about the
# input; nothing until here says the key reached the target tree.
#
# The comparison is against the repo's CHECKED-IN key, never against a
# fingerprint typed out in this script. A fingerprint here would be a
# restatement of configs/rootfs/monitor_id.pub rather than a check on it
# (item 45), and would go on passing after the key was regenerated -- which is
# precisely the event it needs to catch.
AUTHORIZED="$(tar xzOf "$TMP_TARBALL" ./root/.ssh/authorized_keys 2>/dev/null || true)"
if [[ -z "$AUTHORIZED" ]]; then
    echo "ERROR: the archive's ./root/.ssh/authorized_keys is absent or empty." >&2
    echo "       The box would have no ssh access at all -- not the operator's," >&2
    echo "       not the monitor's -- and the only way back in is a serial console." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi

# Both directions are gated, because the two defects are opposite and a single
# assertion only catches one of them:
#   monitor key missing   -> a fleet that looks reachable and answers nothing
#   operator key missing  -> the lockout whose only remedy is the login you
#                            cannot get. provision-rootfs.sh writes this file
#                            with a REDIRECT, so the failure mode it can have is
#                            dropping a key, not duplicating one.
MONITOR_KEY="$(cat "$REPO_DIR/configs/rootfs/monitor_id.pub")"
NKEYS="$(printf '%s\n' "$AUTHORIZED" | grep -c '^ssh-' || true)"
if ! printf '%s\n' "$AUTHORIZED" | grep -qxF "$MONITOR_KEY"; then
    echo "ERROR: the tree does not authorise the monitor's key." >&2
    echo "       Expected this line in ./root/.ssh/authorized_keys:" >&2
    echo "         $(printf '%s' "$MONITOR_KEY" | cut -c1-60)..." >&2
    echo "       It comes from configs/rootfs/monitor_id.pub via" >&2
    echo "       provision-rootfs.sh. Every box-side monitor check would be" >&2
    echo "       UNKNOWN until this is fixed. Do not deploy." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi
if [[ "$NKEYS" -lt 2 ]]; then
    echo "ERROR: ./root/.ssh/authorized_keys carries $NKEYS key line(s); expected 2." >&2
    echo "       The operator's key (mac_id.pub) is missing, so a box whose state" >&2
    echo "       is ever reset would need a serial console to reach. This gate is" >&2
    echo "       on a REDIRECT in provision-rootfs.sh -- read the note there." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi
echo "    ok  ./root/.ssh/authorized_keys -- $NKEYS keys, monitor_key present"

# ---------------------------------------------------------------------------
# sshd must actually READ the writable key directory
# ---------------------------------------------------------------------------
# The second half of the same fact, and the half that fails open. The lines above
# prove the image carries both keys; this proves sshd will look at the path a
# rollout can write to. Without it the keys are present, the fleet looks healthy,
# and the only mechanism for rotating one is a rebuild -- which is the loop this
# change exists to remove.
#
# Asserted against the ARCHIVE's copy of sshd_config, not the build host's, and
# the assertion is the same one provision-rootfs.sh makes at line 191 (item 58):
# the path list is quoted here because it IS the contract, and a `%u` token is
# what makes the directory per-user rather than a single shared file.
SSHD_CONFIG="$(tar xzOf "$TMP_TARBALL" ./etc/ssh/sshd_config 2>/dev/null || true)"
if [[ -z "$SSHD_CONFIG" ]]; then
    echo "ERROR: the archive's ./etc/ssh/sshd_config is absent or empty." >&2
    echo "       sshd would refuse to start and no box would be reachable." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi
if ! printf '%s\n' "$SSHD_CONFIG" | grep -qxF \
        'AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /root/.ssh/authorized_keys'; then
    echo "ERROR: the archive's sshd_config does not set the two-path AuthorizedKeysFile." >&2
    echo "       Expected exactly:" >&2
    echo "         AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /root/.ssh/authorized_keys" >&2
    echo "       Found:" >&2
    printf '%s\n' "$SSHD_CONFIG" | grep -n 'AuthorizedKeysFile' | sed 's/^/         /' >&2 \
        || echo "         (no AuthorizedKeysFile line at all)" >&2
    echo "       With only the baked path, a key rotation needs a rebuild -- and" >&2
    echo "       with no uncommented line, sshd would not read either path." >&2
    rm -f "$TMP_TARBALL" "$LISTING" "$MODES"
    exit 1
fi
echo "    ok  ./etc/ssh/sshd_config -- AuthorizedKeysFile names both paths"

rm -f "$LISTING" "$MODES"

mv "$TMP_TARBALL" "$TARBALL"
echo "    $(du -h "$TARBALL" | cut -f1)  $TARBALL"

if (( TAR_ONLY )); then
    echo ""
    echo "==> --tar-only: stopping here. Deploy with:"
    echo "      ./scripts/02-prepare-pxe.sh --deploy"
    exit 0
fi

# ---------------------------------------------------------------------------
echo ""
echo "==> Deploying via the atomic swap (nfsroot.new -> nfsroot)"
# ---------------------------------------------------------------------------
# Delegated rather than reimplemented: 02-prepare-pxe.sh already stages into
# nfsroot.new, sanity-checks it, and only then moves the live tree aside. A
# second copy of that logic here would be a second place to get it wrong.
"$SCRIPT_DIR/02-prepare-pxe.sh" --deploy

# ---------------------------------------------------------------------------
if (( DO_SETUP )); then
    echo ""
    echo "==> Republishing kernel + initrd + DTB to the TFTP root"
    # -----------------------------------------------------------------------
    # This is not optional after a rebuild. The kernel and initramfs are served
    # over TFTP *separately* from the rootfs tarball, so a new rootfs with the
    # old initramfs is a mismatched pair -- and the initramfs is the half that
    # mounts the writable tmpfs layers and seeds /etc from the archive the
    # rootfs ships. An old initramfs paired with a new rootfs therefore boots
    # with a read-only /etc. Step 6 of 02 reads them from the freshly swapped
    # nfsroot, so it has to run after the deploy, not before.
    "$SCRIPT_DIR/02-prepare-pxe.sh"
fi

cat <<EOF

==> Published.

The rootfs now on Backup-NAS is the one built natively on $CUBOX_ID.

Reboot $CUBOX_ID to netboot it, then verify:

  ./scripts/05-verify-boot.sh $CUBOX_ID

The previous tree is kept on the NAS as nfsroot.old. Once $CUBOX_ID has
rebooted cleanly and 05 passes, remove it:

  ssh $BACKUP_USER@$BACKUP_IP 'rm -rf $BACKUP_CUBOX_DIR/nfsroot.old'

Per-device state in state/$CUBOX_ID/ is untouched by any of this.
EOF

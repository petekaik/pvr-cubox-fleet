#!/bin/bash
# 07-build-native.sh
# Build the target rootfs NATIVELY on cubox-1, onto scratch space on its own SD
# card, then publish it to Backup-NAS as the shared netboot rootfs.
#
# Usage:
#   ./scripts/07-build-native.sh cubox-1
#   ./scripts/07-build-native.sh cubox-1 --disk /dev/mmcblk1
#   ./scripts/07-build-native.sh cubox-1 --jobs 3
#   ./scripts/07-build-native.sh cubox-1 --force     # wipe the target tree first
#   ./scripts/07-build-native.sh cubox-1 --status    # show progress, do not start
#   ./scripts/07-build-native.sh cubox-1 --shell     # open a shell on the builder
#
# This drives configs/rootfs/native-build-worker.sh, which runs on the CuBox.
# Everything after the preflight happens on the device.
#
# WHY THIS REPLACES THE QEMU PATH, NOT SUPPLEMENTS IT. 01/06 exist to build an
# armhf rootfs on a Mac, which means running every armhf binary under qemu. Every
# failure this project has hit came from that arrangement, and the FFmpeg build
# is budgeted in hours there against tens of minutes natively. The emulated path
# stays in the tree as a fallback but should not be the primary one.
#
# The builder boots from the Mac-built rootfs (Phase 3) over the network. It
# must therefore already be up before this script is useful. Build that first:
#   ./scripts/01-build-rootfs.sh && ./scripts/02-prepare-pxe.sh --deploy
#
# Environment overrides: BACKUP_IP, CUBOX_USER, SSH_KEY, MAC_PUBKEY, MAKE_JOBS

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# The site values the chroot needs, from the gitignored .env. Read HERE, on the
# Mac, and shipped to the box rather than read there: the box has no checkout and
# its root is read-only, so /etc/cubox-fleet.env (which provision-rootfs.sh
# generates) describes the image it is already running, not the one being built.
#
# This block is the whole defence against the two build paths diverging. 01 reads
# the same keys and passes them into its container; without this the native path
# would run provision-rootfs.sh with an empty environment, hit the `:?`
# assertions at the top of that file, and fail three hours into a build on the
# device. Before those assertions existed it did something worse: it succeeded,
# baking whatever defaults that file happened to carry.
. "$SCRIPT_DIR/fleet-env.sh"
fleet_require BACKUP_IP       "the TFTP/PXE and NFS host"
fleet_require GATEWAY_IP      "the default gateway and only DNS server"
fleet_require SHARED_EXPORT   "the T2 shared layer's NFS source"
fleet_require STORAGE_IP      "the media host"
fleet_require RECORDINGS_PATH "the recordings tree on Storage-NAS"
fleet_require TRANSCODED_PATH "the transcode output tree on Storage-NAS"
fleet_require CUBOX_1_IP      "cubox-1's address"
fleet_require CUBOX_2_IP      "cubox-2's address"

CUBOX_USER="${CUBOX_USER:-root}"
SSH_KEY="${SSH_KEY:-}"
# -j3, raised from -j2 on 2026-10-04. This default is the operative one: it is
# passed into the worker's environment and overrides the worker's own default.
# The parallelism is RAM-bound, not core-bound -- see the measured note at step 9
# of configs/rootfs/native-build-worker.sh, which also logs this run's true peak.
MAKE_JOBS="${MAKE_JOBS:-3}"
MAC_PUBKEY="${MAC_PUBKEY:-}"
POLL_INTERVAL="${POLL_INTERVAL:-15}"

# The staged sources and the build log live in /build, NOT /root.
#
# The builder's root filesystem is a READ-ONLY NFS mount, so /root cannot be
# written at all -- this used to be /root/native-build.log and it would now fail
# at the first write. /build is a tmpfs mounted by the boot hook, and
# provision-rootfs.sh bakes the empty directory into the image because a
# read-only root cannot create it.
#
# CONSEQUENCE: /build is RAM. The log does NOT survive a reboot. Retrieve it
# before rebooting the box, or the record of why a build failed goes with it.
LOG=/build/native-build.log
SRC=/build

# Is the worker running on the CuBox?
#
# The bracket in `[n]ative` is load-bearing, not decoration. `remote` runs its
# command as `ssh host 'CMD'`, so the remote shell's OWN command line contains
# the literal text of CMD -- and `pgrep -f` matches against full command lines,
# including that shell's. The plain pattern therefore matches the very shell
# running the check, and pgrep exits 0 every single time, whether or not a worker
# exists.
#
# Measured on cubox-1: with nothing running at all, `remote "pgrep -f
# native-build-worker.sh"` returned a pid, while `ps -eo pid,args | grep
# native-build` from a second session showed nothing. The same pattern run via
# `ssh host bash -s` (heredoc, so the shell's argv is just `bash -s`) correctly
# returned nothing -- which is what isolates the cause to the invoking shell's
# command line rather than to the pattern.
#
# Three checks depend on this, and two of them fail dangerously rather than
# noisily:
#   - the "already running" gate below would always take the ALREADY branch, so
#     it would skip the upload AND the launch and then poll an empty log forever
#   - the immediate-exit check after launch would never fire
#   - the death check in the follow loop would never fire, so a build that died
#     would be followed until the heat death of the universe
#
# A regex rather than a literal: the shell's command line holds `[n]ative...`,
# which does not contain the substring `native...`, so it cannot match itself.
# The real worker's argv is `/bin/bash /build/native-build-worker.sh`, which does.
#
# THE BRACKET PROTECTS THIS INVOCATION, NOT THE WHOLE COMMAND. The remote shell's
# argv is the ENTIRE string passed to `remote`, so any *other* unbracketed
# occurrence of the name in that same string re-breaks the check. Measured on
# cubox-1 (2026-09-19), against a live build:
#
#   remote 'pgrep -f "[n]ative-build-worker.sh"'                  -> 2490
#   remote 'grep -c . /build/native-build-worker.sh >/dev/null;
#           pgrep -f "[n]ative-build-worker.sh"'                  -> 1193, 2490
#
# 1193/1203 was the invoking shell itself, its own cmdline naming it:
#   cmd=bash -c grep -c . /build/native-build-worker.sh >/dev/null; for p in ...
# and the extra pid CHANGES on every invocation, which is the tell.
#
# So: keep every remote command that uses WORKER_PGREP free of any other mention
# of the worker's filename. `remote "grep ... /build/native-build-worker.sh"`
# added as a diagnostic beside the gate below would make the gate always-true and
# launch a SECOND worker into the same tree -- the precise corruption the gate
# exists to prevent. If the name must be referenced remotely, bracket it there
# too, or fetch the file with `cat` over a separate call.
WORKER_PGREP='pgrep -f "[n]ative-build-worker.sh" >/dev/null'

# Is the worker running? THREE answers, not two -- and the distinction is
# load-bearing.
#
# `! remote "$WORKER_PGREP"` collapses "the worker is gone" and "this ssh
# failed" into the same non-zero. The follow loop below treated both as a dead
# build. Measured 2026-09-18: a momentary ENETUNREACH -- the box answered ping
# again seconds later with uptime unbroken -- made the loop announce
#
#     ERROR: the worker is gone and the log has no success line.
#     ssh: connect to host 192.0.2.66 port 22: Network is unreachable
#
# while the worker was alive (pid 17066, load 2.55) and compiling FFmpeg. The
# build had to be verified by hand to find that out.
#
# In the "already running" gate the same collapse is worse than a nuisance:
# ALREADY=0 there launches a SECOND worker into the same tree, which is the
# corruption that gate exists to prevent. A check that cannot express the
# question is bad enough when it reports a false failure; here it can also
# report a false success and destroy the build.
#
# ssh exits 255 for its OWN failures and passes the remote command's status
# through otherwise, so pgrep's 1 and ssh's 255 are distinguishable. Retry
# before believing the worse answer.
#
#   0 = running   1 = not running (ssh worked)   2 = unknown (ssh failed)
worker_state() {
    local attempt=0 rc=0
    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))
        rc=0
        remote "$WORKER_PGREP" 2>/dev/null || rc=$?
        case "$rc" in
            0)   return 0 ;;
            255) sleep 5 ;;
            *)   return 1 ;;
        esac
    done
    return 2
}

# cubox-id -> address. bash 3.2 has no associative arrays. Role name is the
# stable handle, address is a .env parameter; keep in step with 02, 04, 05, 08,
# 11 and 16.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

# Printed up to the header's own terminator, not by a line count. The old range
# ran 2 lines PAST the header and printed `set -euo pipefail` as documentation --
# the same defect in the other direction. See docs/08-forensic-lessons.md item 57.
usage() { awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }

CUBOX_ID=""
DISK=""
FORCE=0
MODE=build
while (( $# )); do
    case "$1" in
        cubox-1|cubox-2) CUBOX_ID="$1" ;;
        --disk)   DISK="${2:?--disk needs a value}"; shift ;;
        --jobs)   MAKE_JOBS="${2:?--jobs needs a value}"; shift ;;
        --force)  FORCE=1 ;;
        --status) MODE=status ;;
        --shell)  MODE=shell ;;
        -h|--help) usage 0 ;;
        *) echo "Unknown option: $1" >&2; usage 2 ;;
    esac
    shift
done

[[ -n "$CUBOX_ID" ]] || { echo "ERROR: no cubox-id given." >&2; usage 2; }
CUBOX_IP="$(ip_for "$CUBOX_ID")" || { echo "ERROR: unknown cubox-id: $CUBOX_ID" >&2; exit 2; }

[[ -n "$SSH_KEY" ]] || for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    [[ -f "$k" ]] && { SSH_KEY="$k"; break; }
done
SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes)
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")

remote() { ssh "${SSH_OPTS[@]}" "$CUBOX_USER@$CUBOX_IP" "$@"; }
rcopy()  { scp -q "${SSH_OPTS[@]}" -r "$@"; }

# ---------------------------------------------------------------------------
echo "==> $CUBOX_ID ($CUBOX_IP)"
# ---------------------------------------------------------------------------

if ! remote true 2>/dev/null; then
    cat >&2 <<EOF
ERROR: cannot SSH to $CUBOX_USER@$CUBOX_IP.

The builder must already be netbooting the rootfs built by 01-build-rootfs.sh.
If it has never been flashed or booted, do that first:

  ./scripts/01-build-rootfs.sh
  ./scripts/02-prepare-pxe.sh --deploy
  ./scripts/04-flash-cubox.sh $CUBOX_ID --builder
  ./scripts/05-verify-boot.sh $CUBOX_ID

A CuBox that never appears means no boot.scr on the SD card, TFTP unreachable,
or the NFS export missing. A serial console at 115200 baud shows which.
EOF
    exit 1
fi

ARCH="$(remote 'uname -m')"
if [[ "$ARCH" != armv7l && "$ARCH" != armv6l ]]; then
    echo "ERROR: $CUBOX_ID reports uname -m = '$ARCH', expected armv7l." >&2
    echo "This is not a CuBox, or not the rootfs 01-build-rootfs.sh produced." >&2
    exit 1
fi
echo "    arch:   $ARCH"
echo "    kernel: $(remote 'uname -r')"
echo "    root:   $(remote "grep -m1 ' / ' /proc/mounts | cut -d' ' -f1,3")"

# The builder must be netbooted, not running off the SD. If it were running from
# the SD, the scratch partition would be on the live root device and
# repartitioning it would destroy the running system.
if remote 'grep -qm1 " / nfs " /proc/mounts'; then
    echo "    boot:   NFS (correct -- the SD is free to repartition)"
else
    echo "ERROR: $CUBOX_ID is not netbooted; / is not NFS." >&2
    echo "Repartitioning the SD of a box running from that SD would destroy it." >&2
    remote "grep -m2 ' / \| /boot ' /proc/mounts" >&2 || true
    exit 1
fi

# /build must be writable: it is where the sources are staged and the log is
# written, and on a read-only NFS root nothing else is. The boot hook mounts a
# tmpfs over it. A box that booted with cubox.overlay=off, or whose hook failed
# early, will not have one -- and the failure would otherwise appear much later
# as a permissions error from scp, which reads like a broken key.
if ! remote 'mkdir -p /build && touch /build/.w && rm -f /build/.w'; then
    echo "ERROR: /build is not writable on $CUBOX_ID." >&2
    echo "The boot hook mounts a tmpfs there. Check:" >&2
    echo "  ssh root@$CUBOX_IP 'dmesg | grep cubox-overlay'" >&2
    echo "and confirm cubox.overlay=off is NOT on the kernel cmdline." >&2
    exit 1
fi

case "$MODE" in
    shell)
        echo ""
        echo "Opening a shell on $CUBOX_ID. The build log is $LOG."
        exec ssh "${SSH_OPTS[@]}" -t "$CUBOX_USER@$CUBOX_IP"
        ;;
    status)
        echo ""
        echo "--- $LOG (last 40 lines)"
        remote "test -f $LOG && tail -40 $LOG || echo 'no build log yet'"
        exit 0
        ;;
esac

# If a build is already running, do not start a second one -- two debootstraps
# into the same tree corrupt it in ways that look like random package errors.
#
# An UNKNOWN answer must not be read as "nothing is running". That is the one
# direction of this check that destroys work rather than merely annoying you, so
# it refuses to proceed instead of guessing.
WS=0; worker_state || WS=$?
case "$WS" in
    0) echo ""
       echo "A build is already running on $CUBOX_ID. Following it."
       ALREADY=1 ;;
    1) ALREADY=0 ;;
    *) echo "" >&2
       echo "ERROR: cannot tell whether a build is running on $CUBOX_ID -- ssh keeps failing." >&2
       echo "Refusing to start a second worker: two builds into one tree corrupt it." >&2
       echo "Check the box, then re-run; or use --status to inspect the log." >&2
       exit 1 ;;
esac

# ---------------------------------------------------------------------------
if (( ! ALREADY )); then
    echo ""
    echo "==> Uploading build sources"
    # -----------------------------------------------------------------------
    # Staged to one directory so the worker can put them at the absolute paths
    # the provisioning script expects (/build/...), which is what keeps the two
    # build paths using a single provisioning definition.
    # Straight into /build, which is where provision-rootfs.sh refers to them by
    # absolute path -- the same paths it uses inside the Mac build container. The
    # worker therefore does no staging copy at all; /build IS the staging area.
    remote "rm -rf $SRC/state-src $SRC/initramfs-src $SRC/rootfs-src $SRC/firmware-src $SRC/transcode-src $SRC/shared-src $SRC/provision-rootfs.sh $SRC/mac_id.pub $SRC/monitor_id.pub $SRC/native-build-worker.sh; mkdir -p $SRC"

    rcopy "$REPO_DIR/configs/rootfs/provision-rootfs.sh" "$CUBOX_USER@$CUBOX_IP:$SRC/"
    remote "mkdir -p $SRC/rootfs-src"

    # install-jellyfin.sh is staged but no longer invoked (retired 2026-09-25;
    # the bare-metal Jellyfin server is gone). It travels with the build so the
    # worker's step 8 comment can point at a file that is actually present.
    rcopy "$REPO_DIR/configs/rootfs/install-jellyfin.sh" "$CUBOX_USER@$CUBOX_IP:$SRC/rootfs-src/"
    rcopy "$REPO_DIR/configs/rootfs/build-ffmpeg.sh"     "$CUBOX_USER@$CUBOX_IP:$SRC/rootfs-src/"
    rcopy "$REPO_DIR/configs/state"                      "$CUBOX_USER@$CUBOX_IP:$SRC/state-src"
    rcopy "$REPO_DIR/configs/initramfs"                  "$CUBOX_USER@$CUBOX_IP:$SRC/initramfs-src"
    # Proprietary i.MX6 firmware (CODA VPU + SDMA). ~250 KB, and provisioning
    # fails the build outright if it is absent or zero-length, so a silent
    # omission here cannot ship a VPU-less rootfs.
    rcopy "$REPO_DIR/configs/firmware"                   "$CUBOX_USER@$CUBOX_IP:$SRC/firmware-src"
    # The offline transcode worker, its unit, its control tool and its operator
    # template -- the same four files 03-build-state.sh delivers in Phase A, from
    # the same checked-in sources. provisioning installs them with `install -D`,
    # so a file missing here fails the build rather than shipping a box whose
    # unit starts a 0-byte script. native-build-worker.sh asserts the two that
    # matter; this upload is what they assert against.
    rcopy "$REPO_DIR/configs/transcode"                  "$CUBOX_USER@$CUBOX_IP:$SRC/transcode-src"
    rcopy "$REPO_DIR/configs/shared"                     "$CUBOX_USER@$CUBOX_IP:$SRC/shared-src"
    rcopy "$REPO_DIR/configs/rootfs/native-build-worker.sh" "$CUBOX_USER@$CUBOX_IP:$SRC/native-build-worker.sh"

    # The target rootfs authorises this key, so the finished netboot rootfs can
    # be logged into without a password -- which is what 05-verify-boot.sh and
    # every subsequent script assume.
    if [[ -z "$MAC_PUBKEY" ]]; then
        for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
            [[ -f "$k" ]] && { MAC_PUBKEY="$k"; break; }
        done
    fi
    [[ -f "$MAC_PUBKEY" ]] || {
        echo "ERROR: no SSH public key found to authorise in the target rootfs." >&2
        echo "Set MAC_PUBKEY=/path/to/key.pub" >&2
        exit 1
    }
    rcopy "$MAC_PUBKEY" "$CUBOX_USER@$CUBOX_IP:$SRC/mac_id.pub"
    echo "    authorised operator key: $MAC_PUBKEY"

    # The monitor's key, from its one home in the repo. Checked locally before it
    # travels: an rcopy of a missing file fails, but a zero-byte one does not,
    # and a zero-byte monitor_id.pub provisions into an authorized_keys line
    # that authorises nobody -- the fleet then looks reachable and answers
    # nothing (docs/08 item 58's family).
    MONITOR_PUB="$REPO_DIR/configs/rootfs/monitor_id.pub"
    [[ -s "$MONITOR_PUB" ]] || {
        echo "ERROR: $MONITOR_PUB is missing or empty." >&2
        echo "It is checked in. Restore it from git:" >&2
        echo "  git -C $REPO_DIR checkout configs/rootfs/monitor_id.pub" >&2
        echo "" >&2
        echo "Do NOT regenerate the keypair to repair this. The private half lives" >&2
        echo "outside the tree, and a new pair would not match the public half that" >&2
        echo "provisioning bakes into every box -- so every box would authorise the OLD" >&2
        echo "key while the monitor uses the new one, and the fleet would look reachable" >&2
        echo "and answer nothing. That is the failure the check above exists to catch," >&2
        echo "and until 2026-10-06 this message prescribed it as the remedy." >&2
        exit 1
    }
    rcopy "$MONITOR_PUB" "$CUBOX_USER@$CUBOX_IP:$SRC/monitor_id.pub"
    echo "    authorised monitor key:  $(ssh-keygen -l -f "$MONITOR_PUB" | awk '{print $2}')"

    remote "chmod +x $SRC/native-build-worker.sh"

    # -----------------------------------------------------------------------
    echo ""
    echo "==> Launching the native build"
    # -----------------------------------------------------------------------
    # Detached with setsid so it survives this SSH session ending. A build that
    # dies because a laptop closed its lid, three hours into an FFmpeg compile,
    # is the failure this avoids.
    # The site values ride the launch environment, and from there through `env`
    # into the worker, through chroot, into provision-rootfs.sh. `chroot` does not
    # sanitise the environment, and a variable set by `env` is already exported,
    # so nothing in between has to re-export them -- but if the worker ever grows
    # an `env -i` or a login shell, THIS is the line that stops working, and the
    # symptom will be provision-rootfs.sh stopping on its `:?` assertions rather
    # than a silently wrong image. That is the intended failure direction.
    remote "rm -f $LOG; setsid nohup env DISK='$DISK' FORCE='$FORCE' MAKE_JOBS='$MAKE_JOBS' \
        BACKUP_IP='$BACKUP_IP' GATEWAY_IP='$GATEWAY_IP' SHARED_EXPORT='$SHARED_EXPORT' \
        STORAGE_IP='$STORAGE_IP' RECORDINGS_PATH='$RECORDINGS_PATH' \
        TRANSCODED_PATH='$TRANSCODED_PATH' \
        /bin/bash $SRC/native-build-worker.sh </dev/null >$LOG 2>&1 & disown; sleep 2; echo launched"

    sleep 3
    # Only a positive "not running" is a failure here. An unreachable box right
    # after a launch is ambiguous -- the worker may be starting fine -- and
    # killing the run on that would be a false alarm. The follow loop below
    # resolves it either way.
    WS=0; worker_state || WS=$?
    if (( WS == 1 )); then
        echo "ERROR: the worker exited immediately. Its log:" >&2
        remote "cat $LOG" >&2 || true
        exit 1
    fi
    echo "    running as pid $(remote 'pgrep -f "[n]ative-build-worker.sh" | head -1')"
    echo "    log: $CUBOX_USER@$CUBOX_IP:$LOG"
fi

# ---------------------------------------------------------------------------
echo ""
echo "==> Following the build (detach any time with Ctrl-C; it keeps running)"
echo "    Reattach with: ./scripts/07-build-native.sh $CUBOX_ID --status"
echo ""
# ---------------------------------------------------------------------------
# Poll rather than `tail -f`: this way the exit condition is a line in the log
# rather than the SSH channel closing, so a dropped connection does not look
# like a finished build.
SEEN=0
while true; do
    TOTAL="$(remote "wc -l < $LOG" 2>/dev/null || echo 0)"
    if (( TOTAL > SEEN )); then
        remote "sed -n '$((SEEN + 1)),${TOTAL}p' $LOG" 2>/dev/null || true
        SEEN="$TOTAL"
    fi

    if remote "grep -q 'NATIVE BUILD OK' $LOG" 2>/dev/null; then
        echo ""
        echo "==> Native build finished successfully."
        break
    fi

    WS=0; worker_state || WS=$?
    case "$WS" in
        0) : ;;
        1) echo ""
           echo "ERROR: the worker is gone and the log has no success line." >&2
           remote "tail -30 $LOG" >&2 || true
           exit 1 ;;
        *) echo ""
           echo "WARNING: lost contact with $CUBOX_ID; cannot tell whether the build is still running." >&2
           echo "Exit 2 is 'unknown', not 'failed'. The build very likely continues." >&2
           echo "Reattach with: ./scripts/07-build-native.sh $CUBOX_ID --status" >&2
           exit 2 ;;
    esac

    sleep "$POLL_INTERVAL"
done

cat <<EOF

Next: publish the freshly built tree to Backup-NAS.

  ./scripts/08-publish-rootfs.sh $CUBOX_ID

That rsyncs the tree from the CuBox to nfsroot.new on the NAS, regenerates
nothing, and swaps it in atomically. Afterwards reboot the CuBox and verify:

  ./scripts/05-verify-boot.sh $CUBOX_ID
EOF

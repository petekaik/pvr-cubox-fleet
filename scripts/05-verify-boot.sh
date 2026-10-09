#!/bin/bash
# 05-verify-boot.sh
# Verify a CuBox booted correctly: the NFS root and its writable tmpfs layers,
# non-root reads, VPU device, state persistence, and the offline transcode worker.
#
# These boxes no longer run a Jellyfin server -- transcoded content is served by
# the containerized Jellyfin on Storage-NAS (retired 2026-09-25). The VPU FFmpeg
# check further down is unrelated to that removal and still runs: the transcode
# worker drives it.
#
# Usage: ./scripts/05-verify-boot.sh [cubox-id ...]
#   With no args: checks every configured device (cubox-1 and cubox-2). A device
#   that is DOWN counts as a failure -- name one explicitly to check it alone.
#
# Examples:
#   ./scripts/05-verify-boot.sh
#   ./scripts/05-verify-boot.sh cubox-1
#
# Exits non-zero if any check fails, so this is usable as a deployment gate.

set -uo pipefail
# NOTE: deliberately not `set -e`. Failures are collected and reported rather
# than aborting at the first one -- a partially booted box is exactly the case
# this script exists to diagnose.

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
#
# Fatal rather than defaulted even though this script reports rather than acts: a
# verifier pointed at a guessed address reports confidently about a machine that
# is not in the fleet, which is worse than refusing to run.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require STORAGE_IP       "the media host"
fleet_require RECORDINGS_PATH  "the recordings tree on Storage-NAS"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"
# ConnectTimeout bounds the HANDSHAKE only. ServerAliveInterval is the cheaper
# of the two session guards (it costs nothing when the session is healthy); it
# catches a server that has stopped answering, but NOT a remote command that
# never returns while sshd keeps answering keepalives -- Remote() carries a
# client-side deadline for that. See the comment on remote().
SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o BatchMode=yes
          -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
REMOTE_MAX="${REMOTE_MAX:-30}"

FAILURES=0
UNKNOWNS=0
CHECKS=0
UNKNOWN_LIST=()

# Where this script lives, so the shared-layer section can compare a box's
# delivered file against the REPO's copy (item 64 -- box-against-layer is
# byte-identical by construction and proves only that the copy happened).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# macOS has `md5 -q`; Linux has `md5sum`. Getting this wrong makes the drift
# check below report a spurious FAIL on one platform or the other, which is
# item 72's shape -- a permanent false FAIL is worse than no check.
md5_file() {
    case "$(uname -s)" in
        Darwin) md5 -q "$1" 2>/dev/null ;;
        *)      md5sum "$1" 2>/dev/null | cut -d' ' -f1 ;;
    esac
}

# cubox-id -> address. bash 3.2 has no associative arrays. The role name is the
# stable handle, the address is a .env parameter; keep in step with 02, 04, 07,
# 08, 11 and 16.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

# ping -W is MILLISECONDS on macOS but SECONDS on Linux. Getting this wrong
# makes a healthy box report as down.
ping_once() {
    case "$(uname -s)" in
        Darwin) ping -c 1 -W 1500 "$1" >/dev/null 2>&1 ;;
        *)      ping -c 1 -W 2    "$1" >/dev/null 2>&1 ;;
    esac
}

ok()   { CHECKS=$((CHECKS + 1)); echo "  [ ok ] $*"; }
bad()  { CHECKS=$((CHECKS + 1)); FAILURES=$((FAILURES + 1)); echo "  [FAIL] $*"; }
info() { echo "  [info] $*"; }

# A check that could not be ANSWERED is neither a pass nor a failure. It must be
# visible and it must not exit 0 -- reporting it as a pass is the always-true gate
# of docs/08-forensic-lessons.md item 28; reporting it as a FAIL is the defect this exists to fix.
unknown() {
    CHECKS=$((CHECKS + 1)); UNKNOWNS=$((UNKNOWNS + 1))
    UNKNOWN_LIST+=("$1")
    echo "  [????] $*"
}

# ssh with BOTH a handshake deadline and a session deadline.
#
# ConnectTimeout covers only the TCP/handshake phase. Once the connection is
# ESTABLISHED nothing bounds it: a session that stalls -- no data, no FIN, no RST
# -- makes ssh wait FOREVER, and `set -uo pipefail` has nothing to time out.
# Measured on 2026-09-23: two verify runs sat for 2h23m on
#
#   ssh ... root@<cubox-1> systemctl show -p ExecStop --value networking.service
#
# with the socket ESTABLISHED and nothing queued in either direction, while the
# box answered the identical command in well under a second and reported 12:48
# uptime and a 0.00 load average. The box was healthy; the session was dead. A
# gate that hangs is worse than a gate that is wrong, because it never returns
# and says nothing at all.
#
# macOS ships no `timeout` (and no `gtimeout`), hence the watchdog subshell.
#
# A watchdog kill is reported as 255 -- "could not ask" -- and NOT as the
# command's own answer. SIGTERM gives ssh status 143 (128+15), which would
# otherwise be a non-zero status and read as a content failure, i.e. as the box
# being wrong.
remote() {
    local ip="$1" cmd="$2" rc pid wd
    ssh "${SSH_OPTS[@]}" "root@$ip" "$cmd" 2>/dev/null &
    pid=$!
    # The watchdog's OWN stdio must be redirected, and that redirect is
    # load-bearing rather than tidiness. Without it the subshell inherits this
    # function's stdout -- and when remote() is called inside a command
    # substitution, which it is ~20 times below, the orphaned `sleep` holds the
    # substitution pipe's write end open, so $( ... ) cannot complete until the
    # sleep exits, no matter how fast ssh itself returned. Every such call then
    # costs a flat REMOTE_MAX=30s. Measured on cubox-1, same box, same command,
    # inside $( ): 30s without the redirect, 1s with it. The watchdog still
    # fires and still kills; only its stdio changes.
    ( sleep "$REMOTE_MAX"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 &
    wd=$!
    # 2>/dev/null on the wait is not decoration: when the watchdog fires, bash
    # prints its own "Terminated: 15 ssh ..." job notice, which reads like the
    # script failing. Verified that the redirect suppresses the notice and leaves
    # the status intact (255, via the 143 mapping below).
    wait "$pid" 2>/dev/null; rc=$?
    kill -TERM "$wd" 2>/dev/null
    wait "$wd" 2>/dev/null
    if (( rc == 143 )); then rc=255; fi
    return "$rc"
}

# Three-valued remote test. DO NOT use `if remote ...` directly: see below.
#
#   returns 0  the command ran, the condition holds
#   returns 1  the command ran, the condition does not hold  -> a real FAIL
#   returns 2  the command could NOT be run                  -> UNKNOWN
#
# `ssh` exits 255 for its OWN failures -- unreachable, refused, auth, or simply a
# handshake that outran ConnectTimeout -- and passes the remote command's status
# through otherwise. A bare `if remote ...; then ok; else bad; fi` therefore
# collapses "the answer is no" with "I could not ask", and reports a healthy box
# as broken. That is exactly what happened on 2026-09-22: a transient ssh failure
# produced `[FAIL] /var/lib/jellyfin is not tmpfs` against a tmpfs mount that was
# active, correct and un-restarted for the whole run. docs/08-forensic-lessons.md item 46.
#
# 255 is the tell, and it is the ONLY thing treated as unknown: any other status
# is the remote command's own answer (grep's 1 for no match, test's 1, and so on).
#
# Retried once before being believed, because the observed trigger is a rare and
# load-dependent handshake timeout rather than a persistent fault -- and because
# remote() opens a fresh connection per check (no ControlMaster), so a fleet run
# is ~82 handshakes against a 1 GHz Cortex-A9.
remote_check() {
    local ip="$1" cmd="$2" rc
    remote "$ip" "$cmd"; rc=$?
    if (( rc == 255 )); then
        remote "$ip" "$cmd"; rc=$?
    fi
    if (( rc == 255 )); then return 2; fi
    if (( rc == 0 )); then return 0; fi
    return 1
}

# Report a three-valued remote check in one line. Callers that need extra
# explanatory output on failure should call remote_check directly and case on it.
#   check_remote <ip> <cmd> <ok-message> <fail-message>
check_remote() {
    local ip="$1" cmd="$2" okmsg="$3" failmsg="$4" rc
    remote_check "$ip" "$cmd"; rc=$?
    case "$rc" in
        0) ok      "$okmsg" ;;
        1) bad     "$failmsg" ;;
        *) unknown "$failmsg" ;;
    esac
    return "$rc"
}

verify_one() {
    local CUBOX_ID="$1"
    local CUBOX_IP
    CUBOX_IP="$(ip_for "$CUBOX_ID")" || { bad "unknown cubox-id: $CUBOX_ID"; return 1; }

    echo ""
    echo "============================================================"
    echo " $CUBOX_ID  ($CUBOX_IP)"
    echo "============================================================"

    # --- Reachability -------------------------------------------------------
    echo ""
    echo "Network"
    local up=0
    for _ in 1 2 3 4 5 6; do
        if ping_once "$CUBOX_IP"; then up=1; break; fi
        sleep 5
    done
    if (( up )); then
        ok "$CUBOX_IP responds to ping"
    else
        bad "$CUBOX_IP does not respond to ping"
        echo "       A CuBox that never appears usually means: no boot.scr found"
        echo "       on the SD card, TFTP unreachable, or the NFS export missing."
        echo "       Connect a serial console at 115200 baud to see why."
        return 1
    fi

    # RETRIED, because this is the gate every other check sits behind. It used to be
    # a bare `if ! remote ... true`, which both skipped the retry remote_check()
    # exists to provide and asserted a cause -- "sshd is not up, or the host keys
    # were not restored" -- where the load-dependent handshake timeout is equally
    # consistent. One dropped handshake aborted the whole per-box run, before the
    # ~40 checks that follow, none of which it retried for either.
    if ! remote_check "$CUBOX_IP" true; then
        bad "SSH to root@$CUBOX_IP failed (retried once)"
        echo "       Ping works but SSH does not. Either the box booted without sshd"
        echo "       up, or the per-device host keys were not restored -- or this is"
        echo "       the load-dependent handshake timeout the retry absorbs and it"
        echo "       happened twice. Nothing behind this gate was checked."
        return 1
    fi
    ok "SSH reachable"
    info "$(remote "$CUBOX_IP" 'uname -sr')"

    # --- Root filesystem ----------------------------------------------------
    #
    # The layout under test: / is a READ-ONLY NFS mount with NOTHING layered over
    # it, and every writable path is an explicit tmpfs mounted by the boot hook
    # (configs/initramfs/scripts/nfs-bottom/cubox-overlay).
    #
    # There is deliberately no overlayfs any more. Overlayfs over an NFSv3 lower
    # makes EVERY non-root read fail with EOPNOTSUPP (95): jellyfin.service died
    # with status=203/EXIT_EXEC because its own binary was unreadable to the user
    # it runs as, apt could not use its _apt sandbox, and every User= unit on the
    # fleet failed the same way. docs/08-forensic-lessons.md item 22 has the measurement matrix. If
    # this script ever reports "/ is an overlay" again, read that item before
    # "fixing" it back.
    echo ""
    echo "Root filesystem"
    local root_line
    root_line="$(remote "$CUBOX_IP" "grep -m1 ' / ' /proc/mounts")"

    if [[ -z "$root_line" ]]; then
        bad "cannot determine what / is mounted as"
        info "see 'dmesg | grep cubox-overlay' on the box"
    elif [[ "$root_line" == *" nfs "* || "$root_line" == *" nfs4 "* ]]; then
        ok "/ is an NFS mount"
        if [[ "$root_line" == *" ro,"* ]]; then
            ok "/ is read-only (as exported)"
        else
            bad "/ is mounted read-WRITE; writes would land on the shared rootfs: $root_line"
        fi
    elif [[ "$root_line" == *" overlay "* ]]; then
        bad "/ is still an overlay -- the old boot path is in place"
        info "overlayfs over an NFSv3 lower breaks every non-root read (docs/08-forensic-lessons.md item 22)"
    else
        bad "/ is not NFS: $root_line"
    fi

    # Every writable path, and why each exists. /etc is the only one with
    # CONTENTS -- it is seeded from a cpio archive baked into the image. The
    # others are regenerable, so an empty tmpfs is correct for them.
    local d
    for d in /etc /tmp /var/tmp /var/log /build; do
        check_remote "$CUBOX_IP" "grep -q ' $d tmpfs ' /proc/mounts" \
            "$d is tmpfs" \
            "$d is not tmpfs -- since / is read-only, it is not writable at all"
    done

    # /etc must be both SEEDED and writable. A tmpfs that mounted but whose
    # extraction failed is the dangerous case: it looks mounted, and it is empty.
    # A box with no /etc/passwd cannot be logged into and has no console.
    remote_check "$CUBOX_IP" 'test -s /etc/passwd && test -s /etc/nsswitch.conf && test -s /etc/fstab'
    case $? in
        0) ok "/etc is seeded (passwd, nsswitch.conf, fstab all present)" ;;
        1) bad "/etc is missing passwd/nsswitch.conf/fstab -- the seed did not extract"
           info "see 'dmesg | grep cubox-overlay' for the 'ABORT step1' line" ;;
        *) unknown "/etc seed state could not be read" ;;
    esac

    check_remote "$CUBOX_IP" 'touch /etc/.cubox-write-test && rm -f /etc/.cubox-write-test' \
        "/etc is writable" "/etc is not writable"

    # --- THE REGRESSION TEST FOR THIS ENTIRE CHANGE -------------------------
    # Reading a file on the NFS root AS A NON-ROOT USER is precisely the
    # operation overlayfs used to break. Root was never affected, so a root-only
    # check proves nothing about whether the defect is gone. /usr/lib/os-release
    # lives on the NFS lower and is world-readable.
    echo ""
    echo "Non-root reads (the defect this boot path exists to fix)"
    remote_check "$CUBOX_IP" 'runuser -u nobody -- cat /usr/lib/os-release >/dev/null 2>&1'
    case $? in
        0) ok "a non-root user can read a file on the NFS root" ;;
        1) bad "a non-root user CANNOT read the NFS root -- EOPNOTSUPP is back"
           info "that is docs/08-forensic-lessons.md item 22. Do NOT chase NFS, the export or the mounter;"
           info "the variable is the LAYERING, and there should be no layering to find." ;;
        *) unknown "non-root read of the NFS root could not be tested" ;;
    esac
    # `_apt` alone now. The jellyfin user went away with the bare-metal server
    # (retired 2026-09-25) -- it was one of the two victims of item 22, and the
    # other is still here, so the regression test keeps its teeth. The loop keeps
    # its shape so that a future User= account which has to read the NFS root is
    # one word away from being covered.
    local u
    for u in _apt; do
        remote "$CUBOX_IP" "id -u $u >/dev/null 2>&1" || continue
        check_remote "$CUBOX_IP" "runuser -u $u -- cat /usr/lib/os-release >/dev/null 2>&1" \
            "the $u user can read the NFS root" \
            "the $u user cannot read the NFS root"
    done

    # --- Shutdown safety ----------------------------------------------------
    #
    # docs/08-forensic-lessons.md item 27. / is NFS, so anything that flushes eth0's address during
    # shutdown makes every RPC afterwards block in D state forever: PID1 never
    # reaches systemd-shutdown, the hardware watchdog is never armed, and the box
    # hangs until it is power-cycled or SysRq-B'd. TWO units run ifdown at stop
    # and both must be neutered -- fixing only one just moves the hang to the
    # other. This is cheap to assert here and expensive to discover by rebooting,
    # and it is the one check whose failure costs a hung box rather than a
    # reported error.
    #
    # The FIRST check is the load-bearing one. ifupdown reads its file at runtime,
    # so an absent eth0 stanza neutralises both callers with no daemon-reload and
    # no rootfs rebuild -- it is the only variant of this fix that survives a fresh
    # boot. With no stanza, udev's ifupdown-hotplug bails at
    # `ifquery --allow hotplug -l eth0` before it can start ifup@eth0.service, so
    # the unit never runs, never fails, and eth0 never reaches ifstate -- which is
    # the entry `ifdown -a` walks.
    # --- kernel cmdline ------------------------------------------------------
    #
    # The nfsroot= options are parsed by klibc's nfsmount inside the INITRAMFS,
    # not by mount.nfs. Its entire vocabulary is
    #
    #     hard nfsvers noac nocto nointr nolock retrans rsize soft timeo wsize
    #
    # and `vers=` (util-linux's spelling) and `tcp` (klibc is UDP-only) are both
    # valid for mount.nfs and fatal here. The mount then fails BEFORE sending a
    # packet, so the box resets on the i.MX6 watchdog with no console output --
    # on the wire, indistinguishable from a dead NFS server.
    #
    # scripts/04-flash-cubox.sh now refuses to flash a card carrying such a
    # cmdline. This is the same question asked of the card that actually booted,
    # which is the only thing that covers a card flashed before that gate
    # existed.
    #
    # NETDEV comes from field 6 of the kernel's own ip= parameter -- the same
    # field configure_networking() uses, so it cannot disagree with what booted.
    # It is consumed by the shutdown section below, which must name the interface
    # that carries the NFS root rather than assuming eth0.
    echo ""
    echo "Kernel cmdline"
    local CMDLINE NFSROOT_TOKEN IP_ARG NETDEV _x _opt _name _rest _bad _n
    NETDEV=""
    NFSROOT_TOKEN=""
    IP_ARG=""
    CMDLINE="$(remote "$CUBOX_IP" 'cat /proc/cmdline' || true)"

    if [[ -z "$CMDLINE" ]]; then
        bad "could not read /proc/cmdline from $CUBOX_IP, so the boot parameters are UNKNOWN"
    else
        for _x in $CMDLINE; do
            case "$_x" in
                nfsroot=*) NFSROOT_TOKEN="${_x#nfsroot=}" ;;
                ip=*)      IP_ARG="${_x#ip=}" ;;
            esac
        done

        if [[ -z "$NFSROOT_TOKEN" ]]; then
            bad "the booted cmdline carries no nfsroot="
        else
            _bad=""
            _n=0
            _rest="${NFSROOT_TOKEN#*,}"
            if [[ "$_rest" == "$NFSROOT_TOKEN" ]]; then
                bad "nfsroot= carries no options at all -- nolock is required (no rpc.statd in the initramfs)"
            else
                while [[ -n "$_rest" ]]; do
                    if [[ "$_rest" == *,* ]]; then
                        _opt="${_rest%%,*}"
                        _rest="${_rest#*,}"
                    else
                        _opt="$_rest"
                        _rest=""
                    fi
                    [[ -z "$_opt" ]] && continue
                    _n=$((_n + 1))
                    _name="${_opt%%=*}"
                    case "$_name" in
                        hard|nfsvers|noac|nocto|nointr|nolock|retrans|rsize|soft|timeo|wsize) ;;
                        *) _bad="$_bad $_opt" ;;
                    esac
                done
                if [[ "$_n" -eq 0 ]]; then
                    bad "nfsroot= options parsed to nothing -- this check cannot express the question"
                elif [[ -n "$_bad" ]]; then
                    bad "nfsroot= carries options klibc's nfsmount rejects:$_bad"
                    info "the mount fails before a packet is sent; use nfsvers=, never vers=,"
                    info "and there is no TCP option at all. Re-flash with 04."
                else
                    ok "nfsroot= options are all in klibc's vocabulary ($_n checked)"
                fi
            fi
        fi

        # Field 6 of ip=<client>:<server>:<gw>:<netmask>:<hostname>:<device>:<autoconf>
        if [[ -n "$IP_ARG" ]]; then
            _rest="$IP_ARG"
            _n=0
            while [[ "$_n" -lt 5 && -n "$_rest" ]]; do
                if [[ "$_rest" == *:* ]]; then
                    _rest="${_rest#*:}"
                else
                    _rest=""
                fi
                _n=$((_n + 1))
            done
            NETDEV="${_rest%%:*}"
        fi
        # Guard the 6-vs-7-field ambiguity: with the hostname AND device both
        # empty, field 6 of "ip=a:b:c:d::off" is the literal "off". Ask the box
        # whether the derived name is a real interface rather than trusting the
        # parse -- a wrong name here would aim the shutdown checks at a unit that
        # cannot exist.
        if [[ -n "$NETDEV" ]] && ! remote "$CUBOX_IP" "test -d /sys/class/net/$NETDEV"; then
            info "ip= field 6 parsed as '$NETDEV', which is not an interface on this box"
            NETDEV=""
        fi
        if [[ -z "$NETDEV" ]]; then
            NETDEV="$(remote "$CUBOX_IP" 'for p in /sys/class/net/*; do n=${p##*/}; [ "$n" = lo ] && continue; echo "$n"; break; done' || true)"
        fi
        if [[ -n "$NETDEV" ]]; then
            ok "the booted interface is $NETDEV (from ip=)"
        else
            info "could not determine the boot interface from ip= or /sys/class/net"
        fi
    fi
    [[ -z "$NETDEV" ]] && NETDEV="eth0"

    echo ""
    echo "Shutdown safety (the box must stay rebootable)"
    # NOTE the inverted polarity: here a MATCH is the failure. rc=2 (unknown) must
    # not fall into either branch -- reading it as "no stanza" would report the
    # shutdown hang as fixed on the strength of a dropped connection.
    remote_check "$CUBOX_IP" "grep -qE \"^[[:space:]]*(allow-hotplug|auto)[[:space:]]+$NETDEV\" /etc/network/interfaces"
    case $? in
        0) bad "$NETDEV still has a stanza in /etc/network/interfaces -- the next reboot will hang"
           info "the stanza is what puts $NETDEV in ifstate, which is what ifdown -a walks"
           info "delete it in scripts/03-build-state.sh, re-run that script, and make the"
           info "live file match -- cubox-state's save_etc rsyncs it back every 15 minutes" ;;
        1) ok "$NETDEV has no stanza in /etc/network/interfaces (both ifdown callers skip it)" ;;
        *) unknown "/etc/network/interfaces could not be read, so the shutdown hang is UNTESTED" ;;
    esac

    # Second line: the ExecStop= drop-ins. These need a reload to apply, so a box
    # that has just booted can report them present and correct while systemd is
    # still using the stock ExecStop -- that is exactly how this was once
    # misdiagnosed as fixed. Assert both the file and that systemd has read it.
    #
    # The instance name follows NETDEV rather than being hardcoded, because a
    # renamed interface would silently take ifup@<newname>.service out of this
    # defence -- item 27's failure shape, where the box works until a shutdown
    # and then stops forever. The initramfs hook derives the same name the same
    # way; on eth0 boxes this is identical to what it replaced.
    # These two read a VALUE rather than testing a condition, so a dropped ssh
    # shows up as an empty string -- which is indistinguishable from "there is no
    # ExecStop" and would report a hung-reboot hazard as clear. The status is
    # therefore captured separately, which a command substitution cannot do.
    local unit why reload rc
    for unit in "ifup@${NETDEV}.service" networking.service; do
        why="$(remote "$CUBOX_IP" "systemctl show -p ExecStop --value $unit")"; rc=$?
        if (( rc == 255 )); then
            unknown "$unit ExecStop could not be read"
        elif [[ -z "$why" ]]; then
            ok "$unit has no ExecStop"
        else
            info "$unit still runs '$why' on stop (covered by the stanza check above)"
        fi
    done
    for unit in "ifup@${NETDEV}.service" networking.service; do
        reload="$(remote "$CUBOX_IP" "systemctl show -p NeedDaemonReload --value $unit")"; rc=$?
        if (( rc == 255 )); then
            unknown "$unit reload state could not be read"
        elif [[ "$reload" == "yes" ]]; then
            bad "$unit has unread unit files -- restored config is on disk and inert"
            info "that is every unit the state export delivers, not just this one."
            info "The reboot hazard itself is covered by the stanza check above, so this"
            info "is latent rather than dangerous."
            info "Expected until the next rootfs rebuild: restore_etc() now ends with a"
            info "daemon-reload, but that fix lives in the IMAGE copy of cubox-state and"
            info "the image on the NAS predates it. Rebuilding is the only way to land it."
        fi
    done
    remote_check "$CUBOX_IP" 'test -s /etc/systemd/system/networking.service.d/override.conf'
    case $? in
        0) ok "the networking.service override is in place on the device" ;;
        1) info "networking.service.d/override.conf is missing (defence in depth only;"
           info "the stanza check above is the one that matters)" ;;
        *) unknown "the networking.service override could not be checked" ;;
    esac

    # --- systemd unit health -------------------------------------------------
    #
    # docs/08-forensic-lessons.md item 36. Six units failed on EVERY boot and nothing reported it,
    # because a `failed` unit is not a boot failure -- the box comes up and
    # serves Jellyfin normally. All six were one fault: a path that needs to be
    # writable sitting on the read-only NFS root.
    #
    # The check is deliberately NOT "are any units failed". That is true on a
    # healthy fleet too until this is fixed, and it says nothing about what is
    # wrong or what to do. Two narrower assertions state the intent instead:
    #
    #   * logind is ACTIVE. It wants StateDirectory=systemd/linger under
    #     /var/lib/systemd, and without a writable one it dies with
    #     238/EXIT_STATE_DIRECTORY. Being dead is very likely why `systemctl
    #     reboot` reports failure while rebooting anyway -- there is no
    #     org.freedesktop.login1 to talk to, so it falls back (item 48).
    #   * the housekeeping units are MASKED, because on a read-only root they can
    #     only ever fail, on a timer, forever. Giving them storage would only let
    #     them succeed at doing something pointless.
    echo ""
    echo "systemd units"
    local st
    st="$(remote "$CUBOX_IP" 'systemctl is-active systemd-logind')"
    if [[ "$st" == "active" ]]; then
        ok "systemd-logind is active"
    else
        bad "systemd-logind is '$st' -- /var/lib/systemd is not writable"
        info "expect status=238/EXIT_STATE_DIRECTORY. 238 is STATE_DIRECTORY, not"
        info "RUNTIME_DIRECTORY (240) -- /run/systemd IS writable on this box."
        info "the boot hook must mount a tmpfs over /var/lib/systemd"
    fi

    # is-enabled, not is-active: a masked unit is neither active nor failed, and
    # `systemctl --failed` cannot see it either way. `is-enabled` is the only one
    # of the three that answers the question being asked here.
    for unit in logrotate.timer dpkg-db-backup.timer \
                apt-daily.timer apt-daily-upgrade.timer; do
        st="$(remote "$CUBOX_IP" "systemctl is-enabled $unit 2>&1")"
        if [[ "$st" == "masked" ]]; then
            ok "$unit is masked"
        else
            bad "$unit is '$st', expected masked"
            info "on a read-only root these can only fail, repeatedly. Masking is a"
            info "symlink to /dev/null in /etc/systemd/system, written by"
            info "provision-rootfs.sh -- so it needs a rootfs rebuild to land."
        fi
    done

    # The clock -- and this is the SAME fault as logind above, not a second one.
    # systemd-timesyncd declares StateDirectory=systemd/timesync, dies with the
    # identical 238 on a read-only root, and never opens a socket. docs/08 item 23
    # chased this for a long time as "no NTP client is installed"; the client
    # was installed and enabled the whole time, and synced within ~5 seconds of a
    # 16M tmpfs being mounted over /var/lib/systemd by hand. So a wrong clock is
    # evidence about the /var/lib/systemd mount, not about NTP.
    #
    # is-ACTIVE, never is-enabled. `is-enabled systemd-timesyncd` answers
    # `enabled` on every boot and reads exactly like a solved problem, while
    # is-active answers `failed`. Only the second asks "is the clock syncing",
    # and checking the first is how this stayed open for so long.
    st="$(remote "$CUBOX_IP" 'systemctl is-active systemd-timesyncd')"
    if [[ "$st" == "active" ]]; then
        ok "systemd-timesyncd is active"
    else
        bad "systemd-timesyncd is '$st' -- the clock cannot sync"
        info "expect status=238/EXIT_STATE_DIRECTORY, the same as logind: it wants"
        info "StateDirectory=systemd/timesync under /var/lib/systemd."
    fi

    # And the question that actually matters: is the time RIGHT. An active unit
    # proves only that it started -- it may not have synced yet -- and with no RTC
    # on this board every boot restarts from systemd's clock-epoch floor (the
    # rootfs build time) until it does. A months-wrong clock is also a hard gate
    # on the native build, because apt rejects Release files past Valid-Until.
    #
    # Three answers, not two -- docs/08-forensic-lessons.md item 32. A failed ssh must not be read
    # as "the clock is wrong".
    #
    # The two clocks must also be sampled CLOSE TOGETHER, or the difference
    # measures the MAC'S SLEEP rather than the box's clock. remote() returns when
    # ssh returns, which after a Maintenance Sleep can be an hour later, while the
    # box answered immediately. Measured 2026-09-23: this check reported a skew of
    # 1575 s -- which is exactly the Mac's 14:02:07 -> 14:28:15 sleep window read
    # out of `pmset -g log` -- against a box whose clock was 1 s off the whole
    # time. The box logged the ssh for the epoch at 11:02:09 UTC and the `date -u`
    # below at 11:28:24 UTC, with nothing in between. So the reference is the
    # epoch taken BEFORE the ssh is issued (the box runs its `date` within a
    # handshake of that, sub-second on this LAN), and the bracket width is what
    # says whether that reference means anything at all.
    #
    # And the magnitude must NOT be rendered as `$(( skew / 3600 ))`: integer
    # division turns every skew from 301 s to 3599 s into `0h`, which reads as
    # "the clock is perfect" in the same breath as failing it. That rendering is
    # what made the measurement above so hard to read in the first place.
    local mac_before mac_after box_out box_epoch box_human="" epoch_rc=0
    mac_before="$(date +%s)"
    box_out="$(remote "$CUBOX_IP" 'date +%s; date -u')" || epoch_rc=$?
    mac_after="$(date +%s)"
    # Both values come from ONE round-trip, so the printed time is guaranteed to
    # be the instant that was measured. The old form fetched `date -u` in a
    # separate ssh, which a sleep could push arbitrarily far from the epoch it
    # was being compared against.
    box_epoch="${box_out%%$'\n'*}"
    if [[ "$box_out" == *$'\n'* ]]; then box_human="${box_out#*$'\n'}"; fi

    if (( epoch_rc != 0 )) || [[ -z "$box_epoch" ]]; then
        # unknown(), not info(): this says the clock is UNVERIFIED, and info()
        # increments nothing, so the gate would exit 0 on a box whose clock it
        # never managed to read. That is the always-true gate of item 28 with the
        # sign flipped -- the same defect as the false FAIL above, mirrored.
        unknown "cannot read the clock on $CUBOX_IP (rc=$epoch_rc) -- clock state UNKNOWN, re-run"
    elif (( mac_after - mac_before > 60 )); then
        # The probe straddled a sleep, so the two clocks were not sampled at
        # comparable instants. Neither answer is available -- and a suspended
        # laptop and a box with a wrong clock are indistinguishable from here, so
        # this is the UNKNOWN case and deliberately not a FAIL.
        unknown "clock on $CUBOX_IP could not be compared -- the probe spanned $(( mac_after - mac_before ))s (the Mac slept); re-run on AC power"
    else
        local skew=$(( mac_before - box_epoch ))
        if (( skew < 0 )); then skew=$(( -skew )); fi
        if (( skew <= 300 )); then
            ok "clock agrees with the Mac to within ${skew}s"
        else
            bad "clock is out by ${skew}s ($(( skew / 60 )) min) -- the box reads ${box_human:-$box_epoch}"
            info "both clocks were sampled within $(( mac_after - mac_before ))s of each other,"
            info "so this is the box and not the probe. systemd-timesyncd is active above"
            info "and syncs within seconds of /var/lib/systemd becoming writable, so a"
            info "wrong clock now means that mount failed -- not that NTP is missing."
        fi
    fi

    # --- Identity and state -------------------------------------------------
    echo ""
    echo "Per-device state"
    # Three-valued, like the /mnt/state check five lines below it: a dropped ssh
    # leaves $hostname_now empty and used to be reported as "hostname is ''".
    local hostname_now rc
    hostname_now="$(remote "$CUBOX_IP" hostname)"; rc=$?
    if (( rc == 255 )); then
        hostname_now="$(remote "$CUBOX_IP" hostname)"; rc=$?
    fi
    if (( rc == 255 )); then
        unknown "hostname could not be read -- ssh failed twice"
    elif [[ "$hostname_now" == "$CUBOX_ID" ]]; then
        ok "hostname is $CUBOX_ID"
    else
        bad "hostname is '$hostname_now', expected '$CUBOX_ID'"
    fi

    remote_check "$CUBOX_IP" 'mountpoint -q /mnt/state'
    case $? in
        0) ok "/mnt/state is mounted"
           # NOT "expected on a first boot": 03-build-state.sh's own
           # `mkdir -p "$STATE_DIR"/etc/{network,ssh}` runs on every export it
           # builds, so /mnt/state/etc exists on a fresh one too. A missing etc/
           # is a fault, and a message calling it expected under a [FAIL] verdict
           # tells the operator to ignore the one signal that is right.
           check_remote "$CUBOX_IP" 'test -d /mnt/state/etc' \
               "state export contains restored configuration" \
               "/mnt/state/etc is missing -- the export is mounted but has no etc/" ;;
        1) bad "/mnt/state is not mounted -- persistence is off, reboots will lose the library"
           info "expected $BACKUP_IP:$BACKUP_CUBOX_DIR/state/$CUBOX_ID" ;;
        *) unknown "/mnt/state could not be checked -- persistence is UNKNOWN, not off" ;;
    esac

    # THE JELLYFIN TMPFS LOOPS LIVED HERE. Removed 2026-09-25 with the server.
    #
    # They asserted that /var/lib/jellyfin, /var/cache/jellyfin and
    # /var/log/jellyfin were tmpfs, because Jellyfin refuses an NFS data
    # directory outright. With no Jellyfin on the box those three directories no
    # longer exist -- provision-rootfs.sh stopped creating them -- so the same
    # three checks would report three [FAIL]s on every run against a perfectly
    # healthy fleet. That is the failure mode this project has paid for more than
    # once: a check that cannot be right trains the operator to walk past it.
    #
    # What replaces them is the mount the transcode worker actually depends on.
    # It is stated in THREE values rather than two, because during the changeover
    # the directory legitimately does not exist yet: the image on the NAS
    # predates Phase B. A missing directory is `info` and claims nothing; a
    # directory that exists but is not a mount is a real defect -- the automount
    # unit did not arm -- and is `bad`. The worker's own view of its output root
    # is reported separately in the transcode section below.
    remote_check "$CUBOX_IP" 'test -d /mnt/transcoded'
    case $? in
        0) check_remote "$CUBOX_IP" 'mountpoint -q /mnt/transcoded' \
               "/mnt/transcoded is mounted (the transcode output root)" \
               "/mnt/transcoded exists but is NOT a mount -- the automount did not arm" ;;
        1) info "/mnt/transcoded is absent -- this image predates Phase B, so the worker"
           info "falls back to /build/out, which is RAM and does not survive a reboot" ;;
        *) unknown "/mnt/transcoded could not be checked" ;;
    esac

    # --- The shared dynamic layer (T2) --------------------------------------
    #
    # ONE ssh for the whole section, matching the transcode block's reason: this
    # gate already spends ~45 handshakes per box against a 1 GHz Cortex-A9.
    #
    # THE FSTAB CHECK IS THE ONE THAT MATTERS MOST AND IT IS NOT THE IMAGE'S.
    # /etc/fstab is delivered WHOLE by the per-device state export and wins over
    # the image on every boot, so the line must be verified in the LIVE file. A
    # check against the image's copy would be green while the mount was absent --
    # trap 3, docs/08-forensic-lessons.md item 79. Note also that the mount is
    # `noauto` with no `x-systemd.automount`, so /mnt/shared appears in
    # /proc/mounts only AFTER something has read it: the applier mounts it
    # explicitly. An absent mount here on a healthy box is therefore possible
    # early in a boot, which is why the not-mounted case is not automatically bad.
    #
    # The probe must ALWAYS exit 0. remote() passes the remote status through, and
    # this block reads any non-zero as "could not ask", so a probe whose last
    # command fails would turn every answer into `unknown` -- item 32's collapse,
    # where "the answer is no" and "I could not ask" share a branch. Hence the
    # trailing `echo END=1`.
    echo ""
    echo "Shared dynamic layer (T2)"
    local S_OUT S_RC REPO_WORKER_MD5
    S_OUT="$(remote "$CUBOX_IP" '
        if [ -d /mnt/shared ]; then echo SHAREDDIR=1; else echo SHAREDDIR=0; fi
        if mountpoint -q /mnt/shared 2>/dev/null; then echo MOUNTED=1; else echo MOUNTED=0; fi
        if [ -f /etc/fstab ]; then
            echo FSTABLINE=$(grep -cF "/mnt/shared" /etc/fstab 2>/dev/null)
        else
            echo FSTABLINE=none
        fi
        echo APPLIED=$(cat /mnt/state/fleet/applied 2>/dev/null | tr -d "[:space:]")
        echo CURRENT=$(cat /mnt/shared/current 2>/dev/null | tr -d "[:space:]")
        echo UNITSTATE=$(systemctl is-active cubox-shared-apply.service 2>/dev/null)
        echo UNITRESULT=$(systemctl show -p Result --value cubox-shared-apply.service 2>/dev/null)
        echo UNITEXEC=$(systemctl show -p ExecMainStatus --value cubox-shared-apply.service 2>/dev/null)
        echo UNAVAIL=$(cat /mnt/state/fleet/shared-unavailable 2>/dev/null | tr -d "\n")
        if [ -f /etc/cubox-transcode/worker.sh ]; then
            echo WORKERMD5=$(md5sum /etc/cubox-transcode/worker.sh 2>/dev/null | cut -d" " -f1)
        else
            echo WORKERMD5=none
        fi
        if [ -f /mnt/state/fleet/applied.files ]; then
            echo COLLIDE=$(while read -r p; do
                [ -n "$p" ] || continue
                case "$p" in etc/*) [ -e "/mnt/state/$p" ] && echo "$p" ;; esac
            done < /mnt/state/fleet/applied.files | head -3 | tr "\n" ",")
        else
            echo COLLIDE=none
        fi
        echo END=1
    ')"
    S_RC=$?

    REPO_WORKER_MD5=""
    if [ -f "$SCRIPT_DIR/../configs/transcode/worker.sh" ]; then
        REPO_WORKER_MD5="$(md5_file "$SCRIPT_DIR/../configs/transcode/worker.sh")"
    fi

    if (( S_RC != 0 )); then
        unknown "the shared layer state could not be determined (ssh rc=$S_RC)"
    else
        local S_SHAREDDIR="" S_MOUNTED="" S_FSTABLINE="" S_APPLIED="" S_CURRENT=""
        local S_UNITSTATE="" S_UNITRESULT="" S_UNITEXEC="" S_UNAVAIL=""
        local S_WORKERMD5="" S_COLLIDE=""
        while IFS='=' read -r _k _v; do
            case "$_k" in
                SHAREDDIR)  S_SHAREDDIR="$_v" ;;
                MOUNTED)    S_MOUNTED="$_v" ;;
                FSTABLINE)  S_FSTABLINE="$_v" ;;
                APPLIED)    S_APPLIED="$_v" ;;
                CURRENT)    S_CURRENT="$_v" ;;
                UNITSTATE)  S_UNITSTATE="$_v" ;;
                UNITRESULT) S_UNITRESULT="$_v" ;;
                UNITEXEC)   S_UNITEXEC="$_v" ;;
                UNAVAIL)    S_UNAVAIL="$_v" ;;
                WORKERMD5)  S_WORKERMD5="$_v" ;;
                COLLIDE)    S_COLLIDE="$_v" ;;
            esac
        done <<< "$S_OUT"

        if [[ -z "$S_SHAREDDIR" ]]; then
            unknown "the shared-layer probe returned nothing usable (ssh rc=$S_RC)"
        elif [[ "$S_SHAREDDIR" != "1" ]]; then
            # The image predates the migration. `info`, never `bad` -- an
            # unconditional check here would fire identically on a correctly
            # configured pre-migration box and a broken one, and a check that says
            # the same thing either way trains the operator to walk past it.
            info "/mnt/shared does not exist -- this image predates the shared layer,"
            info "so there is nothing to apply and nothing to be behind on"
        else
            # 1. The fstab line, in the LIVE file. `none` means /etc/fstab itself is
            #    missing, which is its own fault; `0` is the trap-3 no-op.
            case "$S_FSTABLINE" in
                1) ok "the live /etc/fstab carries the /mnt/shared line" ;;
                0) bad "/etc/fstab has NO /mnt/shared line -- the mount cannot happen"
                   info "the image's copy does not help: /etc/fstab is delivered WHOLE"
                   info "by the state export and wins every boot (item 79). Fix it on"
                   info "the NAS, in state/$CUBOX_ID/etc/fstab, or re-run"
                   info "./scripts/03-build-state.sh $CUBOX_ID $CUBOX_IP --add-shared-mount" ;;
                *) unknown "whether /etc/fstab carries the /mnt/shared line could not be read" ;;
            esac

            # 2. Is it mounted, and is a failure recorded?
            case "$S_MOUNTED" in
                1) ok "/mnt/shared is mounted (the fleet's shared dynamic layer)" ;;
                0) if [[ -n "$S_UNAVAIL" ]]; then
                       bad "/mnt/shared is NOT mounted, and the applier recorded why: $S_UNAVAIL"
                       info "the box is running whatever the image and state gave it, which"
                       info "is a working box one generation behind -- not a dead one"
                   else
                       unknown "/mnt/shared is not mounted and no failure was recorded"
                       info "it is noauto with no automount, so it appears only after the"
                       info "applier reads it. Not-mounted on a healthy box is possible"
                       info "early in a boot; with no record it is UNKNOWN, never a FAIL"
                   fi ;;
                *) unknown "whether /mnt/shared is mounted could not be read" ;;
            esac

            # 3. The applier unit. THREE answers again: `no` is also systemd's
            #    default for a condition that was never evaluated (item 76), so an
            #    empty Result is `unknown`, and only `failed` with a non-zero exec
            #    status is `bad`.
            case "$S_UNITRESULT" in
                success) ok "cubox-shared-apply.service succeeded ($S_UNITSTATE)" ;;
                failed)  bad "cubox-shared-apply.service FAILED (ExecMainStatus=$S_UNITEXEC)"
                         info "the apply is non-fatal by design -- it must never fail the"
                         info "boot -- which is exactly why nothing else would report this" ;;
                "")      unknown "cubox-shared-apply.service Result is unset -- it has not"
                         info "been evaluated this boot. Not a failure (item 76)" ;;
                *)       unknown "cubox-shared-apply.service Result=$S_UNITRESULT" ;;
            esac

            # 4. applied == current. This is the check that catches a rollout that
            #    did not reach this box.
            if [[ -z "$S_APPLIED" || -z "$S_CURRENT" ]]; then
                unknown "the applied/current generation could not be read"
                info "applied='$S_APPLIED' current='$S_CURRENT'. A missing record is not"
                info "a fault: 03-build-state.sh --force and a state reset both destroy it"
            elif [[ "$S_APPLIED" == "$S_CURRENT" ]]; then
                ok "the applied generation matches the fleet's current ($S_APPLIED)"
            else
                bad "this box applied generation '$S_APPLIED' but the fleet is on '$S_CURRENT'"
                info "within one timer tick this is normal; a box that stays behind is not."
                info "The monitor's SharedLayerApplied check grades this with a grace" 
                info "window -- that check lives in <MONITOR_REPO> now"
            fi

            # 5. Disjointness (item 77). A path the applier owns that ALSO exists in
            #    the per-device export is a promotion: T3 will win on restore and the
            #    box stops tracking the fleet. Only answerable when both sides exist.
            case "$S_COLLIDE" in
                none|"") if [[ -n "$S_APPLIED" ]]; then
                             ok "no applied path collides with the per-device export"
                         else
                             info "disjointness not testable yet -- nothing recorded as applied"
                         fi ;;
                *)       bad "the shared layer and the per-device export both own: ${S_COLLIDE%,}"
                         info "this is the T2->T3 promotion (item 77): the state save copied"
                         info "the shared layer into per-device state, and T3 wins on restore" ;;
            esac

            # 6. worker.sh against the REPO -- the only non-tautological comparison
            #    (item 64). Compared only once a generation is applied, so the
            #    pre-migration window cannot produce a permanent false FAIL (item 72).
            if [[ -z "$REPO_WORKER_MD5" ]]; then
                info "configs/transcode/worker.sh not found locally -- drift not checked"
            elif [[ "$S_WORKERMD5" == "none" ]]; then
                info "no /etc/cubox-transcode/worker.sh on the box -- not enrolled"
            elif [[ "$S_APPLIED" != "$S_CURRENT" ]]; then
                info "worker.sh drift not graded while the box is behind on generations"
            elif [[ "$S_WORKERMD5" == "$REPO_WORKER_MD5" ]]; then
                ok "worker.sh matches the repo (md5 $S_WORKERMD5)"
            else
                bad "worker.sh does NOT match the repo"
                info "box:  $S_WORKERMD5"
                info "repo: $REPO_WORKER_MD5"
                info "compare box against REPO, never box against /mnt/shared -- the layer's"
                info "copy is byte-identical by construction and proves only that the copy"
                info "happened (item 64)"
            fi
        fi
    fi

    # --- VPU ----------------------------------------------------------------
    echo ""
    echo "VPU (this is the checkpoint that gates the whole project)"
    # THREE-VALUED, with the retry every other check gets. `remote()` maps ssh's own
    # failure to 255 and leaves stdout empty, so a bare `[[ -n "$mods" ]]` cannot
    # tell "the module is not loaded" from "I could not ask" -- on the checkpoint the
    # whole project is judged on. The firmware check below reasons about exactly this
    # in as many words; the module check above it had never been given the same
    # treatment. Written out rather than delegated to remote_check(), which discards
    # stdout and this check needs it.
    local mods rc
    mods="$(remote "$CUBOX_IP" "lsmod | awk '{print \$1}' | grep -xE 'coda[-_]vpu'")"; rc=$?
    if (( rc == 255 )); then
        mods="$(remote "$CUBOX_IP" "lsmod | awk '{print \$1}' | grep -xE 'coda[-_]vpu'")"; rc=$?
    fi
    if (( rc == 255 )); then
        unknown "coda_vpu module could not be checked -- ssh failed twice"
        info "the VPU is UNKNOWN here, not absent. Do not read this as a pass or a fail."
    elif [[ -n "$mods" ]]; then
        ok "coda_vpu module loaded (mainline i.MX6 VPU driver)"
    else
        bad "coda_vpu module is NOT loaded"
        info "the module is 'coda-vpu' (lsmod shows coda_vpu). Plain 'coda' is the"
        info "unrelated Coda distributed filesystem, NOT the VPU. /dev/vpu and"
        info "/dev/galcore are not mainline and should not be expected."
        info "check: ls /lib/modules/\$(uname -r)/kernel/drivers/media/platform/chips-media/"
    fi

    # Firmware is the actual gate, and dmesg is the only authority on it.
    #
    # A loaded module is not a probed device: coda requests its firmware during
    # probe and aborts the probe if that fails, so without the blob the driver
    # is present and completely inert. Both checks this script used to make --
    # "a /dev/video* node exists" and (below) "ffmpeg lists h264_v4l2m2m" --
    # PASS on a box with no firmware at all, so neither was evidence about the
    # VPU. The first is worse than useless here: all nine nodes on this board
    # belong to the IPU camera-capture subsystem, and coda registers none.
    # See docs/08-forensic-lessons.md item 35.
    #
    # Three answers, not two -- docs/08-forensic-lessons.md item 32. `dmesg 2>/dev/null` merges
    # "dmesg is unreadable" with "dmesg holds no coda lines", and on a box
    # without kernel.dmesg_restrict lifted that is a permission error reported
    # as a VPU verdict. This is the checkpoint the whole project is judged on,
    # so it must be able to say "I could not find out" rather than guess.
    # ssh exits 255 for its own failures and passes the remote status through.
    #
    # The LIVE RING BUFFER IS MUTABLE, so it is corroboration and not authority.
    # `dmesg -c` empties it and it wraps on a busy box; either destroys the
    # boot-time probe lines this check depends on. Measured 2026-09-22: a
    # diagnostic that ran `dmesg -c` to isolate its own output made this check
    # report "no CODA960 init ... state unclear" against a box that had just
    # encoded 858 frames through h264_v4l2m2m in the same boot. journald
    # captured those messages when they were emitted and holds them for the life
    # of the boot, so it survives both. Ask it before believing dmesg's absence.
    # (journalctl is best-effort: no journald, or a container, just yields "" and
    # leaves the dmesg verdict standing.)
    local coda_dmesg="" dmesg_all="" dmesg_rc=0 coda_journal=""
    dmesg_all="$(remote "$CUBOX_IP" 'dmesg')" || dmesg_rc=$?
    coda_journal="$(remote "$CUBOX_IP" \
        'journalctl -b -k --no-pager -o cat 2>/dev/null | grep -i coda' || true)"
    if (( dmesg_rc != 0 )) && [[ -z "$coda_journal" ]]; then
        bad "cannot read dmesg on $CUBOX_IP (rc=$dmesg_rc) -- VPU state is UNKNOWN"
        info "this is NOT a firmware verdict. rc=255 means ssh could not ask at all;"
        info "anything else is the remote dmesg failing (usually kernel.dmesg_restrict)."
        info "re-run once the box is reachable and this line reports a verdict."
    else
        coda_dmesg="$(grep -i coda <<<"$dmesg_all" || true)"
        # Union of live buffer and this boot's journal; either may hold the probe.
        local coda_all="$coda_dmesg"
        [[ -n "$coda_journal" ]] && coda_all="$coda_all"$'\n'"$coda_journal"
        # EMPTY, not 0. The suffix below is gated with ${from_journal:+word},
        # and `:+` tests for an UNSET OR EMPTY value -- so `local from_journal=0`
        # made the gate permanently true and the suffix printed on every run,
        # on every box, whether or not the journal was the source. Measured
        # 2026-10-09 (docs/12 task 7 step 3): with `dmesg` in hand, returning 12
        # coda lines in 544ms including the init line, 05 still reported
        # "recovered from the journal of this boot; the live dmesg buffer no
        # longer holds it" -- four times out of four, and with bash -x showing
        # `from_journal=0`. The VERDICT was always right, because the branch is
        # chosen by the greps below and not by this variable; only the message
        # lied, in the direction that reads as an alarm. Item 40's claim that
        # this suffix is a real signal is corrected there.
        local from_journal=""
        if ! grep -qi "Initialized CODA960" <<<"$coda_dmesg" \
           && grep -qi "Initialized CODA960" <<<"$coda_journal"; then
            from_journal=1
        fi
        local coda_trim
        coda_trim="$(tr -d '[:space:]' <<<"$coda_all")"
        if [[ -z "$coda_trim" ]]; then
            # Neither source holds a coda line. coda always prints at probe, so
            # this means the module never probed -- or both logs lost it, which
            # is worth naming so the reader knows the check is not infallible.
            bad "no coda lines in dmesg OR this boot's journal -- cannot tell whether the VPU probed"
            info "if the module is loaded (checked above) and this box transcoded since boot,"
            info "treat this as a logging gap rather than a VPU verdict and say so."
        elif grep -qi "firmware request failed" <<<"$coda_all"; then
            bad "coda FIRMWARE REQUEST FAILED -- the VPU cannot work"
            info "$(grep -i 'failed to load' <<<"$coda_all" | head -3)"
            info "expected /usr/lib/firmware/vpu/vpu_fw_imx6q.bin, installed from"
            info "configs/firmware/ by provision-rootfs.sh"
        elif grep -qi "Initialized CODA960" <<<"$coda_all"; then
            # No apostrophe here: bash does not treat one as literal inside a
            # ${var:+word} expansion even when the whole thing is double-quoted,
            # so it ends the string and the script dies at a distant line with
            # "syntax error near unexpected token". See docs/08-forensic-lessons.md item 25.
            ok "CODA960 VPU initialized${from_journal:+ (recovered from the journal of this boot; the live dmesg buffer no longer holds it)}"
            info "$(grep -i 'Firmware version' <<<"$coda_all" | head -1)"
        else
            bad "coda loaded but no CODA960 init and no firmware error -- state unclear"
            info "$(head -3 <<<"$coda_all")"
            info "note: 'failed to load vpu_fw_imx6q.bin (-2)' lines are the SUCCESS path"
            info "(the driver tries three names); only 'firmware request failed' is fatal."
        fi
    fi

    # Durable, log-independent corroboration: the blob the probe needs must be in
    # the image. This cannot be invalidated by a cleared buffer or a wrapped ring.
    remote_check "$CUBOX_IP" 'test -s /lib/firmware/vpu/vpu_fw_imx6q.bin'
    case $? in
        0) ok "VPU firmware blob is present in the image (log-independent)" ;;
        1) bad "VPU firmware blob is MISSING from the image"
           info "expected /lib/firmware/vpu/vpu_fw_imx6q.bin (docs/08-forensic-lessons.md item 35)" ;;
        *) unknown "the VPU firmware blob could not be checked" ;;
    esac

    # coda must own a V4L2 device. This replaces "does /dev/video* exist",
    # which is true on this board for an unrelated reason. A read that FAILED and
    # a read that found nothing are different answers -- the glob is expanded on
    # the box, so an empty result is a genuine "no coda node".
    local codanode rc
    codanode="$(remote "$CUBOX_IP" 'grep -l coda /sys/class/video4linux/*/name 2>/dev/null')"; rc=$?
    if (( rc == 255 )); then
        unknown "coda V4L2 device ownership could not be checked"
    elif [[ -n "$codanode" ]]; then
        ok "coda owns a V4L2 device (${codanode//$'\n'/ })"
    else
        bad "coda owns NO V4L2 device -- hardware transcoding is unavailable"
        info "every /dev/video* on this board is IPU capture, not the VPU"
    fi

    # --- Storage-NAS recordings --------------------------------------------
    echo ""
    echo "Recordings"
    if [[ -n "$(remote "$CUBOX_IP" "timeout 20 ls /mnt/recordings 2>/dev/null | head -3")" ]]; then
        ok "/mnt/recordings readable from $STORAGE_IP"
    else
        info "/mnt/recordings not readable (Storage-NAS automount is lazy; not fatal)"
        info "expected $STORAGE_IP:$RECORDINGS_PATH"
    fi

    # --- Offline batch transcode worker (Phase B) ---------------------------
    #
    # PRESENCE-CONDITIONAL, and that is the whole design rather than an
    # afterthought. cubox-2 is not enrolled in the transcode cluster yet, so an
    # unconditional check here would fire identically on a correctly-configured
    # box and on a broken one -- which is docs/08-forensic-lessons.md item 51's mistake, where a
    # guard that says the same thing either way trains the operator to walk past
    # it. A box with no worker claims nothing and writes nothing, so "not
    # enrolled" is `info`, never `bad`.
    #
    # ONE ssh for the whole block, not six. remote() opens a fresh connection per
    # call and this gate already spends ~41 handshakes per box against a 1 GHz
    # Cortex-A9 (task #75); six more would be a sixth of the run for one section.
    echo ""
    echo "Offline transcode worker"
    local T_OUT T_RC
    T_OUT="$(remote "$CUBOX_IP" '
        if [ -e /etc/cubox-transcode/worker.sh ]; then echo PRESENT=1; else echo PRESENT=0; exit 0; fi
        if bash -n /etc/cubox-transcode/worker.sh 2>/dev/null; then echo SYNTAX=ok; else echo SYNTAX=bad; fi
        echo ACTIVE=$(systemctl is-active cubox-transcode 2>/dev/null)
        echo AET=$(systemctl show -p ActiveEnterTimestamp --value cubox-transcode 2>/dev/null)
        echo NRELOAD=$(systemctl show -p NeedDaemonReload --value cubox-transcode 2>/dev/null)
        echo NRESTARTS=$(systemctl show -p NRestarts --value cubox-transcode 2>/dev/null)
        echo STOPTO=$(systemctl show -p TimeoutStopUSec --value cubox-transcode 2>/dev/null)
        echo UPTIME=$(cut -d. -f1 /proc/uptime 2>/dev/null)
        if [ -d /mnt/transcoded ]; then echo OUTDIR=/mnt/transcoded
        elif [ -d /build/out ]; then echo OUTDIR=/build/out
        else echo OUTDIR=none; fi
        echo SUMLINE=$(journalctl -u cubox-transcode --no-pager 2>/dev/null | grep -F "pass summary" | tail -1)
    ')"
    T_RC=$?

    if (( T_RC != 0 )); then
        # A truncated or unanswered probe is not "the worker is absent". This is
        # item 46's collapse, in the block that asks the newest question.
        unknown "the transcode worker state could not be determined (ssh rc=$T_RC)"
    else
        # Split on the FIRST `=` only, so the summary line -- which is itself a
        # wall of key=value pairs -- survives intact. A default-IFS split would
        # truncate it at the first space, which is item 51's data corruption.
        local T_PRESENT="" T_SYNTAX="" T_ACTIVE="" T_AET="" T_NRELOAD=""
        local T_NRESTARTS="" T_UPTIME="" T_OUTDIR="" T_SUMLINE=""
        local T_STOPTO="" T_STOPTO_S=""
        while IFS='=' read -r _k _v; do
            case "$_k" in
                PRESENT)   T_PRESENT="$_v" ;;
                SYNTAX)    T_SYNTAX="$_v" ;;
                ACTIVE)    T_ACTIVE="$_v" ;;
                AET)       T_AET="$_v" ;;
                NRELOAD)   T_NRELOAD="$_v" ;;
                NRESTARTS) T_NRESTARTS="$_v" ;;
                STOPTO)    T_STOPTO="$_v" ;;
                UPTIME)    T_UPTIME="$_v" ;;
                OUTDIR)    T_OUTDIR="$_v" ;;
                SUMLINE)   T_SUMLINE="$_v" ;;
            esac
        done <<< "$T_OUT"

        if [[ -z "$T_PRESENT" ]]; then
            unknown "the worker probe returned nothing usable (ssh rc=$T_RC)"
        elif [[ "$T_PRESENT" != "1" ]]; then
            info "not enrolled -- no /etc/cubox-transcode/worker.sh, so no worker is"
            info "expected here. Phase A delivers it through the per-device state export."
        else
            # Static, always answerable, no timing dependency: the installed file
            # is valid shell. The unit runs it as /bin/bash, so a syntax error is
            # a restart loop that reports nothing about its cause.
            # THREE answers, and the empty one is not decoration. An `if ok else
            # bad` here reads a truncated probe -- PRESENT=1 delivered, the rest
            # of the block lost -- as "the file does not parse", which is a false
            # FAIL against a worker that parses perfectly. That is item 46's
            # collapse, and it is the same shape as the empty-ACTIVE case below;
            # fixing one and not the other is how a gate keeps a hole in it.
            case "$T_SYNTAX" in
                ok)  ok "/etc/cubox-transcode/worker.sh parses" ;;
                bad) bad "/etc/cubox-transcode/worker.sh does not parse (bash -n failed)" ;;
                *)   unknown "whether /etc/cubox-transcode/worker.sh parses could not be read" ;;
            esac

            # The question is NOT is-enabled -- that answers `enabled` for a unit
            # that has never once started (item 36), which is exactly the state a
            # missing wants-symlink produces. The question is "has it started
            # during THIS boot", and ActiveEnterTimestamp is the only thing that
            # answers it: systemd clears it every boot.
            #
            # And a fresh box is NOT a failure. Phase A starts the worker from an
            # ExecStartPost drop-in on cubox-state-save.service, which is
            # OnBootSec=10min -- so for the first ten minutes after a reboot the
            # unit is legitimately inactive. Reporting that as a FAIL is item 37's
            # shape: a check asking a question the box cannot answer yet.
            local T_FRESH=0
            case "$T_UPTIME" in
                ''|*[!0-9]*) T_FRESH=0 ;;
                *) (( T_UPTIME < 900 )) && T_FRESH=1 ;;
            esac

            case "$T_ACTIVE" in
                "")
                    # is-active on a unit that does not exist still PRINTS
                    # `inactive`, so an empty reading means systemctl itself did
                    # not run -- which is "could not ask", not "the unit is down".
                    unknown "whether cubox-transcode.service is running could not be read" ;;
                active)
                    ok "cubox-transcode.service is active (since ${T_AET:-unknown})" ;;
                *)
                    if [[ -z "$T_AET" ]] && (( T_FRESH )); then
                        info "cubox-transcode.service has not started yet (uptime ${T_UPTIME}s)"
                        info "Phase A starts it from cubox-state-save.service, OnBootSec=10min."
                        info "Expected within ~15 min of a boot; re-run then."
                    elif [[ -z "$T_AET" ]]; then
                        bad "cubox-transcode.service has never started this boot (state '$T_ACTIVE')"
                        info "$(remote "$CUBOX_IP" 'journalctl -u cubox-transcode -n 6 --no-pager 2>/dev/null | tail -3')"
                    else
                        bad "cubox-transcode.service is '$T_ACTIVE', last active $T_AET (NRestarts=$T_NRESTARTS)"
                        info "RestartSec=60 with StartLimitIntervalSec=0 is deliberate: a broken"
                        info "environment shows as a rising NRestarts, not as a dead unit."
                    fi ;;
            esac

            # Item 27's shape, and it is worth its own check: a unit that arrives
            # on disk and is never re-read runs its OLD configuration -- or, if it
            # did not exist when systemd started, does not run at all -- while the
            # file on disk reads perfectly correct. restore_etc() ends in a
            # daemon-reload for this reason; this is what proves it happened.
            case "$T_NRELOAD" in
                no)  ok "cubox-transcode.service has no unread configuration change" ;;
                yes) bad "cubox-transcode.service needs a daemon-reload (the unit on disk is not the unit running)"
                     info "On a Phase A box this means restore_etc() ran without its reload." ;;
                *)   unknown "whether cubox-transcode.service needs a reload could not be read" ;;
            esac

            # Item 61: the unit shipped with NO TimeoutStopSec, so every stop of an
            # in-flight job waited out DefaultTimeoutStopSec -- 90 seconds of dead
            # time -- and then reported "Failed with result timeout", which reads
            # like a fault and is not one. The fix sets 20s.
            #
            # The guard lives here, in the same change that landed the fix (item
            # 56), because the unit arrives through the per-device state export: an
            # older export silently restores the 90s default, the box keeps working,
            # and nothing else on the fleet would notice until somebody stops a job.
            #
            # -p TimeoutStopUSec, NEVER -p TimeoutStopSec. systemd has no such
            # property and [systemctl show] exits 0 with EMPTY output for a name it
            # does not know -- which is indistinguishable from "unset" (item 63).
            #
            # The probe reports the RAW rendering and the bound is judged here,
            # because "bounded" is a policy of this gate rather than a fact about
            # the box. to_secs() is driven against the seven distinct forms the
            # systemd on this fleet actually prints: 15s 20s 30s 1min 1min 30s 2min 3min
            # 10min. [infinity] -- a unit that opts out of a stop timeout entirely
            # -- is deliberately NOT folded to 0: an unparseable value is "could not
            # read", never "bounded". The ceiling is 60s rather than an exact match
            # on 20s, so tuning the value deliberately does not go red (item 56),
            # while the 90s default and anything worse still does.
            to_secs() {
                local v="$1" t=0 p n unit
                [ -n "$v" ] || return 1
                for p in $v; do
                    n="${p%%[!0-9]*}"; unit="${p#"$n"}"
                    [ -n "$n" ] || return 1
                    case "$unit" in
                        s|'') t=$(( t + n )) ;;
                        min)  t=$(( t + n * 60 )) ;;
                        h)    t=$(( t + n * 3600 )) ;;
                        *)    return 1 ;;
                    esac
                done
                printf '%s' "$t"
            }
            case "$T_STOPTO" in
                "")
                    unknown "whether the stop timeout is bounded could not be read" ;;
                *)
                    if ! T_STOPTO_S="$(to_secs "$T_STOPTO")"; then
                        unknown "whether the stop timeout is bounded could not be parsed from [$T_STOPTO]"
                    elif (( T_STOPTO_S <= 60 )); then
                        ok "stop timeout is bounded at ${T_STOPTO_S}s"
                    else
                        bad "stop timeout is ${T_STOPTO_S}s ($T_STOPTO) -- a stop mid-job burns that long, then reports failure"
                        info "This is item 61: TimeoutStopSec is missing from the unit, so the 90s DefaultTimeoutStopSec applies."
                    fi ;;
            esac

            info "transcode output root on this box: ${T_OUTDIR:-unreadable}"
            if [[ -n "$T_SUMLINE" ]]; then
                info "last pass: ${T_SUMLINE#* }"
            else
                info "no completed pass in this boot's journal yet -- a pass runs for hours,"
                info "so a freshly booted box legitimately has none. Not a fault."
            fi
        fi
    fi

    # --- VPU FFmpeg (the encoder the transcode worker drives) ---------------
    #
    # This section was gated on Jellyfin being installed, because the FFmpeg
    # check lived inside that gate. The server was retired 2026-09-25 and the
    # FFmpeg is now MORE load-bearing, not less: the transcode worker is its only
    # caller left, and it is the entire reason this fleet exists. So the gate is
    # gone and the check runs unconditionally.
    #
    # The gate's own lesson is worth keeping, because it is why it was written as
    # carefully as it was: a dropped ssh would have fired the NEGATIVE branch and
    # reported "not installed" as an aside on a box that HAD it -- a false PASS,
    # which is worse than a false FAIL. rc was separated out for exactly that
    # reason (item 32's rule: "no" and "could not ask" must not share a branch).
    echo ""
    echo "VPU FFmpeg (the encoder the transcode worker drives)"

    # This asks only whether the BINARY was compiled with the v4l2-m2m
    # wrappers -- ffmpeg reads a static table here and cannot see hardware.
    # It passes identically whether or not the VPU works, so it is reported
    # as info, NOT as a pass, and the word "available" is deliberately gone:
    # a green tick here once read as "the VPU works" and it never meant that.
    # The VPU verdict is the coda/dmesg block above.
    #
    # Two questions, asked separately -- docs/08-forensic-lessons.md item 33. "Does the binary
    # run" and "was the encoder compiled in" have different answers and
    # completely different fixes, and collapsing them is what once turned a
    # correct build into "h264_v4l2m2m encoder is MISSING". stderr is merged
    # rather than discarded because it is the only channel carrying the
    # explanation, and rc=255 is separated out because that is ssh failing,
    # not ffmpeg answering -- item 32's rule that "no" and "could not ask"
    # must not share a branch.
    #
    # THIS BLOCK NO LONGER EXPLAINS A FAILURE BY RPATH (docs/12 task 4). Until
    # 2026-10-09 the binary lived under a private prefix that nothing put on the
    # loader path, so it exited 127 without an RPATH -- and the branches here
    # doubled as a defence of that RPATH. The fleet's build now installs at the
    # packaging location (docs/11), which the loader searches by default, so
    # there is no RPATH to name and none to go looking for. Advice pointing at
    # one sends the reader after a mechanism this image does not use.
    local ff=/usr/bin/ffmpeg
    remote_check "$CUBOX_IP" "test -x $ff"
    case $? in
    0)  ok "VPU FFmpeg present at $ff"
        local enc rc
        enc="$(remote "$CUBOX_IP" "$ff -hide_banner -encoders 2>&1")"
        rc=$?
        if [[ $rc -eq 255 ]]; then
            bad "could not ask: ssh to $CUBOX_IP failed (rc=255)"
        elif [[ $rc -ne 0 ]]; then
            bad "$ff does not RUN (rc=$rc) -- a load-path or link failure, NOT a missing encoder"
            info "$(head -2 <<<"$enc")"
            # No RPATH in this build (docs/12 task 3), so this reports the cause
            # instead of naming a tool the reader must go and run: /usr/lib/
            # arm-linux-gnueabihf is on the loader's default path, and anything
            # unresolved here is a genuinely missing library rather than a
            # directory nobody added to the search path. Items 46/62.
            info "unresolved libraries:"
            info "$(remote "$CUBOX_IP" "ldd $ff 2>/dev/null | grep 'not found' || echo '(none -- so the failure is not a missing library)'")"
        else
            # It runs, so the two greps below are now meaningful questions.
            if grep -q h264_v4l2m2m <<<"$enc"; then
                info "h264_v4l2m2m encoder wrapper is compiled in (not evidence the VPU works)"
            else
                bad "h264_v4l2m2m NOT compiled in -- FFmpeg lacks --enable-v4l2-m2m"
            fi
            # The packaging location buys a check the old install could not have:
            # with no RPATH, "everything resolves" is a direct assertion rather
            # than an inference from "the binary started". That is item 33's trap
            # with the check that would have caught it.
            #
            # Three-valued like everything else in this block (item 32): a
            # dropped ssh must not read as "nothing is unresolved", which is the
            # false PASS this whole file exists to avoid -- and neither must an
            # `ldd` that never ran. The obvious form, `ldd $ff 2>/dev/null |
            # grep -q 'not found'`, returns GREP's status, so "ldd answered and
            # found nothing unresolved" and "ldd produced no answer at all" both
            # arrive as rc=1: the same collapse one level down (items 46/62),
            # found by the branch review of 2026-10-09. The output is therefore
            # captured and SHAPE-tested -- a real ldd run prints a `=>` table --
            # and stderr is kept rather than discarded, so `ldd: command not
            # found` cannot arrive as an empty and therefore "clean" answer.
            local ldd_out lrc=0
            ldd_out="$(remote "$CUBOX_IP" "ldd $ff 2>&1")" || lrc=$?
            case $lrc in
            255) unknown "could not ask: ssh to $CUBOX_IP failed while checking $ff's loader path" ;;
            0|1) if   grep -q 'not found' <<<"$ldd_out"; then
                     bad "$ff resolves a library from outside the default loader path"
                 elif grep -qE '=>|statically linked|linux-vdso' <<<"$ldd_out"; then
                     info "ldd: every shared library resolves, with no RPATH"
                 else
                     unknown "ldd on $ff printed no library list (rc=$lrc) -- so it could not be graded"
                 fi ;;
            *)   unknown "ldd on $ff could not be graded (rc=$lrc)" ;;
            esac
            local dec
            dec="$(remote "$CUBOX_IP" "$ff -hide_banner -decoders 2>&1")"
            if grep -q h264_v4l2m2m <<<"$dec"; then
                info "h264_v4l2m2m decoder wrapper is compiled in"
            else
                bad "h264_v4l2m2m decoder NOT compiled in"
            fi
        fi
    ;;
    1)  bad "$ff missing" ;;
    *)  unknown "the VPU FFmpeg could not be checked" ;;
    esac

    # THE :8096 STARTUP PROBE LIVED HERE. Removed 2026-09-25 with the server.
    #
    # The measurement is kept, because it is a false-negative lesson of
    # exactly the shape this project keeps re-learning. Jellyfin took ~110
    # SECONDS from unit start to bind :8096, so a verify run straight after a
    # reboot saw a refused connection on a perfectly healthy box. Measured on
    # cubox-1 2026-09-20: unit started 09:32:26, the first probe got 503, and
    # 200 arrived at ~09:34:18.
    #
    # The fix was to RETRY rather than report the race -- and to bound the
    # retry by the UNIT's state as well as by a count, so that a service that
    # was not running bailed out in seconds instead of minutes. Keep that
    # shape for any future probe of a slow-starting network service here:
    # retry, bound the retry by an independent signal, and treat 503 as
    # "still starting" rather than "broken".
    #
    # One more trap from that block, since it is easy to rewrite badly:
    # curl's connection-refused status is the string 000 and it exits
    # non-zero, so appending a fallback 000 to it produces the unreadable
    # "returned 000000". Capture the status alone and let the message say
    # which case it is.
}

# --- Main --------------------------------------------------------------------

TARGETS=("$@")
if (( ${#TARGETS[@]} == 0 )); then
    # Both nodes are deployed. A device that is DOWN counts as a failure, which
    # is the honest reading -- if cubox-2 is not answering, the fleet is not
    # healthy. To check one box on its own, name it: `05-verify-boot.sh cubox-1`.
    #
    # This defaulted to cubox-1 alone while cubox-2 was still deferred. It is
    # deliberately not made conditional on reachability: skipping an unreachable
    # device would report "all checks passed" for a fleet that is half missing,
    # which is the false-pass shape this project has written four times.
    TARGETS=(cubox-1 cubox-2)
fi

for id in "${TARGETS[@]}"; do
    verify_one "$id" || true
done

echo ""
echo "============================================================"
echo " Summary: $((CHECKS - FAILURES - UNKNOWNS))/$CHECKS checks passed"
if (( UNKNOWNS > 0 )); then
    echo "          $UNKNOWNS check(s) could NOT be answered"
fi
echo "============================================================"
for id in "${TARGETS[@]}"; do
    ip="$(ip_for "$id")" || continue
    if ping_once "$ip"; then echo "  $id ($ip): UP"; else echo "  $id ($ip): DOWN"; fi
done
echo ""

if (( UNKNOWNS > 0 )); then
    # An unanswered check is not a pass. Reporting it as one would be the
    # always-true gate of docs/08-forensic-lessons.md item 28; reporting it as a FAIL is the false
    # negative of item 46, which is what this three-valued form replaced.
    echo "$UNKNOWNS check(s) could not be ANSWERED (ssh failed to run them):"
    for m in "${UNKNOWN_LIST[@]}"; do echo "  - $m"; done
    echo "That is NOT a fault on the box. Re-run -- a dropped handshake is rare and"
    echo "load-dependent, and nothing about the box has been shown to be wrong here."
fi

if (( FAILURES > 0 )); then
    echo "$FAILURES check(s) failed."
    exit 1
fi
if (( UNKNOWNS > 0 )); then
    echo "No check failed, but this run is INCOMPLETE -- exiting non-zero so it"
    echo "cannot be mistaken for a clean pass."
    exit 1
fi
echo "All checks passed."

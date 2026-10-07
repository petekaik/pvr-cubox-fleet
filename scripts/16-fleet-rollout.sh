#!/bin/bash
# 16-fleet-rollout.sh
# Operator surface for the fleet's SHARED DYNAMIC layer (T2, /cubpxe/shared).
#
# Usage:
#   ./scripts/16-fleet-rollout.sh --status              # which box is on which generation
#   ./scripts/16-fleet-rollout.sh --diff [<gen|name>]   # T2/T3 disjointness across EVERY box
#   ./scripts/16-fleet-rollout.sh --clean <box> [<gen>] # repair a collision: drop the
#                                                       #   generation's paths from that
#                                                       #   box's T3 (export AND live /etc)
#   ./scripts/16-fleet-rollout.sh --author <box>        # designate the one box allowed to write T2
#   ./scripts/16-fleet-rollout.sh --stage <name> <dir>  # rsync <dir> to the author, stage it
#   ./scripts/16-fleet-rollout.sh --activate <gen|name> # gate on all boxes, then activate
#   ./scripts/16-fleet-rollout.sh --rollback <gen>      # point `current` back
#   ./scripts/16-fleet-rollout.sh --apply [box ...]     # apply now instead of waiting for the
#                                                       #   15-minute timer
#
# Environment overrides: BACKUP_IP, BACKUP_USER, BACKUP_CUBOX_DIR, REMOTE_MAX,
# REMOTE_MAX_LONG.
#
# WHY THIS EXISTS WHEN `cubox-app` ALREADY DOES THE WORK. cubox-app runs ON a box
# and is authoritative for that box. Three things it structurally cannot see:
#
#   1. THE OTHER BOXES' T3. It validates a candidate against its own state export
#      only, and says so in its own output. T2 is ONE tree both boxes read, so a
#      path disjoint from cubox-1's /mnt/state/etc/ can still collide with
#      cubox-2's -- and cubox-2's applier would then refuse the generation that
#      cubox-1 had already activated. That is a rollout that half-lands, and
#      disjointness (rule 1) is exactly the property that must hold fleet-wide
#      BEFORE anything flips. `--activate` gates on it; `--diff` runs it alone.
#      This is the script's main reason to exist.
#   2. WHETHER THE ROLLOUT ACTUALLY HAPPENED. `applied` vs `current` on one box is
#      visible from that box; whether BOTH boxes converged is not.
#   3. THE AUTHOR DESIGNATION, which is one file on one box.
#
# WHAT IT DELIBERATELY DOES NOT DO: it never writes to the layer itself. `current`
# is flipped by cubox-app on the author box, by temp-file-plus-rename. A second
# writer of that pointer on a second host is how two boxes end up running
# different code under one generation number -- so this script drives, and
# cubox-app writes.
#
# set -euo pipefail; macOS /bin/bash 3.2 -- no associative arrays, no ${var,,}.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Site values, from the gitignored .env. REQUIRED -- see scripts/fleet-env.sh.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER      "the SSH user on the NASes"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"

# How long a query may take before it is a hang rather than an answer.
REMOTE_MAX="${REMOTE_MAX:-60}"
# How long a whole operation may take -- an rsync of a generation, an activate
# that validates and then applies, an apply that copies into /etc. These are
# 1 GHz Cortex-A9s; the query bound above is far too tight for them.
REMOTE_MAX_LONG="${REMOTE_MAX_LONG:-600}"

# LogLevel=ERROR is not cosmetic. OpenSSH 10 prints a four-line
# "connection is not using a post-quantum key exchange algorithm" banner on
# stderr, and nas() -- unlike remote() -- does not swallow stderr, so every NAS
# query in this script would print it. Output that is not the answer is how a
# check's real line gets skimmed past; same family as item 57.
SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o BatchMode=yes
          -o LogLevel=ERROR -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

# cubox-id -> address. bash 3.2 has no associative arrays. Role name is the
# stable handle, address is a .env parameter; keep in step with 02, 04, 05, 07,
# 08 and 11.
ip_for() {
    case "$1" in
        cubox-1) echo "$CUBOX_1_IP" ;;
        cubox-2) echo "$CUBOX_2_IP" ;;
        *) return 1 ;;
    esac
}

# Every configured device, in report order. `case`-driven for the same reason as
# ip_for; adding a third box means adding it in both places, which is the
# convention CLAUDE.md "Important Notes" item 1 already carries.
DEVICES="cubox-1 cubox-2"

log()  { echo "  $*"; }
warn() { echo "  WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

# ssh with BOTH a handshake deadline and a session deadline.
#
# The watchdog's OWN stdio is redirected, and that redirect is load-bearing
# rather than tidiness: without it the subshell inherits this function's stdout,
# and when remote() is called inside a command substitution the orphaned `sleep`
# holds the substitution pipe's write end open, so $( ... ) cannot complete until
# the sleep exits no matter how fast ssh returned. Every such call then costs a
# flat REMOTE_MAX whatever the answer was. Measured in 05-verify-boot.sh on
# cubox-1: 30s without the redirect, 1s with it (docs/08-forensic-lessons.md
# item 74). The watchdog still fires and still kills; only its stdio changes.
#
# A watchdog kill is reported as 255 -- "could not ask" -- and NOT as the
# command's own answer. SIGTERM leaves ssh at 143, which would otherwise read as
# a content failure, i.e. as the box being wrong.
remote() { # remote <ip> <cmd> [<max-seconds>]
    local ip="$1" cmd="$2" max="${3:-$REMOTE_MAX}" rc=0 pid wd
    ssh "${SSH_OPTS[@]}" "root@$ip" "$cmd" 2>/dev/null &
    pid=$!
    ( sleep "$max"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 &
    wd=$!
    # `|| rc=$?`, not `; rc=$?`: under set -e a bare failing `wait` would end the
    # script, which is the one thing a status-preserving wrapper must not do.
    wait "$pid" 2>/dev/null || rc=$?
    kill -TERM "$wd" 2>/dev/null || true
    wait "$wd" 2>/dev/null || true
    if [ "$rc" -eq 143 ]; then rc=255; fi
    return "$rc"
}

# ssh to the NAS. The NAS is BusyBox: everything sent here must be BusyBox shell
# (docs/08-forensic-lessons.md item 8).
nas() { ssh "${SSH_OPTS[@]}" "$BACKUP_USER@$BACKUP_IP" "$@"; }

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

MODE=""
ARG1=""
ARG2=""
APPLY_TARGETS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --status)   MODE=status;   shift ;;
        --diff)     MODE=diff;     shift
                    ARG1=""
                    if [ $# -gt 0 ]; then case "$1" in --*) ;; *) ARG1="$1"; shift ;; esac; fi ;;
        --clean)    MODE=clean;    shift
                    ARG1=""
                    if [ $# -gt 0 ]; then case "$1" in --*) ;; *) ARG1="$1"; shift ;; esac; fi
                    ARG2=""
                    if [ $# -gt 0 ]; then case "$1" in --*) ;; *) ARG2="$1"; shift ;; esac; fi ;;
        --author)   MODE=author;   ARG1="${2:-}"; shift 2 ;;
        --stage)    MODE=stage;    ARG1="${2:-}"; ARG2="${3:-}"; shift 3 ;;
        --activate) MODE=activate; ARG1="${2:-}"; shift 2 ;;
        --rollback) MODE=rollback; ARG1="${2:-}"; shift 2 ;;
        --apply)    MODE=apply;    shift
                    while [ $# -gt 0 ]; do
                        case "$1" in --*) break ;; esac
                        APPLY_TARGETS="$APPLY_TARGETS $1"; shift
                    done ;;
        # An ANCHORED RANGE, not a line count. Six of the eight --help blocks in
        # this repo used to print their own header by line count and five were
        # wrong, two of them silently withholding real content (item 57).
        --help|-h)  sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
        *)          die "unknown argument '$1'. Try --help." ;;
    esac
done

[ -n "$MODE" ] || { sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 2; }

# ---------------------------------------------------------------------------
# Probing
# ---------------------------------------------------------------------------

# One ssh per box, key=value out. Same shape as 05-verify-boot.sh's probes: this
# is a 1 GHz Cortex-A9 and a handshake is not free.
#
# The probe ALWAYS exits 0. remote() passes the remote status through and this
# script reads a non-zero as "could not ask", so a probe whose LAST command
# failed would turn every answer into UNKNOWN -- item 32's collapse, where "the
# answer is no" and "I could not ask" share a branch. Hence the trailing END=1.
probe_box() { # probe_box <ip>
    remote "$1" '
        echo HOST=$(hostname 2>/dev/null)
        if [ -d /mnt/shared ]; then echo SHAREDDIR=1; else echo SHAREDDIR=0; fi
        if mountpoint -q /mnt/shared 2>/dev/null; then echo MOUNTED=1; else echo MOUNTED=0; fi
        echo CURRENT=$(cat /mnt/shared/current 2>/dev/null | tr -d "[:space:]")
        echo APPLIED=$(cat /mnt/state/fleet/applied 2>/dev/null | tr -d "[:space:]")
        echo AUTHOR=$(head -n1 /mnt/state/fleet/author 2>/dev/null | tr -d "[:space:]")
        echo APPLIEDAT=$(cat /mnt/state/fleet/applied.at 2>/dev/null | tr -d "[:space:]")
        echo WRITER=$(cat /mnt/state/fleet/applied.writer 2>/dev/null | tr -d "[:space:]")
        echo UNAVAIL=$(cat /mnt/state/fleet/shared-unavailable 2>/dev/null | tr -d "\n")
        echo PENDING=$(cat /mnt/state/fleet/restart-pending 2>/dev/null | tr -d "\n")
        echo UNITRESULT=$(systemctl show -p Result --value cubox-shared-apply.service 2>/dev/null)
        echo TIMERACTIVE=$(systemctl is-active cubox-shared-apply.timer 2>/dev/null)
        echo END=1
    '
}

# Split a probe's key=value output on the FIRST `=` only. A default-IFS split
# would truncate a value at its first space -- item 51's data corruption, which
# silently truncated every path containing a space.
probe_field() { # probe_field <probe-output> <KEY>
    local out="$1" want="$2" k v
    while IFS='=' read -r k v; do
        if [ "$k" = "$want" ]; then printf '%s' "$v"; return 0; fi
    done <<< "$out"
    return 0
}

# The box that currently holds the author designation.
#
# Matched against the box's OWN hostname, because that is what cubox-app's
# need_author() compares the file against. A cubox-id that happens to equal a
# hostname is a coincidence, not a contract, so this reads the hostname rather
# than assuming it -- retyping a rule is how item 58's verification missed by a
# single backslash and reported "the fix is in place".
#
# A box that cannot be asked is not evidence either way, so this returns 1 (and
# says why) rather than guessing.
find_author() { # -> prints the cubox-id on success
    local d ip out a h
    for d in $DEVICES; do
        ip="$(ip_for "$d")" || continue
        if ! out="$(probe_box "$ip")"; then
            warn "$d is unreachable, so its designation (if any) could not be checked"
            continue
        fi
        a="$(probe_field "$out" AUTHOR)"
        [ -n "$a" ] || continue
        h="$(probe_field "$out" HOST)"
        if [ "$a" = "$h" ]; then printf '%s' "$d"; return 0; fi
        warn "$d holds a designation naming '$a' but its hostname is '$h' -- that box cannot author either"
    done
    return 1
}

# ---------------------------------------------------------------------------
# --status
# ---------------------------------------------------------------------------

cmd_status() {
    echo "Fleet rollout status"
    echo ""

    local fleet_current="" fleet_current_src=""
    local d ip out cur app author

    for d in $DEVICES; do
        ip="$(ip_for "$d")" || { warn "$d has no address in ip_for()"; continue; }

        if ! out="$(probe_box "$ip")"; then
            printf '  %-8s %-15s UNREACHABLE -- not "fine", and not "behind" either\n' "$d" "$ip"
            continue
        fi

        cur="$(probe_field "$out" CURRENT)"
        app="$(probe_field "$out" APPLIED)"
        author="$(probe_field "$out" AUTHOR)"

        if [ -z "$fleet_current" ] && [ -n "$cur" ]; then
            fleet_current="$cur"; fleet_current_src="$d"
        fi

        # applied vs current, in MORE THAN TWO VALUES. An empty `applied` is
        # UNKNOWN, not a failure: 03-build-state.sh --force and a state reset both
        # destroy the record, and a box that has never applied is not a broken box.
        local verdict
        if [ "$(probe_field "$out" SHAREDDIR)" != "1" ]; then
            verdict="pre-migration -- /mnt/shared is not in this image"
        elif [ -z "$cur" ]; then
            verdict="UNKNOWN -- the layer's current generation could not be read"
        elif [ -z "$app" ]; then
            verdict="UNKNOWN -- no applied record (never applied, or the state was reset)"
        elif [ "$app" = "$cur" ]; then
            verdict="current"
        else
            verdict="BEHIND -- applied $app, fleet on $cur"
        fi

        printf '  %-8s %-15s applied=%-6s %s\n' "$d" "$ip" "${app:-?}" "$verdict"

        if [ -n "$app" ]; then
            # FIRST FIELD ONLY. `applied.writer` is a two-token value on the
            # live fleet -- measured on cubox-1: `cubox-1  2026-10-03T00:46:37Z`
            # -- because the layer's `generations/<n>/AUTHOR` is written by
            # `cubox-app` as `printf '%s  %s\n' hostname timestamp`, and
            # `cubox-shared-apply` records the whole line. The probe then strips
            # whitespace with `tr -d "[:space:]"`, so this printed
            # `by cubox-12026-10-03T00:46:37Z`: two fields collided and the
            # timestamp lost its separating space, which reads as a corrupt
            # hostname rather than as a second field.
            #
            # The applier is T1, so the record itself is repaired only by a
            # rebuild; this side is a Mac script and costs nothing, so the
            # displayed name is correct today and stays correct after the
            # rebuild makes the stored value single-token. `awk` rather than
            # `cut -d' '` because the AUTHOR separator is TWO spaces and the
            # value arrives already whitespace-stripped.
            printf '  %-8s                  applied at %s by %s\n' "" \
                "$(probe_field "$out" APPLIEDAT)" \
                "$(probe_field "$out" WRITER | awk '{print $1}')"
        fi

        if [ "$(probe_field "$out" MOUNTED)" != "1" ]; then
            local un; un="$(probe_field "$out" UNAVAIL)"
            if [ -n "$un" ]; then
                printf '  %-8s                  layer NOT mounted: %s\n' "" "$un"
            elif [ "$(probe_field "$out" SHAREDDIR)" = "1" ]; then
                # noauto with no x-systemd.automount: the mount appears when
                # something reads it, so "not mounted yet" is normal on a fresh
                # boot and is not the same state as "failed to mount".
                printf '  %-8s                  layer not mounted yet (noauto -- normal before first use)\n' ""
            fi
        fi

        if [ "$(probe_field "$out" UNITRESULT)" = "failed" ]; then
            printf '  %-8s                  cubox-shared-apply.service FAILED\n' ""
        fi

        # The timer IS the convergence guarantee: a box with it inactive will not
        # pick up a new generation on its own, and nothing else would say so.
        #
        # Gated on the image actually carrying the layer, because on a
        # pre-migration box the timer is ABSENT by definition -- and a line that
        # is always present and always alarming is how a real alarm stops being
        # read (item 72's rule, applied to the operator surface this time).
        if [ "$(probe_field "$out" SHAREDDIR)" = "1" ] \
           && [ "$(probe_field "$out" TIMERACTIVE)" != "active" ]; then
            printf '  %-8s                  cubox-shared-apply.timer is NOT active -- this box will\n' ""
            printf '  %-8s                  not converge on its own\n' ""
        fi

        local pend; pend="$(probe_field "$out" PENDING)"
        if [ -n "$pend" ]; then
            printf '  %-8s                  transcode restart deferred: %s\n' "" "$pend"
        fi

        if [ -n "$author" ]; then
            printf '  %-8s                  author: %s\n' "" "$author"
        fi
    done

    echo ""
    if [ -n "$fleet_current" ]; then
        log "the fleet's current generation is $fleet_current (read from $fleet_current_src)"
    else
        log "no box could report the layer's current generation. That is UNKNOWN,"
        log "not 'the fleet is broken' -- --diff reads the layer from the NAS side"
        log "and needs no box up."
    fi
}

# ---------------------------------------------------------------------------
# --diff : the fleet-wide disjointness check (rule 1)
# ---------------------------------------------------------------------------

# Read a candidate's delivered paths from the NAS, not from a box: this must work
# when no box is up, and the NAS copy is the one that will be activated.
#
# BusyBox on the NAS (item 8), so sed/cat/test only, no bashisms.
#
# The split is on the literal TWO SPACES md5sum emits -- `${line#*  }` -- which is
# the applier's own rule (cubox-shared-apply's manifest_line). Item 51 measured a
# default-IFS split silently TRUNCATING every path containing a space, and that is
# a data corruption rather than a display bug. This is a retyping of the applier's
# parser, so it is a place to be suspicious of: if the MANIFEST format ever
# changes, this and manifest_line move together or neither does.
# Only etc/ paths are worth listing here: they are the ones delivered into a
# box's /etc, so only they can collide with /mnt/state/etc/. The rest of the
# layer (apps/, scripts/) lands outside T3's namespace by construction.
#
# A generation delivers etc/ paths from TWO index files, and this reads both.
# MANIFEST lists files; LINKS lists symlinks (a wants symlink, or a mask).
# Reading only MANIFEST made this gate BLIND to every symlink collision while
# the box's own applier checks both -- so it could report a fleet disjoint and
# let --activate flip `current`, and then cubox-2 alone would refuse, which is
# the fleet split this gate exists to prevent. Measured 2026-09-30: the staged
# candidate carried a wants symlink that collided on cubox-2 and this said
# nothing. The applier is the authority (cubox-shared-apply step 8); this is a
# retyping of it, and item 58 governs retypings: they move together or neither.
delivered_etc_paths() { # delivered_etc_paths <gen-or-staged-name>
    local name="$1" p mf="" lk=""
    for p in "$BACKUP_CUBOX_DIR/shared/generations/$name/MANIFEST" \
             "$BACKUP_CUBOX_DIR/shared/.staging/$name/MANIFEST"; do
        if nas "test -f '$p'" 2>/dev/null; then mf="$p"; break; fi
    done
    # MANIFEST is the one that must exist. LINKS is absent in a generation with
    # no symlinks, which is the common case rather than an error.
    [ -n "$mf" ] || return 1
    for p in "$BACKUP_CUBOX_DIR/shared/generations/$name/LINKS" \
             "$BACKUP_CUBOX_DIR/shared/.staging/$name/LINKS"; do
        if nas "test -f '$p'" 2>/dev/null; then lk="$p"; break; fi
    done
    # Both files put the path SECOND, after the same literal two spaces (md5 in
    # MANIFEST, link target in LINKS), so one sed reads both.
    #
    # The resolvers are hoisted into `mf`/`lk` ABOVE rather than tested inside
    # this pipe: a brace group in a pipeline runs in a SUBSHELL, so a flag set
    # inside it is discarded -- and the failure mode is a gate that reports
    # "no MANIFEST" for every candidate while looking correct. Measured here
    # 2026-09-30, minutes after writing it, on the first run.
    {
        nas "sed -n 's|^[^ ]*  \(etc/.*\)\$|\1|p' '$mf'" 2>/dev/null
        if [ -n "$lk" ]; then
            nas "sed -n 's|^[^ ]*  \(etc/.*\)\$|\1|p' '$lk'" 2>/dev/null
        fi
    } | LC_ALL=C sort -u
}

# For one box: given candidate paths on STDIN, print the ones that ALREADY exist
# in that box's per-device export. One ssh, not one per path.
#
# stdin rather than argv is not a style choice. ssh joins its command argv with
# spaces and the remote shell re-splits it, so a multi-line list passed as an
# argument arrives as many arguments (item 81, measured). stdin is the only
# channel that carries a list intact.
#
# Returns 2 for "could not ask" -- deliberately distinct from "asked, found
# nothing", which is 0 with no output (item 46).
#
# The existence test is `-e OR -L`, the applier's own test verbatim. `-e` alone
# is false for a DANGLING symlink, and a mask (`-> /dev/null`) is delivered as
# exactly that shape, so the weaker test would miss a real collision.
collide_on_box() { # collide_on_box <ip> ; reads paths on stdin
    local ip="$1" out rc=0
    out="$(ssh "${SSH_OPTS[@]}" "root@$ip" '
        if ! mountpoint -q /mnt/state 2>/dev/null; then echo NOSTATE=1; echo END=1; exit 0; fi
        while read -r p; do
            [ -n "$p" ] || continue
            if [ -e "/mnt/state/$p" ] || [ -L "/mnt/state/$p" ]; then echo "$p"; fi
        done
        echo END=1
    ' 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then return 2; fi
    # A box whose /mnt/state is NOT MOUNTED cannot be graded, and the empty result it
    # would otherwise produce is a FALSE GREEN rather than a weak one. /mnt/state is a
    # baked directory on the read-only root, so `-e` would be answering about the
    # image's empty mountpoint while the box's real export -- the thing this gate
    # exists to search -- was never consulted. Reported as "disjoint", that reads as
    # the strongest possible answer on the one box that has the item-77 promotion.
    #
    # `case` rather than `... | grep -q`: under `set -o pipefail` a producer killed by
    # grep's early exit returns 141 even when grep MATCHED (item 26, which aborted a
    # build here once). MANIFEST paths are all `etc/...`, so nothing legitimate can
    # contain this token.
    case "$out" in
        *NOSTATE=1*) return 2 ;;
    esac
    # Drops the sentinel, which is not a path.
    printf '%s\n' "$out" | grep -v '^END=1$' | grep -v '^$' || true
    return 0
}

# Resolve the generation a mode should talk about: the argument if given, else the
# layer's own `current` -- so a bare --diff/--clean is a statement about what the
# fleet is RUNNING rather than about nothing. Shared by both modes because two
# copies of this would drift, and the error below is the useful part.
resolve_gen() { # resolve_gen <gen|name|""> ; echoes the gen
    local gen="$1" cur
    if [ -n "$gen" ]; then printf '%s\n' "$gen"; return 0; fi
    cur="$(nas "cat '$BACKUP_CUBOX_DIR/shared/current' 2>/dev/null | tr -d '[:space:]'" 2>/dev/null)" || true
    if [ -z "$cur" ]; then
        # The likeliest cause BY FAR is that the layer has never been seeded,
        # which is migration Step 1 -- so say that instead of leaving the
        # operator to infer it from a path they cannot see.
        die "no readable 'current' at $BACKUP_CUBOX_DIR/shared/current on the NAS.
       If the shared layer has never been created, this is expected: it is
       seeded by './scripts/02-prepare-pxe.sh' (Step 8), which is migration
       step 1 and is additive -- nothing reads the tree until a box is running
       the image that carries cubox-shared-apply.
       Otherwise, pass the generation explicitly: <gen|name>"
    fi
    printf '%s\n' "$cur"
}

cmd_diff() {
    local gen paths n
    gen="$(resolve_gen "${1:-}")" || exit 1
    echo "Fleet-wide disjointness for '$gen'"
    echo ""

    paths="$(delivered_etc_paths "$gen")" \
        || die "no MANIFEST for '$gen' on the NAS (neither an activated generation nor a staged candidate)."

    n=0
    [ -n "$paths" ] && n="$(printf '%s\n' "$paths" | grep -c .)" || true
    n="${n:-0}"
    if [ "$n" -eq 0 ]; then
        log "generation $gen delivers no etc/ paths, so it cannot collide with any box's T3."
        return 0
    fi
    log "$n etc/ path(s) delivered; checking each against every box's T3"
    echo ""

    local bad=0 unknown=0 d ip hits rc
    for d in $DEVICES; do
        ip="$(ip_for "$d")" || continue
        rc=0
        hits="$(printf '%s\n' "$paths" | collide_on_box "$ip")" || rc=$?
        if [ "$rc" -eq 2 ]; then
            printf '  %-8s UNKNOWN -- could not read this box\n' "$d"
            unknown=$((unknown + 1))
        elif [ -n "$hits" ]; then
            printf '  %-8s COLLISION\n' "$d"
            printf '%s\n' "$hits" | while IFS= read -r h; do
                [ -n "$h" ] && printf '             %s\n' "$h"
            done
            bad=$((bad + 1))
        else
            printf '  %-8s disjoint (%s path(s) checked)\n' "$d" "$n"
        fi
    done

    echo ""
    if [ "$bad" -gt 0 ]; then
        echo "REFUSED: a path the shared layer delivers also exists in a per-device" >&2
        echo "export. T3 wins on restore, so that box would stop tracking the fleet --" >&2
        echo "silently, and self-reinforcingly (docs/08-forensic-lessons.md item 77)." >&2
        echo "" >&2
        echo "Fix: delete it from that box's state export AND its live /etc, or" >&2
        echo "rename the path in the layer. Do NOT flip 'current'." >&2
        echo "" >&2
        echo "  ./scripts/16-fleet-rollout.sh --clean <box> <gen>   # does both" >&2
        exit 1
    fi
    if [ "$unknown" -gt 0 ]; then
        echo "INCOMPLETE: $unknown box(es) could not be read. A box that could not be" >&2
        echo "asked is not a box that is fine (item 46). Re-run when it answers." >&2
        exit 1
    fi
    log "every box is disjoint from '$gen'."
}

# ---------------------------------------------------------------------------
# --clean : remove a generation's delivered paths from ONE box's T3
# ---------------------------------------------------------------------------

# The repair for a collision `--diff` just reported, and a BOOTSTRAP rather than a
# routine step. It is needed because save_etc() rsyncs /etc/systemd/system
# RECURSIVELY: within 15 minutes of boot, every path the layer delivers -- and in
# fact the box's entire systemd tree -- is promoted into that box's per-device
# export. T3 is restored BEFORE the layer is applied, so the promoted copy wins
# and the box stops tracking the fleet (item 77).
#
# TWO COPIES MUST GO, NOT ONE, and this is the part that is not obvious:
#
#   - the EXPORT copy is what the applier's disjointness check sees, so removing
#     it is what lets the generation apply at all;
#   - the LIVE /etc copy is what the next save RE-PROMOTES the export FROM.
#     Delete only the export and the box puts it back within 15 minutes.
#
# Measured on this fleet 2026-09-30, which is why both are here: cubox-1 read
# disjoint at 12:56 and COLLISION at 13:0x with nothing having touched it but its
# own save timer. The first attempt at this repair cleaned the exports only.
#
# Deleting the live copy costs nothing: every path here is one the generation is
# about to deliver, and /etc is tmpfs seeded from the image, so a reboot restores
# the image's own copy of anything the layer has not yet re-placed.
#
# Only paths the GENERATION DELIVERS are ever touched -- the set is computed from
# the layer, never taken from an argument -- so this cannot be aimed at a file
# that exists for another reason. rm -f plus rmdir rather than `rm -rf` on a
# computed path, deliberately: a deletion aimed by a variable is the shape
# cubox-state guards its own de-promotion loop against, and `rm -rf` here would
# also take a directory whose sibling contents are none of this command's
# business.
cmd_clean() {
    local box="$1" gen ip paths hits rc=0
    [ -n "$box" ] || die "usage: 16-fleet-rollout.sh --clean <box> [<gen|name>]"
    ip="$(ip_for "$box")" || die "unknown box '$box'"
    gen="$(resolve_gen "${2:-}")" || exit 1

    paths="$(delivered_etc_paths "$gen")" \
        || die "no MANIFEST for '$gen' on the NAS (neither an activated generation nor a staged candidate)."

    hits="$(printf '%s\n' "$paths" | collide_on_box "$ip")" || rc=$?
    if [ "$rc" -eq 2 ]; then
        die "$box could not be read, so nothing was changed. A box that could not
       be asked is not a box that is clean (item 46)."
    fi
    if [ -z "$hits" ]; then
        log "$box is already disjoint from '$gen' -- nothing to clean."
        return 0
    fi

    log "cleaning $box for '$gen'"
    echo ""
    printf '%s\n' "$hits" | while IFS= read -r h; do
        [ -n "$h" ] && printf '  removing  %s   (export + live /etc)\n' "$h"
    done
    echo ""

    # One ssh, the list on STDIN. ssh joins argv with spaces and the remote shell
    # re-splits it, so a multi-line list passed as an argument arrives as many
    # arguments (item 81, measured). SSH_OPTS already carries ConnectTimeout.
    printf '%s\n' "$hits" | ssh "${SSH_OPTS[@]}" "root@$ip" '
        n=0
        while read -r p; do
            [ -n "$p" ] || continue
            exp="/mnt/state/$p"
            live="/etc/${p#etc/}"
            rm -f "$exp"  2>/dev/null
            rm -f "$live" 2>/dev/null
            # An empty directory left behind still SAYS the thing is delivered
            # from here, which is the same lie 03-build-state.sh refuses to tell.
            # rmdir, not rm -rf: it fails harmlessly on a directory that still
            # holds anything else (multi-user.target.wants does).
            rmdir "$(dirname "$exp")"  2>/dev/null
            rmdir "$(dirname "$live")" 2>/dev/null
            n=$((n + 1))
        done
        echo "CLEANED=$n"
        echo END=1
    ' >/dev/null || die "the deletion on $box did not complete; re-run --diff to see the state"

    # Re-ask, rather than trusting the exit status of the deletion. The claim
    # being made is "this box is now disjoint", and only a fresh read supports it.
    rc=0
    hits="$(printf '%s\n' "$paths" | collide_on_box "$ip")" || rc=$?
    if [ "$rc" -eq 2 ]; then
        die "$box could not be read back after cleaning; re-run --diff."
    fi
    if [ -n "$hits" ]; then
        printf '%s\n' "$hits" | while IFS= read -r h; do
            [ -n "$h" ] && warn "STILL COLLIDING: $h"
        done
        die "$box still collides with '$gen' after cleaning. Do not activate."
    fi

    log "$box is now disjoint from '$gen'."
    echo ""
    log "next:  ./scripts/16-fleet-rollout.sh --diff $gen     (all boxes)"
}

# ---------------------------------------------------------------------------
# --author
# ---------------------------------------------------------------------------

cmd_author() {
    local box="$ARG1" ip d other
    [ -n "$box" ] || die "usage: 16-fleet-rollout.sh --author <box>"
    ip="$(ip_for "$box")" || die "unknown box '$box'"

    # Delegated, not reimplemented: the designation is written BY cubox-app, so
    # its format is whatever cubox-app says it is. `--set` records the box's own
    # `hostname`, which is exactly what its need_author() compares against.
    remote "$ip" "cubox-app author --set" "$REMOTE_MAX_LONG" \
        || die "could not set the author designation on $box"

    # Clearing everywhere else is not tidiness. A stale designation is not inert:
    # need_author() on the OLD author would still pass, so it could still stage
    # and activate -- which is the entire failure the designation exists to
    # prevent, and it is silent.
    for d in $DEVICES; do
        [ "$d" = "$box" ] && continue
        other="$(ip_for "$d")" || continue
        if remote "$other" "cubox-app author --clear"; then
            log "cleared the designation on $d"
        else
            warn "could not clear the designation on $d -- if it was the previous"
            warn "author it can still stage and activate. Clear it by hand."
        fi
    done
    echo ""
    log "$box is the designated author."
}

# ---------------------------------------------------------------------------
# --stage
# ---------------------------------------------------------------------------

cmd_stage() {
    local name="$ARG1" src="$ARG2" box ip tmp rc=0
    [ -n "$name" ] || die "usage: 16-fleet-rollout.sh --stage <name> <dir>"
    [ -n "$src" ]  || die "usage: 16-fleet-rollout.sh --stage <name> <dir>"
    [ -d "$src" ]  || die "stage: '$src' is not a directory"

    box="$(find_author)" || die "no box reports a usable author designation. Designate one: --author <box>"
    ip="$(ip_for "$box")" || die "the author '$box' has no address in ip_for()"

    # /build is tmpfs on the box, so it is the right place for a candidate we are
    # about to hand to cubox-app: it cannot be left behind to confuse a later boot.
    tmp="/build/.fleet-stage/$name"
    log "staging '$src' -> $box:$tmp"
    remote "$ip" "rm -rf '$tmp' && mkdir -p '$tmp'" || die "could not prepare $tmp on $box"

    # rsync writes a temp file and renames, which matters here for the same reason
    # it matters for the layer itself: a consumer must never read a half-written
    # file. It is also why nobody should "optimise" this into a `cp`.
    rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$src/" "root@$ip:$tmp/" \
        || die "rsync to $box failed"

    remote "$ip" "cubox-app stage '$name' '$tmp'" "$REMOTE_MAX_LONG" || rc=$?
    if [ "$rc" -eq 0 ]; then
        remote "$ip" "rm -rf '$tmp'" || warn "could not clean up $tmp on $box"
        echo ""
        log "staged as '$name'. Next:"
        log "  ./scripts/16-fleet-rollout.sh --diff $name       (fleet-wide disjointness)"
        log "  ./scripts/16-fleet-rollout.sh --activate $name"
    else
        warn "stage failed. The source is still at $box:$tmp for inspection; the"
        warn "candidate (if one was created) is still on the layer -- and nothing live"
        warn "changed, because 'current' has not moved."
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# --activate / --rollback
# ---------------------------------------------------------------------------

cmd_activate() {
    local name="$ARG1" box ip
    [ -n "$name" ] || die "usage: 16-fleet-rollout.sh --activate <gen|name>"

    # THE GATE. cubox-app validates against the author box's T3 only, and says so
    # in its own output; this is the check it cannot make. Running it BEFORE the
    # flip rather than after is the whole point -- a collision discovered
    # afterwards is a rollout that half-landed, with one box already on the new
    # generation and another refusing it.
    cmd_diff "$name"
    echo ""

    box="$(find_author)" || die "no box reports a usable author designation. Designate one: --author <box>"
    ip="$(ip_for "$box")" || die "the author '$box' has no address in ip_for()"

    log "activating '$name' on the author ($box), which applies it there first"
    remote "$ip" "cubox-app activate '$name'" "$REMOTE_MAX_LONG" \
        || die "cubox-app activate failed on $box -- 'current' was not flipped (see above)"

    echo ""
    log "activated. Other boxes converge on their next timer tick (OnUnitActiveSec=15min),"
    log "or now with:  ./scripts/16-fleet-rollout.sh --apply"
    log ""
    log "NOTE: a box mid-pass defers the transcode restart to the next pass boundary,"
    log "so 'the worker is still on the old script' for a few minutes after activation"
    log "is expected, not a fault (--status shows it as 'transcode restart deferred')."
}

cmd_rollback() {
    local gen="$ARG1" box ip
    [ -n "$gen" ] || die "usage: 16-fleet-rollout.sh --rollback <gen>"
    box="$(find_author)" || die "no box reports a usable author designation"
    ip="$(ip_for "$box")" || die "the author '$box' has no address in ip_for()"
    log "rolling back to $gen on the author ($box)"
    remote "$ip" "cubox-app rollback '$gen'" "$REMOTE_MAX_LONG" || die "rollback failed on $box"
    echo ""
    log "rolled back. Other boxes converge on their next timer tick."
}

# ---------------------------------------------------------------------------
# --apply
# ---------------------------------------------------------------------------

cmd_apply() {
    local targets="$APPLY_TARGETS" d ip out cur app
    [ -n "$targets" ] || targets="$DEVICES"
    for d in $targets; do
        ip="$(ip_for "$d")" || { warn "unknown box '$d'"; continue; }
        printf '  %-8s ' "$d"
        # Run the applier DIRECTLY rather than `systemctl start
        # cubox-shared-apply.service`: that unit is Before=basic.target, and
        # re-running a oneshot through systemd would race the boot transaction it
        # belongs to. The applier is an ordinary idempotent program -- running it
        # again is the supported path, and it skips when already in sync.
        if remote "$ip" "/usr/local/sbin/cubox-shared-apply apply" "$REMOTE_MAX_LONG"; then
            if ! out="$(probe_box "$ip")"; then
                echo "ran, but the box stopped answering -- re-run --status"
                continue
            fi
            cur="$(probe_field "$out" CURRENT)"
            app="$(probe_field "$out" APPLIED)"
            if [ -z "$cur" ]; then
                echo "ran, but the layer's current generation could not be read"
            elif [ "$app" = "$cur" ]; then
                echo "applied $app"
            else
                echo "ran, but applied='${app:-none}' and current='$cur' -- NOT converged"
            fi
        else
            echo "FAILED -- see 'cubox-shared-apply --status' on the box for why"
        fi
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

case "$MODE" in
    status)   cmd_status ;;
    diff)     cmd_diff "$ARG1" ;;
    clean)    cmd_clean "$ARG1" "$ARG2" ;;
    author)   cmd_author ;;
    stage)    cmd_stage ;;
    activate) cmd_activate ;;
    rollback) cmd_rollback ;;
    apply)    cmd_apply ;;
esac

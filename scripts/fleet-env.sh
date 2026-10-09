#!/bin/bash
# fleet-env.sh -- the fleet's site-specific values, loaded from .env.
#
# SOURCE this file. Do not execute it.
#
#     SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#     . "$SCRIPT_DIR/fleet-env.sh"
#
#     fleet_require BACKUP_IP    "the TFTP/PXE and NFS host"
#     fleet_require STORAGE_IP   "the media host"
#
# This file is the only place a script learns an address. It reads `.env` at the
# repo root, which is gitignored: this repository is published, and one LAN's
# addresses are parameters of a deployment of it rather than part of its design.
# `.env.example` is committed and carries the same keys with documentation-range
# placeholders.
#
# THERE ARE NO DEFAULTS, deliberately. A default would have to be *some*
# address, and a wrong address is worse than an absent one: a box whose fstab
# names the wrong NAS fails in a way that is indistinguishable from the NAS being
# down, and a box that netboots the wrong server does not come up at all. So the
# values are required, and their absence is fatal and named. This is the same
# rule the gate follows -- an unanswerable question is reported as unanswerable
# rather than answered with a guess (docs/08-forensic-lessons.md items 46, 62).

# Resolved from this file rather than from $0, so it holds when sourced from
# anywhere. `pwd -P` because a symlinked checkout would otherwise put `..` in the
# error message below.
_FLEET_ENV_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# FLEET_ENV relocates the file, for a checkout whose .env deliberately lives
# outside it -- a shared operator box, or a test.
FLEET_ENV="${FLEET_ENV:-$(cd "$_FLEET_ENV_LIB_DIR/.." && pwd -P)/.env}"

# fleet_indirect <VAR>
#
# Prints the value of the variable NAMED by $1, or nothing if it is unset.
#
# This exists instead of `${!VAR:-}` because that spelling is a **bad
# substitution in bash 3.2**, which is still what /bin/bash is on macOS -- the
# same vintage that forces the `case`-driven device tables elsewhere in this
# repository. `${!VAR}` alone is fine in 3.2 but trips `set -u` on an unset name,
# so it runs under a temporarily relaxed nounset, restored to whatever the caller
# actually had rather than assumed.
fleet_indirect() {
    local name="$1" value had_u=0
    case $- in *u*) had_u=1 ;; esac
    set +u
    value="${!name}"
    if [ "$had_u" = 1 ]; then set -u; fi
    printf '%s' "$value"
}

# --- .env -------------------------------------------------------------------
#
# READ rather than sourced, and the difference is load-bearing rather than fussy.
#
# A plain `. "$FLEET_ENV"` would be shorter, and it was what stood here first. It
# is wrong: assigning unconditionally means .env OUTRANKS the caller's
# environment, and every script in this tree advertises the opposite in its own
# header ("Environment overrides: BACKUP_IP, ..."). The damage is not theoretical
# -- the first run of scripts/test-state-build.sh with the sourcing version sent
# the suite at /share/<BACKUP_VOLUME>/cubpxe instead of its fixture tree, because .env
# quietly overwrote the BACKUP_CUBOX_DIR the suite had set. A configuration file
# that silently outranks the command line is the failure mode this whole exercise
# is about.
#
# So: the caller wins, .env supplies only what is unset. That is the usual dotenv
# convention, it is what the headers promise, and it is what makes
# `BACKUP_CUBOX_DIR=/tmp/fixture ./scripts/03-build-state.sh cubox-1 <ip>` behave
# the way anyone would expect.
#
# Values are assigned with `printf -v`, not `eval`: a value containing a quote or
# a backslash -- a path with an apostrophe, say -- would be a syntax error under
# eval and is simply a string here. Matched surrounding quotes are stripped so
# that a path written as KEY="a b" means what it looks like.
if [ -f "$FLEET_ENV" ]; then
    while IFS= read -r _fleet_line || [ -n "$_fleet_line" ]; do
        case "$_fleet_line" in ''|'#'*) continue ;; esac
        case "$_fleet_line" in *=*) ;; *) continue ;; esac
        _fleet_key="${_fleet_line%%=*}"
        _fleet_val="${_fleet_line#*=}"
        _fleet_key="${_fleet_key//[[:space:]]/}"
        # Same rule the worker applies to its own config file: a key that is not
        # a plain identifier is skipped rather than evaluated. Nothing here is
        # attacker-supplied, but a typo'd line should not become a command.
        case "$_fleet_key" in ''|*[!A-Za-z0-9_]*) continue ;; esac
        case "$_fleet_val" in
            \"*\"|\'*\') _fleet_val="${_fleet_val#?}"; _fleet_val="${_fleet_val%?}" ;;
        esac
        # Already supplied by the caller? Then it stands.
        [ -n "$(fleet_indirect "$_fleet_key")" ] && continue
        printf -v "$_fleet_key" '%s' "$_fleet_val"
    done < "$FLEET_ENV"
    unset _fleet_line _fleet_key _fleet_val
fi

# fleet_require <VAR> <description>
#
# Fatal when <VAR> is unset or empty. The description is folded into the message
# so the reader is told which *fact* is missing, not just which name.
fleet_require() {
    local name="$1" what="${2:-}"
    if [ -n "$(fleet_indirect "$name")" ]; then
        return 0
    fi
    {
        echo "ERROR: $name is not set."
        if [ -n "$what" ]; then
            echo "       $name is $what."
        fi
        echo
        if [ -f "$FLEET_ENV" ]; then
            echo "  It is missing from: $FLEET_ENV"
        else
            echo "  There is no $FLEET_ENV yet. Create it from the template:"
            echo "      cp '$(dirname "$FLEET_ENV")/.env.example' '$FLEET_ENV'"
        fi
    } >&2
    exit 1
}

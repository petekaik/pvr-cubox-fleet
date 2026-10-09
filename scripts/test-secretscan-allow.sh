#!/bin/sh
# Negative control for .secretscan-allow.
#
# "The scan is green now" is exactly the evidence a broken scan also produces,
# so this proves the three things that a green run cannot: that the allowlist
# does not reach the HARD half, that it opens no hole in the allowlist file
# itself, and that each entry is scoped to what it claims rather than being a
# blanket mount-point exemption.
#
# The scanner is the operator's global tooling (~/.local/bin/check-secrets.sh)
# and is not part of this repo, so this exits 0 with a skip when it is absent --
# same shape as test-shared-apply.sh being CuBox-only. Point SECRETSCAN at a
# different copy to run it against one.
#
# usage: ./scripts/test-secretscan-allow.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo=$(dirname "$here")
SCANNER=${SECRETSCAN:-$HOME/.local/bin/check-secrets.sh}

if [ ! -x "$SCANNER" ]; then
    echo "SKIP: $SCANNER not installed (set SECRETSCAN= to test a different copy)"
    exit 0
fi

T=${TMPDIR:-/tmp}/secretscan-allow-test.$$
trap 'rm -rf "$T"' EXIT INT TERM
R=$T/repo
mkdir -p "$R/docs" "$R/scripts"
git -C "$R" init -q

# The real allowlist is the fixture, so a new entry that is too broad is caught
# here rather than in a published address.
cp "$repo/.secretscan-allow" "$R/.secretscan-allow"

plant() { printf '%s\n' "$2" > "$R/$1"; }

# The planted strings are assembled from parts, deliberately: a test for a
# secret scanner is a file full of things a secret scanner must catch, and
# exempting THIS file would blind the check to a real token typed into it later.
# Lines that carry ${...} are filtered as placeholders, so the file stays clean
# on its own terms instead of on an exception.
PREFIX=ghp_
LAN=192.168.7.
MNT=/mnt
SHARE=/share
USERS=/Users

# --- must be caught ---------------------------------------------------------
plant scripts/hard.sh       "token = ${PREFIX}AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
plant scripts/lan.sh        "NAS=${LAN}9"
plant scripts/mnt-other.sh  "mount /dev/sdb1 ${MNT}/randomdisk"
plant scripts/share-real.sh "cp -a ${SHARE}/HDA_DATA/cubpxe/x /tmp/"
plant scripts/userpath.sh   "open ${USERS}/someone/projects/thing"
# ...including when a real key sits in the allowlist file itself, which is the
# one file the SOFT half skips. This is the hole the skip could have opened.
plant .secretscan-allow     "$(cat "$R/.secretscan-allow")
key = ${PREFIX}BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

# --- must not be reported ---------------------------------------------------
plant scripts/design-mount.sh  'mkdir -p /mnt/state/etc /mnt/transcoded/out'
plant scripts/usr-share.sh     'ls /usr/share/doc/debian'
plant scripts/fixture.sh       'cp /share/fixture-nas-vol/x /tmp/'
plant docs/08-forensic-lessons.md "cp -a ${SHARE}/HDA_DATA/cubpxe/x /tmp/"

rc=0
out=$("$SCANNER" "$R" 2>&1) || rc=$?

fail=0
check() { # check <expect 0|1> <path> <label>
    if printf '%s\n' "$out" | grep -qE "^  (SECRET|DETAIL|ENVFILE|KEYFILE) +$(printf '%s' "$2" | sed 's/\./\\./g')\$"
    then got=1; else got=0; fi
    [ "$got" = "$1" ] || { echo "FAIL [$3] $2: caught=$got, want $1"; fail=$((fail + 1)); }
}

check 1 scripts/hard.sh       'HARD secret'
check 1 scripts/lan.sh        'private LAN address'
check 1 scripts/mnt-other.sh  'unlisted /mnt path'
check 1 scripts/share-real.sh 'real /share path outside the forensic record'
check 1 scripts/userpath.sh   'user home path'
check 1 .secretscan-allow     'HARD secret planted in the allowlist file'
check 0 scripts/design-mount.sh     'design mount'
check 0 scripts/usr-share.sh        '/usr/share is not /share'
check 0 scripts/fixture.sh          'synthetic fixture volume'
check 0 docs/08-forensic-lessons.md 'forensic record'

[ "$rc" = 1 ] || { echo "FAIL: expected exit 1 on a repo full of planted secrets, got $rc"; fail=$((fail + 1)); }

# And the allowlist alone must scan clean, or the entries do not do their job.
rm -f "$R"/scripts/*.sh "$R"/docs/08-forensic-lessons.md
cp "$repo/.secretscan-allow" "$R/.secretscan-allow"   # undo the planted key above
plant scripts/design-mount.sh 'mkdir -p /mnt/state/etc'
"$SCANNER" "$R" >/dev/null 2>&1 || { echo "FAIL: allowlist alone does not scan clean"; fail=$((fail + 1)); }

if [ "$fail" -eq 0 ]; then
    echo "OK: 12 secretscan allowlist controls hold"
else
    echo "FAIL: $fail of 12 controls failed"
    exit 1
fi

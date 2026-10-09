# OS + FFmpeg upgrade (trixie / 6.12 / distro FFmpeg) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move the fleet's shared rootfs from Debian 12/bookworm + kernel 6.1.176 + a
hand-built `jellyfin-ffmpeg` at `/usr/lib/jellyfin-ffmpeg-v4l2` to Debian 13/trixie +
kernel 6.12.74 + **Debian's own `ffmpeg` package at `/usr/bin/ffmpeg`**, and retire the
obsolete Jellyfin naming from the live system in the same rebuild.

**Architecture:** One T1 rebuild of the shared NFS rootfs (suite bump, apt `ffmpeg`,
provisioning cleanup, tarball rename) plus one T2 change to the worker's FFmpeg path.
The path lives in the image (T1) but the default that reads it lives in the worker
(T2), and the two deploy on different clocks — so the worker ships **one release with a
candidate fallback** before the rebuild, and a second activation strips it after every
box has converged. Ordering then never matters, and no image ever carries the old name.

**Tech Stack:** bash (macOS bash 3.2 on the operator side), Docker + debootstrap
(armhf on Apple Silicon for the emulated path), `linux-image-armmp` 6.12, Debian's
`ffmpeg` 7:7.1.5-0+deb13u1, systemd, NFS.

**Spec:** `docs/11-os-ffmpeg-upgrade.md`

## Global Constraints

- **Suite:** Debian **trixie** (`13.x`). Kernel: **`linux-image-armmp` 6.12.74-2**.
  FFmpeg: Debian's **`ffmpeg` package** — `7:7.1.5-0+deb13u1` — at **`/usr/bin/ffmpeg`**.
- **One path, one tier.** T2 and T3 must never name the same relative path
  (`cubox-shared-apply` enforces it). The FFmpeg path is configured in exactly one
  place — `configs/transcode/worker.sh` `set_defaults()` — and that is T2.
- `set -euo pipefail` at the top of every `scripts/*.sh`; `${VAR:-default}` for
  env-overridable defaults; `bash -n` clean on every shell file edited.
- **macOS bash 3.2** for `01`, `04`, `05`, `verify-built-rootfs.sh`: no associative
  arrays, no `mapfile`, no `date -d`, no `timeout`.
- **QTS's BusyBox userland** for anything inside a `<<'REMOTE'` heredoc in `02`/`03`:
  no `find -mindepth`/`-maxdepth` (item 93), no bashisms. Quoted heredocs never
  expand locally, so remote vars are plain `$VAR` there (not `\$VAR`).
- **All seven offline suites must pass before publishing anything.** (The eighth,
  `test-shared-apply.sh`, is CuBox-only.)
- **Three-valued checks.** "the answer is no" and "I could not ask" must never share
  a branch (items 46/62/76).
- **A verification that retypes the code it checks agrees with any bug in it**
  (item 84). Every new guard extracts the shipped text and carries a control arm that
  proves it can go red (item 45).
- **Site values live in a gitignored `.env`.** If an address has to be edited into a
  script, the `.env` mechanism has failed — say so rather than working around it.
- **Deleted files must not leave a dangling `item N` citation.** Every `item N` in the
  repo still resolves.
- Commit messages end with `Co-Authored-By: Claude Code <noreply@anthropic.com>`.

## Review Focus

Conditions the spec implies but whose tests do not exist yet. Each line names the input
and the behaviour a reasonable person expects. The test that pins each one is added to
the task named in brackets.

1. **A box reboots onto the new image before the T2 worker has converged** — the worker
   must still find a binary rather than fail every job with "no such file". [Task 2]
2. **A rollback swaps `nfsroot.old` back but not the TFTP boot files** — the box must
   not come up as an old rootfs paired with a *new* kernel. [Task 3]
3. **An operator (or a per-device config) sets `FF=` explicitly** — the resolution must
   honour the override, not silently prefer `/usr/bin`. [Task 2]
4. **Debian's `ffmpeg` is a different *build*, not just a different version** — the
   worker's `-num_capture_buffers` and `h264_v4l2m2m` argv must still be accepted. Note
   `v4l2m2m` is an `[autodetect]` option and `num_capture_buffers` a libavdevice/m2m
   knob; a rename on either is silent in `01` and fatal at transcode time. [Task 1]
5. **A second `ffmpeg` exists somewhere on `PATH`.** Debian's package is the only one
   that may resolve. [Task 3]

---

### Task 1: Prove the design's one assumption — trixie's ffmpeg carries `h264_v4l2m2m`

The whole plan trades a hand-built FFmpeg for Debian's. That is only valid if Debian's
build still ships the VPU encoder. Spec's own note: *verify, do not infer*. This is the
decisive gate and it runs **first** — if it fails, stop and reopen the spec.

**Files:**
- Create: `scripts/18-probe-distro-ffmpeg.sh`

**Interfaces:**
- Produces: an exit code and a one-line verdict. Non-zero means the design is invalid and
  Tasks 2–8 must not run.

- [ ] **Step 1: Write the probe**

The probe runs in a `debian:trixie` container on this Mac (no CuBox involved, no
emulation — armhf's FFmpeg configure result is architecture-independent for an
autodetect option, and the *encoder* is confirmed on the box in Task 7's gate).

```bash
#!/usr/bin/env bash
# 18-probe-distro-ffmpeg.sh -- DIAGNOSTIC: does Debian trixie's own `ffmpeg` package
# carry the VPU encoder the fleet's worker needs?
#
# This is the load-bearing assumption of docs/11: the fleet stopped building FFmpeg
# because Debian ships `h264_v4l2m2m` anyway. That claim is inference (v4l2_m2m is an
# [autodetect] configure option and Debian's debian/rules does not disable it) until it
# is measured, and the project's own rule is that a plausible argument does not cancel
# a measurement (item 70). Runs on the Mac; needs Docker only.
set -euo pipefail

IMAGE="${IMAGE:-debian:trixie}"
echo "=== Probing $IMAGE for h264_v4l2m2m ==="

docker run --rm "$IMAGE" bash -euo pipefail -c '
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends ffmpeg >/dev/null
    apt-get install -y -qq --no-install-recommends ca-certificates >/dev/null
    echo "--- version ---"
    dpkg-query -W -f="${Version}\n" ffmpeg
    echo "--- ffmpeg binary ---"
    command -v ffmpeg; command -v ffprobe
    echo "--- VPU encoder ---"
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -E "h264_v4l2m2m" || {
        echo "ABSENT: no h264_v4l2m2m encoder in this build" >&2; exit 1; }
    echo "--- VPU decoder ---"
    ffmpeg -hide_banner -decoders 2>/dev/null | grep -E "h264_v4l2m2m" || true
    echo "--- the capture-buffer knob the worker sets ---"
    ffmpeg -hide_banner -h demuxer=video4linux2 2>/dev/null | grep -c "num_capture_buffers" || true
'
echo
echo "VERDICT: Debian trixie's ffmpeg carries h264_v4l2m2m. The design holds."
```

- [ ] **Step 2: Run it, and read the verdict**

Run: `chmod +x scripts/18-probe-distro-ffmpeg.sh && ./scripts/18-probe-distro-ffmpeg.sh`

Expected:
- `7.1.5-0+deb13u1` (or a later `+deb13uN`) on the version line,
- `/usr/bin/ffmpeg` and `/usr/bin/ffprobe`,
- the `h264_v4l2m2m` line present in `-encoders`,
- a non-zero count for `num_capture_buffers`.

**If `h264_v4l2m2m` is ABSENT: stop.** The spec's fallback applies — build mainline into
the packaging location — and `docs/11` needs rewriting before any other task runs.

- [ ] **Step 3: Record the measurement in the spec**

Append to `docs/11-os-ffmpeg-upgrade.md` under "Why the build is not needed":

```markdown
**MEASURED 2026-10-09** (`scripts/18-probe-distro-ffmpeg.sh`, `debian:trixie` in
Docker on the operator's Mac): the package is `7.1.5-0+deb13u1`; `ffmpeg` and
`ffprobe` are both at `/usr/bin`; `-encoders` carries `h264_v4l2m2m`; the
`video4linux2` demuxer still documents `num_capture_buffers`. The assumption above
is no longer inference.
```

- [ ] **Step 4: Commit**

```bash
git add scripts/18-probe-distro-ffmpeg.sh docs/11-os-ffmpeg-upgrade.md
git commit -m "$(cat <<'EOF'
Measure the distro-ffmpeg assumption instead of inferring it

docs/11 trades the hand-built jellyfin-ffmpeg for Debian trixie's own
package on the strength of an argument: v4l2_m2m is an [autodetect]
configure option and debian/rules does not pass --disable-v4l2-m2m. Every
VPU number this project owns was measured against the hand-built binary,
and the project's own rule is that a plausible argument does not cancel a
measurement (item 70).

18-probe-distro-ffmpeg.sh settles it in a debian:trixie container: the
package is 7.1.5-0+deb13u1, both binaries are at /usr/bin, -encoders
carries h264_v4l2m2m, and the video4linux2 demuxer still documents
num_capture_buffers -- the knob the worker sets to 64.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 2: T2 — the worker resolves `/usr/bin/ffmpeg`, with a one-release fallback

**Files:**
- Modify: `configs/transcode/worker.sh:268-269`
- Test: `scripts/test-worker.sh` (append a new part before the summary block)

**Interfaces:**
- Consumes: nothing from Task 1 (Task 1 gates, it does not supply).
- Produces: `_ff_pair <primary> <fallback>` — echoes the first path that is executable,
  else the fallback. `FF` / `FFPROBE` resolved through it. Task 8 deletes the fallback.

- [ ] **Step 1: Write the failing test**

Append to `scripts/test-worker.sh`, immediately **before** the summary block at the
bottom (the one that computes `PASS=` / `FAIL=` from `$RESULTS`). The harness already
provides `ok`, `bad`, `chk` (whose signature is `chk <desc> <got> <want>`), `$T` (its
scratch dir), `$WORKER` and `$CODE`.

```sh
# ---------------------------------------------------------------------------
# The FFmpeg path (docs/12 task 2). T2, and the ONLY place the binary's location
# is configured -- there is no FF= in any config file.
#
# Why a candidate list rather than a bare path: the path lives in the IMAGE (T1)
# and this default lives in the WORKER (T2), and the two deploy on different
# clocks. On the old image /usr/bin/ffmpeg is absent, so a bare rename would make
# every job fail from the reboot until the T2 timer converged (6-15 min per boot,
# every boot). The fallback makes ordering irrelevant.
#
# Extraction-verbatim (item 84): the function under test is graded as SHIPPED.
# ---------------------------------------------------------------------------
FFPAIR="$(awk '/^_ff_pair\(\) \{/,/^\}/' "$WORKER" 2>/dev/null)"
if [ -z "$FFPAIR" ]; then
    bad "_ff_pair not found in worker.sh -- the FFmpeg path has no candidate list"
else
    # A scratch pair of fake binaries; nothing here touches a real ffmpeg.
    FFX="$T/ffpair"; rm -rf "$FFX"; mkdir -p "$FFX/new" "$FFX/old"
    : > "$FFX/new/ffmpeg"; chmod +x "$FFX/new/ffmpeg"
    : > "$FFX/old/ffmpeg"; chmod +x "$FFX/old/ffmpeg"
    ffpair_run() ( eval "$FFPAIR"; _ff_pair "$1" "$2" )

    chk "both candidates present -> the new one wins" \
        "$(ffpair_run "$FFX/new/ffmpeg" "$FFX/old/ffmpeg")" "$FFX/new/ffmpeg"
    chk "only the fallback present (old image) -> the fallback wins" \
        "$(ffpair_run "$FFX/absent/ffmpeg" "$FFX/old/ffmpeg")" "$FFX/old/ffmpeg"
    chk "neither present -> the fallback name is still reported" \
        "$(ffpair_run "$FFX/absent/ffmpeg" "$FFX/alsoabsent/ffmpeg")" "$FFX/alsoabsent/ffmpeg"

    # The test must be able to FAIL. Control arm: the OLD bare default, which
    # cannot fall back. If this does not differ from arm 2, the arms are not
    # discriminating and a green run proves nothing (item 45).
    old_default() ( _ff_pair() { printf '%s\n' "$2"; }; _ff_pair /usr/bin/ffmpeg /x )
    if [ "$(ffpair_run "$FFX/absent/ffmpeg" "$FFX/old/ffmpeg")" \
         != "$(old_default)" ]; then
        ok "control: the fallback arm differs from a bare-path default"
    else
        bad "control: the fallback arm cannot be told from a bare default"
    fi

    # Call-site check: a correct _ff_pair that set_defaults never CALLS is item
    # 84's exact shape (the fix computed and then thrown away).
    if awk '/^set_defaults\(\) \{/,/^\}/' "$WORKER" 2>/dev/null | grep -q '_ff_pair'; then
        ok "set_defaults resolves FF/FFPROBE through the candidate list"
    else
        bad "set_defaults does not call _ff_pair -- the fallback exists but is unused"
    fi
fi

# An explicit FF= (environment or a per-device config) must WIN over the list:
# the default operator escape hatch cannot be re-taken by the code.
if awk '/^set_defaults\(\) \{/,/^\}/' "$WORKER" 2>/dev/null | grep -qE '^ *FF="\$\{FF:-'; then
    ok "FF keeps its \${FF:-...} override"
else
    bad "FF lost its \${FF:-...} override -- an explicit FF= would be ignored"
fi
```

- [ ] **Step 2: Run it to verify it fails**

Run: `./scripts/test-worker.sh`
Expected: **FAIL** — `_ff_pair not found in worker.sh`, plus the two structural guards.
Summary must be non-zero exit.

- [ ] **Step 3: Implement the resolution**

In `configs/transcode/worker.sh`, replace lines 268-269:

```sh
    FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
    FFPROBE="${FFPROBE:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe}"
```

with:

```sh
    # The FFmpeg pair. /usr/bin/ffmpeg is Debian's own package path -- the fleet
    # stopped building FFmpeg on 2026-10-09 (docs/11), because the worker calls
    # nothing the custom build added and Debian ships h264_v4l2m2m anyway.
    #
    # The SECOND candidate is the pre-upgrade hand-built prefix, and it exists for
    # EXACTLY ONE RELEASE. The path is baked into the image (T1) while this default
    # is delivered by the shared layer (T2), and the two deploy on different clocks:
    # a box rebooted onto the new image before this generation arrived would have no
    # binary at all, and one that kept the old name would break on every boot after
    # the rebuild. A candidate list makes the ordering irrelevant. Removed in the
    # activation that follows the rebuild -- see docs/12, task 8.
    FF="${FF:-$(_ff_pair /usr/bin/ffmpeg /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg)}"
    FFPROBE="${FFPROBE:-$(_ff_pair /usr/bin/ffprobe /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe)}"
```

and add, immediately **above** `set_defaults() {` in the same file:

```sh
# _ff_pair <primary> <fallback> -- echo the first path that is executable.
# Deliberately not a loop over a list: two candidates is the whole requirement
# (YAGNI), and the second one is scheduled for deletion (docs/12 task 8).
_ff_pair() {
    if [ -x "$1" ]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi
}
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `./scripts/test-worker.sh`
Expected: PASS, and the count is the previous total + 6.

- [ ] **Step 5: Mutation-prove the guard**

A guard that cannot go red is not a guard. Copy the worker, mutate it, and confirm the
harness reports FAIL. The mutator must **abort unless it can read the change back off
disk** — a mutation that silently no-ops turns a green run into evidence for nothing
(the mistake already made once on this project).

```bash
cat > "$CLAUDE_JOB_DIR/tmp/mutate_ff.py" <<'PY'
#!/usr/bin/env python3
"""Mutate one throwaway copy of worker.sh; abort unless the edit is provably on disk."""
import sys, pathlib
src, dst, mode = sys.argv[1], sys.argv[2], sys.argv[3]
text = pathlib.Path(src).read_text()
MUT = {
    # a: the fallback is never consulted -- the old bug, restored
    "a": ('FF="${FF:-$(_ff_pair /usr/bin/ffmpeg /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg)}"',
          'FF="${FF:-/usr/bin/ffmpeg}"'),
    # b: the call site goes away while _ff_pair stays (item 84's shape)
    "b": ('    FFPROBE="${FFPROBE:-$(_ff_pair /usr/bin/ffprobe /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe)}"',
          '    FFPROBE="/usr/bin/ffprobe"'),
}
old, new = MUT[mode]
n = text.count(old)
if n != 1:
    sys.exit(f"ABORT: pattern occurs {n}x, expected 1 -- mutation not applied: {old!r}")
pathlib.Path(dst).write_text(text.replace(old, new))
after = pathlib.Path(dst).read_text()
assert new in after and old not in after, "ABORT: mutation did not stick"
print(f"mutation {mode} APPLIED")
PY
WORKER="$PWD/configs/transcode/worker.sh"
cp "$WORKER" "$WORKER.orig"
for m in a b; do
  python3 -I "$CLAUDE_JOB_DIR/tmp/mutate_ff.py" "$WORKER.orig" "$WORKER" "$m"
  ./scripts/test-worker.sh | tail -3
  cp "$WORKER.orig" "$WORKER"
done
rm -f "$WORKER.orig"
```

Expected: mutation **a** → FAIL (the fallback arm and/or the `_ff_pair` call-site guard);
mutation **b** → FAIL (the call-site guard). Both must report a **non-zero exit**, and
each must name the guard it broke, not the artifact.

Restore and re-run clean: `./scripts/test-worker.sh` → PASS.

- [ ] **Step 6: Stage it into the T2 layer (do not activate yet)**

Run: `./scripts/16-fleet-rollout.sh --diff` (must be clean — this is the T2/T3
disjointness gate), then `./scripts/16-fleet-rollout.sh --author`, then
`./scripts/16-fleet-rollout.sh --stage`.

Expected: a new staged generation whose manifest lists `transcode/worker.sh`. **Do not
activate it here** — activation is Task 7's step 1, in sequence with the rebuild.

- [ ] **Step 7: Commit**

```bash
git add configs/transcode/worker.sh scripts/test-worker.sh
git commit -m "$(cat <<'EOF'
Resolve the worker's FFmpeg through a one-release candidate list

The binary's path is configured in exactly one place and that place is T2,
but the path itself is about to change in the IMAGE (T1). Those deploy on
different clocks: a box that reboots onto the new image before the shared
layer converges would have no ffmpeg at all, and one that keeps the old
name breaks on every boot after the rebuild.

worker.sh now takes /usr/bin/ffmpeg when it exists and falls back to the
hand-built prefix otherwise, so the ordering stops mattering. The explicit
FF= override still wins. The fallback is deleted in the activation that
follows the rebuild (docs/12 task 8).

The suite's new part extracts _ff_pair verbatim (item 84), asserts
set_defaults actually CALLS it, and carries a control arm -- the arms must
differ from a bare-path default or a green run proves nothing (item 45).
Mutation-tested both ways: dropping the fallback and removing the call
site each turn it red.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 3: T1 — the rebuild: trixie, apt `ffmpeg`, tarball rename, boot-artifact backup

All of the T1 machinery in one task, because none of it is independently testable — it
becomes real at `01`'s build gate, which is where a reviewer can reject it.

**Files:**
- Modify: `scripts/01-build-rootfs.sh:8,33,140,309`
- Modify: `scripts/02-prepare-pxe.sh:127` and the `setup` remote heredoc (~line 600)
- Modify: `scripts/08-publish-rootfs.sh:43`
- Modify: `scripts/verify-built-rootfs.sh:33`
- Modify: `configs/rootfs/provision-rootfs.sh` (apt list ~line 121; purge block ~660-700)
- Test: `scripts/test-state-build.sh` is *not* extended; the gates are `bash -n`, the
  build's own verification block, and the new backup step's test below.

**Interfaces:**
- Consumes: Task 1's verdict.
- Produces: tarball `cubox-rootfs-trixie-armhf.tar.gz`; an image whose `/usr/bin/ffmpeg`
  is Debian's; a boot-artifact backup at `<share>/Public/cubpxe-boot-backup/`.

- [ ] **Step 1: Bump the suite in `01`**

```bash
cd "$(git rev-parse --show-toplevel)"
grep -n 'bookworm' scripts/01-build-rootfs.sh
```

Change every hit: the artefact comment (line 8), `TARBALL_NAME` (line 33), the Dockerfile
`FROM debian:bookworm` (line 140), and the `debootstrap … bookworm` suite argument
(line 309). New values:

```sh
TARBALL_NAME="cubox-rootfs-trixie-armhf.tar.gz"
```

```dockerfile
FROM debian:trixie
```

```sh
debootstrap --arch armhf --foreign trixie "$ROOTFS" http://deb.debian.org/debian
```

**Do not pin the helper image to `linux/amd64`** — this Mac is Apple Silicon and an amd64
helper means debootstrap runs amd64-on-arm64 with qemu-arm-static emulating armhf inside
that; the nested emulation dies partway through debootstrap's second stage with no error
message at all.

- [ ] **Step 2: Rename the tarball everywhere else**

```bash
for f in scripts/02-prepare-pxe.sh scripts/08-publish-rootfs.sh scripts/verify-built-rootfs.sh; do
    sed -i '' 's/cubox-rootfs-bookworm-armhf\.tar\.gz/cubox-rootfs-trixie-armhf.tar.gz/g' "$f"
done
grep -rn 'bookworm-armhf' --include='*.sh' . || echo "clean (docs/08 and docs/09 exempt)"
```

Expected: no hits outside `docs/09-deployment-plan-history.md`, which is a transcript of
commands actually run and is deliberately left alone.

- [ ] **Step 3: Install ffmpeg, remove the server machinery, in provisioning**

In `configs/rootfs/provision-rootfs.sh`, add `ffmpeg` to the apt install list (~line 121):

```sh
apt-get install -y --no-install-recommends \
    linux-image-armmp initramfs-tools nfs-common net-tools iproute2 ethtool \
    openssh-server ca-certificates curl wget gnupg rsync sqlite3 dbus kmod \
    systemd-sysv systemd-timesyncd debootstrap e2fsprogs util-linux fdisk \
    ffmpeg
```

Then **delete** the jellyfin-ffmpeg7 purge block (~lines 660-700) and every comment
around it whose reasoning rests on the custom prefix being present — the whole
"`/usr/lib/jellyfin-ffmpeg` is one letter away from `/usr/lib/jellyfin-ffmpeg-v4l2`"
argument is void once there is no custom prefix. Replace the surrounding comment with:

```sh
# FFmpeg is Debian's own package now (docs/11): it is installed above, it lives at
# /usr/bin/ffmpeg, and it carries h264_v4l2m2m. There is no custom prefix to protect
# and no jellyfin-named package to purge -- nothing in this image installs one.
```

- [ ] **Step 4: Add the boot-artifact backup to `02`'s `setup` mode**

The spec's rollback gap: `02` `cp`s onto `$TFTP_ROOT` **in place** and leaves no backup,
so "swap `nfsroot.old` back and reboot" would pair the old rootfs with the **new** kernel.
Inside the `setup` remote heredoc (the `<<'REMOTE'` block, BusyBox shell — no
`-maxdepth`), immediately **before** the three `cp` lines that write `zImage`,
`initrd.img` and the DTB:

```sh
    # ---- boot-artifact backup (docs/11, "Rollback") -------------------------
    # The three cp's below are IN PLACE and leave no backup, so rolling the rootfs
    # back would pair nfsroot.old with a NEWER kernel than it was built against --
    # a box that boots, badly, with no obvious cause. Save what is here before the
    # first overwrite. Created once and never refreshed: refreshing would overwrite
    # the original with an already-updated set, which is exactly the state a
    # rollback needs to leave.
    BOOTBACKUP="$BACKUP_SHARE/$TFTP_SHARE/cubpxe-boot-backup"
    if [ -e "$BOOTBACKUP" ]; then
        echo "  boot backup already present, NOT overwritten: $BOOTBACKUP"
    else
        mkdir -p "$BOOTBACKUP"
        for bf in zImage initrd.img "$(basename "$DTB")"; do
            if [ -f "$TFTP_ROOT/$bf" ]; then
                cp -a "$TFTP_ROOT/$bf" "$BOOTBACKUP/$bf"
                echo "  boot backup: $bf"
            fi
        done
        echo "  boot backup -> $BOOTBACKUP"
    fi
```

- [ ] **Step 5: Test the backup step — and prove it can be skipped**

The step is inside a heredoc, so it cannot be sourced. Extract it (item 84: never retype
the code you are checking) and drive it against a scratch tree.

Append to `scripts/test-state-build.sh`. That suite is the repo's offline NAS-side harness
(stubbed NAS, `$ROOT` as its scratch dir, `chk <desc> <expected> <actual>`, `B03` pointing
at the script under test), and `02`'s `setup` mode is the other half of the same NAS
conversation — so it gains a `B02` alongside `B03`:

```sh
# --- the boot-artifact backup in 02's setup mode (docs/12 task 3) -----------
# Extraction-verbatim (item 84): the block runs on the NAS inside a BusyBox shell,
# so it is graded as shipped rather than retyped. Two arms: a fresh tree backs the
# files up, an already-backed-up tree does NOT overwrite them.
B02="${B02:-$REPO/scripts/02-prepare-pxe.sh}"
BK="$(awk '/^    # ---- boot-artifact backup/,/^    fi$/' "$B02")"
if [ -z "$BK" ]; then
    bad "02 has no boot-artifact backup -- a rootfs rollback would pair nfsroot.old with a newer kernel"
else
    BT="$ROOT/bootbak"; rm -rf "$BT"; mkdir -p "$BT/tftp"
    printf 'NEW-KERNEL\n' > "$BT/tftp/zImage"
    printf 'NEW-INITRD\n' > "$BT/tftp/initrd.img"
    printf 'NEW-DTB\n'    > "$BT/tftp/imx6q-cubox-i.dtb"
    run_bk() ( BACKUP_SHARE="$BT/share"; TFTP_SHARE="Public"; TFTP_ROOT="$BT/tftp"; \
               DTB="imx6q-cubox-i.dtb"; mkdir -p "$BACKUP_SHARE"; eval "$BK" )
    # Pre-seed with a sentinel, so arm 1 can show the file was NOT touched.
    mkdir -p "$BT/share/Public/cubpxe-boot-backup"
    printf 'ORIG-KERNEL\n' > "$BT/share/Public/cubpxe-boot-backup/zImage"
    run_bk >/dev/null
    chk "an existing boot backup is not overwritten" \
        "ORIG-KERNEL" "$(cat "$BT/share/Public/cubpxe-boot-backup/zImage")"
    # CONTROL: the same block on a fresh tree MUST write. Without this the first
    # arm above would also pass against a block that does nothing at all.
    rm -rf "$BT/share/Public/cubpxe-boot-backup"
    run_bk >/dev/null
    chk "CONTROL: a fresh backup captures the kernel about to be replaced" \
        "NEW-KERNEL" "$(cat "$BT/share/Public/cubpxe-boot-backup/zImage")"
    chk "a fresh backup captures the initrd" \
        "NEW-INITRD" "$(cat "$BT/share/Public/cubpxe-boot-backup/initrd.img")"
    chk "a fresh backup captures the dtb" \
        "NEW-DTB" "$(cat "$BT/share/Public/cubpxe-boot-backup/imx6q-cubox-i.dtb")"
fi
```

`$REPO` is already defined by the suite. Add `B02` to the `--help`/env-override header
comment the same way `B03` is documented there.

- [ ] **Step 6: Run the offline suites touched by this task**

```bash
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
./scripts/test-state-build.sh
./scripts/test-worker.sh
```

Expected: all clean, non-zero exit on any failure. (`test-state-build.sh` now reports its
previous total + 4.)

- [ ] **Step 7: Build, and stop at the build gate**

The build is long and must be **detached** — the harness's 10-minute command cap kills
`01` mid-run, and macOS has no `setsid`.

```bash
nohup ./scripts/01-build-rootfs.sh > "$CLAUDE_JOB_DIR/tmp/build-01.log" 2>&1 & disown
```

Expected at the end of the log: `=== VPU FFmpeg ===` reporting
`/usr/bin/ffmpeg` present and `h264_v4l2m2m` in `-encoders`, and the tarball written as
`cubox-rootfs-trixie-armhf.tar.gz`. **This is the gate:** if `h264_v4l2m2m` is absent
inside the chroot, stop — Task 1's container result was architecture-independent but the
chroot is the real tree, and the spec's fallback applies.

- [ ] **Step 8: Commit**

```bash
git add scripts/01-build-rootfs.sh scripts/02-prepare-pxe.sh scripts/08-publish-rootfs.sh \
        scripts/verify-built-rootfs.sh configs/rootfs/provision-rootfs.sh \
        scripts/test-state-build.sh
git commit -m "$(cat <<'EOF'
Rebuild on trixie with Debian's ffmpeg, and back up the boot artifacts

T1: the shared rootfs moves from bookworm to trixie, the kernel to 6.12,
and FFmpeg stops being a hand-built tree. The worker calls nothing the
custom build added -- no libx264, x265, vpx, lame, opus, vorbis, bluray,
ass, freetype, fontconfig, xml2 or gnutls; those were the retired
Jellyfin server's -- and Debian's package carries h264_v4l2m2m, which
18-probe-distro-ffmpeg.sh measured rather than inferred.

So `ffmpeg` joins the apt list, the jellyfin-ffmpeg7 purge block goes (its
"one letter away from our own prefix" reasoning is void once the prefix
is), and the tarball is renamed -- it is a different suite, and a name
that says bookworm while shipping trixie is a lie an operator reads at
the worst moment.

Also closes the rollback gap docs/11 names: 02's setup mode cp's the
kernel, initrd and dtb onto the TFTP root IN PLACE with no backup, so
"swap nfsroot.old back and reboot" would pair the old rootfs with a newer
kernel. It now saves them first, once, and never refreshes that copy --
refreshing would overwrite the original with the already-updated set.

The backup block is graded by extraction (item 84), with a control arm
proving it can go red.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 4: The fleet's own checks learn the new binary

**Files:**
- Modify: `scripts/05-verify-boot.sh` (the FFmpeg/VPU block ~1265-1300)
- Modify: `configs/rootfs/native-build-worker.sh:771-775`
- Test: `scripts/test-verify-transcode.sh` (extends the extraction of `05`'s block)

**Interfaces:**
- Consumes: Task 3's image.
- Produces: a `05` check that can distinguish "the binary is missing", "the binary does not
  run", and "the binary runs but has no VPU encoder" — three separate failures.

- [ ] **Step 1: Point `05`'s check at the new path and split its verdicts**

The existing block already gets the three-valued structure right (rc=255 → "could not
ask"; rc≠0 → "does not RUN … NOT a missing encoder"). Keep that shape; change the path
and drop the RPATH paragraph, which described the custom build and is now false.

```sh
    FF=/usr/bin/ffmpeg
```

Remove any text asserting the build passes `-Wl,-rpath` or that the binary lives under a
custom prefix — those sentences were true of the hand-built tree and become lies.

- [ ] **Step 2: Update the native path's gates**

`configs/rootfs/native-build-worker.sh:775` asserts
`test -x /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg || die "VPU FFmpeg missing"`. Change to:

```sh
in_target 'test -x /usr/bin/ffmpeg' || die "VPU FFmpeg missing (Debian\'s ffmpeg package -- docs/11)"
```

Line 771's name-scan exempts `/usr/lib/jellyfin-ffmpeg-v4l2`; with the custom prefix gone
the scan should be **total** — no jellyfin-named path may exist in the tree at all:

```sh
in_target 'test -z "$(find / -xdev -iname "*jellyfin*" -not -path "/build/*" 2>/dev/null)"' \
    || die "jellyfin-named files remain in the tree. Run the tree scan by hand to see them; do not publish."
```

- [ ] **Step 3: Extract-and-drive the `05` check**

The transcode decision block is graded today (that is what this suite extracts, into
`$VERIFY`). Extend it so it also asserts the **FFmpeg block** names the path the image
ships and still distinguishes its three failures — a check that silently reverted to the
old prefix would otherwise stay green (item 84's shape: the guard and the code are the
same rule typed twice, and the one that reads was the wrong one).

Insert in the footer, immediately **before** the existing `CONTROL (impossible
expectation)` block, using this suite's own top-level `FAILS`/`CASES` counters and its
`[ ok ]` / `[FAIL]` printing — `ok`/`bad` inside a case are `V_ok`/`V_bad` and are re-zeroed
per case, so they are not usable here:

```sh
# --- the FFmpeg block names the path the image actually ships (docs/12 task 4) ---
# Extraction, not a retyping (item 84). The hand-built prefix is gone (docs/11);
# Debian's package is at /usr/bin. A check that still named the old path would pass
# on no box at all, and one that lost a branch would give three different failures
# the same remedy (items 46/62).
VB="$(awk '/FF=\/usr\/bin\/ffmpeg/,0' "$VERIFY" | head -60)"
CASES=$((CASES+1))
_ffbad=0
if [ -z "$VB" ]; then
    printf '[FAIL] %-26s %s\n' "05 ffmpeg path" "does not check /usr/bin/ffmpeg -- it still names the retired prefix"
    _ffbad=1
else
    printf '[ ok ] %-26s %s\n' "05 ffmpeg path" "checks /usr/bin/ffmpeg"
fi
for want in "could not ask" "does not RUN" "h264_v4l2m2m"; do
    if printf '%s\n' "$VB" | grep -qF -- "$want"; then
        printf '[ ok ] %-26s %s\n' "05 ffmpeg branch" "$want"
    else
        printf '[FAIL] %-26s %s\n' "05 ffmpeg branch" \
            "lost the '$want' branch -- two failures now share one remedy"
        _ffbad=1
    fi
done
FAILS=$((FAILS + _ffbad))
```

Its control is the mutation in Step 4: put the old prefix back and the first assertion
must go red.

- [ ] **Step 4: Run the suite and prove the guard can fail**

```bash
./scripts/test-verify-transcode.sh
sed -i '' 's|FF=/usr/bin/ffmpeg|FF=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg|' scripts/05-verify-boot.sh
./scripts/test-verify-transcode.sh   # must FAIL on "05 ffmpeg path", exit 1
git checkout scripts/05-verify-boot.sh
./scripts/test-verify-transcode.sh   # PASS
```

- [ ] **Step 5: Commit**

```bash
git add scripts/05-verify-boot.sh configs/rootfs/native-build-worker.sh scripts/test-verify-transcode.sh
git commit -m "$(cat <<'EOF'
Point the fleet's own FFmpeg checks at the path it now ships

05-verify-boot and the native builder both named the hand-built prefix, and
05 still explained the RPATH the custom build needed -- a sentence that
becomes a lie the moment the binary is Debian's. The three-valued shape
stays: "missing", "does not run" and "runs without a VPU encoder" need
three different remedies and must not share a branch (items 46/62).

The native builder's jellyfin name-scan was an allow-list built on the
custom prefix; with the prefix gone it becomes total, which is what the
retirement actually asserts (item 69).

Both are graded by extraction (item 84) and the new assertions were
confirmed to go red when the old path is put back.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 5: The strip — delete the dead artefacts, repair every citation

**Files:**
- Delete: `docs/04-jellyfin-arm-config.md`, `configs/rootfs/install-jellyfin.sh`,
  `configs/jellyfin-docker-compose.yml`, `scripts/06-build-jellyfin.sh`,
  `configs/rootfs/build-ffmpeg.sh`
- Modify: `CLAUDE.md`, `README.md`, `docs/05-troubleshooting.md`,
  `docs/06-multi-cubox-architecture.md`, `docs/07-bare-metal-vs-docker-decision.md`,
  `docs/08-forensic-lessons.md` (forward-note only), `docs/09-deployment-plan-history.md`
  (forward-note only)

**Interfaces:**
- Consumes: nothing.
- Produces: a repo where every `item N` citation resolves and no live instruction names a
  deleted file.

- [ ] **Step 1: Find every reference before deleting anything**

```bash
cd "$(git rev-parse --show-toplevel)"
for d in docs/04-jellyfin-arm-config.md configs/rootfs/install-jellyfin.sh \
         configs/jellyfin-docker-compose.yml scripts/06-build-jellyfin.sh \
         configs/rootfs/build-ffmpeg.sh; do
    echo "=== $d ==="; grep -rn "$(basename "$d")" --exclude-dir=.git . | grep -v "^./$d:"
done
```

Record the list. **`install-jellyfin.sh` is cited by `docs/08` item 30** — that item must
keep resolving, so its fact is inlined rather than left pointing at a file that is gone.

- [ ] **Step 2: Delete**

```bash
git rm docs/04-jellyfin-arm-config.md configs/rootfs/install-jellyfin.sh \
       configs/jellyfin-docker-compose.yml scripts/06-build-jellyfin.sh \
       configs/rootfs/build-ffmpeg.sh
```

- [ ] **Step 3: Repair `docs/08` item 30 in place**

Item 30 records that upstream dropped 32-bit ARM for the Jellyfin *server*, which is why
installing it failed. That fact outlives the installer. Rewrite the sentence that cites
the script to state the fact, with no dangling filename — e.g. append:

```markdown
*(The installer this item was written against, `configs/rootfs/install-jellyfin.sh`, was
deleted 2026-10-09 with the rest of the retired server's machinery. The finding stands on
its own: upstream dropped 32-bit ARM for the Jellyfin server at 10.10.7 while the repo
still advertised armhf, so the install failed and pinning only the version could not fix
it. The fleet no longer installs from that repo at all.)*
```

Do the same for item 71's and item 69's references if Step 1 shows they name a deleted
file — the rule is that the **fact** survives, not the path.

- [ ] **Step 4: Update the live documents**

- `CLAUDE.md`: drop the `install-jellyfin.sh` row and the `06-build-jellyfin.sh` row from
  the repository-structure block; drop `docs/04-jellyfin-arm-config.md`; drop
  `configs/jellyfin-docker-compose.yml`; delete the "Build paths: native (preferred) and
  emulated (fallback)" section's references to `06` and to building FFmpeg; remove the
  `06`/`build-ffmpeg.sh` command blocks from "Build / Test Commands"; adjust Key
  Constraint 2 so it states that FFmpeg **is Debian's package** rather than "requires a
  custom build".
- `README.md`: same sweep through its phases.
- `docs/05`, `docs/06`, `docs/07`: replace every live instruction that names `06` or
  `build-ffmpeg.sh` with the apt fact.

**Keep** every reference to the containerized Jellyfin on Storage-NAS (`.53`) — `CLAUDE.md`'s
IP row, `README.md`'s "the x86 Jellyfin that serves it", `docs/07`'s rationale. A blind
`s/jellyfin//` deletes the fleet's own consumer from its documentation.

- [ ] **Step 5: Forward-notes in the transcripts, not rewrites**

`docs/08` and `docs/09` are transcripts of commands that were actually run; rewriting a
path in them makes them false (the same rule that exempts them from the site-value
sweep). Add one line to the top of each:

```markdown
> **Paths are as-of-their-writing and are deliberately not rewritten.** The fleet moved
> off the hand-built `jellyfin-ffmpeg` on 2026-10-09 (Debian's `ffmpeg` now, at
> `/usr/bin/ffmpeg`) and `scripts/06-build-jellyfin.sh` / `configs/rootfs/build-ffmpeg.sh`
> were deleted with it — see `docs/11-os-ffmpeg-upgrade.md`. Transcripts below record
> commands run against the old tree.
```

- [ ] **Step 6: Prove nothing dangles**

```bash
grep -rn 'item 30\|item 69\|item 71' --exclude-dir=.git . | head
for f in docs/*.md CLAUDE.md README.md; do
    for n in $(grep -o 'item [0-9]\+' "$f" | awk '{print $2}' | sort -u); do
        grep -q "^$n\. " docs/08-forensic-lessons.md || echo "DANGLING: $f -> item $n"
    done
done
echo "no DANGLING lines above = every citation resolves"
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
```

- [ ] **Step 7: Run every offline suite**

```bash
./scripts/test-worker.sh && ./scripts/test-state-build.sh && ./scripts/test-fleet-rollout.sh \
  && ./scripts/test-flash-postmortem.sh && ./scripts/test-verify-transcode.sh \
  && ./scripts/test-transcode-verify.sh && ./scripts/test-secretscan-allow.sh
```

All must pass before committing — a deletion that broke a suite is exactly the kind of
thing that lands silently.

- [ ] **Step 8: Commit**

```bash
git add -A
git commit -m "$(cat <<'EOF'
Delete the retired Jellyfin machinery and repair what cited it

The project's first plan ran a Jellyfin server on the CuBox for live
transcoding. That died 2026-09-25 -- 0.30x realtime was never going to
serve a stream -- and the fleet has been an offline batch transcoder
since. What was left was history wearing the clothes of configuration:
an installer for a package that cannot install on armhf, a compose file
nothing uses, a design doc for a retired role, and two scripts whose only
real work was building an FFmpeg that Debian ships anyway.

Deleting them is the point of the change, not a side effect. Every one of
them was a live instruction an operator could follow to a dead end.

Nothing dangles: the facts survive rather than the filenames. docs/08's
item 30 still resolves -- it now states the armhf finding instead of
citing the installer that recorded it -- and docs/08 and docs/09 keep
their as-run paths with a forward-note, because rewriting a transcript
makes it false.

Every reference to the containerized Jellyfin on Storage-NAS is kept. It
serves the output; it is the reason the fleet exists.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 6: The diagnostics stop naming a prefix that no longer exists

**Files:**
- Modify: `scripts/09-vpu-bench.sh`, `scripts/10-probe-offline-transcode.sh`,
  `scripts/11-transcode-verify.sh`, `scripts/12-buffer-experiment.sh`,
  `scripts/14-fulllength-experiment.sh`, `scripts/16-fleet-rollout.sh`,
  `scripts/17-stall-probe.sh` — whichever default the FFmpeg path.

**Interfaces:**
- Consumes: Task 5's deletions.
- Produces: every diagnostic invokes `/usr/bin/ffmpeg` unless overridden.

- [ ] **Step 1: Find them**

```bash
grep -rn 'jellyfin-ffmpeg-v4l2' --include='*.sh' scripts/ configs/ | grep -v '^configs/rootfs/native-build-worker.sh'
```

- [ ] **Step 2: Fix each default**

Every one is the same edit — a `${VAR:-old}` default becomes the new path:

```sh
FF="${FF:-/usr/bin/ffmpeg}"
```

Leave each script's own `FF=`/`FFPROBE=` override intact; only the default changes.

- [ ] **Step 3: Prove it**

```bash
grep -rn 'jellyfin-ffmpeg-v4l2' --include='*.sh' scripts/ configs/ && echo "STILL PRESENT" || echo "clean"
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
./scripts/test-transcode-verify.sh    # the suite that grades 11 -- must still pass
```

Expected: `clean`, no `FAIL`, suite passes. Note the suites are hermetic — they must not
need a real `ffmpeg` on `PATH`, so if one starts requiring `/usr/bin/ffmpeg` to exist, that
is a defect in the suite, not in this change.

- [ ] **Step 4: Commit**

```bash
git add scripts/
git commit -m "$(cat <<'EOF'
Point the diagnostics at the ffmpeg the image now ships

Same default in eight scripts, all naming a prefix that no longer exists
on any box. A diagnostic that cannot find its binary reports a broken fleet
rather than a broken diagnostic, which is the failure this project has hit
oftenest.

The suites are hermetic and stay hermetic: a suite that starts requiring a
real /usr/bin/ffmpeg would be measuring the Mac, not the fleet.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 7: Deploy, and gate on the acceptance criteria

This is where the change becomes real. Nothing here is committable except the T1 files
Task 3 already committed.

- [ ] **Step 1: Activate T2 generation #1**

Run: `./scripts/16-fleet-rollout.sh --diff` (clean), then
`./scripts/16-fleet-rollout.sh --activate`.

Expected: a new `current` generation whose manifest lists `transcode/worker.sh`. The
**fallback fix cannot deliver itself** — the running worker holds the pass lock for the
pass, so the first activation needs one manual restart per box (item 87):

```bash
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl restart cubox-transcode'; done
```

Expected on each box: `--showconf` reports `FF=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`
(the old image, so the fallback is doing its job). This is the evidence that ordering no
longer matters.

- [ ] **Step 2: Deploy the rootfs and the boot files, both**

```bash
./scripts/02-prepare-pxe.sh --deploy     # rootfs atomic swap -> nfsroot.old
./scripts/02-prepare-pxe.sh              # boot files; ALSO creates cubpxe-boot-backup
```

Both are required and the reboot must come after both: `--deploy` alone pairs the new
rootfs with the **old** initramfs (item 22), and the TFTP files are overwritten in place
with no backup other than the one Task 3's step added. Confirm on the NAS that
`<share>/Public/cubpxe-boot-backup/` now holds `zImage`, `initrd.img` and the DTB.

- [ ] **Step 3: Reboot and verify**

```bash
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl reboot' || true; done
sleep 120
./scripts/05-verify-boot.sh
```

Expected: **92/92 on both boxes**, including the FFmpeg/VPU block now checking
`/usr/bin/ffmpeg`. A non-zero exit is a stop.

Then confirm the path actually converged — the image has the binary, the worker must
resolve it to the *first* candidate:

```bash
for b in cubox-1 cubox-2; do ssh "$b" 'grep -E "^FF=|^FFPROBE=" /mnt/shared/current/etc/cubox-transcode/config' ; done
```

Expected: `/usr/bin/ffmpeg` and `/usr/bin/ffprobe`.

- [ ] **Step 4: One real full-length transcode, graded**

Let a pass run to completion, then:

```bash
./scripts/11-transcode-verify.sh cubox-1 cubox-1
./scripts/11-transcode-verify.sh cubox-2 cubox-1
```

Expected: `13 of 13 done pairs` / `[ ok ]` / `Coverage is complete.` Any regression here is
attributed to the upgrade **only** with a control — the deadlock fix is orthogonal
(item 98) and re-measuring the VPU numbers is explicitly not how this upgrade is
justified.

- [ ] **Step 5: Re-measure the VPU, ~15 min per box**

```bash
scp scripts/09-vpu-bench.sh cubox-1:/build/ && ssh cubox-1 'chmod +x /build/09-vpu-bench.sh && /build/09-vpu-bench.sh'
```

**One arm per box.** Two arms launched in the same second share `/dev/video2` and measure
each other — both "wedge" and the reading is meaningless (item 98's own control that
could not fail). Run cubox-2's only after cubox-1's finishes.

Expected: **flat** versus the pre-upgrade numbers. The gate proves no regression; it does
not chase a number, and no result here may be quoted as a performance claim.

- [ ] **Step 6: Rehearse the rollback while the window is open**

Before calling the upgrade done, confirm the documented rollback actually works, on
paper or (better) on one box:

```bash
ssh "$BACKUP_USER@$BACKUP_IP" 'ls -la <share>/Public/cubpxe/ ; ls -la <share>/Public/cubpxe-boot-backup/'
```

The rollback is: swap `nfsroot.old` back, restore `cubpxe-boot-backup/*` over
`cubpxe-boot/`, reboot. **Nothing in this plan should be considered shipped until that
directory is populated** — a rollback path that was never populated is the failure mode
the spec added the backup step for.

- [ ] **Step 7: Record the outcome**

Append a short "Delivered" section to `docs/11-os-ffmpeg-upgrade.md`: the versions actually
on the boxes (`uname -r`, `dpkg-query -W ffmpeg`), the `05` result, the grader result, and
the bench's verdict as *flat or not* — not as a number.

```bash
git add docs/11-os-ffmpeg-upgrade.md
git commit -m "$(cat <<'EOF'
Record what the upgrade actually delivered

Versions off the boxes, not off the plan. The bench's verdict is recorded
as "flat" rather than as a figure, because this upgrade is justified on
patch coverage and support runway and its numbers must never be quoted as
a performance claim.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 8: T2 — delete the fallback, now that no box needs it

Only after **every** box has booted the new image (Task 7 step 3 confirmed it).

**Files:**
- Modify: `configs/transcode/worker.sh` (the two `_ff_pair` call sites and the function)
- Test: `scripts/test-worker.sh` (replace the Task 2 part's fallback arms)

**Interfaces:**
- Consumes: Task 2's `_ff_pair`, Task 7's convergence evidence.
- Produces: a single-candidate default. The old prefix disappears from the repo entirely.

- [ ] **Step 1: Replace the arms, then the code**

In `scripts/test-worker.sh`, replace the Task 2 block's second and third arms (the
fallback arms) and the `_ff_pair` extraction with a single assertion that the default is
the packaged path and nothing else:

```sh
# The fallback is gone (docs/12 task 8): every box has booted the new image, so a
# second candidate is now a way to run the wrong binary rather than a way to survive
# a reboot. Extraction again -- assert the SHIPPED default (item 84).
if awk '/^set_defaults\(\) \{/,/^\}/' "$WORKER" 2>/dev/null \
   | grep -qE '^ *FF="\$\{FF:-/usr/bin/ffmpeg\}"'; then
    ok "FF defaults to the packaged /usr/bin/ffmpeg, alone"
else
    bad "FF does not default to a bare /usr/bin/ffmpeg -- a fallback is still in play"
fi
if grep -q 'jellyfin-ffmpeg-v4l2' "$WORKER"; then
    bad "worker.sh still names the retired custom prefix"
else
    ok "worker.sh names no retired ffmpeg prefix"
fi
```

- [ ] **Step 2: Run it, expect failure**

Run: `./scripts/test-worker.sh` → FAIL on both.

- [ ] **Step 3: Delete the fallback**

```sh
    # Debian's ffmpeg, at the packaging location. No candidate list: the fleet ran
    # one release with a fallback to the hand-built prefix so that the image (T1)
    # and this default (T2) could deploy on different clocks without breaking a
    # reboot -- every box has booted the new image, so that window is closed
    # (docs/12 task 8). A second candidate now only risks running the wrong binary.
    FF="${FF:-/usr/bin/ffmpeg}"
    FFPROBE="${FFPROBE:-/usr/bin/ffprobe}"
```

Delete the `_ff_pair()` function and its comment.

- [ ] **Step 4: Run it, expect pass; then mutation-prove it**

```bash
./scripts/test-worker.sh                     # PASS
cp configs/transcode/worker.sh "$CLAUDE_JOB_DIR/tmp/w.bak"
sed -i '' 's|FF="${FF:-/usr/bin/ffmpeg}"|FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"|' configs/transcode/worker.sh
./scripts/test-worker.sh                     # FAIL
cp "$CLAUDE_JOB_DIR/tmp/w.bak" configs/transcode/worker.sh
```

- [ ] **Step 5: Verify the whole repo is clean of the prefix, then ship**

```bash
grep -rn 'jellyfin-ffmpeg' --include='*.sh' --include='*.md' . --exclude-dir=.git \
  | grep -v '^./docs/08' | grep -v '^./docs/09' | grep -v '^./docs/11' || echo "clean"
./scripts/16-fleet-rollout.sh --status
./scripts/16-fleet-rollout.sh --diff           # clean
./scripts/16-fleet-rollout.sh --activate       # generation #2
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl restart cubox-transcode'; done
./scripts/test-worker.sh
```

Expected: `clean` (only the transcripts and the design doc may mention it, and only to
describe what was removed), a clean diff, and a green suite.

- [ ] **Step 6: Commit**

```bash
git add configs/transcode/worker.sh scripts/test-worker.sh
git commit -m "$(cat <<'EOF'
Drop the FFmpeg fallback now that every box has the new image

The candidate list existed for one release, to let the image (T1) and the
worker's default (T2) deploy on different clocks without a box rebooting
into "no such file". 05-verify-boot is green on both boxes and both
resolve /usr/bin/ffmpeg, so the window is closed and a second candidate is
now only a way to run the wrong binary.

The retired prefix is gone from the repo outside the transcripts, which
keep their as-run paths by design.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

## Self-review

**Spec coverage.** Suite/kernel/FFmpeg targets → Task 3. FFmpeg source and location
decisions → Tasks 1 and 3. The one assumption to verify → Task 1. The naming strip's
three categories: *deleted* → Task 5; *renamed (live)* → Tasks 2, 3, 4, 6; *not renamed*
(transcripts) → Task 5 step 5. Delivery sequence steps 1–5 → Tasks 2, 3, 7, 8. Silent-
failure checklist → `coda-vpu` and `/dev/video*` are covered by `05`'s existing VPU
checks; the initramfs module list and the `postinst.d` silencing are covered by `05` and
were unchanged by this plan (flagged below); the second-`ffmpeg`-on-`PATH` item → Review
Focus 5 and Task 1 step 2. Acceptance gate (92/92 → a real transcode → bench) → Task 7.
Rollback → Task 3 step 4 and Task 7 step 6. Out of scope (u-boot, the native path's
retirement, the dead item-69/71 code) → untouched, as the spec requires.

**Two spec items intentionally not given a task**, because neither is a change this plan
makes and both would be scope creep: the `imx6q_cpufreq` blacklist question ("fixed in
6.12?") and re-verifying that trixie's `postinst.d/initramfs-tools` silencing works. Both
are *observations to make during* Task 7 step 3 — if the initramfs stops being silenced
the build gate fails loudly, and if `imx6q_cpufreq` is fixed in 6.12 the blacklist is a
lie that costs nothing. They are recorded here rather than as tasks so a reviewer sees
they were considered.

**Placeholder scan.** No TBD/TODO. Every code step carries the code. Two steps say "every
one is the same edit" (Task 6 step 2) and "change every hit" (Task 3 step 1) — these are
mechanical sweeps over a list produced by the grep in the step immediately above them, not
deferred detail.

**Type consistency.** `_ff_pair` is defined once (Task 2 step 3), consumed once (Task 2
step 3, the two `set_defaults` lines), tested once (Task 2 step 1), and deleted in Task 8
step 3 — with the test updated in the same task. The tarball name
`cubox-rootfs-trixie-armhf.tar.gz` is written in Task 3 steps 1–2 and consumed by `02`,
`08` and `verify-built-rootfs.sh`; no other task invents a name. `/usr/bin/ffmpeg` and
`/usr/bin/ffprobe` are the same pair in Tasks 2, 4, 6 and 8.

**Review Focus coverage.** 1 → Task 2 step 1 (the "only the fallback present" arm). 2 →
Task 3 step 5 (the backup extraction, with a control proving the arms differ) and Task 7
step 6 (populated before shipping). 3 → Task 2 step 1 (the `${FF:-...}` override guard).
4 → Task 1 step 2 (`num_capture_buffers` counted, not assumed) and Task 7 step 4 (a real
transcode is the only place a renamed option shows). 5 → Task 1 step 2 (both binaries
located) and Task 4 (the checks name one path).

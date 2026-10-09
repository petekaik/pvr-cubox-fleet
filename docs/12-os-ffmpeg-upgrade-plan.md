# OS + FFmpeg upgrade (trixie / 6.12 / built FFmpeg 9) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move the fleet's shared rootfs from Debian 12/bookworm + kernel 6.1.176 + a
hand-built `jellyfin-ffmpeg` at `/usr/lib/jellyfin-ffmpeg-v4l2` to Debian 13/trixie +
kernel 6.12.74 + **a hand-built mainline FFmpeg 9 at the packaging locations**
(`/usr/bin/ffmpeg`, `/usr/lib/arm-linux-gnueabihf/`), and retire the obsolete Jellyfin
naming from the live system in the same rebuild.

**Architecture:** One T1 rebuild of the shared NFS rootfs (suite bump, FFmpeg 9 built into
the packaging locations, provisioning cleanup, tarball rename) plus one T2 change to the
worker's FFmpeg path. The path lives in the image (T1) but the default that reads it lives
in the worker (T2), and the two deploy on different clocks — so the worker ships **one
release with a candidate fallback** before the rebuild, and a second activation strips it
after every box has converged. Ordering then never matters, and no image ever carries the
old name.

**Tech Stack:** bash (macOS bash 3.2 on the operator side), Docker + debootstrap + qemu
armhf for the emulated path, `linux-image-armmp` 6.12, mainline FFmpeg `n9.0.2`, systemd,
NFS.

**Spec:** `docs/11-os-ffmpeg-upgrade.md`

## Global Constraints

- **Suite:** Debian **trixie** (`13.x`). Kernel: **`linux-image-armmp` 6.12.74-2**.
- **FFmpeg:** **built from mainline source**, pinned to the `n9.0.2` tag, installed at the
  **packaging locations** — `--prefix=/usr --libdir=/usr/lib/arm-linux-gnueabihf`, so the
  binary is `/usr/bin/ffmpeg` and `/usr/bin/ffprobe`.
- **One path, one tier.** T2 and T3 must never name the same relative path
  (`cubox-shared-apply` enforces it). The FFmpeg path is configured in exactly one place —
  `configs/transcode/worker.sh` `set_defaults()` — and that is T2.
- `set -euo pipefail` at the top of every `scripts/*.sh`; `${VAR:-default}` for
  env-overridable defaults; `bash -n` clean on every shell file edited.
- **macOS bash 3.2** for `01`, `04`, `05`, `verify-built-rootfs.sh`: no associative
  arrays, no `mapfile`, no `date -d`, no `timeout`.
- **QTS's BusyBox userland** for anything inside a `<<'REMOTE'` heredoc in `02`/`03`: no
  `find -mindepth`/`-maxdepth` (item 93), no bashisms. Quoted heredocs never expand
  locally, so remote vars are plain `$VAR` there (not `\$VAR`).
- **Long builds must be detached.** The harness's 10-minute command cap kills `01`/`06`
  mid-run; macOS has no `setsid`. Launch with `nohup … & disown` and follow the log.
- **All seven offline suites must pass before publishing anything.** (The eighth,
  `test-shared-apply.sh`, is CuBox-only.)
- **Three-valued checks.** "the answer is no" and "I could not ask" must never share a
  branch (items 46/62/76).
- **A verification that retypes the code it checks agrees with any bug in it** (item 84).
  Every new guard extracts the shipped text and carries a control arm that proves it can go
  red (item 45).
- **Site values live in a gitignored `.env`.** If an address has to be edited into a
  script, the `.env` mechanism has failed — say so rather than working around it.
- **Deleted files must not leave a dangling `item N` citation.** Every `item N` in the repo
  still resolves.
- Commit messages end with `Co-Authored-By: Claude Code <noreply@anthropic.com>`.

## The one thing to be honest about

The upgrade's stated justification is **security patches and support runway**. Debian
trixie's `ffmpeg` (`7:7.1.5-0+deb13u1`) carries Debian's security backports; a binary this
fleet compiles itself carries none, and reaches the boxes only through a rebuild →
`02 --deploy` → reboot. That is a real cost, paid deliberately: the reason to build is that
Debian's 7.1 is patched only for trixie's lifetime while upstream's `n9.0.x` release branch
keeps receiving point releases, so the runway is longer but it is the *operator's* to
collect — a rebuild against a newer `n9.0.x` is what picks up an FFmpeg CVE, and nothing
does it automatically. This plan does not try to make that free; it makes the rebuild
routine (Task 7 records the exact versions so the next rebuild is a diff, not a
rediscovery).

## Review Focus

Conditions the spec implies but whose tests do not exist yet. Each line names the input and
the behaviour a reasonable person expects. The test that pins each one is added to the task
named in brackets.

1. **FFmpeg 9's `v4l2_m2m` is not FFmpeg 7.1's.** `-max_interleave_delta 1` is a
   workaround for a drain/deadlock in the 7.1 encoder path, and item 98 measured mainline's
   `v4l2_m2m_*.c` byte-identical to the fork's **for 7.1 only**. A source that used to
   deadlock must complete under the new binary, or the fleet's whole transcode loop is
   broken. [Task 7]
2. **The install location is the loader's problem, not just `--prefix`'s.** A hand-built
   FFmpeg put at the packaging locations must run with **no RPATH** and resolve its own
   shared libraries from `/usr/lib/arm-linux-gnueabihf`, and must not be shadowed by — or
   shadow — anything else on `PATH`. [Task 3]
3. **A box reboots onto the new image before the T2 worker has converged** — the worker
   must still find a binary rather than fail every job with "no such file". [Task 2]
4. **An operator (or a per-device config) sets `FF=` explicitly** — the resolution must
   honour the override, not silently prefer `/usr/bin`. [Task 2]
5. **A rollback swaps `nfsroot.old` back but not the TFTP boot files** — the box must not
   come up as an old rootfs paired with a *new* kernel. [Task 3]
6. **FFmpeg 9's configure option set has moved.** The build is pinned by tag for exactly
   this reason; an unpinned clone silently resolving to a different major is a
   reproducibility bug this repo has already hit once. [Task 1]

---

### Task 1: Gate — pin the tag, and prove it configures with `v4l2_m2m` on armhf

The whole plan assumes mainline FFmpeg 9 (a) still supports 32-bit ARM and (b) still
autodetects the V4L2 mem2m API. Neither is inferable: `jellyfin-ffmpeg` *dropped* armhf at
v8, and the configure option set moves between majors — this repo has already been bitten
once by a clone silently resolving to FFmpeg 8.1.2 while the configure line was written for
7.x. This task is the decisive gate and it runs **first**.

**Files:**
- Create: `scripts/18-probe-ffmpeg9.sh`

**Interfaces:**
- Produces: the pinned tag and its commit hash (consumed by Task 3), and an exit code.
  Non-zero means the design is invalid and Tasks 2–8 must not run.

- [x] **Step 1: Write the probe**

Runs a `debian:trixie` **armhf** container on this Mac (qemu-arm-static, which this project
already uses for whole rootfs builds — a `configure` is minutes, not hours). It clones,
checks out the pinned tag, and runs the **fleet's own configure line**, then reads the
summary.

```bash
#!/usr/bin/env bash
# 18-probe-ffmpeg9.sh -- DIAGNOSTIC: does mainline FFmpeg 9 build for armhf with the
# V4L2 mem2m encoder the fleet's worker needs?
#
# docs/11 trades the jellyfin-ffmpeg fork for mainline. Three things must be measured
# before any of that matters, because all three have moved under this project before:
#   1. armhf is still a supported architecture in mainline (jellyfin-ffmpeg dropped it
#      at v10.11 / FFmpeg 8 -- the *fork* did, which is why this is not inferable);
#   2. --enable-v4l2-m2m still autodetects to yes against trixie's kernel headers;
#   3. the tag exists and its commit hash is recordable, so the build is reproducible
#      (2026-09-18: an unpinned clone silently resolved to 8.1.2 under a 7.x configure
#      line, and nothing noticed until the build failed).
#
# Runs on the Mac. Needs Docker. Minutes, not hours -- this configures, it does not build.
set -euo pipefail

TAG="${FFMPEG_TAG:-n9.0.2}"
IMAGE="${IMAGE:-debian:trixie}"
SRC_DIR="${SRC_DIR:-/usr/src/ffmpeg}"

echo "=== Probing mainline FFmpeg $TAG for armhf + v4l2_m2m ==="

docker run --rm --platform linux/arm/v7 "$IMAGE" \
    bash -euo pipefail -c '
TAG="'"$TAG"'"; SRC_DIR="'"$SRC_DIR"'"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    build-essential pkg-config git ca-certificates libdrm-dev >/dev/null

echo "--- the tag exists, and where it points ---"
git init -q "$SRC_DIR" && cd "$SRC_DIR"
git remote add origin https://git.ffmpeg.org/ffmpeg.git
git fetch -q --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG"
git checkout -q "tags/$TAG"
git rev-parse HEAD

echo "--- version the tree claims ---"
cat RELEASE 2>/dev/null || true

echo "--- configure, with the fleet line (Task 3) ---"
./configure \
    --prefix=/usr \
    --libdir=/usr/lib/arm-linux-gnueabihf \
    --enable-v4l2-m2m \
    --enable-libdrm \
    --enable-shared \
    --disable-static \
    --disable-doc >/dev/null

echo "--- what configure decided ---"
echo "arch:        $(grep -m1 '^ARCH=' ffbuild/config.mak || true)"
grep -E '^CONFIG_V4L2_M2M' ffbuild/config.mak || true
grep -E 'v4l2_m2m' ffbuild/config.log | tail -3

# config.mak is where a completed configure writes its decisions, and the encoding is
# CONFIG_V4L2_M2M=yes. Grep THAT -- a check written against a format that does not
# exist can never go green, which is the same defect as one that can never go red.
if ! grep -q '^CONFIG_V4L2_M2M=yes' ffbuild/config.mak; then
    echo "ABSENT: configure did NOT enable v4l2_m2m on armhf" >&2
    grep -i 'v4l2' ffbuild/config.log | tail -10 >&2
    exit 1
fi
echo "OK: v4l2_m2m is enabled"
'
echo
echo "VERDICT: mainline FFmpeg $TAG configures for armhf with v4l2_m2m."
```

- [x] **Step 2: Run it, and read the verdict**

Run: `chmod +x scripts/18-probe-ffmpeg9.sh && ./scripts/18-probe-ffmpeg9.sh`

Expected:
- a 40-character commit hash printed,
- configure exiting **0** (an unrecognised option in FFmpeg aborts configure — that is how
  the `--enable-v4l2-request` defect surfaced on 2026-09-18),
- `CONFIG_V4L2_M2M=yes` present in `ffbuild/config.mak`.

**If configure aborts, or `v4l2_m2m` is absent: stop.** The option set has moved, and Task 3
must not be written against flags nobody has checked. Bring the finding back before editing
anything else.

- [x] **Step 3: Confirm the tag is the newest `n9.0.x`, then record it**

```bash
git ls-remote --tags https://git.ffmpeg.org/ffmpeg.git 'refs/tags/n9.0.*' | awk '{print $2}' | sed 's|refs/tags/||' | sort -V | tail -5
```

If a newer `n9.0.x` exists, raise `FFMPEG_TAG` in `scripts/18-probe-ffmpeg9.sh` and in
Task 3's default to it and re-run Step 2. Then append to `docs/11-os-ffmpeg-upgrade.md`:

```markdown
**MEASURED 2026-10-09** (`scripts/18-probe-ffmpeg9.sh`, `debian:trixie` armhf under
qemu): mainline FFmpeg **n9.0.2** (<commit hash>) configures for armhf with
`v4l2_m2m` enabled, from the fleet's own configure line. armhf is supported in mainline
(the fork dropped it at v8, which is a property of the fork, not of FFmpeg). The tag is
pinned; the earlier unpinned clone resolved to 8.1.2 under a 7.x configure line.
```

- [x] **Step 4: Commit**

```bash
git add scripts/18-probe-ffmpeg9.sh docs/11-os-ffmpeg-upgrade.md
git commit -m "$(cat <<'EOF'
Measure mainline FFmpeg 9's armhf + v4l2_m2m support instead of inferring it

Three facts the plan rests on, all of which have moved under this project
before: that mainline still supports 32-bit ARM (the jellyfin-ffmpeg FORK
dropped it at v8, which says nothing about FFmpeg), that
--enable-v4l2-m2m still autodetects yes against trixie's headers, and
that the tag exists so the build is reproducible.

The third is not theoretical. On 2026-09-18 an unpinned clone silently
resolved to FFmpeg 8.1.2 while the configure line had been written
against the 7.x option set, and nothing noticed until the build failed.

18-probe-ffmpeg9.sh configures the pinned tag for armhf under qemu and
reads what configure decided. It stops before compiling, because the
question is whether the option set is the one Task 3 is written against.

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
- Produces: `_ff_pair <primary> <fallback>` — echoes the first path that is executable, else
  the fallback. `FF` / `FFPROBE` resolved through it. Task 8 deletes the fallback.

- [x] **Step 1: Write the failing test**

Append to `scripts/test-worker.sh`, immediately **before** the summary block at the bottom
(the one that computes `PASS=` / `FAIL=` from `$RESULTS`). The harness already provides
`ok`, `bad`, `chk` (whose signature is `chk <desc> <got> <want>`), `$T` (its scratch dir),
`$WORKER` and `$CODE`.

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

- [x] **Step 2: Run it to verify it fails**

Run: `./scripts/test-worker.sh`
Expected: **FAIL** — `_ff_pair not found in worker.sh`, plus the two structural guards.
Summary must be a non-zero exit.

- [x] **Step 3: Implement the resolution**

In `configs/transcode/worker.sh`, replace lines 268-269:

```sh
    FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"
    FFPROBE="${FFPROBE:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe}"
```

with:

```sh
    # The FFmpeg pair. /usr/bin/ffmpeg is where the fleet's own build now installs
    # (docs/11, docs/12 task 3) -- the packaging location, so nothing has to know a
    # private prefix any more.
    #
    # The SECOND candidate is the pre-upgrade hand-built prefix, and it exists for
    # EXACTLY ONE RELEASE. The path is baked into the image (T1) while this default is
    # delivered by the shared layer (T2), and the two deploy on different clocks: a box
    # rebooted onto the new image before this generation arrived would have no binary
    # at all, and one that kept the old name would break on every boot after the
    # rebuild. A candidate list makes the ordering irrelevant. Removed in the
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

While in this file, fix the two comments in `scripts/test-worker.sh` (~347, ~354) that
explain *which host runs what* by naming the old prefix — "the fleet's only build is at
`/usr/lib/jellyfin-ffmpeg-v4l2/bin/`" and "the worker's default
`/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffprobe`, which does not exist on the Mac". The measured
*conclusion* in that comment (which host skips which section, 153 vs 136) is what matters and
was true when written; the reason it gives for it is what changes, and Task 6 step 3 covers
the consequence — the box now has an `ffmpeg` on `PATH`, so those gates start running there.

- [x] **Step 4: Run the test to verify it passes**

Run: `./scripts/test-worker.sh`
Expected: PASS, and the count is the previous total + 6.

- [x] **Step 5: Mutation-prove the guard**

A guard that cannot go red is not a guard. Copy the worker, mutate it, and confirm the
harness reports FAIL. The mutator must **abort unless it can read the change back off
disk** — a mutation that silently no-ops turns a green run into evidence for nothing (the
mistake already made once on this project).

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

Expected: mutation **a** → FAIL (the fallback arm and/or the call-site guard); mutation
**b** → FAIL (the call-site guard). Both must report a **non-zero exit**, and each must
name the guard it broke, not the artefact.

Restore and re-run clean: `./scripts/test-worker.sh` → PASS.

- [x] **Step 6: Stage it into the T2 layer (do not activate yet)**

Run: `./scripts/16-fleet-rollout.sh --diff` (must be clean — this is the T2/T3 disjointness
gate), then `./scripts/16-fleet-rollout.sh --author`, then `./scripts/16-fleet-rollout.sh
--stage`.

Expected: a new staged generation whose manifest lists `transcode/worker.sh`. **Do not
activate it here** — activation is Task 7's step 1, in sequence with the rebuild.

- [x] **Step 7: Commit**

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

### Task 3: T1 — the rebuild: trixie, FFmpeg 9 at the packaging locations, boot-artifact backup

**Files:**
- Modify: `scripts/01-build-rootfs.sh:8,33,140,309`
- Modify: `scripts/02-prepare-pxe.sh:127` and the `setup` remote heredoc (~line 600)
- Modify: `scripts/08-publish-rootfs.sh:43`
- Modify: `scripts/verify-built-rootfs.sh:33`
- Modify: `configs/rootfs/build-ffmpeg.sh:20,25-45,144-165,203`
- Modify: `configs/rootfs/native-build-worker.sh:771-775`
- Modify: `configs/rootfs/provision-rootfs.sh` (~539, ~660-700)
- Keep (contents change): `scripts/06-build-jellyfin.sh`
- Test: `scripts/test-state-build.sh` gains the boot-backup block below.

**Interfaces:**
- Consumes: Task 1's pinned tag and hash.
- Produces: tarball `cubox-rootfs-trixie-armhf.tar.gz`; an image whose `/usr/bin/ffmpeg` is
  FFmpeg 9; a boot-artifact backup at `<share>/Public/cubpxe-boot-backup/`.

- [x] **Step 1: Bump the suite in `01`**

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

- [x] **Step 2: Rename the tarball everywhere else**

```bash
for f in scripts/02-prepare-pxe.sh scripts/08-publish-rootfs.sh scripts/verify-built-rootfs.sh; do
    sed -i '' 's/cubox-rootfs-bookworm-armhf\.tar\.gz/cubox-rootfs-trixie-armhf.tar.gz/g' "$f"
done
grep -rn 'bookworm-armhf' --include='*.sh' . || echo "clean (docs/09 is a transcript and exempt)"
```

- [x] **Step 3: Repoint the FFmpeg build at mainline 9 and the packaging locations**

`configs/rootfs/build-ffmpeg.sh` keeps its job; four things about it change.

**(a) The prefix — and with it, the RPATH.**

```sh
FFMPEG_PREFIX="${FFMPEG_PREFIX:-/usr}"
FFMPEG_LIBDIR="${FFMPEG_LIBDIR:-/usr/lib/arm-linux-gnueabihf}"
SRC_DIR="${SRC_DIR:-/usr/src/ffmpeg}"
```

`--prefix=/usr --libdir=/usr/lib/arm-linux-gnueabihf` is exactly where Debian's own
`ffmpeg` package puts things, which is what "install it where the packaging system would"
means. It also **deletes a whole class of bug**: `/usr/lib/arm-linux-gnueabihf` is on the
dynamic loader's default search path, so the `--extra-ldflags="-Wl,-rpath,…"` line comes
**out** and item 33's trap — a correct build nothing could reach — stops being possible.

**(b) The source and the pin.** Replace the clone URL and tag. The comment block at lines
25-45 argues for `v7.1.4-3` and must be rewritten rather than left standing: its rationale
("the configure line was written against the 7.x option set") is being deliberately
retired by this task, and its claim that the fleet is version-matched to a Jellyfin server
is already history (the server was retired 2026-09-25).

```sh
FFMPEG_REPO="${FFMPEG_REPO:-https://git.ffmpeg.org/ffmpeg.git}"
FFMPEG_TAG="${FFMPEG_TAG:-n9.0.2}"      # Task 1 verified this is the newest n9.0.x
```

Delete the `nyanmisaka/jellyfin-ffmpeg` fallback URL outright — it is a *fork of FFmpeg*,
not an upstream mirror, and falling back to it would silently reinstall the very thing this
change removes.

**(c) The configure line.** Replace lines 144-165 with:

```sh
./configure \
    --prefix="$FFMPEG_PREFIX" \
    --libdir="$FFMPEG_LIBDIR" \
    --enable-v4l2-m2m \
    --enable-libdrm \
    --enable-shared \
    --disable-static \
    --disable-doc
```

The `--enable-libx264 --enable-libx265 --enable-libvpx --enable-libmp3lame --enable-libopus
--enable-libvorbis --enable-libbluray --enable-libass --enable-libfreetype
--enable-libfontconfig --enable-libxml2 --enable-gnutls` block is **deleted**, and with it
`--enable-gpl --enable-version3`, which existed only to license those libraries. The worker
invokes `h264_v4l2m2m`, `aac`, `yadif`, `copy` and the mp4 muxer — none of the twelve is
reachable from it, and each one costs a build-dependency package and minutes of compile on
a 1 GHz Cortex-A9. `--enable-libdrm` stays: the m2m path uses it for buffer allocation.

**(d) The build-dependency install.** Whatever the script installs before configuring must
shrink to match: `build-essential pkg-config ca-certificates git libdrm-dev`. Trim the rest
only after confirming no other reference in the script names one.

- [x] **Step 4: Make provisioning stop pretending the old name exists**

The `jellyfin-ffmpeg7` purge block (~lines 660-700) and the comments around it (~539) are
built on the premise that a *second*, dangerously similarly-named path
(`/usr/lib/jellyfin-ffmpeg` vs `/usr/lib/jellyfin-ffmpeg-v4l2`) is the one real hazard.
With FFmpeg installed at `/usr/bin` and `/usr/lib/arm-linux-gnueabihf`, **there is no
jellyfin-named path at all**, so the allow-list exception is not a hazard to manage — it is
a lie that says one path may survive. Replace the whole block with a total assertion:

```sh
# The retired Jellyfin server's machinery is gone from this image: nothing installs
# it, nothing depends on it, and FFmpeg is the fleet's own build at the packaging
# locations (docs/11). So the scan is TOTAL -- if anything jellyfin-named survives in
# the tree, the removal is incomplete and the image must not ship. This used to be an
# allow-list carved around /usr/lib/jellyfin-ffmpeg-v4l2, and that exception is what
# made the assertion weak: it said "one of these may live here", which is exactly the
# condition the retirement was meant to end (docs/08 item 69).
if find / -xdev -iname '*jellyfin*' -not -path '/proc/*' -not -path '/sys/*' 2>/dev/null | grep -q .; then
    echo "ERROR: jellyfin-named files remain in the tree. The removal did not complete." >&2
    find / -xdev -iname '*jellyfin*' -not -path '/proc/*' -not -path '/sys/*' 2>/dev/null >&2
    exit 1
fi
```

Also add `git` and `libdrm-dev`/`pkg-config`/`build-essential` to the apt install list only
if `build-ffmpeg.sh` runs in this same chroot — check which path actually drives the build
and put them where the build is, not in both.

- [x] **Step 5: Keep `06` — it is the emulated FFmpeg step, and it keeps its name**

> **Superseded 2026-10-09:** the file was renamed to
> **`scripts/06-extend-rootfs-ffmpeg.sh`**. The *number* was the citation handle
> all along, so every `06` reference below and in `docs/08` still resolves; only
> the misleading `-jellyfin` tail moved. Recorded in
> `docs/11-os-ffmpeg-upgrade.md` §"The naming strip". The rest of this step —
> keep the step, repoint it at mainline FFmpeg, make the name-scan total — stands
> as written.

`scripts/06-build-jellyfin.sh` was going to be deleted because it had nothing left to do.
It has something to do again: step 2 is the FFmpeg build, and this task repoints it.
**Keep the filename.** `CLAUDE.md` already sanctions this — every doc and script in the
repo cites `06` by number, and `06`'s step numbering is load-bearing for diagnostics
("died at worker step 8", item 30). What changes inside it:

- step 1 stays (a stale volume may still carry the retired server; item 71);
- step 2's FFmpeg build now produces `/usr/bin/ffmpeg` — so its presence check and every
  `-x $ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg` test becomes `-x $ROOTFS/usr/bin/ffmpeg`;
- every `-not -path "$ROOTFS/usr/lib/jellyfin-ffmpeg-v4l2"` exemption comes **out** of the
  jellyfin name-scans (~lines 244, 260, 333), because Task 3 step 4 made the scan total;
- the header comment's claim that it installs a Jellyfin server goes (it has not since
  2026-09-25).

- [x] **Step 6: Update the native path's gates**

`configs/rootfs/native-build-worker.sh:775` asserts
`test -x /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg || die "VPU FFmpeg missing"`. Change to:

```sh
in_target 'test -x /usr/bin/ffmpeg' || die "VPU FFmpeg missing (the fleet's own build at the packaging location -- docs/11)"
```

Line 771's name-scan carries the same allow-list; make it total:

```sh
in_target 'test -z "$(find / -xdev -iname "*jellyfin*" -not -path "/build/*" 2>/dev/null)"' \
    || die "jellyfin-named files remain in the tree. Run the tree scan by hand to see them; do not publish."
```

`scripts/08-publish-rootfs.sh` — the native path's publish gate — carries the same two
things and needs the same treatment:

- **line 116**, the pre-publish presence list, tests `/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`.
  That path is exactly what this change removes, so left alone the gate would refuse to
  publish every correct tree from here on. Change it to `/usr/bin/ffmpeg`.
- **lines 156/161**, the jellyfin remnant scan, is the *same allow-list* as the one above —
  a second retyping of one rule (item 84), which is why it moves in the same commit.
  It becomes total, and its message changes with it: `Only /usr/lib/jellyfin-ffmpeg-v4l2 may
  remain. Do not deploy.` asserts the very exception that no longer exists.

This is the path whose whole justification was *building FFmpeg in tens of minutes instead
of hours under emulation* — so it is back in service and is the **preferred** build route
(`CLAUDE.md`: native preferred, emulated fallback).

- [x] **Step 7: Add the boot-artifact backup to `02`'s `setup` mode**

The spec's rollback gap: `02` `cp`s onto `$TFTP_ROOT` **in place** and leaves no backup, so
"swap `nfsroot.old` back and reboot" would pair the old rootfs with the **new** kernel.
Inside the `setup` remote heredoc (the `<<'REMOTE'` block, BusyBox shell — no `-maxdepth`),
immediately **before** the three `cp` lines that write `zImage`, `initrd.img` and the DTB:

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

- [x] **Step 8: Test the backup step — and prove it can be skipped**

The step is inside a heredoc, so it cannot be sourced. Extract it (item 84: never retype the
code you are checking) and drive it against a scratch tree.

Append to `scripts/test-state-build.sh`. That suite is the repo's offline NAS-side harness
(stubbed NAS, `$ROOT` as its scratch dir, `chk <desc> <expected> <actual>`, `B03` pointing at
the script under test), and `02`'s `setup` mode is the other half of the same NAS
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

`$REPO` is already defined by the suite. Add `B02` to the env-override header comment the
same way `B03` is documented there.

- [x] **Step 9: Run the offline suites touched by this task**

```bash
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
./scripts/test-state-build.sh
./scripts/test-worker.sh
```

Expected: all clean, non-zero exit on any failure. (`test-state-build.sh` now reports its
previous total + 4.)

- [x] **Step 10: Build — native (preferred), and stop at the build gate**

Native, because FFmpeg is being compiled and the whole point of that path is tens of minutes
on the device instead of hours under emulation:

```bash
nohup ./scripts/07-build-native.sh cubox-1 > "$CLAUDE_JOB_DIR/tmp/build-07.log" 2>&1 & disown
./scripts/07-build-native.sh cubox-1 --status     # follow it
```

Then publish:

```bash
./scripts/08-publish-rootfs.sh cubox-1
```

If no CuBox is up, the emulated fallback is `01` then `06` — both detached:

```bash
nohup ./scripts/01-build-rootfs.sh > "$CLAUDE_JOB_DIR/tmp/build-01.log" 2>&1 & disown
nohup ./scripts/06-build-jellyfin.sh > "$CLAUDE_JOB_DIR/tmp/build-06.log" 2>&1 & disown
```

**This is the gate.** In the build log and then in the published tree, all four must hold:

1. `ffmpeg -hide_banner -encoders | grep v4l2m2m` shows `h264_v4l2m2m`;
2. `command -v ffmpeg` is `/usr/bin/ffmpeg` and `ffprobe` is `/usr/bin/ffprobe`;
3. `ldd /usr/bin/ffmpeg | grep 'not found'` is **empty** — the packaging libdir is on the
   loader's default path, so this must pass with no RPATH (Review Focus 2);
4. the tree contains **no** `jellyfin`-named path at all.

A failure at 1 is Task 1's fallback: re-read the spec before continuing. A failure at 3 is
the packaging-location decision being wrong, and is the one thing that would put the RPATH
back.

- [x] **Step 11: Commit**

```bash
git add scripts/01-build-rootfs.sh scripts/02-prepare-pxe.sh scripts/08-publish-rootfs.sh \
        scripts/verify-built-rootfs.sh scripts/06-build-jellyfin.sh \
        configs/rootfs/build-ffmpeg.sh configs/rootfs/provision-rootfs.sh \
        configs/rootfs/native-build-worker.sh scripts/test-state-build.sh
git commit -m "$(cat <<'EOF'
Rebuild on trixie, build FFmpeg 9 at the packaging locations, back up boot files

T1: bookworm -> trixie, kernel -> 6.12, and FFmpeg moves from the fork's
7.1.4 under a private prefix to mainline n9.0.2 at /usr/bin plus
/usr/lib/arm-linux-gnueabihf -- the locations Debian's own package would
use, which is the point: nothing else on the fleet has to know a private
prefix, and the RPATH that item 33's trap needed stops existing.

The clone URL loses its nyanmisaka fallback, which is a fork of FFmpeg
rather than an upstream mirror -- falling back to it would quietly
reinstall what this change removes.

Twelve --enable-lib* flags go with it. The worker invokes h264_v4l2m2m,
aac, yadif, copy and the mp4 muxer; libx264, x265, vpx, mp3lame, opus,
vorbis, bluray, ass, freetype, fontconfig, xml2 and gnutls were the
retired Jellyfin server's, and each cost a build dependency and minutes on
a 1 GHz Cortex-A9.

The jellyfin name-scan becomes TOTAL. It was an allow-list carved around
/usr/lib/jellyfin-ffmpeg-v4l2, which is what made it weak -- "one of these
may live here" is the condition the retirement was meant to end.

06-build-jellyfin.sh stays and keeps its name: it is the emulated FFmpeg
step and CLAUDE.md already cites it by number everywhere, including
diagnostics that resolve "died at worker step 8".

Also closes the rollback gap docs/11 names: 02's setup mode cp's the
kernel, initrd and dtb onto the TFTP root IN PLACE with no backup, so
"swap nfsroot.old back and reboot" would pair the old rootfs with a newer
kernel. It saves them first, once, and never refreshes that copy.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 4: The fleet's own checks learn the new binary

**Files:**
- Modify: `scripts/05-verify-boot.sh` (the FFmpeg/VPU block ~1265-1300)
- Test: `scripts/test-verify-transcode.sh` (a new block in its footer)

**Interfaces:**
- Consumes: Task 3's image.
- Produces: a `05` check that distinguishes "the binary is missing", "the binary does not
  run", and "the binary runs but has no VPU encoder" — three separate failures.

- [x] **Step 1: Point `05`'s check at the new path, and delete the RPATH story**

The block already gets the three-valued structure right (rc=255 → "could not ask"; rc≠0 →
"does not RUN … NOT a missing encoder"; else the two encoder greps). Keep that shape
exactly. Change the path at `scripts/05-verify-boot.sh:1258`:

```sh
    # The fleet's own FFmpeg, at the packaging location (docs/11). Not "custom" any
    # more in any sense that matters: it is where Debian's own package would put
    # these files, on the loader's default search path.
    local ff=/usr/bin/ffmpeg
```

and the success line two below it:

```sh
    0)  ok "VPU FFmpeg present at $ff"
```

Then **delete** the three lines that explain a failure in terms of RPATH — they are at
~1270-1275 and read `the build passes -Wl,-rpath; check with:` / `readelf -d $ff | grep -i
rpath` / the `/etc/ld.so.conf.d` note. With no RPATH, following that advice finds nothing
and sends the reader after a mechanism the image no longer uses. Trim the comment paragraph
above the path (~1247-1257) the same way: it currently explains that "the binary is built
`--enable-shared` into a directory nothing puts on the loader path", which is the old
install's problem and is no longer true.

- [x] **Step 2: Replace the deleted RPATH advice with the measurement it only recommended**

The RPATH block being removed told the reader to go run `readelf`. Put `ldd` in its place,
so the failing branch reports the cause instead of naming a tool to look for it — and put it
where a load failure actually lands, which is the `rc≠0` branch:

```sh
        elif [[ $rc -ne 0 ]]; then
            bad "$ff does not RUN (rc=$rc) -- a load-path or link failure, NOT a missing encoder"
            info "$(head -2 <<<"$enc")"
            # No RPATH in this build (docs/12 task 3): /usr/lib/arm-linux-gnueabihf is
            # on the loader's default path, so anything unresolved here is a genuinely
            # missing library rather than a directory nobody added to the search path.
            # Items 46/62: report the cause, do not suggest a tool the reader must run.
            info "unresolved libraries:"
            info "$(ldd "$ff" 2>/dev/null | grep 'not found' || echo '  (none -- the failure is not a missing library')"
```

`ldd` runs on the box, so call it through `remote`, matching every other command in this
block (`remote "$CUBOX_IP" "ldd $ff 2>/dev/null | grep 'not found'"`).

The packaging location also buys a check the old install could not have — with no RPATH,
"everything resolves" is a direct assertion rather than an inference from "the binary
started". Add it to the **running** branch, before the encoder greps:

```sh
            # A binary that runs but resolves a library from somewhere private would be
            # a defect rather than a curiosity now (docs/11). This is item 33's trap with
            # the check that would have caught it.
            if remote "$CUBOX_IP" "ldd $ff 2>/dev/null | grep -q 'not found'"; then
                bad "$ff resolves a library from outside the default loader path"
            fi
```

- [x] **Step 3: Extract-and-drive the `05` check**

The transcode decision block is graded today (that is what this suite extracts, into
`$VERIFY`). Extend it so it also asserts the **FFmpeg block** names the path the image ships
and still distinguishes its three failures — a check that silently reverted to the old
prefix would otherwise stay green (item 84's shape: the guard and the code are the same rule
typed twice, and the one that reads was the wrong one).

Insert in the footer, immediately **before** the existing `CONTROL (impossible expectation)`
block, using this suite's own top-level `FAILS`/`CASES` counters and its `[ ok ]` / `[FAIL]`
printing — `ok`/`bad` inside a case are `V_ok`/`V_bad` and are re-zeroed per case, so they
are not usable here:

```sh
# --- the FFmpeg block names the path the image actually ships (docs/12 task 4) ---
# Extraction, not a retyping (item 84). The private prefix is gone (docs/11);
# the fleet's own build installs at the packaging location. A check that still named
# the old path would pass on no box at all, and one that lost a branch would give
# three different failures the same remedy (items 46/62).
VB="$(awk '/local ff=\/usr\/bin\/ffmpeg/,0' "$VERIFY" | head -60)"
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

- [x] **Step 4: Run the suite and prove the guard can fail**

```bash
./scripts/test-verify-transcode.sh
sed -i '' 's|local ff=/usr/bin/ffmpeg|local ff=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg|' scripts/05-verify-boot.sh
./scripts/test-verify-transcode.sh   # must FAIL on "05 ffmpeg path", exit 1
git checkout scripts/05-verify-boot.sh
./scripts/test-verify-transcode.sh   # PASS
```

- [x] **Step 5: Commit**

```bash
git add scripts/05-verify-boot.sh scripts/test-verify-transcode.sh
git commit -m "$(cat <<'EOF'
Point the fleet's checks at the binary it now ships

05-verify-boot named the private prefix, and it still explained the RPATH
the old install needed -- a sentence that becomes a lie the moment FFmpeg
lives at the packaging location. The three-valued shape stays: "missing",
"does not run" and "runs without a VPU encoder" need three different
remedies and must not share a branch (items 46/62).

The packaging location buys a check the old install could not have: with
no RPATH, ldd resolving everything is a direct assertion rather than an
inference from "the binary started". That is item 33's trap with the
check that would have caught it.

Graded by extraction (item 84), and the new assertions were confirmed to
go red when the old path is put back.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 5: The strip — delete what is dead, repair every citation

Scope note: only three files are dead now. `scripts/06-build-jellyfin.sh` and
`configs/rootfs/build-ffmpeg.sh` were on the deletion list when FFmpeg was coming from
apt; with a source build they have their jobs back (Task 3), so they stay. This task is
about the *server*, which nothing revives.

**Files:**
- Delete: `docs/04-jellyfin-arm-config.md`, `configs/rootfs/install-jellyfin.sh`,
  `configs/jellyfin-docker-compose.yml`
- Modify: `CLAUDE.md`, `README.md`, `docs/05-troubleshooting.md`,
  `docs/06-multi-cubox-architecture.md`, `docs/07-bare-metal-vs-docker-decision.md`,
  `docs/08-forensic-lessons.md` (forward-note / citation repair), `docs/09-deployment-plan-history.md`
  (forward-note only); `docs/11-os-ffmpeg-upgrade.md` is read here (step 6) but written in
  Task 7 step 8

**Interfaces:**
- Consumes: nothing.
- Produces: a repo where every `item N` citation resolves and no live instruction names a
  deleted file.

- [x] **Step 1: Find every reference before deleting anything**

```bash
cd "$(git rev-parse --show-toplevel)"
for d in docs/04-jellyfin-arm-config.md configs/rootfs/install-jellyfin.sh \
         configs/jellyfin-docker-compose.yml; do
    echo "=== $d ==="; grep -rn "$(basename "$d")" --exclude-dir=.git . | grep -v "^./$d:"
done
```

Record the list. **`install-jellyfin.sh` is cited by `docs/08` item 30** — that item must
keep resolving, so its fact is inlined rather than left pointing at a file that is gone.

- [x] **Step 2: Delete**

```bash
git rm docs/04-jellyfin-arm-config.md configs/rootfs/install-jellyfin.sh \
       configs/jellyfin-docker-compose.yml
```

- [x] **Step 3: Repair `docs/08` item 30 in place**

Item 30 records that upstream dropped 32-bit ARM for the Jellyfin *server*, which is why
installing it failed. That fact outlives the installer. Rewrite the sentence that cites the
script to state the fact, with no dangling filename — append:

```markdown
*(The installer this item was written against, `configs/rootfs/install-jellyfin.sh`, was
deleted 2026-10-09 with the rest of the retired server's machinery. The finding stands on
its own: upstream dropped 32-bit ARM for the Jellyfin server at 10.10.7 while the repo still
advertised armhf, so the install failed and pinning only the version could not fix it. The
fleet no longer installs from that repo at all — and note that the *FFmpeg* fork's armhf
abandonment is a different fact about a different project, which does not apply to mainline
FFmpeg.)*
```

Do the same for any other item Step 1 shows naming a deleted file — the rule is that the
**fact** survives, not the path.

- [x] **Step 4: Correct the reason, in the places that still state the old one**

`configs/rootfs/build-ffmpeg.sh`'s header says the Debian and Jellyfin *packages* lack
`--enable-v4l2-m2m` and that this is why a custom build exists. That is precisely the
question docs/11 asked and answered — and the answer is that the option is an
`[autodetect]` one, so the claim about Debian's package is unverified and probably wrong for
trixie. After Task 1 and Task 3 the honest reason is narrower and worth stating exactly:

```sh
# Why a custom build at all: to get the option set the fleet wants at the location the
# packaging system would use. Debian trixie's ffmpeg may well carry v4l2_m2m -- the
# option autodetects -- but it also carries a 7.1 branch patched only for trixie's
# lifetime, and this fleet would rather build from an upstream release branch it can
# follow. Nothing here claims the package is broken; that claim was never measured.
```

- [x] **Step 5: Update the live documents**

- `CLAUDE.md`: drop `docs/04-jellyfin-arm-config.md` and `configs/jellyfin-docker-compose.yml`
  from the structure block; drop the `install-jellyfin.sh` row. **Key Constraint 2 stays** —
  "Bare-metal FFmpeg with VPU requires a custom build" is true again, so check its wording
  against Task 3's prefix change and the dropped `--enable-lib*` set, and update the
  `jellyfin-ffmpeg7` paragraph, which describes a package nothing installs.
- `README.md`: same sweep through its phases, and the plan summary at the top, which still
  frames the fleet around a Jellyfin server.
- `docs/05`, `docs/06`, `docs/07`: remove or repair any live instruction naming `docs/04` or
  the compose file.

**Keep** every reference to the containerized Jellyfin on Storage-NAS (`.53`) — `CLAUDE.md`'s
IP row, `README.md`'s "the x86 Jellyfin that serves it", `docs/07`'s rationale. A blind
`s/jellyfin//` deletes the fleet's own consumer from its documentation.

- [x] **Step 6: Confirm the spec still agrees with the plan**

`docs/11-os-ffmpeg-upgrade.md` was amended at plan time, when decision 1 reversed — it now
records the build, the packaging locations, and what giving up Debian's backports costs.
Nothing here should need to change it. This step exists because the two documents must not
be allowed to drift apart while the plan is executed, and a spec that quietly disagrees with
its own implementation is how a fleet ends up with two designs:

```bash
grep -n 'n9.0.2\|packaging location\|no Debian security updates\|zImage' docs/11-os-ffmpeg-upgrade.md
grep -c 'Debian.s own `ffmpeg` package\|installed from Debian' docs/11-os-ffmpeg-upgrade.md \
  && echo "SPEC DRIFTED back to the package decision"
```

The first grep must show the build decision and the boot-artifact filename; the second must
print `0`.

- [x] **Step 7: Forward-notes in the transcripts, not rewrites**

`docs/08` and `docs/09` are transcripts of commands that were actually run; rewriting a path
in them makes them false (the same rule that exempts them from the site-value sweep). Add
one line to the top of each:

```markdown
> **Paths are as-of-their-writing and are deliberately not rewritten.** The fleet moved to
> mainline FFmpeg 9 at the packaging locations on 2026-10-09 (was: the fork's 7.1.4 under
> `/usr/lib/jellyfin-ffmpeg-v4l2`) — see `docs/11-os-ffmpeg-upgrade.md`. Transcripts below
> record commands run against the old tree, including its prefix.
```

- [x] **Step 8: Prove nothing dangles**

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

**The citation loop has known false positives, and this is the count to expect.** Run
2026-10-09 it printed nine DANGLING lines and zero real dangles: `item N` in this repo also
names `CLAUDE.md`'s **Key Constraints** (`item 2`, `item 3` — e.g. docs/08's "item 3's
silent-failure gate") and its **Important Notes** (`item 1` — docs/02, docs/05:340,
docs/06:318), and docs/07's `item 1`/`item 4` are its own numbered list. docs/08 begins at
item 6, so `^[1-5]\. ` can never match in it. Read the nine, confirm each names another
list, and move on — a check whose "off" value is also "wrong list" cannot be graded alone
(item 76).

- [x] **Step 9: Run every offline suite**

```bash
./scripts/test-worker.sh && ./scripts/test-state-build.sh && ./scripts/test-fleet-rollout.sh \
  && ./scripts/test-flash-postmortem.sh && ./scripts/test-verify-transcode.sh \
  && ./scripts/test-transcode-verify.sh && ./scripts/test-secretscan-allow.sh
```

All must pass before committing — a deletion that broke a suite is exactly the kind of thing
that lands silently.

- [x] **Step 10: Commit**

```bash
git add -A
git commit -m "$(cat <<'EOF'
Delete the retired Jellyfin server's machinery, and record the new FFmpeg reason

The project's first plan ran a Jellyfin server on the CuBox for live
transcoding. That died 2026-09-25 -- 0.30x realtime was never going to
serve a stream -- and the fleet has been an offline batch transcoder
since. What was left was history wearing the clothes of configuration: an
installer for a package that cannot install on armhf, a compose file
nothing uses, and a design doc for a retired role.

Deleting them is the point of the change, not a side effect. Every one was
a live instruction an operator could follow to a dead end.

Nothing dangles: the facts survive rather than the filenames. docs/08's
item 30 still resolves -- it now states the armhf finding instead of citing
the installer that recorded it -- and docs/08 and docs/09 keep their
as-run paths with a forward-note, because rewriting a transcript makes it
false.

build-ffmpeg.sh's header also stops asserting that Debian's package lacks
v4l2_m2m, which was never measured and is probably wrong. The reason to
build is runway, and it says so now.

docs/11 records the reversal of its own decision 1 and what it costs: no
Debian security backports, and no automatic path for an FFmpeg CVE.

Every reference to the containerized Jellyfin on Storage-NAS is kept. It
serves the output; it is the reason the fleet exists.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 6: The diagnostics stop naming a prefix that no longer exists

**Files:**
- Modify: `scripts/09-vpu-bench.sh:60`, `scripts/10-probe-offline-transcode.sh:53-54`,
  `scripts/11-transcode-verify.sh:376,961`, `scripts/12-buffer-experiment.sh:36`,
  `scripts/13-corruption-survey.sh:42-43`, `scripts/14-fulllength-experiment.sh:54-55`,
  `scripts/17-stall-probe.sh:44` — every diagnostic that defaults the FFmpeg path.

**Interfaces:**
- Consumes: Task 5's deletions.
- Produces: every diagnostic invokes `/usr/bin/ffmpeg` unless overridden.

Two files the grep below will also find are **not** this task's business, and it is worth
knowing which: `scripts/08-publish-rootfs.sh` (a publish gate — Task 3 step 6) and
`scripts/test-worker.sh` (comments about which host runs what — Task 2 step 3). And
`scripts/03-build-state.sh:506` names `/usr/lib/jellyfin-ffmpeg/ffmpeg`, which is the
**stock Debian package**, one letter from the fleet's old prefix and the whole subject of
that comment. It is a historical finding about a package this fleet never used, it stays
accurate, and it is left alone.

- [x] **Step 1: Find them**

```bash
cd "$(git rev-parse --show-toplevel)"
grep -rn 'jellyfin-ffmpeg-v4l2' --include='*.sh' scripts/ configs/
```

- [x] **Step 2: Fix each default**

Every one is the same edit — a `${VAR:-old}` default becomes the new path. Two shapes exist,
and both must be caught (the second has no quotes and no braces, so a naive
`s|/usr/lib/jellyfin-ffmpeg-v4l2/bin|/usr/bin|` is the safer sweep here):

```sh
FF="${FF:-/usr/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/usr/bin/ffprobe}"
```

```sh
FF=${FF:-/usr/bin/ffmpeg}          # 09-vpu-bench.sh:60, unquoted
PREFIX=/usr/bin                     # 17-stall-probe.sh:44, a directory, not a file
```

Two of the hits are not defaults but **fallbacks for a missing `ffprobe`** and need the same
value — `11-transcode-verify.sh:376` (`command -v ffprobe 2>/dev/null || echo <prefix>/…`)
and `:961` (`[ -n "$fp" ] || fp=<prefix>/…`). Leave each script's own `FF=`/`FFPROBE=`
override intact; only the default changes. The hits in `configs/rootfs/build-ffmpeg.sh` and
`scripts/06-build-jellyfin.sh` are Task 3's business and should already be gone by now — if
any remain, Task 3 is incomplete.

- [x] **Step 3: Prove it**

```bash
grep -rn 'jellyfin-ffmpeg-v4l2' --include='*.sh' scripts/ configs/ && echo "STILL PRESENT" || echo "clean"
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done
./scripts/test-transcode-verify.sh    # the suite that grades 11 -- must still pass
```

Expected: `clean`, no `FAIL`, suite passes.

**What `clean` actually looks like, measured 2026-10-09.** The grep is **not** empty and
should not be expected to be: it still matches **comments that cite the old prefix as
history** — `06-build-jellyfin.sh:214` and `08-publish-rootfs.sh:149` (item 69's allow-list
exception), `native-build-worker.sh:776`, `provision-rootfs.sh:540,685,718` — plus **Task 8's
own `worker.sh:286-287`**, which must still name it because that is the fallback being
deleted there. No *default* names it after this task. A grep that matches a comment and a
live default identically cannot grade this on its own (item 76); read the eleven lines.

**One consequence worth knowing before it surprises someone (item 89).** The suites are
hermetic by design, but `test-worker.sh` is not symmetric between hosts, and this change moves
the boundary. Its artifact gates open with `FF_R="$(command -v ffmpeg)"` and **skip on any
host without an `ffmpeg` on `PATH`** — measured 2026-10-03: `cubox-1` has none, "the fleet's
only build is at `/usr/lib/jellyfin-ffmpeg-v4l2/bin/`", so the file ran **153 checks on the
Mac and 136 on the box**. After this upgrade the box *has* `/usr/bin/ffmpeg`, so the box takes
the other branch and runs those gates too. That is the intended direction — more coverage on
the box, which is where the fleet is — but it means the two hosts' counts stop differing there,
and anyone holding "136 on the box" as a fixed number needs to know it moved. Record the new
counts on both hosts in Task 7 step 4's evidence rather than assuming either.

- [x] **Step 4: Commit**

```bash
git add scripts/
git commit -m "$(cat <<'EOF'
Point the diagnostics at the ffmpeg the image now ships

Same default in eight scripts, all naming a prefix that no longer exists
on any box. A diagnostic that cannot find its binary reports a broken
fleet rather than a broken diagnostic, which is the failure this project
has hit oftenest.

The suites are hermetic and stay hermetic: a suite that starts requiring a
real /usr/bin/ffmpeg would be measuring the Mac, not the fleet.

Co-Authored-By: Claude Code <noreply@anthropic.com>
EOF
)"
```

---

### Task 7: Deploy, and gate on the acceptance criteria

This is where the change becomes real. Nothing here is committable except the versions
recorded at the end.

- [x] **Step 1: Activate T2 generation #1**

Run: `./scripts/16-fleet-rollout.sh --diff` (clean), then
`./scripts/16-fleet-rollout.sh --activate`.

The **fallback fix cannot deliver itself** — the running worker held the pass lock for the
life of the process, and after item 87's fix it holds it per pass, so the first activation
still needs one manual restart per box:

```bash
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl restart cubox-transcode'; done
```

Expected on each box: `--showconf` reports `FF=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg` —
the *old* image, so the fallback is doing its job. That is the evidence that ordering no
longer matters.

- [x] **Step 2: Deploy the rootfs and the boot files, both**

```bash
./scripts/02-prepare-pxe.sh --deploy     # rootfs atomic swap -> nfsroot.old
./scripts/02-prepare-pxe.sh              # boot files; ALSO creates cubpxe-boot-backup
```

Both are required and the reboot must come after both: `--deploy` alone pairs the new rootfs
with the **old** initramfs (item 22). Confirm on Backup-NAS that
`<share>/Public/cubpxe-boot-backup/` now holds `zImage`, `initrd.img` and the DTB.

> **CORRECTED 2026-10-09, before it ran — running this step as written would have
> destroyed the rollback.** `08-publish-rootfs.sh` already invokes BOTH modes: line 526 runs
> `02-prepare-pxe.sh --deploy` and line 540 runs `02-prepare-pxe.sh` (guarded by
> `DO_SETUP`, i.e. skipped only under `--no-setup`). Task 3 step 10 publishes with 08, so by
> the time this step is reached the swap has happened once already — and 02's swap is
> `rm -rf nfsroot.old; mv nfsroot nfsroot.old; mv nfsroot.new nfsroot`
> (`02-prepare-pxe.sh:284-288`). A second `--deploy` therefore makes `nfsroot.old` the NEW
> tree and the rollback target evaporates, silently, while everything looks correct — the
> exact failure step 7 exists to catch, arrived at from the other side.
>
> **As executed:** `08-publish-rootfs.sh cubox-1` (no `--tar-only`, no `--no-setup`) is the
> deploy, and this step is a **confirmation only** — that the TFTP root carries the new
> kernel/initrd/DTB and that `cubpxe-boot-backup/` is populated with `zImage`, `initrd.img`
> and the DTB. Nothing is invoked for this step beyond the read-only probes in step 7.

- [x] **Step 3: Reboot and verify**

```bash
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl reboot' || true; done
sleep 120
./scripts/05-verify-boot.sh
```

Expected: **92/92 on both boxes**, including the FFmpeg block now checking `/usr/bin/ffmpeg`
and the loader check from Task 4. A non-zero exit is a stop.

Then confirm the path actually converged — the image has the binary, and the worker must
resolve it to the *first* candidate:

```bash
for b in cubox-1 cubox-2; do
    ssh "$b" '/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -version >/dev/null 2>&1 && echo "old binary STILL PRESENT" || echo "old binary gone"'
    ssh "$b" 'systemctl show cubox-transcode -p ExecStart'   # or --showconf on the worker
done
```

Expected: the old prefix is **absent** (Task 3's total scan), and the worker reports
`/usr/bin/ffmpeg`.

> **MEASURED 2026-10-09 — 90/92, not 92/92, and the two reds are the WORKING TREE, not the
> fleet.** Both boxes reported `[FAIL] worker.sh does NOT match the repo`. `05-verify-boot.sh`
> hashes the Mac's **working tree** — `REPO_WORKER_MD5="$(md5_file "$SCRIPT_DIR/../configs/transcode/worker.sh")"`,
> `05-verify-boot.sh:763` — and the working tree at that moment held **Task 8's uncommitted
> `_ff_pair` deletion**, which by construction is not on either box yet. So the check was
> reporting the edit in progress, correctly and by design.
>
> Settled by an md5 triple-match rather than by a re-run, because the re-run would only
> re-report the same edit: working tree `48a3bb94a9c150a3c9a7dd4f5dd12651`, `HEAD`
> `b7e8619d5d164e2c0d23c5a915e0e99e`, and **both boxes `b7e8619d…` — byte-identical to HEAD**.
> Item 64's rule applies in reverse here: comparing a box against the *repo* proves the
> *delivery*, so when the repo checkout is mid-edit the comparison measures the edit.
>
> The other 90 checks passed on both boxes, including the whole FFmpeg block against
> `/usr/bin/ffmpeg` and the Task 4 loader check. **The clean 92/92 is re-run after Task 8
> activates and the working tree is committed** — that run is the acceptance evidence; this
> one is recorded so the number is not mistaken for a fleet fault later.
>
> Convergence confirmed independently on both boxes: `/usr/lib/jellyfin-ffmpeg-v4l2` is
> **gone**, and `/etc/cubox-transcode/worker.sh --showconf` reports `FF /usr/bin/ffmpeg` and
> `FFPROBE /usr/bin/ffprobe` — the first candidate, not the fallback.

> **CLOSED 2026-10-09 — 92/92 on both boxes, and the run that produced it found a defect in
> `05` itself.**
>
> Rebooted rather than merely re-run, because the two earlier reds were the working tree
> (above) and one of them could only clear once the tree was *delivered*. Boots
> `b82dce12`/`3d02b938`, `uptime -s` 17:31:54Z / 17:31:57Z; both workers came back `active` at
> 17:32:32 — started by `cubox-shared-apply` **during boot**, not by the 10-minute timer,
> which is the mechanism this layer was built on. Closing run, 17:34:02Z: **`rc=0`,
> `Summary: 92/92 checks passed`, zero `[FAIL]` on both boxes.**
>
> The drift check — the one that reads the *Mac's working tree* against each box — is green
> on both, `worker.sh matches the repo (md5 48a3bb94a9c150a3c9a7dd4f5dd12651)`, which is the
> other half of the 90/92 diagnosis above: it was the edit in progress, and it cleared the
> moment the edit and the delivered generation agreed.
>
> **What the run found on the way, and why it is recorded here rather than passed over.**
> The VPU checkpoint — the check this whole project is judged on — read:
>
> ```
>   [ ok ] CODA960 VPU initialized (recovered from the journal of this boot; the live dmesg buffer no longer holds it)
>   [info] [   21.279476] coda 2040000.vpu: Firmware version: 3.1.1
> ```
>
> on **both** boxes, ~60 s after a reboot, on a box whose `dmesg` holds the init line and
> returns it in 544 ms. Repeated four times, same output. That sent this session hunting for a
> log-eviction mechanism — the ring buffer, the volatile journal, the boot ordering — and the
> mechanism was never the question: **the suffix was gated on `${from_journal:+…}` against a
> variable initialised `local from_journal=0`.** `:+` tests for **unset or empty**, so `0` is
> exactly as truthy as `1` and the sentence printed on every run, on every box, from the day
> it was written. `bash -x` shows `from_journal=0` while it printed. The **verdict** was right
> every time — the branch is chosen by the greps, not by this variable — which is why no
> census, no count and no diff could see it. Only the message was wrong, and wrong in the
> direction that reads as an alarm. **The two earlier notes in this project that read that
> suffix as a signal were reading a constant**; `docs/08` item 40 is corrected in place.
>
> Fixed (`local from_journal=""`), and unlike the two `09`-side limitations this one is
> **guarded rather than recorded**: `scripts/test-verify-transcode.sh` now extracts this span
> from `05` (marker-bounded, never retyped — item 84) and drives both directions —
> `dmesg-holds-it` (suffix must be **absent**: the regression case) and `journal-only` (suffix
> must be **present**: item 40's genuine 19-hour ring-wrap, which a blanket deletion would
> break) — with two `--mutate` rows, one of which restores the original `=0` verbatim and goes
> red. `05` re-run after the fix: suffix gone, `92/92`, `rc=0`.
>
> Two observations that are **not** findings and are recorded so nobody re-derives them:
> both boxes' early-boot kernel messages carry the syslog hostname `cubox-1` (the shared
> image's `/etc/hostname` fallback, replaced by the state restore — the shared image must not
> name a device, so this is cosmetic and left alone), and `09-vpu-bench.sh`'s two baked-in
> default recordings are gone from the library (see step 6 — the defaults are left stale on
> purpose, because hardcoding another path rots the same way).

- [x] **Step 4: Check the encoder by name, not by inference**

```bash
for b in cubox-1 cubox-2; do
    ssh "$b" '/usr/bin/ffmpeg -hide_banner -version | head -1'
    ssh "$b" '/usr/bin/ffmpeg -hide_banner -encoders | grep v4l2m2m'
    ssh "$b" '[ -c /dev/video2 ] || ls /dev/video*'
    ssh "$b" 'dmesg | grep -i coda | tail -3'
done
```

Expected: `ffmpeg version 9.0.2`, the `h264_v4l2m2m` encoder line, `/dev/video*` present, and
`coda` bound. `coda` moved to `kernel/drivers/media/platform/chips-media/` at 6.8 — the
module is `coda-vpu` and appears as `coda_vpu` in `lsmod`; plain `coda` is the unrelated
Coda *filesystem*.

> **MEASURED 2026-10-09 — all four, on both boxes.** `ffmpeg version n9.0.2`; the encoder
> table carries `h264_v4l2m2m` (and `h263`/`hevc`/`mpeg4`/`vp8_m2m`); `/dev/video0`–`/dev/video12`
> present; `coda_vpu` loaded with `v4l2_mem2mem` above it and the kernel saying
> `coda 2040000.vpu: coda-video-encoder registered as video2` / `coda-video-decoder registered
> as video3` at ~21 s. The module count is itself a small reading: cubox-2 showed
> `coda_vpu 98304 1` (one holder — it was mid-job) against cubox-1's `0` (worker stopped for
> step 5), so the refcount is a live indicator of which box has the VPU open.

- [x] **Step 5: One real full-length transcode — and specifically an old deadlock source**

This is the acceptance step that matters most, and it is not a formality. `-max_interleave_delta
1` is a workaround for the **FFmpeg 7.1** encoder's drain behaviour, and item 98's
byte-comparison of `v4l2_m2m_*.c` against mainline holds **for 7.1 only**. FFmpeg 9 is a
different encoder path with a different history, so the workaround must be re-proved rather
than assumed to carry over:

1. Pick a source from the skiplist that the 7.1 binary deadlocked on without the option —
   the item-98 measurement names one that wedged at frame 977 and 13953.
2. Transcode it **with** `-max_interleave_delta 1` present (the shipped argv) and confirm it
   completes: `rc=0`, a full-length artifact, frame count near the source's.
3. Then, on a scratch copy only, run it **without** the option to see whether FFmpeg 9 still
   needs it. If it completes either way, the option is now harmless-but-unnecessary and that
   is worth recording — do not remove it on that basis alone, since one source is not the
   library.

Then grade the pass:

```bash
./scripts/11-transcode-verify.sh cubox-1 cubox-1
./scripts/11-transcode-verify.sh cubox-2 cubox-1
```

Expected: `13 of 13 done pairs` / `[ ok ]` / `Coverage is complete.`

> **CORRECTED 2026-10-09, from the run — the two commands above cannot work, and the
> failure names the wrong cause.** `11-transcode-verify.sh` takes *every* positional as a
> cubox-id and appends one row per id to its `$T/params` table (`11-transcode-verify.sh:598`).
> Passing `cubox-1` twice therefore puts **two rows with the same id** in that table, and the
> Shard loop's reachability read is
> `awk -F'|' -v i="$id" '$1 == i { print $9 }'` (`:654`) — which returns `1\n1`, so the string
> test `[ "$reach" = "1" ]` at `:658` is false for **every** box and each one is skipped by a
> bare `continue`, before the walk is ever attempted. The script then reports
>
> ```
> [FAIL] no box could be walked -- the source listing is unavailable on every one
> ```
>
> and exits 2 — blaming the source listing and the network for a **duplicate argument**.
> Measured three ways on the same tree the same minute: `11 cubox-1 cubox-1` → that FAIL;
> `11 cubox-1` → the walk runs and grades cubox-1 alone, but reports `GAP 2` because the
> shard tiling needs *both* boxes' `TOTAL`; `11` (no device arguments, which defaults to
> `cubox-1 cubox-2`, `:339`) → `[ ok ]`, `GAP 0`, `Coverage is complete.`
>
> **As executed:** `./scripts/11-transcode-verify.sh` with **no device arguments**, once.
>
> The expected string is also off by its key. The grader's own audio line reads
> `11 of 11 done pairs` on a tree holding **13 sources of which 11 are done** — the plan's
> `13 of 13 done pairs` reads the source count onto the pair count. What this step actually
> asserts is that every **done** pair is verified and no source is orphaned, and that is
> exactly what the two lines report: `audio stream counts compared on cubox-1 for 11 of 11
> done pairs` and `accounted 13 of 13 source(s), all in exactly one bucket`. Both green; 0
> orphaned sources. (The `orphan 25` figure is the expected one — the x86 pool writes into
> the same output tree, which the grader says in its own heading.)
>
> Left alone deliberately: the duplicate-id trap is a robustness defect in `11`, not a
> property of this upgrade, and it is **not** in scope here — recorded so the next reader
> does not spend this hour. It deserves its own change (`11` should reject a repeated id, or
> the reach read should take the *last* match rather than all of them).

> **MEASURED 2026-10-09 — the option is STILL REQUIRED on FFmpeg 9, and the deadlock is the
> same one.** Both arms ran the shipped argv against the item-98 source
> (`Dinofarmi-(S)/Dinofarmi-(S)_-_Pieni-villikko.-Dinof.ts`, duration 595.250644 s,
> bit_rate 4919983, derived BR 5903k), sequentially on cubox-1 with its worker stopped. The
> only variable between them is the option (`/build/ff9-arm.sh`):
>
> | Arm | argv | result |
> |---|---|---|
> | A | the shipped argv, **with** `-max_interleave_delta 1` | `rc=0`, wall **2222 s**, **595.120 s** artifact, 449893906 B, **frame 14828**, maxrss 94176 KiB |
> | B | identical **without** the option | `rc=137`, 4194352 B, **no moov**, duration `<none>` |
>
> A's frame count is **14828** — the same number item 98 recorded for the full-source 7.1 run,
> so the source is the same and the completion is the same shape. **The workaround carries
> across the major version; it is not harmless-but-unnecessary, and it must not be removed.**
>
> B did not merely run slowly. It reached frame 169 of ~14875 and then spent **2334 of its
> 2376 progress ticks frozen at that one frame** — about 19.5 minutes of the script's
> 2700 s cap. The thread dump taken while it stood names item 98's mechanism exactly:
>
> ```
> enc0:0:h264_v4l2m2m                      do_sys_poll        <- the encoder, blocked in poll
> dec0:1:h264, av:h264:df0..df4, mux0:mp4,
> enc0:1:aac, vf#0:0, af#0:1, ffmpeg       futex_wait_queue   <- every consumer, waiting on it
> ```
>
> Arm B was killed at ~19.5 min rather than left for its cap: the freeze was established three
> independent ways (a frozen frame counter, the encoder in `do_sys_poll`, every consumer
> futex-blocked) and letting the watchdog expire would only have changed the *label* on the
> kill. Recorded so the number is not read as a clean timeout.
>
> **One observation, deliberately not promoted to a finding.** B's onset is *earlier* than
> item 98's — frame 169 at 8.7 s of content, against item 98's frame 977 — and the driver
> printed its own notice immediately before the freeze:
>
> ```
> [h264_v4l2m2m @ 0x13612b0] All capture buffers returned to userspace. Increase
> num_capture_buffers to prevent device deadlock or dropped packets/frames.
> ```
>
> `CAPTURE_BUFFERS` is 64 here, as shipped. Item 98 concluded the capture pool was *not* the
> cause (64 and 128 froze at the same frame) — **on 7.1**. Whether 9 moved the onset, or
> whether one run is simply one run, is not answerable from a single sample, and this plan's
> own rule is that one source is not the library. Left open on purpose; the option is what
> the gate asked about and the option is what was measured.
>
> **The gate's "published" half is NOT satisfied on the new binary, and this is the honest
> state.** The source's published artifact (`/mnt/transcoded/Dinofarmi-(S)/…Dinof.mp4`) is
> dated `Oct 9 12:04` — **before** the deploy — so it was produced by the 7.1 binary plus the
> workaround, and it cannot stand as evidence for FFmpeg 9. Clearing it so the worker would
> redo it was **not** done: moving a published artifact out of the served library is a change
> to shared production state, and it was declined as unauthorised. Arm A above proves the
> encoder path on the new binary; what remains unproven end-to-end is *that source* through
> the worker's publish path, which a normal pass will settle the next time the source is
> selected (it sits at 2 of `MAX_ATTEMPTS=3`, so `worker.sh:1339` still selects it).
>
> **Corrected 2026-10-09T19:18Z, read-only, on both boxes — it will not settle itself.**
> No skiplist on either box carries a Dinofarmi entry; both still read exactly as they did on
> 2026-09-25, so the source is at **0** attempts, not 2. And attempts are moot either way:
> `is_done()` (`worker.sh:1144`) is tested at `:1335`, *before* the attempts gate at `:1339`,
> so with the artifact present (mtime `Oct 9 12:04`, 449645845 B — far above the 1 MiB
> `MIN_BYTES` floor) the source is `done` and neither box offers it again. **The gate's
> published half cannot close on its own** — only by clearing that artifact, which remains
> declined. "A normal pass will settle it" was an inference about code the code does not
> implement (`docs/08` item 91's shape).
>
> The worker's publish path on FFmpeg 9 is however **independently proven**, on cubox-2, on a
> real 1800 s library source, during this same window:
>
> ```
> 2026-10-09T17:04:24Z cubox-2   verify: ok -- 985.6 MiB, duration 1000/1000 of source, audio=1
> 2026-10-09T17:04:24Z cubox-2   published /mnt/transcoded/Futurama/Futurama_-_Amy-piiloutuu-jäniks.mp4  (5499s wall)
> ```

- [x] **Step 6: Re-measure the VPU, ~15 min per box**

```bash
scp scripts/09-vpu-bench.sh cubox-1:/build/ && ssh cubox-1 'chmod +x /build/09-vpu-bench.sh && /build/09-vpu-bench.sh'
```

**One arm per box.** Two arms launched in the same second share `/dev/video2` and measure
each other — both "wedge" and the reading is meaningless (item 98's own control that could
not fail). Run cubox-2's only after cubox-1's finishes.

Expected: **flat** versus the pre-upgrade numbers. No 32-bit-ARM NEON deinterlace exists in
any FFmpeg, so yadif remains C and stays ~58% of the cost (item 41); the gate proves no
regression and chases no number, and no result here may be quoted as a performance claim.

> **AS EXECUTED 2026-10-09 — the command above cannot run on this library, so the suite that
> answers the fleet's question, `--deint`, was run alone.**
>
> 1. **Both baked-in default sources are gone.** `SRC`'s `Futurama_2026-09-17_16-55.ts` and
>    `DSRC`'s whole `Elokuva_ 007 No Time to Die (16)/` directory no longer exist in the
>    recordings tree, so the invocation as written exits 2 (`cannot read source`) before a
>    single row runs. Overridden on both boxes to a real 1080i library recording,
>    `Futurama_-_Bender-laukaistaan-va.ts` at `DSS=600` — same file, same offset, so the two
>    arms are comparable.
> 2. **`--matrix` cannot produce a reading and `--split` is half dead.** Both drive VPU
>    *decode*, which hangs on library content (item 49 — reproduced here as `rc=137` with zero
>    frames), and their x264 comparison rows now fail `Unrecognized option 'preset'` (`rc=8`)
>    because **libx264 is not in the new build** — a deliberate consequence of the dead-weight
>    drop described under "Why a custom build". Neither is a defect of this upgrade; both make
>    `--deint` the only suite that answers anything.
> 3. **The matrix block was crashing on the outcome it exists to report.** It died with
>    `/build/09-vpu-bench.sh: line 139: ftot + : syntax error: operand expected` on the first
>    stream killed by `$CAP`, because `frames()` printed **nothing** for a log carrying no
>    frame count and `par()` sums it inside `$(( ))`. A killed stream is the *expected* result
>    for the VPU-decode rows — the script's own prose says `rc=137` with no frames "IS the
>    result, not a failed run" — so the suite crashed on the case it was written for.
>    `frames()` now prints `0`. Verified by extracting the real function and driving it rather
>    than retyping its pipeline (item 84): empty log → `0`, missing file → `0`, a real log →
>    `750`, and `$((5 + $(frames empty)))` → `5` instead of a syntax error.
>    **The stale defaults are left stale on purpose** — the alternative is hardcoding another
>    library path that rots the same way, and both blocks already fail self-explainably (a
>    guarded `exit 2`, and a `SKIP` that names `DSRC=`).
> 4. **The fix is visible inside this run, one box either side of it.** The driver copies `09`
>    to each box as that box's turn starts, so cubox-2 (17:06) ran the old copy and printed an
>    empty frames column for E and F, while cubox-1 (17:17, after the edit) printed `frames=0`
>    and the corrected prose. Not asserted — it is in the output.
>
> One arm per box, cubox-2 then cubox-1, **both workers stopped** (`/run/cubox-transcode.started`
> set, so the stop is durable for the boot and the applier's deferred restart cannot fire
> mid-measurement). **Verdict: flat.** Not a performance claim, and not a like-for-like figure
> against item 41 — that measurement used a different recording, so a cross-run comparison is
> formally void. The like-for-like readings are *within* this run:
>
> | row | cubox-2 | cubox-1 |
> |---|---|---|
> | A exact Jellyfin chain | 93.4 s, 0.32× | 92.9 s, 0.32× |
> | B no yadif | 39.7 s | 37.4 s |
> | C no scale | 92.5 s | 93.2 s |
> | D no yadif, no scale | 37.7 s | 37.9 s |
> | E VPU decode + filters | rc=137, frames=0 | rc=137, frames=0 |
> | F VPU decode, no filters | rc=137, frames=0 | rc=137, frames=0 |
> | G video copy + aac | 14.1 s, 2.13× | 14.1 s, 2.13× |
>
> - **yadif is still ~58% of the pass** (B against A: 57.5% and 59.7%) — exactly where item 41
>   left it, and FFmpeg 9 has no 32-bit-ARM NEON deinterlace either, so nothing was expected to
>   move and nothing did.
> - **C ≈ A**: Jellyfin's scale filter is still a no-op at 1920×1080.
> - **Item 49 is unchanged**: the VPU-decode rows hang at the 200 s cap with ~0 CPU-seconds
>   burned, on 6.12 and FFmpeg 9 exactly as they did on 6.1 and 7.1.

- [x] **Step 7: Rehearse the rollback while the window is open**

```bash
ssh "$BACKUP_USER@$BACKUP_IP" 'ls -la <share>/Public/cubpxe/ ; ls -la <share>/Public/cubpxe-boot-backup/'
```

The rollback is: swap `nfsroot.old` back, restore `cubpxe-boot-backup/*` over `cubpxe-boot/`,
reboot. **Nothing in this plan should be considered shipped until that directory is
populated** — a rollback path that was never populated is the failure the backup step exists
to prevent.

> **MEASURED 2026-10-09 — populated, and the two trees are unambiguously distinguishable.**
> `<BACKUP_CUBOX_DIR>` is `/share/<BACKUP_VOLUME>/cubpxe` itself (so the plan's
> `<share>/Public/cubpxe/` is one directory too deep), and the boot backup is the *sibling*
> `/share/<BACKUP_VOLUME>/Public/cubpxe-boot-backup/` holding `zImage`, `initrd.img` and
> `imx6q-cubox-i.dtb`, all `Oct 4 21:50` — the pre-upgrade boot set, created once and never
> refreshed, which is what makes it a rollback rather than a mirror.
>
> The rootfs pair, read off the NAS rather than inferred:
>
> | | `nfsroot` (live) | `nfsroot.old` (rollback) |
> |---|---|---|
> | `/etc/debian_version` | `13.7` | `12.15` |
> | `/lib/modules` | `6.12.107+deb13-armmp` | `6.1.0-50-armmp` |
> | `/usr/bin/ffmpeg` | present (331432 B) | **absent** |
> | `/usr/lib/jellyfin-ffmpeg-v4l2` | **absent** | present |
>
> So the rollback target is the whole previous generation — OS, kernel, boot files and FFmpeg
> together — and neither tree is a partial. This is the check step 2's correction exists to
> protect: a second `--deploy` would have made `nfsroot.old` the new tree and this table would
> read `13.7` on both sides.

- [x] **Step 8: Record the outcome**

Append a "Delivered" section to `docs/11-os-ffmpeg-upgrade.md`: the tag and commit hash
actually built, `uname -r`, `ffmpeg -version`'s first line, the `05` result, the grader
result, the deadlock source's outcome, and the bench's verdict as *flat or not* — not as a
number. This is what makes the next rebuild a diff instead of a rediscovery.

```bash
git add docs/11-os-ffmpeg-upgrade.md
git commit -m "$(cat <<'EOF'
Record what the upgrade actually delivered

Versions off the boxes, not off the plan, plus the FFmpeg tag and commit
hash that were actually built -- a self-built binary is only reproducible
if the record names the revision.

The deadlock source's outcome is recorded alongside, because
-max_interleave_delta 1 works around the 7.1 encoder and FFmpeg 9 is a
different path: whether it still needs the option is now a measured fact
rather than an assumption carried across a major version.

The bench's verdict is "flat" rather than a figure. This upgrade is
justified on patch coverage and support runway, and its numbers must never
be quoted as a performance claim.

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

- [x] **Step 1: Replace the arms, then the code**

In `scripts/test-worker.sh`, replace the Task 2 block with:

```sh
# The fallback is gone (docs/12 task 8): every box has booted the new image, so a
# second candidate is now a way to run the wrong binary rather than a way to survive
# a reboot. Extraction again -- assert the SHIPPED default (item 84).
if awk '/^set_defaults\(\) \{/,/^\}/' "$WORKER" 2>/dev/null \
   | grep -qE '^ *FF="\$\{FF:-/usr/bin/ffmpeg\}"'; then
    ok "FF defaults to /usr/bin/ffmpeg, alone"
else
    bad "FF does not default to a bare /usr/bin/ffmpeg -- a fallback is still in play"
fi
if grep -q 'jellyfin-ffmpeg-v4l2' "$WORKER"; then
    bad "worker.sh still names the retired private prefix"
else
    ok "worker.sh names no retired ffmpeg prefix"
fi
```

Keep the `${FF:-...}` override guard from Task 2 — that one is permanent.

> **As executed, 2026-10-09 — three deviations, all narrowings rather than widenings:**
> (1) the extracted block is bound once as `SD="$(awk '/^set_defaults() {/,/^}/' "$WORKER")"`
> and read twice, instead of an inline `awk` here and a second extraction below — one
> extraction, two consumers. (2) **FFPROBE is graded too.** The block as drafted asserted only
> `FF`, which is the very shape the Task 2 text above calls out in its own words ("one graded
> line is half a guard" — the version that looked only at FF passed a mutant that removed
> FFPROBE's fallback). Two named assertions, one per variable, both derived from the same
> extraction. The `jellyfin-ffmpeg-v4l2` scan below is the third arm and goes red under the
> step-4 mutation as well. (3) The step-4 mutation therefore reports **2 failed**, not 1.
> Measured: before the `_ff_pair` deletion → `161 passed, 3 failed`; after → `164 passed, 0
> failed`; under the mutation → `162 passed, 2 failed`; restored → `164 passed, 0 failed`.
> The Mac's count moves from the 153 recorded at `test-worker.sh:350` to **164** — the box's
> count must be re-measured after Task 7 boots the new image, because the artifact gates flip
> direction on it (item 89: green names a host).

- [x] **Step 2: Run it, expect failure**

Run: `./scripts/test-worker.sh` → FAIL on both.

- [x] **Step 3: Delete the fallback**

```sh
    # The fleet's own FFmpeg, at the packaging location. No candidate list: one release
    # ran with a fallback to the old private prefix so that the image (T1) and this
    # default (T2) could deploy on different clocks without breaking a reboot -- every
    # box has booted the new image, so that window is closed (docs/12 task 8). A second
    # candidate now only risks running the wrong binary.
    FF="${FF:-/usr/bin/ffmpeg}"
    FFPROBE="${FFPROBE:-/usr/bin/ffprobe}"
```

Delete the `_ff_pair()` function and its comment.

- [x] **Step 4: Run it, expect pass; then mutation-prove it**

```bash
./scripts/test-worker.sh                     # PASS
cp configs/transcode/worker.sh "$CLAUDE_JOB_DIR/tmp/w.bak"
sed -i '' 's|FF="${FF:-/usr/bin/ffmpeg}"|FF="${FF:-/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg}"|' configs/transcode/worker.sh
./scripts/test-worker.sh                     # FAIL
cp "$CLAUDE_JOB_DIR/tmp/w.bak" configs/transcode/worker.sh
```

- [x] **Step 5: Verify the whole repo is clean of the prefix, then ship**

```bash
grep -rn 'jellyfin-ffmpeg' --include='*.sh' --include='*.md' . --exclude-dir=.git \
  | grep -v '^./docs/08' | grep -v '^./docs/09' | grep -v '^./docs/11' || echo "clean"
./scripts/16-fleet-rollout.sh --status
./scripts/16-fleet-rollout.sh --diff           # clean
./scripts/16-fleet-rollout.sh --activate       # generation #2
for b in cubox-1 cubox-2; do ssh "$b" 'systemctl restart cubox-transcode'; done
./scripts/test-worker.sh
```

Expected: a clean diff, and a green suite. **`clean` is not achievable and the grep above
cannot be empty** — measured reasoning, 2026-10-09: `jellyfin-ffmpeg` is a *substring of a
package name the purge code must spell*, so `provision-rootfs.sh` matches on
`dpkg -s jellyfin-ffmpeg7` and on `rm -rf /usr/lib/jellyfin-ffmpeg`, and this task's own test
arm matches on the literal it forbids. The remainder after this task is therefore: the purge
lines, `test-worker.sh`'s guard, and the transcripts (docs/08, docs/09) plus docs/11, which
keep their as-run paths by design. Three more measured 2026-10-09 and deliberately left, so a
reviewer does not read them as misses: `test-worker.sh:347,360` (two comments recording the
2026-10-03 measurement that the box had no `ffmpeg` on PATH, in past tense and with the
counts that follow from it), `CLAUDE.md`'s Key Constraint 2 (it explains what the retired
prefix *was*, which is the sentence that retired it), and `docs/07`'s historical decision
record. What the grep is *for* is the thing Task 6 made visible — that no **default** and no
**live** comment names the retired private prefix any more.

> **AS EXECUTED 2026-10-09 — the command list above is missing its first two invocations, and
> the generation carries two files more than its name says.** Both are narrowings of the same
> kind: an omission that would have failed loudly, and a superset that would have been
> invisible.
>
> **1. `--activate` cannot be reached without `--author` and `--stage`.** The real surface is
> `--stage <name> <dir>` (rsync a tree to the author box, then `cubox-app stage`) and
> `--activate <gen|name>` (`16-fleet-rollout.sh:12-13`, `:666-687`). Both take arguments the
> plan's list has no place for — in particular `--stage` needs the **directory** whose `etc/`
> becomes the generation, and the plan never says where that directory comes from. Recorded
> because the next reader will hit the same blank.
>
> **2. The candidate was built FROM generation 0008's tree, not from `configs/`.** That is what
> established the file set (six files plus the `.wants` symlink, which `rsync -a` carries and
> `scp -r` does **not** — `scp` dereferenced it into an 8423-byte regular file on the first
> attempt, which would have turned a symlink into a second copy of the unit). The repo's
> working-tree copies were then overlaid. The manifest diff against 0008 is exactly three
> files:
>
> | path | 0008 | 0009 | why |
> |---|---|---|---|
> | `etc/cubox-transcode/worker.sh` | `b7e8619d…` | `48a3bb94…` | **this task** |
> | `etc/cubox-transcode/transcode-ctl` | `48f12b09…` | `dba08680…` | citation + comment |
> | `etc/systemd/system/cubox-state-save.service.d/transcode-start.conf` | `228736ed…` | `0db2fb09…` | comment |
>
> The two extra files are **comment-only**, and both are repo-side edits dated **2026-10-06**
> that had never been delivered: `transcode-ctl` still said "see CLAUDE.md item 54" where the
> repo now says `docs/08` (Task 5's citation repair), and `transcode-start.conf` was missing
> the "THERE IS A THIRD PARTY" paragraph about `cubox-shared-apply`'s `post_systemd()`. They
> are in this generation because the alternative — staging only `worker.sh` — would have left
> the layer permanently behind its own repo, which is the divergence item 90 spent thirteen
> hours mis-reporting as a box fault. **Disjointness is unaffected**: neither adds a path, and
> the gate reports the same 7 `etc/` paths before and after. Named here so the generation's
> manifest is not read as containing changes its title does not mention.
>
> **3. Activated while cubox-1's worker was deliberately stopped (Task 7 step 5), and that
> produced the cleanest evidence the `/run` gate has had.** `cubox-shared-apply` on the
> activation said, in its own words:
>
> ```
> NOT starting cubox-transcode.service: /run/cubox-transcode.started says it already
> started this boot, so the stop was deliberate (systemctl start overrides)
> ```
>
> — i.e. the stop survived not only the 15-minute save timer but a **generation activation**,
> which is a second reader of the same marker (item 54's own third-party paragraph, the one
> this generation is delivering). `--apply` then converged cubox-2, which deferred its restart
> instead: `cubox-transcode.service NOT restarted: a pass is in flight; the 15-minute timer
> will retry at the next pass boundary`. Both behaviours are the designed ones — a box
> stopped on purpose, and a box mid-pass.
>
> Fleet state after: `--status` reads `applied=0009   current` on **both** boxes, and both live
> copies are `48a3bb94a9c150a3c9a7dd4f5dd12651` with **0** occurrences of `_ff_pair`.
>
> **`05-verify-boot.sh` then reported 91/92, and the one red is this task's own stop** —
> `cubox-transcode.service is 'inactive', last active 15:32:30`. That is the honest count for
> this moment, and it corrects Task 7 step 3's 90/92 exactly as diagnosed there: the **drift
> check went green on both boxes the instant the working tree and the delivered generation
> agreed**, so both earlier reds were the edit in progress and neither was a fleet fault. The
> worker is restarted after Task 7 step 6; 92/92 is the closing number.

> **CLOSED 2026-10-09 — the closing number is 92/92, measured after the reboot.** Both boxes
> took generation 0009 and both were restarted, so the 91/92 above was the deliberate stop and
> nothing else. The final `05` run is Task 7 step 3's, at 17:34:02Z, and its only post-hoc
> change is the `05` message defect that run exposed (corrected there, and in `docs/08` item
> 40): it does not touch this task. `--status` reads `applied=0009 current` on both, the live
> `worker.sh` on both is `48a3bb94a9c150a3c9a7dd4f5dd12651`, and `_ff_pair` occurs **0** times
> in the delivered file — which is what this task was for.

- [x] **Step 6: Commit**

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

**Spec coverage.** Suite/kernel targets → Task 3. FFmpeg source and location → Tasks 1 and
3. The naming strip's three categories: *deleted* → Task 5; *renamed (live)* → Tasks 2, 3, 4,
6; *not renamed* (transcripts) → Task 5 step 7. Delivery sequence steps 1–5 → Tasks 2, 3, 7,
8. Silent-failure checklist: the encoder gate → Task 3 step 10 and Task 7 step 4; `coda-vpu`
and `/dev/video*` → Task 7 step 4; the initramfs module list and the `postinst.d` silencing
→ `05`'s existing checks (unchanged by this plan, flagged below); a second `ffmpeg` on
`PATH` → Review Focus 2 and Task 3 step 10. Acceptance gate (92/92 → a real transcode →
bench) → Task 7. Rollback → Task 3 step 7 and Task 7 step 7. Out of scope (u-boot, the dead
item-69/71 code) → untouched; the native build path is **explicitly back in scope** as the
preferred route, reversing the earlier draft's decision to retire it, because its whole
justification was building FFmpeg on the device.

**Two spec items intentionally not given a task**, because neither is a change this plan
makes and both would be scope creep: the `imx6q_cpufreq` blacklist question ("fixed in
6.12?") and re-verifying that trixie's `postinst.d/initramfs-tools` silencing still works.
Both are observations to make during Task 7 step 3 — if the initramfs stops being silenced
the build gate fails loudly, and if `imx6q_cpufreq` is fixed in 6.12 the blacklist is a lie
that costs nothing.

**Placeholder scan.** No TBD/TODO. Every code step carries the code. Three steps are
mechanical sweeps over a list produced by the grep immediately above them (Task 3 steps 1–2,
Task 6 steps 1–2) — the list is generated, not deferred. Task 3 step 3 describes four
deliberate changes to a file rather than pasting it whole, because two of the four are
*deletions* from a 200-line script and the exact surviving text is the script's own.

**Type consistency.** `_ff_pair` is defined once (Task 2 step 3), consumed once (Task 2 step
3, the two `set_defaults` lines), tested once (Task 2 step 1), and deleted in Task 8 step 3
with its test updated in the same task. `/usr/bin/ffmpeg` and `/usr/bin/ffprobe` are the
same pair in Tasks 2, 3, 4, 6, 7 and 8. `FFMPEG_TAG=n9.0.2` is set in Task 1 step 1, verified
in Task 1 step 3, and consumed by Task 3 step 3 — one name, three places. The tarball name
`cubox-rootfs-trixie-armhf.tar.gz` is written in Task 3 steps 1–2 and consumed by `02`, `08`
and `verify-built-rootfs.sh`; no other task invents a name.

**Review Focus coverage.** 1 → Task 7 step 5 (an old deadlock source, measured with and
without the option). 2 → Task 3 step 10 and Task 4 step 2 (the loader assertion) plus Task 7
step 4. 3 → Task 2 step 1 (the "only the fallback present" arm). 4 → Task 2 step 1 (the
`${FF:-...}` override guard). 5 → Task 3 step 8 and Task 7 step 7. 6 → Task 1 step 2 (an
unrecognised option aborts configure) and Task 1 step 3 (the tag is confirmed newest and
pinned).

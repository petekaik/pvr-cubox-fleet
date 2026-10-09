# pvr-cubox-fleet

Two SolidRun **CuBox i4Pro** nodes, network-booted from a NAS, running an
**offline batch transcode cluster** on the i.MX6 VPU.

They are not media servers. They exist to pre-deinterlace a DVB 1080i library
once, in batch, so that the x86 Jellyfin that serves it can direct-play the
result forever after.

---

## Why this exists

The CuBox i4Pro has a hardware H.264 encoder — the i.MX6 **VPU** — and a 1 GHz
ARM core that cannot transcode video in software. That combination makes it
useful for exactly one job, and the measurements say which one:

| | measured |
|---|---|
| Live transcode, one 1080p stream | **0.30× realtime**, 348 CPU-s per 30 s of video |
| …of which the software deinterlace (`yadif`) | **58%** |
| Direct play / copy the video, transcode audio only | **1.36× realtime**, 24 CPU-s |
| Offline batch (no per-playback deadline) | **~0.33× realtime** |

So live transcoding is out — the whole library is DVB 1080i (`field_order=tt`),
which forces `yadif` onto every playback, and even with the deinterlace removed
it is 0.73×, still below realtime. A second concurrent transcode fails outright
against the CMA pool. **The answer was to stop transcoding, not to speed it up:**
run the identical pipeline once in batch, and every later viewing costs a
direct play.

The VPU FFmpeg is at `/usr/bin/ffmpeg` — the packaging location, since
2026-10-09 — and the transcode worker is its only caller. It is the reason the
fleet exists — never delete it, and never describe it as removed.

Full reasoning: [`docs/07`](docs/07-bare-metal-vs-docker-decision.md), and
`docs/08-forensic-lessons.md` items 49 and 52.

## The four tiers

Every fact has one obvious home, and **the cost of changing it is decided by
which home that is**. Naming the tiers is what keeps a cheap change cheap.

| Tier | Where | What lives there | How it ships |
|---|---|---|---|
| **T0** | The SD card | `boot.scr`: u-Boot script — server address, static IP, kernel cmdline | re-flash the card |
| **T1** | `<nas>/cubpxe/nfsroot` | Shared **read-only** Debian rootfs, plus the kernel/initrd/DTB that go over TFTP | rebuild the rootfs |
| **T2** | `<nas>/cubpxe/shared` → `/mnt/shared` | Shared **dynamic** layer: `generations/<n>/`, `current`, `apps/` | stage a generation, no reboot |
| **T3** | `<nas>/cubpxe/state/cubox-N` → `/mnt/state` | **Per-device** persistence: identity, ssh host keys, `/etc/fstab`, worker state | re-run `03-build-state.sh` |

Two rules keep this honest, and both have bitten:

- **One path, one tier.** T2 and T3 must never name the same relative path.
- **T2 is fleet-owned.** Never hand-edit it on a box; publish a generation.

`/etc` is tmpfs on every boot, seeded from an archive baked into the initramfs —
which is why per-device configuration is *delivered* by the T3 state export
rather than edited in place.

See [`docs/06`](docs/06-multi-cubox-architecture.md) for the architecture and
[`docs/02`](docs/02-storage-nfs-design.md) / [`docs/03`](docs/03-pxe-boot-design.md)
for the NFS and boot designs.

## Getting started

The scripts in `scripts/` are authoritative. `CLAUDE.md` is the working
reference — current status, the constraint list, and the forensic index.

### 1. Tell the scripts where your network is

Nothing in this repository contains a real address. Every LAN address and NAS
path is a parameter of a deployment, not part of the design, so it lives in a
gitignored `.env` and **there are no defaults** — a default would have to name
*some* host, and a box that netboots the wrong server does not come up at all.

```bash
cp .env.example .env
$EDITOR .env
```

Each script stops with an error naming the key it is missing rather than
guessing. `.env.example` documents every key and what it means.

### 2. Prepare the NAS, then bootstrap

```bash
# One-time, on Backup-NAS
./scripts/02-prepare-pxe.sh

# Bootstrap rootfs, built on the Mac under Docker + qemu. Needed once, to get a
# CuBox far enough up to build its own.
./scripts/01-build-rootfs.sh
./scripts/02-prepare-pxe.sh --deploy
./scripts/04-flash-cubox.sh cubox-1 --builder
# ... insert the card, netboot cubox-1 ...
./scripts/05-verify-boot.sh cubox-1
```

### 3. From then on, build natively

Building on the device is far faster and has none of qemu's silent failure
modes:

```bash
./scripts/07-build-native.sh cubox-1     # ~40 min, must be detached
./scripts/08-publish-rootfs.sh cubox-1
./scripts/05-verify-boot.sh cubox-1
```

**Both build paths run the same `configs/rootfs/provision-rootfs.sh`,** and both
must carry the same site values into it — the Mac path via `docker run -e`, the
native path via the launch environment. A value that reaches one and not the
other bakes a wrong address into an image, silently. When you add a key, add it
to both.

> **A native build takes ~40 minutes and the FFmpeg step is most of it.** Launch
> it detached (`nohup … & disown`); a dropped terminal kills it. A failure
> *after* FFmpeg re-clones and recompiles all of it — the resume only covers
> failures inside FFmpeg. See `docs/08` for the rest of the traps.

## Scripts

| | |
|---|---|
| `01-build-rootfs.sh` | Build the shared rootfs on the Mac (Docker + qemu, armhf) |
| `02-prepare-pxe.sh` | Prepare/verify the PXE + NFS host on Backup-NAS |
| `03-build-state.sh` | Create or refresh one device's T3 state export |
| `04-flash-cubox.sh` | Write a boot card (SPL, u-Boot, templated `boot.scr`) |
| `05-verify-boot.sh` | The three-valued health gate, per box |
| `06-extend-rootfs-ffmpeg.sh` | Mac/emulated build — the fallback when no CuBox is up |
| `07-build-native.sh` | Build the rootfs natively on a CuBox |
| `08-publish-rootfs.sh` | Publish a built rootfs to the NAS and re-seed TFTP |
| `09-vpu-bench.sh` | **Diagnostic.** VPU throughput and concurrency, on a box |
| `10-probe-offline-transcode.sh` | **Diagnostic.** The offline-cluster questions, on a box |
| `11-transcode-verify.sh` | Fleet coverage: is every recording DONE, or owned by one box? |
| `12`/`13`/`14-*.sh` | **Diagnostics.** Buffer, corruption and full-length experiments |
| `16-fleet-rollout.sh` | Operator surface for the T2 shared layer: `--diff`, `--activate`, `--clean`, `--status` |
| `fleet-env.sh` | The only loader of `.env`. Sourced, never executed |

`06` was called `06-build-jellyfin.sh` until 2026-10-09. What it adds is the
**VPU FFmpeg**, not Jellyfin — the server was dropped on 2026-09-25, and the
name outlived it. It keeps the `06` number because the number, not the
descriptive half, is what the docs and the forensic items cite; only the tail
changed.

### `05-verify-boot.sh` is three-valued, and that matters

`[FAIL]` is real. `[????]` means **re-run** — the check could not be *run*
(a dropped ssh, an unmounted export), which is a different situation from a
check that ran and found the box broken. A verifier that reports a transient
network fault as a content failure of the box is a verifier you learn to ignore.

## Tests

All offline, no box required:

```bash
for t in scripts/test-*.sh; do bash "$t"; done
```

They are **hermetic** — every one passes with no `.env` at all, and that is a
property worth keeping. Note that `env -i` does *not* achieve it: `fleet-env.sh`
resolves `.env` from the script's own location, so a test must set the site
values it depends on explicitly.

`scripts/test-shared-apply.sh` is the one exception: it needs a CuBox.

## Documentation

| | |
|---|---|
| `CLAUDE.md` | Working reference: current status, constraints, forensic index |
| [`docs/01`](docs/01-target-cubox-specs.md) | Target hardware specs |
| [`docs/02`](docs/02-storage-nfs-design.md) | Storage and NFS design |
| [`docs/03`](docs/03-pxe-boot-design.md) | PXE/TFTP boot design |
| [`docs/05`](docs/05-troubleshooting.md) | Troubleshooting, by symptom |
| [`docs/06`](docs/06-multi-cubox-architecture.md) | The four-tier architecture |
| [`docs/07`](docs/07-bare-metal-vs-docker-decision.md) | Bare metal vs Docker on this board |
| [`docs/08`](docs/08-forensic-lessons.md) | **The forensic record** — ~100 numbered items, each a defect and what it cost |
| [`docs/09`](docs/09-deployment-plan-history.md) | The original deployment plan, kept as a record |
| [`docs/10`](docs/10-audit-2026-10-06.md) | The 2026-10-06 audit |

**`docs/08` is the one to read.** Nearly every constraint in `CLAUDE.md` cites
an item there, and the items are written to be worth reading on their own — the
symptom, the wrong explanation that was believed first, and the measurement that
settled it.

`docs/09` is the **original plan, not a description of what was built.** Several
of its central choices were abandoned after measurement (overlayfs over NFS,
HTTP boot, per-device overlay trees). Where it and the scripts disagree, the
scripts are right.

## Related projects

- **sentinel** — the fleet monitor: health checks, the drift store, and the
  dashboard. It holds the private half of the keypair whose public half is
  `configs/rootfs/monitor_id.pub`. It is not published, so there is no link. The
  dependency runs one way: **the monitor may depend on the fleet; the fleet must
  not depend on the monitor.**
- **[qnap-pvr](https://github.com/<GITHUB_USER>/qnap-pvr)** — the existing
  TVH/postproc Docker stack on Storage-NAS. This fleet *reads* its recordings
  over NFS and does not modify them.
- **[qnap-driver-builder](https://github.com/<GITHUB_USER>/qnap-driver-builder)** —
  builds the DVB kernel modules QTS's stock kernel omits, which is what makes the
  tuner on Storage-NAS work at all. NAS-side, and independent of this fleet.

## Notes for a reader deploying this elsewhere

- **The site values are the only thing you must change.** If you find yourself
  editing an address into a script, the `.env` mechanism has failed — say so
  rather than working around it. The `<GITHUB_USER>` in the links above is one of
  them: the handle is the operator's, not the design's.
- **`configs/rootfs/monitor_id.pub` is a real public key** and is tracked on
  purpose. The matching private key is not in this repository and never should
  be.
- **Two documents are deliberately not published**: `docs/00-network-baseline.md`
  and `prompt-deploy-cubox.txt` are inventories of one particular LAN rather than
  descriptions of the design. They are gitignored, not deleted.
- The `.env` file is named exactly in `.gitignore`, never `.env*` — that glob
  would swallow the committed `.env.example` and a fresh clone would have no
  template.

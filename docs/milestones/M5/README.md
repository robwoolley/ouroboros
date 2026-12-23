# M5: ros-image-core cold seed and warm rebuild

Status: done · Gate: T04, T05, T06, T08

## Objective

The first full builds: `ros-image-core` for `qemux86-64` from an empty cache
(cold seed), then the same sources again (warm), proving the cache works and
setting the first time and hit-rate figures.

The gate is spec section 6: the seed completes and uploads sstate, downloads
and a manifest (T04); a warm build takes under 60 minutes with under 5% sstate
misses (T05); oe-core objects the Yocto CDN has come from it (T06, D34); and a fetch of
everything succeeds with only our download mirror (T08).

## Method

Four things found in M4 shape the plan:

- **Layers follow branches.** Only oe-core, bitbake, meta-yocto and
  meta-openembedded are pinned by the upstream kas files. meta-ros, meta-clang,
  meta-clang-revival, meta-intel-realsense, meta-python-ai,
  meta-virtualization, meta-zenoh and meta-qt6 are not, so two runs can build
  different sources. All are locked first (T5.1).
- **Restored tasks fetch nothing.** A recipe restored from sstate downloads no
  sources, so they never reach our mirror and T08 would fail. The seed also
  fetches everything with `bitbake --runall=fetch` (T5.2).
- **A seed runs for hours.** It gets its own workflow with a 480-minute limit
  (T5.2). Login renewal is proven only over about 20 minutes.
- **A timed-out step saves no hash database.** The seed must stop bitbake
  cleanly before any step limit (T5.2).
- **Interruption handling is M6.** A reclaimed Spot instance keeps what was
  already uploaded but loses the hash database. The cold seed runs on the
  on-demand pool (D31).

Order: T5.1 first; T5.2 to T5.5 in parallel after it; then the paid runs T5.6
and T5.7; T5.8 last. Writing T5.1 to T5.5 costs nothing beyond pull-request
checks. Each paid run needs Rob's OK. Before the seed:

1. Short Spot runs to check T5.3, T5.4 and T5.5 after they merge.
2. A short on-demand run: that pool has never been used (M3; method in T5.2).
3. A renewal test over more than an hour, so that a failure does not first show
   in the seed (T5.2).

Not in M5: Spot interruption handling and automatic retry (M6); pruning (M7);
a build matrix, so jobs beyond the runner cap being dropped does not yet bite;
push and pull-request triggers for `build.yml`; a weekly schedule for the
seed. CloudWatch build metrics and `logs/<run-id>/` in S3 move to M7
(D32).

Cost, a guess until measured: a cold seed of 2 to 6 hours on on-demand is a few
dollars, with a ceiling of about $9 an attempt at the watchdog limit; warm
builds on Spot are under a dollar each. The budget is $100 a month; it showed
$2.43 spent when the M4 verifier read AWS Budgets.

## Decisions

D29 to D33 in [decisions.md](../../decisions.md) were accepted on 2026-12-22.

Also for Rob before the seed: T04 asks for an empty bucket, and the bucket
holds the M4 test objects. Deleting them needs Rob's OK at that point.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T5.1 Lock every layer | container-build, workflows | done | [T5.1](T5.1-lock-layers.md) |
| T5.2 Seed workflow and full fetch | workflows | done | [T5.2](T5.2-seed-workflow.md) |
| T5.3 Build accounting in the job summary | workflows, container-build | done | [T5.3](T5.3-build-accounting.md) |
| T5.4 Minimal manifest | cache-ops, workflows | done | [T5.4](T5.4-manifest.md) |
| T5.5 Downloads-mirror test mode | container-build, workflows | done | [T5.5](T5.5-downloads-mirror-mode.md) |
| T5.6 Cold seed | orchestrator | done | [T5.6](T5.6-cold-seed.md) |
| T5.7 Warm rebuild | orchestrator | done | [T5.7](T5.7-warm-rebuild.md) |
| T5.8 Verify M5 | verifier | done | [T5.8](T5.8-verify.md) |
| T5.9 Mirror shallow git sources | container-build | done | [T5.9](T5.9-shallow-mirror.md) |

## Implementation

T5.1 to T5.5 are merged. Before the seed, short runs on GitHub covered the on-demand pool, the shared
host steps, the seed workflow with its manifest, the mirror-only mode (passing
and failing) and an OIDC login after 330 minutes; the task files have the
targets and run numbers. The cold seed (T5.6) passed at the first
attempt in 2 h 6 min. The warm rebuild (T5.7) took
10 minutes with 3 of 4273 sstate tasks missed. The gate passed after T5.9; see below.

## Gate result

**PASS** on 2026-12-23 (verifier, `main` at b143999): T08 was run again and
passes. T04, T05 and T06 stand from the first run at 504ed5e, as the only code
change since, T5.9 (which downloads are mirrored), leaves task signatures
alone. Those runs built fe3ee11, which differs from 504ed5e only in docs.

| Test | Result | Evidence |
| --- | --- | --- |
| T04 Cold seed | pass (first run) | run 51333612842 |
| T05 Warm build | pass (first run) | run 51362835512; the second seed 51396729790 at b143999 also missed 3 of 4273 |
| T06 Yocto mirror use (D34) | pass (first run) | as below |
| T08 Downloads mirror | pass | run 51401257200: only our mirror, CDN and cache writes off; 715 `do_fetch` tasks, none failed; uninative fetched |

The mirror that passed was filled by the cold seed and the second seed; a
single cold seed with T5.9 has not been run. No instance was left running. AWS
Budgets showed $3.05 of $100, which lags behind.

### First run

**FAIL** on 2026-12-23 (verifier, `main` at 504ed5e): T04, T05 and T06 pass,
T08 fails.

| Test | Result | Evidence |
| --- | --- | --- |
| T04 Cold seed | pass | run 51333612842: empty cache, 2 h 6 min; sstate, downloads, hash database and manifest uploaded, 0 failed |
| T05 Warm build | pass | run 51362835512: 10 min, 3 of 4273 sstate tasks missed |
| T06 Yocto mirror use (D34) | pass | all 732 `core` objects in our bucket that the warm run could have used were asked of the CDN: 253 are there, 479 are not. The 479 matches the accounting's count from our cache; the 253 are among its 1196 from the CDN |
| T08 Downloads mirror | **fail** | run 51367269019: 5 of 715 `do_fetch` tasks failed with `NetworkAccess` |

- **T08:** the mirror has no `gitshallow_` tarball for `binutils` or `glibc`.
  Likely cause, from reading the code and not reproduced:
  `mirror_updates.bbclass` copies only a git source's `fullmirror` tarball, and
  these recipes use a shallow one (`fullshallow`). Fix: T5.9.
- T06 was checked after the warm run, and which objects came from our cache is
  inferred from matching counts.
- After the run no instance was left running. AWS Budgets showed $3.05 of $100
  spent; billing lags, so the day's runs may not all be in it.
- Seen, not a failure: the seed built at least 253 `core` objects that the CDN
  serves now. Why has not been investigated.

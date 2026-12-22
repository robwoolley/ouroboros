# M4: Cache plumbing

Status: done · Gate: a `zlib-native` build uploads its sstate and `.siginfo` to S3 when `CACHE_WRITE=1`, and makes no S3 writes otherwise

## Objective

Builds read sstate from the Yocto CDN and then from our S3 bucket, and
downloads from our bucket and then upstream. Trusted builds write back as tasks finish. The container never
holds AWS credentials.

## Method

The original plan had bitbake talk to S3 itself, with boto3 in the image. That
needs credentials inside the container, which D19 rules out. D27 has the runner
host move the data instead:

```
before the build   host: S3 sstate/<release>/, downloads/  ->  NVMe mirror directory
during the build   sstate reads: local, Yocto CDN, then file:// mirror
                   download reads: local, file:// mirror, then upstream
                   bitbake writes: finished object -> outbox (CACHE_WRITE=1)
                   host: outbox -> S3, in a loop
after the build    host: last upload, then hashserv/<release>/db.sqlite.zst
```

- `ci/kas/mirrors.yml` and `mirror-cdn.yml`: for sstate, the Yocto CDN and then the
  `file://` mirror; for downloads, our mirror and then upstream; hash equivalence with Yocto's server upstream (T4.1).
- `ci/layers/meta-ros-ci/`: OE4T's `mirror_updates.bbclass` (MIT), reduced to
  `file://` (T4.2).
- `ci/kas/cache-write.yml`: turns the class on, trusted builds only (T4.3).
- `ci/scripts/cache-sync.sh`: the host side, using the `aws` CLI and OIDC (T4.4).
- `.github/workflows/build.yml` and `ci/scripts/build.sh` (T4.5).

Two separate controls stop untrusted writes. The build adds `cache-write.yml`
only when `CACHE_WRITE=1`, and the job assumes the write role only then. The
write role's trust policy accepts only `build.yml` and `cache-seed.yml` on
`main` (D20). For pull requests and branches the trust policy holds even if the
first control is wrong. On `main` both depend on `CACHE_WRITE`, so
`cache-sync.sh` also refuses to upload unless it is `1`.

## Facts that shape the tasks

- The cache is split by Yocto release (D28): M4 uses only `wrynose`, but the key
  layout is in place for more combinations. Two things must be solved before a
  second ROS distro or a third release: a pending build of one distro can be
  cancelled by another in the same queue, and more than two release queues can
  exceed the Spot cap of 2, where extra jobs are dropped.

- The CI roles' sessions last one hour and a seed may run eight. The upload loop
  must renew its credentials through OIDC (T4.4).
- The write role's `job_workflow_ref` pin has never been used in a real run.
  M4 is its first test, and it can only happen from `main`.
- A concurrency group keeps one running and one pending run and cancels older
  pending ones (seen in T3.7). Serialized builds therefore skip some pushes to
  `main`: the newest one runs, which is acceptable for a cache.
- Copying the cache out to a GitHub-hosted runner costs internet egress and may
  not fit its disk, so the S3 copy runs only on `ouroboros-spot`.

- Everything the container writes is hostile input to the host steps that hold
  credentials: the outbox, the hashserv database, the logs, and the repository copy
  under `WORKDIR` (T4.4, T4.5).
- **Accepted for M4, decide before M5:** some layers in the build follow branches
  rather than commits (T1.3), so a cache-writing build trusts whatever those
  branches hold that day. `kas lock` would pin them.
- Comments in `ci/container/Dockerfile`, `spot-watch.sh` and `bb-spot.sh` still
  describe boto3 or uploads from the class. Correct each when its file is next
  changed.

## Carried over from M3

Jobs beyond a pool's cap are dropped, not queued: the scale-up Lambda rejects
the message at the cap, the queue retries it 3 times with a 30 s visibility
timeout, and then it goes to the dead-letter queue while the job stays queued
with no runner. **For M4:** `build.yml` has one job, no matrix, and a concurrency
group, so it cannot exceed the cap by itself. The retry setting is decided when a
matrix or parallel pull-request builds are first planned (M5). A build workflow
must not assume excess jobs wait.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T4.1 Mirrors fragment | container-build | done | [T4.1](T4.1-mirrors-fragment.md) |
| T4.2 meta-ros-ci layer | container-build | done | [T4.2](T4.2-meta-ros-ci-layer.md) |
| T4.3 Cache-write fragment | container-build | done | [T4.3](T4.3-cache-write-fragment.md) |
| T4.4 Host cache sync and hashserv save/restore | workflows | done | [T4.4](T4.4-host-cache-sync.md) |
| T4.5 Build workflow skeleton | workflows | done | [T4.5](T4.5-build-workflow.md) |
| T4.6 Verify M4 | verifier | done | [T4.6](T4.6-verify.md) |

Order: T4.1 and T4.2 in parallel; T4.3 after T4.2; T4.4 can start with them;
T4.5 needs all four; T4.6 last. T4.1 to T4.4 cost nothing. Money starts with the
`build.yml` dispatches on `ouroboros-spot`, each of which needs Rob's OK.

## Implementation

- `ci/kas/mirrors.yml` and `mirror-cdn.yml`: read from local `file://` mirrors
  and the Yocto CDN; `websockets` 10.4 hash-pinned in the image (T4.1).
- `ci/layers/meta-ros-ci/`: `mirror_updates.bbclass` writes new sstate objects
  and downloads to a local outbox (T4.2), turned on by
  `ci/kas/cache-write.yml` (T4.3).
- `ci/scripts/cache-sync.sh` and `.py`: the host copies the cache in, uploads
  the outbox during the build and saves the hash database (T4.4).
- `.github/workflows/build.yml` and `ci/scripts/build.sh`: the dispatched build
  on `ouroboros-spot` (T4.5).

## Gate result

**PASS**, 2026-12-22, at commit `94d8b0b` (sandbox). Runs are under
`https://github.com/robwoolley/ouroboros/actions/runs/<id>`.

| Check | Result | Evidence |
| --- | --- | --- |
| Writes off make no S3 change | pass | 51149594529: bucket empty before and after |
| Writes on upload sstate, `.siginfo`, sources, hash database | pass | 51151185577: 18 files and the database; the saved database passed an integrity check |
| Read back from our cache | pass | 51156164390, CDN off: 8 of 8 sstate objects; bucket unchanged |
| Yocto CDN | pass | 51135243526: 8 of 8 from the CDN |
| Credential renewal and upload during the build | pass | 51159130364 (`glibc`, 900 s sessions): 740 files uploaded, none failed (job log); S3 object times show 52 written after the first session expired and before the build ended |
| Target package archives uploaded | pass | 51159130364: `glibc` package, packagedata, package_qa and package_write_rpm |
| No credentials in the container | pass, with limits | Printed environment and a local `crops-run.sh` test with dummy values; token file checked by reading the code |
| Signatures with and without `cache-write.yml` | pass | `zlib-native`: 26 of 26 identical |
| Isolation (T03) | pass, one known exception | The OIDC smoke test (51151261875, dispatched on `main`, not a pull-request job) refused the write; `check-iam-trust.sh` passed every role check but exits 1 because the account has the operator IAM user (open since M2) |
| Nothing left running | pass | No instances or volumes |

The `verifier` ran
51149594529, 51151185577, 51156164390 and the smoke test; the orchestrator ran
51135243526 (which the verifier checked) and 51159130364 (checked by the
orchestrator only).

**Timings:** queue to job start 1 to 2 minutes. `zlib-native` jobs about 3
minutes; `glibc` 21 minutes (8 of 340 sstate objects from mirrors, 740 files and
1.2 GB uploaded). The cache pull took 1 to 2 seconds per prefix, for at most
16 sstate files and 2 downloads, which says nothing about a large cache. Cost is estimated at well under $1 and not yet checked in
billing.

### Open after M4

- Public job logs show each runner's EC2 instance ID, because the runner is
  named after it (M3 setup). Not yet decided.
- Trusting the Yocto CDN and hash-equivalence server in cache-writing builds is
  not yet recorded as a decision; needed before M5.
- Reading sources from our `downloads/` mirror has not been exercised.
- `ros-image-core` signature setup has not been timed on a runner.

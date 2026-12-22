# M4: Cache plumbing

Status: in_progress · Gate: a `zlib-native` build uploads its sstate and `.siginfo` to S3 when `CACHE_WRITE=1`, and makes no S3 writes otherwise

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
| T4.1 Mirrors fragment | container-build | in progress | [T4.1](T4.1-mirrors-fragment.md) |
| T4.2 meta-ros-ci layer | container-build | todo | [T4.2](T4.2-meta-ros-ci-layer.md) |
| T4.3 Cache-write fragment | container-build | todo | [T4.3](T4.3-cache-write-fragment.md) |
| T4.4 Host cache sync and hashserv save/restore | workflows | in progress | [T4.4](T4.4-host-cache-sync.md) |
| T4.5 Build workflow skeleton | workflows | todo | [T4.5](T4.5-build-workflow.md) |
| T4.6 Verify M4 | verifier | todo | [T4.6](T4.6-verify.md) |

Order: T4.1 and T4.2 in parallel; T4.3 after T4.2; T4.4 can start with them;
T4.5 needs all four; T4.6 last. T4.1 to T4.4 cost nothing. Money starts with the
`build.yml` dispatches on `ouroboros-spot`, each of which needs Rob's OK.

## Implementation

Not started.

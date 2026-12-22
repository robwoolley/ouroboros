# M4: Cache plumbing

Status: todo · Gate: a `zlib-native` build uploads its sstate and `.siginfo` to S3 when `CACHE_WRITE=1`, and makes no S3 writes otherwise

## Objective

Builds read sstate and downloads from the Yocto CDN and then S3, and trusted
builds write back after every task.

## Method

- `ci/kas/mirrors.yml`: `SSTATE_MIRRORS` with the Yocto CDN first, then
  `s3://${CI_BUCKET}/sstate/PATH`; `SOURCE_MIRROR_URL` + `own-mirrors` for
  downloads; `BB_SIGNATURE_HANDLER = "OEEquivHash"`, `BB_HASHSERVE = "auto"`
  with Yocto's server upstream.
- `ci/kas/cache-write.yml`: `mirror_updates`, `UPDATE_SSTATE_MIRROR`,
  `UPDATE_DOWNLOADS_MIRROR`, `BB_GENERATE_MIRROR_TARBALLS = "1"`.
- `ci/layers/meta-ros-ci/`: `mirror_updates.bbclass` and its `s3session`
  helper ported from OE4T tegra-demo-distro with the licence header kept.
  (meta-ros's `awsci.yml` uses the same class from tegra-demo-distro.)
- Phase-1 hashserv: restore `hashserv/db.sqlite.zst` before the build, save
  it after trusted builds, jobs serialized in a concurrency group.
- boto3 in the image.

## Carried over from M3

Jobs beyond a pool's cap are dropped, not queued: the scale-up Lambda rejects
the message at the cap, the queue retries it 3 times with a 30 s visibility
timeout, and then it goes to the dead-letter queue while the job stays queued
with no runner. Before a build matrix wider than the pool exists (T4.5), decide
between the module's job-retry setting and a longer visibility timeout with more
receives. A build workflow must not assume excess jobs wait.

## Planned tasks

T4.1 mirrors fragment · T4.2 meta-ros-ci layer · T4.3 cache-write fragment ·
T4.4 hashserv save/restore · T4.5 build workflow skeleton · T4.6 verify

## Implementation

Not started.

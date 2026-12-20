# M5: ros-image-core cold seed and warm rebuild

Status: todo · Gate: T04, T05, T06, T08

## Objective

The first real builds: `ros-image-core` for `qemux86-64` from an empty
bucket (cold seed), then the same commit again (warm), proving the cache
works and setting the time and hit-rate baseline.

## Method

- `build.yml` and `cache-seed.yml` on `ouroboros-spot`, running
  `bb-spot.sh ros-image-core` through crops-run.sh, with on-demand retry on
  exit 75 and `timeout-minutes` of 120 (builds) and 480 (seed).
- Job summary with bitbake's sstate summary; buildstats and logs to
  `logs/<run-id>/`; build metrics to CloudWatch.
- `write-manifest.sh` minimal version, so manifests exist before the pruner.
- T08 with `BB_NO_NETWORK = "1"` and only the S3 mirror.
- Record cost per cold and warm build in the milestone README.

## Planned tasks

T5.1 build and seed workflows · T5.2 job summary and metrics · T5.3 cold seed
· T5.4 warm rebuild · T5.5 downloads-mirror test · T5.6 verify

## Implementation

Not started.

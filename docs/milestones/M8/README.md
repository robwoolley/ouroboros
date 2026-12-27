# M8: Expand

Status: in progress · Gate (D51): `desktop-full` builds and rebuilds warm; `ros-image-core` still meets T05; a sync PR is built read-only

## Objective

Grow from one image to what meta-ros needs: the `desktop-full` packages, and a
build of each superflore sync PR before it is merged. Still one release, one
distro and one machine.

## Method

- **Desktop first.** A separate profile with its own cache, so that nothing
  changes for `ros-image-core` (D47 to D50). The code (T8.1) and the paid runs
  (T8.2) are separate tasks.
- **Then sync PRs** (T8.4), polled from ouroboros by a workflow that cannot
  write the cache (D52).
- **World is sized, not built** (T8.5). Its cost is unknown until `desktop-full`
  has real figures.
- **Upstream** (T8.6): report what M8 works around, and test CROPS PRs that
  already exist.

Left out of M8 (D53):

- **Moving the workflows to ros/meta-ros.** The runners and the AWS roles accept
  only this repository, and a workflow called from meta-ros runs as meta-ros, so
  it would need a new GitHub App installation and new trust policies. Polling
  gives most of the benefit without that.
- **An always-on hashserv** (A5). It is a fixed monthly cost to let builds of
  one cache run side by side. Reconsider when builds regularly wait in the queue.
- More releases, distros and machines.

Cost: T8.1, T8.3 and T8.5 use no paid runner. T8.2 is a handful of Spot runs at
a dollar or two each (estimate), plus up to about $5 for each on-demand retry
after an interruption. T8.4 adds a recurring cost only if Rob turns its
schedule on. Each paid run needs Rob's OK,
except `parse.yml` runs (T8.9) up to $5 a month in total (D57).

## Decisions

D46 to D54 were accepted on 2026-12-24, D55 on 2026-12-25, D56 and D57 on
2026-12-26, D58 on 2026-12-27.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T8.1 Desktop profile | container-build, workflows, cache-ops (manifest key) | done | [T8.1](T8.1-desktop-full.md) |
| T8.2 Build desktop-full on the runners | orchestrator | done | [T8.2](T8.2-desktop-runs.md) |
| T8.3 Prune the desktop cache | cache-ops, workflows | todo | [T8.3](T8.3-prune-desktop.md) |
| T8.4 Build superflore sync PRs | workflows, container-build | in progress | [T8.4](T8.4-sync-pr-builds.md) |
| T8.5 Size the ROS world build | container-build | done | [T8.5](T8.5-ros-world.md) |
| T8.6 Upstream contributions | orchestrator, container-build | todo | [T8.6](T8.6-upstream.md) |
| T8.7 Verify M8 | verifier | todo | [T8.7](T8.7-verify.md) |
| T8.8 A wider Spot pool | infra | done | [T8.8](T8.8-spot-capacity.md) |
| T8.9 Parse checks on the Spot runners | workflows | in progress | [T8.9](T8.9-parse-workflow.md) |

Order: T8.1, then T8.2. T8.4 after T8.1, since both change `build.sh` and the
build action. T8.3 after T8.2 and the M7 gate. T8.5 after T8.2. T8.6 at any
time. T8.7 last, and not before the M7 gate.

T7.4 allows no merges between its two rebuilds (from about 2027-01-06): hold M8
merges and desktop writes for that time.

## Implementation

T8.1 is done: the `desktop` profile resolves `desktop-full` in local parses and
built `zlib-native` through `build.sh` in the build image. `desktop-full` has built and
rebuilt warm on the runners (T8.2). World is sized (T8.5): it resolves only with
about 100 packages skipped, and building it is future work.

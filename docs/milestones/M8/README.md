# M8: Expand

Status: todo · Gate: Rob's call

## Objective

Grow from one image on one machine to what meta-ros needs.

## Method (candidates)

- A `desktop-full` image, then the ROS world build (`world.yml`).
- The sync-PR trigger: build superflore sync branches.
- Move workflows to ros/meta-ros, or call ouroboros from there.
- Always-on hashserv (A5) if spend allows.
- Upstream CROPS changes: arm64 images, an ubuntu-24.04 image.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T8.1 Build desktop-full | container-build, workflows | todo (needs D46 to D50) | [T8.1](T8.1-desktop-full.md) |

## Implementation

Not started.

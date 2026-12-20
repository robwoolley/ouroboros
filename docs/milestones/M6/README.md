# M6: Spot resilience

Status: todo · Gate: T07

## Objective

A Spot interruption mid-build stops bitbake cleanly, keeps the sstate of
finished tasks, exits 75, and the retry finishes on on-demand.

## Method

- `spot-watch.sh` and `bb-spot.sh` (already in `ci/scripts/`, tested against
  a fake bitbake) running inside the CROPS container; confirm bitbake gets
  SIGINT in the foreground there.
- AWS Fault Injection Service action
  `aws:ec2:send-spot-instance-interruptions` on a sandbox runner mid-build.

## Planned tasks

T6.1 integration in the container · T6.2 FIS experiment template ·
T6.3 interruption test · T6.4 verify

## Implementation

Not started.

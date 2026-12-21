# M6: Spot resilience

Status: todo · Gate: T07

## Objective

A Spot interruption mid-build stops bitbake cleanly, keeps the sstate of
finished tasks, exits 75, and the retry finishes on on-demand.

## Method

- `bb-spot.sh` (already in `ci/scripts/`, tested against a fake bitbake)
  running inside the CROPS container; confirm bitbake gets SIGINT in the
  foreground there. `spot-watch.sh` runs on the runner host (D24: the
  container cannot reach the metadata service) and writes a flag file in the
  workdir that `bb-spot.sh` reads; adapt both scripts and their tests, and
  start `spot-watch.sh` from the runner AMI or the job's host-side step.
- AWS Fault Injection Service action
  `aws:ec2:send-spot-instance-interruptions` on a sandbox runner mid-build.

## Planned tasks

T6.1 integration in the container · T6.2 FIS experiment template ·
T6.3 interruption test · T6.4 verify

## Implementation

Not started.

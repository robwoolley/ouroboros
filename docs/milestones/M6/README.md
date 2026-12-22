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
  Harden it while moving: `curl --max-time` on every metadata call (a dropped
  packet can hang a call for the TCP timeout), and a visible warning at startup
  if the token cannot be fetched, because after T3.4 the copy still started by
  `bb-spot.sh` inside the container fails open and silently (it cannot read the
  metadata service and so never signals an interruption).
- AWS Fault Injection Service action
  `aws:ec2:send-spot-instance-interruptions` on a sandbox runner mid-build.

- On interruption, drain the outbox and run `hashserv-save` before the instance
  goes. Until then an interrupted job's database changes are lost, though its
  uploaded objects survive.

## Planned tasks

T6.1 integration in the container · T6.2 FIS experiment template ·
T6.3 interruption test · T6.4 verify

## Implementation

Not started.

# infra/packer/runner-ami

The runner host image for M3 (T3.2). See
[docs/milestones/M3/T3.2-runner-ami.md](../../../docs/milestones/M3/T3.2-runner-ami.md).

Ubuntu 22.04 with Docker CE, the GitHub Actions runner (preinstalled, pinned),
AWS CLI v2, an NVMe formatter, the start-runner service, a root-owned host
watchdog and a `DOCKER-USER` firewall rule. The AMI replaces the module's user
data (`enable_userdata=false`, T3.3).

## Build (only with Rob's OK, spec 7.3)

Needs: Packer (the pinned `amazon` plugin comes from `packer init`), the
**Session Manager plugin** for the AWS CLI on the machine running Packer
(<https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html>),
and AWS credentials through `AWS_PROFILE`. The calling identity needs permission
to launch and stop an instance, create and delete a temporary key pair, security
group, IAM role and instance profile, start SSM sessions, and create the AMI and
snapshot; that IAM policy is not part of this task.

```sh
cd infra/packer/runner-ami
cp runner-ami.pkrvars.hcl.example runner-ami.pkrvars.hcl   # git-ignored; fill in
./check-versions.sh
packer init .
packer fmt -check .
packer validate -var-file=runner-ami.pkrvars.hcl .
packer build   -var-file=runner-ami.pkrvars.hcl .          # costs money; Rob's OK
```

Cost: an `m6id.large` for about 15 minutes (a few cents), plus a 50 GiB gp3
snapshot (a couple of dollars a month while an AMI exists; deregister old AMIs and
delete their snapshots by hand, with Rob's OK).

## Pins (reviewable; the build fails closed on a mismatch)

| What | Pin | Where it came from (read 2026-12-21) |
| --- | --- | --- |
| Base AMI | Canonical's AWS owner id (in `versions.pkr.hcl`), name `ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*`, newest match | Canonical's published owner id and naming scheme |
| Docker apt key | `9DC858229FC7DD38854AE2D88D81803C0EBFCD88`, file `files/docker-apt.asc` (one key) | Docker's key file from `download.docker.com`; fingerprint matches the one in Docker's Ubuntu install guide |
| docker-ce, docker-ce-cli | `5:29.10.2-1~ubuntu.22.04~jammy` | newest in Docker's `jammy` `stable` Packages index |
| containerd.io | `2.4.3-1~ubuntu.22.04~jammy` | same index |
| Actions runner | `2.339.1`, SHA-256 `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` | GitHub release API digest for `actions-runner-linux-x64-2.339.1.tar.gz`; a download here hashed to the same value |
| AWS CLI v2 | `2.44.5`, key `FB5DB77FD5C118B80511ADA8A6310ACC4672475C` (`ci/container/aws-cli-team.asc`, unchanged) | same pins as `ci/container/Dockerfile`; `check-versions.sh` compares them |
| Packer `amazon` plugin | `1.8.4` | latest release of hashicorp/packer-plugin-amazon |
| Module the start logic derives from | github-aws-runners `8.1.2` (also an AMI tag) | `images/start-runner.sh` and `modules/runners/templates/start-runner.sh` at that tag |

Bumping any of these is a reviewed PR that updates `versions.pkr.hcl` and this
table. The Docker pins age: when `apt` no longer has the pinned version the build
fails, which is the signal to bump.

## What is in the image

- **User `runner`**: non-root, in the `docker` group, no sudo, password locked.
  The runner lives in `/opt/actions-runner` (owned by `runner`).
- **`ouroboros-nvme.service`**: formats the instance-store NVMe (xfs; RAID 0 if
  there are several) and mounts it at `/mnt/nvme`, owned by `runner`. With no
  instance store it logs that and leaves `/mnt/nvme` as a directory on the root
  volume.
- **`ouroboros-docker-user-fw.service`**: after Docker starts (and on every Docker
  restart), inserts a `DOCKER-USER` rule dropping forwarded traffic to
  `169.254.169.254` (and the IPv6 equivalent when Docker's IPv6 chain exists).
  Nothing is written to disk, no extra package, no listener. Second layer for D24;
  the IMDS hop limit of 1 is the first. It protects the unprivileged build
  container only.
- **`ouroboros-start-runner.service`** (`/usr/local/sbin/ouroboros-start-runner`):
  see below.
- **`ouroboros-watchdog.timer`**: every five minutes a root-owned script powers
  the host off once uptime reaches `/etc/ouroboros/watchdog.env` `MAX_MINUTES`
  (default 540, variable `watchdog_max_minutes`). It is an accident bound only;
  a workflow can stop it (see "Trust").
- **Docker**: `/etc/docker/daemon.json` pins the default bridge to
  `172.17.0.1/16` (no overlap with the storage stack's VPC, `10.42.0.0/16` by
  default; re-check if `vpc_cidr` changes). The daemon does not default to host
  networking and no TCP socket is exposed. The build fails if anything listens on
  TCP other than sshd, so nothing listens on the bridge gateway; sshd and the SSM
  agent are disabled in the image.
- **`/opt/ouroboros/spot-watch.d`**: empty and unused. The job starts
  `ci/scripts/spot-watch.sh` from its own checkout (D35), so nothing is baked
  into the image.

## start-runner (what T3.3 must provide)

At boot the unit reads the instance tag `ghr:ssm_config_path` (from IMDS tags if
enabled on the launch template, else `ec2:DescribeTags`), then the parameters
`<path>/run_as`, `agent_mode`, `enable_jit_config` and `token_path`, then
`<token_path>/<instance-id>` (the JIT config). Requirements on the module
configuration:

- `enable_userdata = false`; ephemeral, JIT config on (the script refuses
  anything else and ends the instance);
- `runner_run_as = "runner"` (the script refuses `root` and unknown users);
- labels are carried inside the JIT config, so none are set on the host;
- the instance role can read the config-path parameters, read and delete its own
  token parameter, and `ec2:TerminateInstances` on itself (the script also powers
  off, and the launch template terminates on shutdown);
- an instance without the tag ends itself, unless it carries an explicit manual
  opt-out: the file `/etc/ouroboros/allow-untagged` (absent from the AMI) or the
  instance tag `ouroboros:manual=true`. Any early failure (no IMDS token,
  unreadable identity, missing parameters) also ends the instance, rather than
  idling until the watchdog. Messages go to the journal and the console, never
  the JIT config.

The JIT config goes into a shell variable, never a file or argv; the SSM
parameter is deleted straight after reading; the runner is started with
`setpriv` as `runner` with the configuration in its environment
(`ACTIONS_RUNNER_INPUT_JITCONFIG`; the runner clears it from its environment block, but `/proc/<pid>/environ` keeps the original, readable by same-uid steps, see Trust), with `--no-new-privs`; the
script prints nothing from the SSM responses.

## Runner self-update

The runner tarball is pinned and checksummed. A just-in-time runner never runs
`config.sh`, so `--disableupdate` cannot be passed, and the module's
`disable_runner_autoupdate` applies to non-JIT registration only. The pin is the
first control: keep it at (or just behind) the current release, and rebuild the AMI
when the runner is released. If GitHub ever requires a newer version the runner
updates itself at start; T3.7 should read the runner version from a job.

## Trust (D26)

The runner user can use Docker, which is root-equivalent. A modified workflow can
remove the `DOCKER-USER` rule, stop the watchdog and read the instance
credentials. The controls against that are sole write access, the caps and the
T3.6 alarm, not this image. While a job runs the runner process's environment
(readable by processes of the same user) holds the JIT config; it is only useful
for the runner that is already registered.

## Notes to confirm

- **Confirmed by `packer init` and `packer validate` (Packer 1.16.3):** plugin
  `amazon` 1.8.4 exists and installs; the template is valid with `encrypt_boot`
  together with an `encrypted` launch mapping, `imds_support = "v2.0"`, the
  `metadata_options` block, `temporary_security_group_source_cidrs`, and a
  `temporary_iam_instance_profile_policy_document` written as `Version` plus a
  `Statement` block. The `source_ami` and `source_ami_name` tags use
  `{{ .SourceAMI }}` and `{{ .SourceAMIName }}`, which exist in the plugin's
  build-info template data (read in the 1.8.4 source). Validate does not call AWS.
- **Still needs a real build:** that EC2 accepts the encryption settings together,
  that Packer's temporary security group with the loopback source CIDR leaves no
  usable inbound rule, that the temporary instance profile is enough for Session
  Manager, and that the tag templates render in the created AMI.
- The CROPS image is not baked into the AMI (Rob's decision): jobs pull it by
  digest.
- The SSM agent snap is kept from starting by a systemd drop-in
  (`ConditionPathExists=/nonexistent`, installed by `cleanup.sh`; Packer's running
  session is unaffected), and `ouroboros-start-runner` runs
  `snap stop --disable amazon-ssm-agent` at boot. The agent's state directories are
  removed last, best effort (the agent can rewrite files until it stops; harmless, since it never starts on the new image). The boot-time `snap stop` is wrapped in `timeout 30` because snapd may still be seeding on first boot. T3.5 checks `snap services amazon-ssm-agent` on a test host.
- A failed `ouroboros-nvme.service` (format, mdadm or mount error) triggers
  `ouroboros-poweroff-on-failure.service`, so the host powers off and the launch
  template terminates it rather than idling. The same `OnFailure=` is on the firewall and
  start-runner units, so a failed firewall unit, or a start-runner killed by SIGKILL or
  OOM (which skips its trap), also powers the host off.
- Power-off only ends the instance if the launch template sets
  `instance_initiated_shutdown_behavior = terminate`. T3.3 must set it (the module's
  launch template does, per the module research; confirm at plan time) and T3.5
  confirms it on a running host.
- `/mnt/nvme` is mounted without `nosuid,nodev`; T3.5 tests whether Yocto under
  CROPS works with them before they are added.
- The NVMe unit waits for udev and retries up to about 30 s before it falls back
  to the root volume; it logs which path it took.

## Not tested offline

The build, the start script against a real module config, the NVMe unit on an
instance-store host, and the `DOCKER-USER` rule on a real host. T3.7 covers them.

## Notes from the first real build

- The first successful build took about 33 minutes and produced a private,
  encrypted, 50 GiB AMI with no launch permissions.
- **Credentials can expire mid-build.** Packer's `amazon` plugin (1.8.4) cannot
  read an `aws login` profile, so the build was run with short-lived credentials
  exported by `aws configure export-credentials --format env` for that one
  command. Those credentials expired before the end, so Packer could not wait
  for the AMI or delete its temporary instance, security group, key pair, IAM
  role and instance profile, or close its SSM session. Run the build with fresh
  credentials, then check for leftovers: `aws ec2 describe-instances`,
  `describe-key-pairs`, `describe-security-groups`, `aws iam list-roles` and
  `list-instance-profiles` for names starting with `packer`, and
  `aws ssm describe-sessions --state Active`.
- **To fix at the next rebuild:** the AMI's `ImdsSupport` came out empty
  (`imds_support = "v2.0"` did not register; the runners' launch template sets
  IMDSv2 and hop limit 1 at launch, so this is not a hole), and the
  `source_ami` and `source_ami_name` tags did not render.
- The variables reach the provisioners through `{{ .Vars }}` in
  `execute_command`; a custom `execute_command` ignores `environment_vars`
  without it.


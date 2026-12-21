#!/usr/bin/env bash
# provision.sh - runs as root on the Packer build instance (T3.2).
#
# Installs Docker CE, the GitHub Actions runner and AWS CLI v2, creates the
# runner user, and installs the host services (NVMe, DOCKER-USER rule,
# start-runner, watchdog). Every download is checked against a pin from
# versions.pkr.hcl; a mismatch fails the build.
#
# Inputs (environment, set by the template): DOCKER_KEY_FPR, DOCKER_CE_VERSION,
# DOCKER_CE_CLI_VERSION, CONTAINERD_IO_VERSION, RUNNER_VERSION, RUNNER_SHA256,
# AWSCLI_VERSION, AWSCLI_KEY_FPR, WATCHDOG_MAX_MINUTES.
# Uploaded files are in /tmp/ouroboros-ami.

set -euo pipefail

SRC=/tmp/ouroboros-ami
RUNNER_USER=runner
RUNNER_DIR=/opt/actions-runner

missing=""
for v in DOCKER_KEY_FPR DOCKER_CE_VERSION DOCKER_CE_CLI_VERSION CONTAINERD_IO_VERSION \
         RUNNER_VERSION RUNNER_SHA256 AWSCLI_VERSION AWSCLI_KEY_FPR WATCHDOG_MAX_MINUTES; do
    if [ -z "${!v:-}" ]; then missing="$missing $v"; fi
done
if [ -n "$missing" ]; then
    echo "missing required variable(s):$missing" >&2
    exit 1
fi
case "$WATCHDOG_MAX_MINUTES" in
    '' | *[!0-9]*) echo "WATCHDOG_MAX_MINUTES must be a whole number" >&2; exit 1 ;;
esac
# DRY_RUN_CHECK_ENV=1: stop here (used to test the variable wiring without
# touching the system).
if [ "${DRY_RUN_CHECK_ENV:-}" = 1 ]; then
    echo "environment ok"
    exit 0
fi

curl_get() { curl -fsSL --proto '=https' --tlsv1.2 --proto-redir '=https' --retry 3 "$@"; }

# Print the primary-key fingerprint of the single key in a key file, using a
# throwaway keyring; fail if the file holds anything other than one key.
single_key_fpr() {
    local keyfile="$1" home nkeys
    home="$(mktemp -d)"
    chmod 700 "$home"
    nkeys="$(GNUPGHOME="$home" gpg --batch --show-keys --with-colons "$keyfile" | grep -c '^pub')"
    if [ "$nkeys" != 1 ]; then
        rm -rf "$home"
        echo "expected exactly one key in $keyfile, found $nkeys" >&2
        return 1
    fi
    GNUPGHOME="$home" gpg --batch --show-keys --with-colons "$keyfile" | awk -F: '$1=="fpr"{print $10; exit}'
    rm -rf "$home"
}

echo "== base packages"
# Never prompt about restarting services after upgrades.
export NEEDRESTART_MODE=a
# Packer starts provisioning while cloud-init may still hold the apt lock.
cloud-init status --wait >/dev/null 2>&1 || true
apt-get update
apt-get upgrade -y
# mdadm: RAID 0 when a host has several instance-store disks. gnupg and unzip
# are needed for the signature checks below and stay installed.
apt-get install -y --no-install-recommends \
    ca-certificates curl git gnupg iptables jq mdadm unzip util-linux xfsprogs
# Hosts are ephemeral and rebuilt from this AMI: no unattended upgrades at boot.
systemctl disable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

echo "== Docker CE (apt repository, key fingerprint checked, versions pinned)"
got_fpr="$(single_key_fpr "$SRC/docker-apt.asc")"
if [ "$got_fpr" != "$DOCKER_KEY_FPR" ]; then
    echo "Docker apt key fingerprint mismatch: got '$got_fpr'" >&2
    exit 1
fi
install -d -m 0755 /etc/apt/keyrings
gpg --batch --dearmor --yes -o /etc/apt/keyrings/docker.gpg "$SRC/docker-apt.asc"
chmod 0644 /etc/apt/keyrings/docker.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu jammy stable" \
    > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y --no-install-recommends \
    "docker-ce=${DOCKER_CE_VERSION}" \
    "docker-ce-cli=${DOCKER_CE_CLI_VERSION}" \
    "containerd.io=${CONTAINERD_IO_VERSION}"
apt-mark hold docker-ce docker-ce-cli containerd.io

echo "== runner user"
# Non-root, in the docker group (which is root-equivalent: see T3.2), no sudo.
useradd --create-home --shell /bin/bash --user-group "$RUNNER_USER"
usermod -aG docker "$RUNNER_USER"
passwd -l "$RUNNER_USER"
RUNNER_UID="$(id -u "$RUNNER_USER")"
[ "$RUNNER_UID" != 0 ]
if grep -rIEq "^[^#]*\\b${RUNNER_USER}\\b" /etc/sudoers /etc/sudoers.d 2>/dev/null; then
    echo "runner user must not appear in sudoers" >&2
    exit 1
fi

echo "== Docker daemon configuration"
# Bridge networking only (D24): never host networking by default. The default
# bridge subnet is pinned and documented in README.md; it must not overlap the
# VPC CIDR (the storage stack uses 10.42.0.0/16 by default).
install -d -m 0755 /etc/docker
install -m 0644 "$SRC/daemon.json" /etc/docker/daemon.json
systemctl restart docker
systemctl enable docker

echo "== AWS CLI v${AWSCLI_VERSION} (signature checked as in ci/container/Dockerfile)"
work="$(mktemp -d)"
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --import "$SRC/aws-cli-team.asc"
imported="$(gpg --batch --with-colons --fingerprint | awk -F: '$1=="fpr"{print $10; exit}')"
nkeys="$(gpg --batch --with-colons --list-keys | grep -c '^pub')"
if [ "$imported" != "$AWSCLI_KEY_FPR" ] || [ "$nkeys" != 1 ]; then
    echo "AWS CLI signing key fingerprint mismatch or unexpected key count: got '$imported', $nkeys key(s)" >&2
    exit 1
fi
url="https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip"
curl_get "$url" -o "$work/awscliv2.zip"
curl_get "$url.sig" -o "$work/awscliv2.sig"
gpg --batch --status-fd 1 --verify "$work/awscliv2.sig" "$work/awscliv2.zip" > "$work/status" \
    || { cat "$work/status" >&2; exit 1; }
grep -q '^\[GNUPG:\] GOODSIG ' "$work/status"
grep -q "^\[GNUPG:\] VALIDSIG .* ${AWSCLI_KEY_FPR}\$" "$work/status"
unzip -q "$work/awscliv2.zip" -d "$work"
"$work/aws/install"
rm -rf "$work"
unset GNUPGHOME
aws --version

echo "== GitHub Actions runner v${RUNNER_VERSION} (SHA-256 checked)"
work="$(mktemp -d)"
curl_get "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    -o "$work/runner.tar.gz"
echo "${RUNNER_SHA256}  $work/runner.tar.gz" | sha256sum -c -
install -d -m 0755 "$RUNNER_DIR"
tar -xzf "$work/runner.tar.gz" -C "$RUNNER_DIR"
rm -rf "$work"
# OS packages the runner needs (libicu and friends), from the runner's own script.
"$RUNNER_DIR/bin/installdependencies.sh"
# Same user and group names; the start script chowns again at boot (upstream does).
chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR"
# Pre-create the runner's .env and .path (as env.sh does at first start).
(cd "$RUNNER_DIR" && setpriv --reuid="$RUNNER_UID" --regid="$(id -g "$RUNNER_USER")" --init-groups \
    env -i HOME="/home/$RUNNER_USER" PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" ./env.sh)
# Self-update: JIT runners never run config.sh, so --disableupdate cannot be
# passed (see README.md, "Runner self-update"). The pin is the first control.

echo "== host files"
install -d -m 0755 /etc/ouroboros /opt/ouroboros /opt/ouroboros/spot-watch.d
# M6 puts spot-watch.sh on the host; /opt/ouroboros/spot-watch.d is its place.
install -m 0755 "$SRC/bin/ouroboros-nvme-setup"        /usr/local/sbin/ouroboros-nvme-setup
install -m 0755 "$SRC/bin/ouroboros-docker-user-fw"    /usr/local/sbin/ouroboros-docker-user-fw
install -m 0755 "$SRC/bin/ouroboros-start-runner"      /usr/local/sbin/ouroboros-start-runner
install -m 0755 "$SRC/bin/ouroboros-watchdog"          /usr/local/sbin/ouroboros-watchdog
printf 'MAX_MINUTES=%s\n' "$WATCHDOG_MAX_MINUTES" > /etc/ouroboros/watchdog.env
chmod 0644 /etc/ouroboros/watchdog.env
printf 'RUNNER_USER=%s\nRUNNER_DIR=%s\n' "$RUNNER_USER" "$RUNNER_DIR" > /etc/ouroboros/runner.env
chmod 0644 /etc/ouroboros/runner.env
for u in ouroboros-nvme.service ouroboros-docker-user-fw.service ouroboros-start-runner.service \
         ouroboros-watchdog.service ouroboros-watchdog.timer ouroboros-poweroff-on-failure.service; do
    install -m 0644 "$SRC/systemd/$u" "/etc/systemd/system/$u"
done
systemctl daemon-reload
systemctl enable ouroboros-nvme.service ouroboros-docker-user-fw.service \
    ouroboros-start-runner.service ouroboros-watchdog.timer
# The mount point exists in the image; the NVMe unit mounts over it at boot.
install -d -m 0755 -o "$RUNNER_USER" -g "$RUNNER_USER" /mnt/nvme

echo "== checks on the build instance"
docker version --format 'docker server {{.Server.Version}}'
bridge_subnet="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Subnet}}')"
[ "$bridge_subnet" = "172.17.0.0/16" ] || { echo "unexpected bridge subnet $bridge_subnet" >&2; exit 1; }
id -nG "$RUNNER_USER" | tr ' ' '\n' | grep -qx docker
# Nothing may listen on TCP except sshd (port 22), which cleanup.sh disables for
# the image and which Packer needs during the build. This covers the Docker
# bridge gateway (172.17.0.1) and the wildcard addresses.
listeners="$(ss -H -ltn | awk '{print $4}' | grep -vE ':22$|^127\.|^\[::1\]' || true)"
if [ -n "$listeners" ]; then
    echo "unexpected TCP listeners on the build host:" >&2
    echo "$listeners" >&2
    exit 1
fi
ss -H -lun || true
bash -n /usr/local/sbin/ouroboros-start-runner
systemd-analyze verify /etc/systemd/system/ouroboros-*.service /etc/systemd/system/ouroboros-watchdog.timer || true
echo "provision.sh done"

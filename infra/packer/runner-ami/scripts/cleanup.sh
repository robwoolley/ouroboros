#!/usr/bin/env bash
# cleanup.sh - runs as root on the Packer build instance, last (T3.2).
#
# Removes everything that must not be in the image: ssh keys and
# authorized_keys (including Packer's throwaway key), cloud-init state and
# /var/lib/cloud, logs, the journal, shell history, apt lists and temporary
# files; disables sshd and the SSM agent so nothing listens in the image
# (nothing may listen on the Docker bridge gateway). Packer's session stays
# open after its key is deleted; it only has to stop the instance.

set -euo pipefail
unset HISTFILE

echo "== disable listeners and agents (effective from the next boot)"
systemctl disable ssh.service ssh.socket 2>/dev/null || true
systemctl mask ssh.service ssh.socket 2>/dev/null || true
# The SSM agent is a snap on Ubuntu, and Packer's own session runs through it, so
# `snap stop --disable` now would cut the session. Disable it at unit level now
# (effective next boot) and also schedule `snap stop --disable` a few seconds
# after this script returns, when only the instance shutdown is left. Whether
# the agent is really disabled in the image cannot be checked inside this
# session: T3.5 checks `snap services amazon-ssm-agent` on a test instance.
systemctl disable snap.amazon-ssm-agent.amazon-ssm-agent.service amazon-ssm-agent.service 2>/dev/null || true
systemd-run --on-active=20s --unit=ouroboros-ssm-agent-off snap stop --disable amazon-ssm-agent 2>/dev/null || true

echo "== apt"
apt-get clean
rm -rf /var/lib/apt/lists/*

echo "== ssh keys and authorized_keys"
rm -f /etc/ssh/ssh_host_*
rm -rf /root/.ssh
for d in /home/*; do
    if [ -d "$d" ]; then rm -rf "$d/.ssh"; fi
done

echo "== shell history"
rm -f /root/.bash_history /root/.viminfo /root/.lesshst
for d in /home/*; do
    if [ -d "$d" ]; then rm -f "$d/.bash_history" "$d/.viminfo" "$d/.lesshst"; fi
done

echo "== cloud-init state and machine id"
cloud-init clean --logs --seed 2>/dev/null || true
rm -rf /var/lib/cloud/* /var/log/cloud-init*.log
rm -f /etc/netplan/50-cloud-init.yaml
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id

echo "== logs and journal"
journalctl --rotate >/dev/null 2>&1 || true
journalctl --vacuum-time=1s >/dev/null 2>&1 || true
rm -rf /var/log/journal/*
find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' -o -name '*.xz' \) -delete
find /var/log -type f -exec truncate -s 0 {} +
rm -f /var/log/runner-startup.log

echo "== SSM agent identity state"
rm -rf /var/lib/amazon/ssm /var/snap/amazon-ssm-agent/common

echo "== temporary files"
rm -rf /tmp/ouroboros-ami /var/tmp/*

sync
echo "cleanup.sh done"

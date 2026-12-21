#!/usr/bin/env bash
# check-versions.sh - fail if the AWS CLI pins in versions.pkr.hcl differ from
# ci/container/Dockerfile (they must stay identical), or if the committed
# Docker apt key does not have the pinned fingerprint. Offline; no AWS.
#
# Usage: infra/packer/runner-ami/check-versions.sh   Exit: 0 ok, 1 mismatch.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
status=0

pin() { sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$1" | head -1; }
arg() { sed -nE "s/^ARG $2=(.*)$/\1/p" "$1" | head -1; }

for pair in "awscli_version:AWSCLI_VERSION" "awscli_key_fpr:AWSCLI_KEY_FPR"; do
    local_name="${pair%%:*}"; arg_name="${pair##*:}"
    a="$(pin "$here/versions.pkr.hcl" "$local_name")"
    b="$(arg "$root/ci/container/Dockerfile" "$arg_name")"
    if [ -z "$a" ] || [ "$a" != "$b" ]; then
        echo "mismatch: $local_name ('$a') vs Dockerfile $arg_name ('$b')" >&2
        status=1
    fi
done

want="$(pin "$here/versions.pkr.hcl" docker_key_fpr)"
home="$(mktemp -d)"
chmod 700 "$home"
got="$(GNUPGHOME="$home" gpg --batch --show-keys --with-colons "$here/files/docker-apt.asc" | awk -F: '$1=="fpr"{print $10; exit}')"
nkeys="$(GNUPGHOME="$home" gpg --batch --show-keys --with-colons "$here/files/docker-apt.asc" | grep -c '^pub')"
rm -rf "$home"
if [ "$got" != "$want" ] || [ "$nkeys" != 1 ]; then
    echo "docker-apt.asc: fingerprint '$got' ($nkeys key(s)) differs from pin '$want'" >&2
    status=1
fi

[ "$status" = 0 ] && echo "versions ok"
exit "$status"

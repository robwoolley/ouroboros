# ouroboros build container: the CROPS poky image plus the tools CI needs.
#
# Base: crops/poky:ubuntu-22.04, pinned by digest (spec 3.1). Never "latest",
# which on Docker Hub is the same image as ubuntu-18.04. The digest below was
# read from Docker Hub on 2026-12-20 (tag last pushed 2025-11-01).
#
# The CROPS entrypoint, user setup and dumb-init are kept exactly as they are:
# we add packages as root and switch back to the "usersetup" user, which the
# entrypoint needs to create a user matching the workdir's owner.
#
# M1 added only what the dry run needs. M2/T2.3 adds the AWS CLI v2 for the
# scripts that run with the instance role. There is no boto3: the runner host
# moves the S3 cache (D27). M4 takes websockets from pip.

ARG CROPS_BASE=crops/poky:ubuntu-22.04@sha256:b9c23dda35b1711411e58e7806010c8d83a179ae990e130bebc147545b78006e
FROM ${CROPS_BASE}

ARG KAS_VERSION=5.5
# Do not override AWSCLI_VERSION or AWSCLI_KEY_FPR with --build-arg except in a
# reviewed PR that also updates aws-cli-team.asc.
ARG AWSCLI_VERSION=2.44.5
# Full fingerprint of the AWS CLI Team signing key (key ID A6310ACC4672475C),
# from https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
# The key itself is aws-cli-team.asc next to this file (copied from the same page).
ARG AWSCLI_KEY_FPR=FB5DB77FD5C118B80511ADA8A6310ACC4672475C

USER root

# Refresh the base packages: the Docker Hub tag is over a year old, so this
# picks up Ubuntu security fixes (the image is rebuilt weekly for the same
# reason). zstd is used for logs and manifests.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates python3-pip zstd \
 && rm -rf /var/lib/apt/lists/*

RUN pip3 install --no-cache-dir "kas==${KAS_VERSION}"

# websockets lets bitbake talk to Yocto's hash-equivalence server over wss://.
# Its version and wheel hash are in requirements-websockets.txt, bumped by
# hand. It is installed after kas, separately, because --require-hashes would
# otherwise demand a hash for everything kas pulls in. The last command fails
# the build if python3 would import another version. The file is bind-mounted
# for this RUN only, so it never enters an image layer.
RUN --mount=type=bind,source=requirements-websockets.txt,target=/tmp/requirements-websockets.txt \
    pip3 install --no-cache-dir --require-hashes --no-deps --only-binary=:all: \
        -r /tmp/requirements-websockets.txt \
 && python3 -c 'import re, sys, websockets; want = re.search(r"^websockets==(\S+)", open(sys.argv[1]).read(), re.M).group(1); sys.exit(websockets.__version__ != want)' /tmp/requirements-websockets.txt

# AWS CLI v2 from the official x86-64 zip, exact version in the URL, with its
# detached GPG signature checked against a pinned key fingerprint.
#
# This check fails closed ON PURPOSE. The AWS signing key has been rotated
# before and this one expires on 2027-07-01 (AWS lists the expiry on the install
# page). When the key expires or is replaced, this build fails: that is the
# check doing its job. Fetch the new key and fingerprint from the AWS install
# page, review them, and update aws-cli-team.asc and AWSCLI_KEY_FPR in a PR.
# Do NOT bypass the check (no --no-verify, no skipping gpg, no "|| true").
#
# gnupg, unzip and curl are installed only if missing and purged again, with
# the zip and the throwaway GNUPGHOME, in this same layer. The (public) key is
# bind-mounted for this RUN only, so it never enters an image layer.
RUN --mount=type=bind,source=aws-cli-team.asc,target=/tmp/aws-cli-team.asc \
    set -eu; \
    added=""; \
    for p in curl gnupg unzip; do \
        dpkg -s "$p" >/dev/null 2>&1 || added="$added $p"; \
    done; \
    if [ -n "$added" ]; then \
        apt-get update; \
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $added; \
    fi; \
    work="$(mktemp -d)"; \
    export GNUPGHOME="$work/gnupg"; \
    mkdir -m 700 "$GNUPGHOME"; \
    gpg --batch --import /tmp/aws-cli-team.asc; \
    imported="$(gpg --batch --with-colons --fingerprint | awk -F: '$1=="fpr"{print $10; exit}')"; \
    nkeys="$(gpg --batch --with-colons --list-keys | grep -c '^pub')"; \
    if [ "$imported" != "$AWSCLI_KEY_FPR" ] || [ "$nkeys" != 1 ]; then \
        echo "AWS CLI signing key fingerprint mismatch or unexpected key count: got '$imported', $nkeys key(s)" >&2; exit 1; \
    fi; \
    url="https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip"; \
    curl -fsSL --proto '=https' --tlsv1.2 --proto-redir '=https' "$url" -o "$work/awscliv2.zip"; \
    curl -fsSL --proto '=https' --tlsv1.2 --proto-redir '=https' "$url.sig" -o "$work/awscliv2.sig"; \
    gpg --batch --status-fd 1 --verify "$work/awscliv2.sig" "$work/awscliv2.zip" > "$work/status" || { cat "$work/status" >&2; exit 1; }; \
    grep -q '^\[GNUPG:\] GOODSIG ' "$work/status"; \
    grep -q "^\[GNUPG:\] VALIDSIG .* $AWSCLI_KEY_FPR\$" "$work/status"; \
    unzip -q "$work/awscliv2.zip" -d "$work"; \
    "$work/aws/install"; \
    rm -rf "$work"; \
    if [ -n "$added" ]; then \
        apt-get purge -y $added; \
    fi; \
    rm -rf /var/lib/apt/lists/*; \
    aws --version

# Layer checkouts belong to the user the entrypoint creates, not to root, so
# git would otherwise refuse to work in them ("dubious ownership").
RUN git config --system --add safe.directory '*'

LABEL org.opencontainers.image.source="https://github.com/robwoolley/ouroboros" \
      org.opencontainers.image.description="CROPS poky (Ubuntu 22.04) + kas for meta-ros CI" \
      org.opencontainers.image.licenses="GPL-2.0-only AND MIT"

USER usersetup

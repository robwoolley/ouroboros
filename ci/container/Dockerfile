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
# M1 adds only what the dry run needs. awscli v2 and boto3 arrive in M2 and M4
# when the jobs start talking to S3.

ARG CROPS_BASE=crops/poky:ubuntu-22.04@sha256:b9c23dda35b1711411e58e7806010c8d83a179ae990e130bebc147545b78006e
FROM ${CROPS_BASE}

ARG KAS_VERSION=5.5

USER root

# Refresh the base packages: the Docker Hub tag is over a year old, so this
# picks up Ubuntu security fixes (the image is rebuilt weekly for the same
# reason). zstd is used for logs and manifests; python3-websockets lets
# bitbake talk to a hash-equivalence server over ws:// or wss://.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates python3-pip python3-websockets zstd \
 && rm -rf /var/lib/apt/lists/*

RUN pip3 install --no-cache-dir "kas==${KAS_VERSION}"

# Layer checkouts belong to the user the entrypoint creates, not to root, so
# git would otherwise refuse to work in them ("dubious ownership").
RUN git config --system --add safe.directory '*'

LABEL org.opencontainers.image.source="https://github.com/robwoolley/ouroboros" \
      org.opencontainers.image.description="CROPS poky (Ubuntu 22.04) + kas for meta-ros CI" \
      org.opencontainers.image.licenses="GPL-2.0-only AND MIT"

USER usersetup

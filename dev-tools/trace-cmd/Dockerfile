# SPDX-License-Identifier: GPL-2.0-or-later
#
# Build environment for a host-side trace-cmd matching the Debian 12 amd64
# guests' version exactly. The host OS (Grid5000's Debian Trixie image) ships
# a newer trace-cmd than the guests, and the two aren't wire-compatible for
# multi-agent recording (`trace-cmd record -A ... -o file` fails on the
# newer host build with "-o incompatible with agent recording") — building
# against the same Debian 12 base the guests use sidesteps the skew entirely.
ARG BASE_IMAGE=debian:12-slim
FROM ${BASE_IMAGE}

RUN apt-get update \
    && apt-get install -y --no-install-recommends trace-cmd ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY build.sh /usr/local/bin/build-trace-cmd
WORKDIR /build
ENTRYPOINT ["bash", "/usr/local/bin/build-trace-cmd"]

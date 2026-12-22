#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Runs inside the build container with an empty host directory at /build.
# Extracts the container's Debian 12 trace-cmd binary plus its
# project-specific shared libs (not libc/ld-linux, which glibc guarantees
# forward compatibility for) so the result can run unmodified on a newer
# host distro while staying wire-compatible with the guests' own trace-cmd.
set -euo pipefail
cd /build
[[ -z $(find . -mindepth 1 -maxdepth 1 -print -quit) ]] || {
    echo 'error: mount a new, empty build directory at /build' >&2; exit 1
}

mkdir release
BIN="$(command -v trace-cmd)"
cp "$BIN" release/trace-cmd

for lib in libtraceevent.so.1 libtracefs.so.1 libzstd.so.1; do
    path=$(ldd "$BIN" | awk -v l="$lib" '$1 == l { print $3 }')
    [[ -n "$path" ]] || { echo "error: $lib not found via ldd" >&2; exit 1; }
    cp "$path" "release/$lib"
done

dpkg-query -W > release/build-packages.txt
release/trace-cmd --version | tee release/version.txt
(cd release && sha256sum trace-cmd libtraceevent.so.1 libtracefs.so.1 libzstd.so.1 > SHA256SUMS)
echo 'Completed release: /build/release'

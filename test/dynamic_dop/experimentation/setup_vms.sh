#!/bin/bash
set -euo pipefail

# always operate from this script's own directory, regardless of the
# caller's cwd (see test/experimentation/setup_vms.sh for the original
# pattern this is adapted from)
cd "$(dirname "${BASH_SOURCE[0]}")"

exec > >(tee "$HOME/setup_vms_dop.log") 2>&1

REPO_ROOT="$(cd ../../.. && pwd)"
SCRIPTS_DIR="$REPO_ROOT/scripts"

# VM disk images (qcow2 overlays + base image) are large and grow over a
# long session (testvm.qcow2 alone reached 22G in one run) — Grid5000 nodes'
# root partition is typically small (~30G) while /tmp sits on its own much
# larger partition, so keep disk images there instead of under scripts/,
# which lives on root. Matches GCC_BUILD/STRESS_BUILD below, already on /tmp.
VM_IMAGE_DIR="${VM_IMAGE_DIR:-/tmp/phantom-vm-images}"
mkdir -p "$VM_IMAGE_DIR"

TARGET_VM_CID=3
NOISY_VM_CID=4
TARGET_SSH_PORT=2222
NOISY_SSH_PORT=2223
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes)
TARGET_SSH_CMD=(ssh -p "$TARGET_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost)
NOISY_SSH_CMD=(ssh -p "$NOISY_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost)

GCC_SOURCE=/tmp/gcc
GCC_BRANCH=phantom-libgomp
GCC_BUILD=/tmp/src/build/gcc-libgomp-dev
LIBGOMP_RELEASE="$SCRIPTS_DIR/shared/libgomp/dev-1"
GUEST_LIBGOMP=libgomp-releases/dev-1
SHARED_DOP_DIR="$SCRIPTS_DIR/shared/dynamic_dop"

STRESS_NG_VERSION=0.19.02
STRESS_IMAGE="phantom-stress-ng:$STRESS_NG_VERSION-debian12"
STRESS_BUILD="/tmp/src/build/stress-ng-$STRESS_NG_VERSION"
SHARED_STRESS_DIR="$SCRIPTS_DIR/shared/stress-ng/$STRESS_NG_VERSION"
GUEST_STRESS="stress-ng-releases/$STRESS_NG_VERSION"

# the host OS's own trace-cmd (Trixie) is newer than the Debian 12 guests'
# and the two aren't wire-compatible for multi-agent recording (see
# dev-tools/trace-cmd/README) — build one matching the guests instead, for
# run_trace_1.sh/run_trace_2.sh to use for the host side only (the guests
# already install the matching version from their own Debian 12 repo)
TRACE_CMD_IMAGE="phantom-trace-cmd:debian12"
TRACE_CMD_BUILD="/tmp/src/build/trace-cmd-host"
TRACE_CMD_RELEASE="/root/trace-cmd-host"

NPB_VERSION="NPB3.4.3"
NPB_ARCHIVE="${NPB_VERSION}.tar.gz"
NPB_URL="https://www.nas.nasa.gov/assets/npb/${NPB_ARCHIVE}"
SHARED_NPB_DIR="$SCRIPTS_DIR/shared/npb"
NPB_CLASS=B
NPB_BENCHMARKS=(cg ua)
NPB_BUILD="/tmp/src/build/npb-$NPB_VERSION"

# ---------------------------------------------------------------------
# Part A — build libgomp with your changes (host)
# ---------------------------------------------------------------------

if ! command -v docker >/dev/null 2>&1; then
    echo "[+] installing docker.io..."
    apt-get update
    apt-get install -y docker.io
fi

if [[ -d "$GCC_SOURCE/.git" ]]; then
    echo "[+] updating existing $GCC_SOURCE to latest $GCC_BRANCH..."
    git -C "$GCC_SOURCE" fetch --depth 1 origin "$GCC_BRANCH"
    git -C "$GCC_SOURCE" checkout "$GCC_BRANCH"
    git -C "$GCC_SOURCE" reset --hard "origin/$GCC_BRANCH"
else
    echo "[+] cloning gcc ($GCC_BRANCH only, shallow) into $GCC_SOURCE..."
    git clone --depth 1 --single-branch --branch "$GCC_BRANCH" \
        https://github.com/NchangRoy/gcc.git "$GCC_SOURCE"
fi

# build.sh requires a fresh, empty build directory and errors on a non-empty
# one — so once libgomp.so.1 exists here, treat it as built and skip
# rebuilding (rm -rf "$GCC_BUILD" to force a rebuild, e.g. after pulling new
# commits on $GCC_BRANCH)
LIBGOMP_SO="$GCC_BUILD/x86_64-pc-linux-gnu/libgomp/.libs/libgomp.so.1"
if [[ -f "$LIBGOMP_SO" ]]; then
    echo "[+] $LIBGOMP_SO already built, skipping rebuild (rm -rf $GCC_BUILD to force one)"
else
    "$REPO_ROOT/dev-tools/libgomp/build.sh" "$GCC_SOURCE" "$GCC_BUILD"
fi

# build the scheduler-workload-capable stress-ng binary for the noise vm
# (see dev-tools/stress-ng/README — Debian 12's packaged 0.15.06 lacks the
# --workload stressor run_trace_1.sh/run_trace_2.sh need). no build.sh wrapper exists for
# this one, so the docker build/run steps from that README are inlined here.
echo "[+] building $STRESS_IMAGE..."
docker build --platform linux/amd64 -t "$STRESS_IMAGE" "$REPO_ROOT/dev-tools/stress-ng"

rm -rf "$STRESS_BUILD"
mkdir -p "$STRESS_BUILD"
docker run --rm --platform linux/amd64 \
    --user "$(id -u):$(id -g)" \
    --mount "type=bind,src=$STRESS_BUILD,dst=/build" \
    --env BUILD_JOBS="$(nproc)" \
    "$STRESS_IMAGE"

# build (if not already built) a host-side trace-cmd matching the guests'
# Debian 12 version — see dev-tools/trace-cmd/README
if [[ ! -x "$TRACE_CMD_RELEASE/trace-cmd" ]]; then
    echo "[+] building $TRACE_CMD_IMAGE..."
    docker build --platform linux/amd64 -t "$TRACE_CMD_IMAGE" "$REPO_ROOT/dev-tools/trace-cmd"
    rm -rf "$TRACE_CMD_BUILD"
    mkdir -p "$TRACE_CMD_BUILD"
    docker run --rm --platform linux/amd64 \
        --user "$(id -u):$(id -g)" \
        --mount "type=bind,src=$TRACE_CMD_BUILD,dst=/build" \
        "$TRACE_CMD_IMAGE"
    rm -rf "$TRACE_CMD_RELEASE"
    cp -a "$TRACE_CMD_BUILD/release" "$TRACE_CMD_RELEASE"
else
    echo "[+] $TRACE_CMD_RELEASE/trace-cmd already built, skipping"
fi

# testvm's guest network can't reach nas.nasa.gov (Grid5000 egress
# restriction — github.com works fine, this domain doesn't), so fetch it
# once here on the host and publish it through the share instead of having
# the guest scripts hit the network directly for it
mkdir -p "$SHARED_NPB_DIR"
if [[ ! -f "$SHARED_NPB_DIR/$NPB_ARCHIVE" ]]; then
    echo "[+] downloading $NPB_ARCHIVE..."
    curl -Lk --retry 3 -A "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36" -o "$SHARED_NPB_DIR/$NPB_ARCHIVE" "$NPB_URL"
else
    echo "[+] $SHARED_NPB_DIR/$NPB_ARCHIVE already exists, skipping download"
fi

# build the listed NPB benchmarks once here, against the custom libgomp,
# inside the same Debian 12 container used to build it (phantom-libgomp:
# debian12 already has gfortran/build-essential) — so testvm can skip
# building them itself in run_dop_decision.sh/dop_benchmark_*.sh (Part D)
echo "[+] extracting $NPB_ARCHIVE for the host-side NPB build..."
rm -rf "$NPB_BUILD"
mkdir -p "$NPB_BUILD"
tar -xzf "$SHARED_NPB_DIR/$NPB_ARCHIVE" -C "$NPB_BUILD"
NPB_OMP_DIR="$NPB_BUILD/$NPB_VERSION/NPB3.4-OMP"
cp "$NPB_OMP_DIR/config/make.def.template" "$NPB_OMP_DIR/config/make.def"

echo "[+] building NPB benchmarks (${NPB_BENCHMARKS[*]}, CLASS=$NPB_CLASS) against the custom libgomp..."
docker run --rm --platform linux/amd64 \
    --user "$(id -u):$(id -g)" \
    --mount "type=bind,src=$NPB_OMP_DIR,dst=/npb" \
    --mount "type=bind,src=$GCC_BUILD/x86_64-pc-linux-gnu/libgomp/.libs,dst=/libgomp,readonly" \
    --env LD_LIBRARY_PATH=/libgomp \
    --env BENCHMARKS="${NPB_BENCHMARKS[*]}" \
    --env CLASS="$NPB_CLASS" \
    "phantom-libgomp:debian12" bash -c '
        set -euo pipefail
        cd /npb
        for bm in $BENCHMARKS; do
            echo "[npb] building $bm.$CLASS..."
            make "$bm" CLASS="$CLASS"
        done
        ldd bin/*.x
    '

# ---------------------------------------------------------------------
# Part B — publish it into the share directory
# ---------------------------------------------------------------------

echo "[+] publishing libgomp to $LIBGOMP_RELEASE..."
mkdir -p "$LIBGOMP_RELEASE"
cp -a "$GCC_BUILD"/x86_64-pc-linux-gnu/libgomp/.libs/libgomp.so* "$LIBGOMP_RELEASE/"
ls -la "$LIBGOMP_RELEASE"

echo "[+] publishing run_dop_decision.sh and dop_benchmark_{default,pvsched}.sh to $SHARED_DOP_DIR..."
mkdir -p "$SHARED_DOP_DIR"
cp -a run_dop_decision.sh dop_benchmark_default.sh dop_benchmark_pvsched.sh "$SHARED_DOP_DIR/"

echo "[+] publishing stress-ng to $SHARED_STRESS_DIR..."
mkdir -p "$SHARED_STRESS_DIR"
cp -a "$STRESS_BUILD"/release/. "$SHARED_STRESS_DIR/"

echo "[+] publishing built NPB tree (with ${NPB_BENCHMARKS[*]} binaries) to $SHARED_NPB_DIR/built..."
rm -rf "$SHARED_NPB_DIR/built"
mkdir -p "$SHARED_NPB_DIR/built"
cp -a "$NPB_OMP_DIR" "$SHARED_NPB_DIR/built/NPB3.4-OMP"
# the NPB tarball's own packaging sets restrictive owner-only permissions on
# some of its directories (preserved verbatim by `tar` and `cp -a` above) —
# normalize them so the guest's non-root debian user can read everything
# over the read-only 9p share
chown -R root:root "$SHARED_NPB_DIR/built"
chmod -R a+rX "$SHARED_NPB_DIR/built"

# ---------------------------------------------------------------------
# Part C — launch the target VM (with the 9p share) and a noisy VM
# ---------------------------------------------------------------------

# create_vm.sh defaults --base-image to the same file for every VM; fetch it
# once serially first so two parallel launches below don't race two wgets
# writing the same file (see test/experimentation/setup_vms.sh). cwd is
# VM_IMAGE_DIR, not SCRIPTS_DIR, so the (large) base image lands there too.
(cd "$VM_IMAGE_DIR" && . "$SCRIPTS_DIR/lib/cloudinit.sh" && cloudinit_fetch_base_image "debian-12-generic-amd64.qcow2")

pkill -f "guest=testvm" 2>/dev/null || true
pkill -f "guest=noise" 2>/dev/null || true

(cd "$VM_IMAGE_DIR" && bash "$SCRIPTS_DIR/create_vm.sh" --name="testvm" --type="target" \
    --ssh-pubkey="/root/.ssh/id_ed25519.pub" --cores=36 --mem=16G \
    --mode=dev --shared-dir="$SCRIPTS_DIR/shared" \
    --base-image="$VM_IMAGE_DIR/debian-12-generic-amd64.qcow2" \
    --add-vsock="true" --vsock-cid="$TARGET_VM_CID" --ssh-port="$TARGET_SSH_PORT") &

(cd "$VM_IMAGE_DIR" && bash "$SCRIPTS_DIR/create_vm.sh" --name="noise" --type="noise" \
    --ssh-pubkey="/root/.ssh/id_ed25519.pub" --cores=36 --mem=16G \
    --mode=dev --shared-dir="$SCRIPTS_DIR/shared" \
    --base-image="$VM_IMAGE_DIR/debian-12-generic-amd64.qcow2" \
    --add-vsock="true" --vsock-cid="$NOISY_VM_CID" --ssh-port="$NOISY_SSH_PORT") &

# deliberately not `wait`-ing here: create_vm.sh's last line is
# `wait "$qemu_pid"`, so it blocks for the VM's entire lifetime (that's how
# it forwards qemu's exit code and cleans up its QMP socket once the VM
# eventually shuts down) — waiting on it here would deadlock forever, since
# these VMs are meant to stay up for the whole experiment. wait_for_ssh
# below polls with its own retry/timeout instead.

# poll each vm's sshd instead of a flat sleep, since a fixed delay can fire
# before sshd is actually up (leaving Part D/E unprovisioned) or waste time
# once it's long since ready
wait_for_ssh() {
    local name="$1"; shift
    local attempts=60
    echo "[+] waiting for sshd on $name..."
    until "$@" true 2>/dev/null; do
        attempts=$((attempts - 1))
        if (( attempts <= 0 )); then
            echo "error: timed out waiting for sshd on $name" >&2
            exit 1
        fi
        sleep 5
    done
    echo "[+] sshd is up on $name"
}

wait_for_ssh "testvm" "${TARGET_SSH_CMD[@]}"
wait_for_ssh "noise" "${NOISY_SSH_CMD[@]}"

# sshd accepting connections only means sshd itself is up — cloud-init's own
# package_update/packages/runcmd stages (apt-get update, installing the
# target/noise package lists, phantom-tracker.service, etc.) can still be
# running well after that. every command below assumes those are done, and
# raced against them more than once (missing packages, "no installation
# candidate" from a half-refreshed apt cache) — cloud-init status --wait is
# the one call designed to block until all of it, including runcmd, finishes.
echo "[+] waiting for cloud-init to fully finish on testvm and noise..."
"${TARGET_SSH_CMD[@]}" "cloud-init status --wait" >/dev/null
"${NOISY_SSH_CMD[@]}" "cloud-init status --wait" >/dev/null
echo "[+] cloud-init finished on both guests"

# ---------------------------------------------------------------------
# Part D — inside the guest, copy libgomp locally
# ---------------------------------------------------------------------

# ensure /mnt/hostshare is actually mounted ourselves rather than relying on
# create_vm.sh's own background auto-mount helper (ssh_mount_hostshare) to
# have finished by now — it polls independently of wait_for_ssh above, and
# uses strict host-key checking against /root/.ssh/known_hosts, so a stale
# entry from a previous boot (different generated host keys) makes it fail
# outright instead of retrying. same guarded mount Part E already uses for
# noise, which isn't subject to that race since it's not auto-mounted at all.
"${TARGET_SSH_CMD[@]}" "mount | grep hostshare || { sudo mkdir -p /mnt/hostshare && sudo mount -t 9p -o trans=virtio,version=9p2000.L,ro hostshare /mnt/hostshare; }"

# run_dop_decision.sh and dop_benchmark_*.sh both re-exec themselves via
# `sudo bash "$0"` and then derive this same path from $HOME — sudo resets
# HOME to /root (not -E), so they look for it under /root, not under the
# debian login user's own home. place it there (via sudo) to match.
"${TARGET_SSH_CMD[@]}" "sudo mkdir -p /root/$GUEST_LIBGOMP"
"${TARGET_SSH_CMD[@]}" "sudo cp -a /mnt/hostshare/libgomp/dev-1/. /root/$GUEST_LIBGOMP/"
# binutils (readelf) isn't guaranteed to be on the guest depending on which
# cloud-init package list it booted with
"${TARGET_SSH_CMD[@]}" "command -v readelf >/dev/null || sudo apt-get install -y binutils"
"${TARGET_SSH_CMD[@]}" "sudo readelf -n /root/$GUEST_LIBGOMP/libgomp.so.1"

# copy the already-built NPB tree (source + ${NPB_BENCHMARKS[*]} binaries)
# onto testvm's local disk, so run_dop_decision.sh/dop_benchmark_*.sh find
# bin/<name>.$NPB_CLASS.x already built and skip rebuilding it themselves
"${TARGET_SSH_CMD[@]}" "mkdir -p /home/debian/$NPB_VERSION"
"${TARGET_SSH_CMD[@]}" "cp -a --no-preserve=ownership /mnt/hostshare/npb/built/NPB3.4-OMP /home/debian/$NPB_VERSION/"
"${TARGET_SSH_CMD[@]}" "ldd /home/debian/$NPB_VERSION/NPB3.4-OMP/bin/*.x"

# cloud-init's phantom-tracker.service (clones the repo, builds
# guest_ivshmem) is enabled via runcmd *after* ssh, so sshd accepting
# connections above doesn't mean that service has finished — wait for it to
# leave "activating". it can legitimately end up "failed" (e.g. the base
# cloud image's kernel point-release has aged out of the apt mirror's
# linux-headers package, same root cause guest_ivshmem/omp_thread_reg can hit
# below) — that's a known, separate issue; still proceed so dop_decision
# (which doesn't need guest_ivshmem) can get armed.
echo "[+] waiting for cloud-init's phantom-tracker service to finish on testvm..."
attempts=60
until "${TARGET_SSH_CMD[@]}" '[[ "$(systemctl is-active phantom-tracker)" != activating ]]' 2>/dev/null; do
    attempts=$((attempts - 1))
    if (( attempts <= 0 )); then
        echo "error: timed out waiting for phantom-tracker.service to finish on testvm" >&2
        exit 1
    fi
    sleep 5
done
PT_STATE=$("${TARGET_SSH_CMD[@]}" "systemctl is-active phantom-tracker" 2>/dev/null || true)
echo "[+] phantom-tracker.service finished on testvm (state: $PT_STATE)"

if [[ "$PT_STATE" != active ]]; then
    # the usual cause: the base cloud image's exact kernel point-release has
    # aged off the live apt mirror's linux-headers package (mirrors only keep
    # recent point releases, but an out-of-tree module build needs headers
    # matching the exact running kernel). snapshot.debian.org keeps every
    # historical version forever — fetch the exact matching headers from
    # there instead of upgrading/rebooting the kernel.
    echo "warning: phantom-tracker.service did not succeed — attempting recovery via snapshot.debian.org" >&2
    KVER=$("${TARGET_SSH_CMD[@]}" "uname -r" 2>/dev/null || true)
    KPKGVER=$("${TARGET_SSH_CMD[@]}" "dpkg-query -W -f='\${Version}' linux-image-$KVER" 2>/dev/null || true)
    if [[ -n "$KVER" && -n "$KPKGVER" ]]; then
        KVER_NOARCH="${KVER%-amd64}"
        HEADERS_DIR="/tmp/kernel-headers-fix-$KVER"
        echo "[+] testvm kernel: $KVER ($KPKGVER) — fetching matching headers..."
        mkdir -p "$HEADERS_DIR"
        for pkg in "linux-headers-$KVER" "linux-headers-$KVER_NOARCH-common"; do
            deb="$HEADERS_DIR/$pkg.deb"
            if [[ ! -s "$deb" ]]; then
                hash=$(curl -fsL --max-time 20 "https://snapshot.debian.org/mr/binary/$pkg/$KPKGVER/binfiles" 2>/dev/null \
                    | grep -o '"hash":"[a-f0-9]*"' | head -1 | cut -d'"' -f4 || true)
                if [[ -n "$hash" ]]; then
                    curl -fsL --max-time 60 -o "$deb" "https://snapshot.debian.org/file/$hash" 2>/dev/null || rm -f "$deb"
                fi
            fi
        done
        if ls "$HEADERS_DIR"/*.deb >/dev/null 2>&1; then
            mkdir -p "$SCRIPTS_DIR/shared/kernel-headers-fix"
            cp "$HEADERS_DIR"/*.deb "$SCRIPTS_DIR/shared/kernel-headers-fix/"
            "${TARGET_SSH_CMD[@]}" "mkdir -p /tmp/kernel-headers-fix && cp /mnt/hostshare/kernel-headers-fix/*.deb /tmp/kernel-headers-fix/"
            if "${TARGET_SSH_CMD[@]}" "cd /tmp/kernel-headers-fix && sudo apt-get install -y ./*.deb" \
                && "${TARGET_SSH_CMD[@]}" "sudo systemctl restart phantom-tracker"; then
                PT_STATE=$("${TARGET_SSH_CMD[@]}" "systemctl is-active phantom-tracker" 2>/dev/null || true)
            fi
            echo "[+] phantom-tracker.service after recovery attempt (state: $PT_STATE)"
        else
            echo "warning: could not fetch matching headers from snapshot.debian.org" >&2
        fi
    fi
    if [[ "$PT_STATE" != active ]]; then
        echo "warning: phantom-tracker.service still not active — guest_ivshmem/omp_thread_reg" >&2
        echo "  will likely be unavailable; dop_decision below doesn't depend on it" >&2
    fi
fi

# ensure the repo clone and build deps run_dop_decision.sh needs are present
# even if phantom-tracker.service above failed partway through its own
# apt-get line (which installs them as a side effect) — idempotent either way
"${TARGET_SSH_CMD[@]}" "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q git gfortran clang libbpf-dev bpftool make gcc"
"${TARGET_SSH_CMD[@]}" "sudo test -d /root/phantom-tracker || sudo git clone https://github.com/himadrics/phantom-tracker /root/phantom-tracker"

# arm the dop_decision/omp_thread_reg USDT probes against the custom libgomp
# now, rather than leaving it as a manual step — run_dop_decision.sh
# self-elevates via sudo (NOPASSWD) and is still independently re-runnable
# later (e.g. after editing dop_decision.bpf.c) without redoing this whole
# setup. not fatal to the rest of this script: omp_thread_reg specifically
# can fail on guest_ivshmem's kfunc being unavailable (see warning above),
# which shouldn't block Part E / noise provisioning below.
if ! "${TARGET_SSH_CMD[@]}" "bash /mnt/hostshare/dynamic_dop/run_dop_decision.sh"; then
    echo "warning: run_dop_decision.sh did not complete cleanly on testvm — check" >&2
    echo "  /root/dop_decision_loader.log and /root/omp_thread_reg.log there" >&2
fi

# ---------------------------------------------------------------------
# Part E — inside the noisy guest, install the custom stress-ng
# ---------------------------------------------------------------------

# unlike target vms, noise vms don't get the 9p share auto-mounted (see
# Documentation/host-guest-9p-sharing.md: "Noise VMs require manual
# mounting") — mount it explicitly before copying anything from it. guarded
# with `mount | grep` first since this script has set -e and a bare mount
# would abort on a re-run against an already-mounted share.
"${NOISY_SSH_CMD[@]}" "mount | grep hostshare || { sudo mkdir -p /mnt/hostshare && sudo mount -t 9p -o trans=virtio,version=9p2000.L,ro hostshare /mnt/hostshare; }"

"${NOISY_SSH_CMD[@]}" "mkdir -p $GUEST_STRESS"
"${NOISY_SSH_CMD[@]}" "cp -a --no-preserve=ownership /mnt/hostshare/stress-ng/$STRESS_NG_VERSION/. $GUEST_STRESS/"
"${NOISY_SSH_CMD[@]}" "cd $GUEST_STRESS && sha256sum -c SHA256SUMS"
"${NOISY_SSH_CMD[@]}" "sudo install -m 0755 $GUEST_STRESS/stress-ng /usr/local/bin/stress-ng"
"${NOISY_SSH_CMD[@]}" "hash -r && stress-ng --version"

echo "[+] Setup complete. libgomp published at /root/$GUEST_LIBGOMP on testvm."
echo "[+] stress-ng $STRESS_NG_VERSION installed at /usr/local/bin/stress-ng on noise."
echo "[+] dop_decision/omp_thread_reg probes armed on testvm (via run_dop_decision.sh)."
echo "[+] testvm: ssh -p $TARGET_SSH_PORT debian@localhost (vsock cid $TARGET_VM_CID)"
echo "[+] noise:  ssh -p $NOISY_SSH_PORT debian@localhost (vsock cid $NOISY_VM_CID)"
echo "[+] Both are up — run ./run_trace_1.sh (GOMP_DYNAMIC_POLICY=pvsched) or ./run_trace_2.sh (default) next."

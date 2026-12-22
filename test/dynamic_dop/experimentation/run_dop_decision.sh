#!/bin/bash
set -euo pipefail

# re-exec as root (sudo's default HOME reset, not -E, so ~/phantom-tracker
# below resolves to /root/phantom-tracker rather than the calling user's home)
if [[ $EUID -ne 0 ]]; then
    exec sudo bash "$0" "$@"
fi

exec > >(tee "$HOME/run_dop_decision.log") 2>&1

GUEST_LIBGOMP="$HOME/libgomp-releases/dev-1"

cd ~/phantom-tracker

if ! git remote get-url upstream >/dev/null 2>&1; then
    git remote add upstream https://github.com/NchangRoy/phantom-tracker.git
fi
git fetch upstream
git checkout -B main upstream/main

# ---------------------------------------------------------------------
# Build and attach the dop_decision USDT program
# ---------------------------------------------------------------------

cd ~/phantom-tracker/test/dynamic_dop
make LIBGOMP_PATH="$GUEST_LIBGOMP/libgomp.so.1"

# kill any dop_decision.loader left over from a previous run of this script
# — otherwise its probe stays attached alongside the new one, double-firing
pkill -f dop_decision.loader 2>/dev/null || true
sleep 1

# blocks forever (sleep loop until SIGINT/SIGTERM) to keep its USDT probe
# attached across the benchmark run below — backgrounded and redirected to
# its own log, same reasoning as omp_thread_reg.loader/barrier_sync.loader
# in test/experimentation/target_vm.sh: otherwise it holds this script's tee
# pipe open and whatever invokes this script never sees EOF
../bin/dop_decision.loader > "$HOME/dop_decision_loader.log" 2>&1 &
DOP_LOADER_PID=$!
sleep 3

if ! kill -0 "$DOP_LOADER_PID" 2>/dev/null; then
    echo "error: dop_decision.loader exited early — check $HOME/dop_decision_loader.log" >&2
    exit 1
fi

# ---------------------------------------------------------------------
# Build and attach the OpenMP thread tracker (omp_thread_reg)
#
# cloud-init normally builds and starts this at boot (test/experimentation/
# target_vm.sh), but that's wired to the old full-custom-GCC-toolchain
# LIBGOMP_PATH, which doesn't exist in this workflow — only a standalone
# libgomp.so.1 is shipped here — so its boot-time attempt fails silently.
# Rebuild and start it explicitly against the custom libgomp instead.
# ---------------------------------------------------------------------

cd ~/phantom-tracker/pvsched-ebpf/guest
make clean
make LIBGOMP_PATH="$GUEST_LIBGOMP/libgomp.so.1"

pkill -f omp_thread_reg.loader 2>/dev/null || true
sleep 1
# clears only this program's own pins, not the whole bpffs — dop_decision's
# USDT link isn't pinned, so a blanket "rm -rf /sys/fs/bpf/*" (as in
# target_vm.sh) would be needlessly destructive here. cloud-init's own boot-
# time attempt (guest_ivshmem_driver_setup.sh, against the system libgomp)
# pins the same 5 paths and then exits — pinned links/maps outlive the
# process that created them, so cloud-init's pins are still live in the
# kernel even with no matching process; all 5 must be cleared (not just the
# map) or this program's own re-pin attempt fails with "File exists".
rm -f /sys/fs/bpf/omp_threads_map /sys/fs/bpf/links/master \
    /sys/fs/bpf/links/sched_switch /sys/fs/bpf/links/sched_process_exit \
    /sys/fs/bpf/links/sched_process_exec

./omp_thread_reg.loader > "$HOME/omp_thread_reg.log" 2>&1 &
sleep 3

if [[ ! -e /sys/fs/bpf/omp_threads_map ]]; then
    echo "error: omp_thread_reg.loader did not pin /sys/fs/bpf/omp_threads_map" >&2
    echo "  it likely exited early (check $HOME/omp_thread_reg.log)" >&2
    exit 1
fi

# ---------------------------------------------------------------------
# Install and compile the NAS CG benchmark against the custom libgomp
# (same approach as test/experimentation/default.sh / barrier_sync.sh:
# point LD_LIBRARY_PATH at the custom runtime rather than the README's
# -L/-rpath/-l:libgomp.so.1 link flags, since that's the established
# convention elsewhere in this project)
# ---------------------------------------------------------------------

NPB_VERSION="NPB3.4.3"
NPB_ARCHIVE="${NPB_VERSION}.tar.gz"
NPB_URL="https://www.nas.nasa.gov/assets/npb/${NPB_ARCHIVE}"

NPB_ROOT="/home/debian/$NPB_VERSION"
NPB_DIR="$NPB_ROOT/NPB3.4-OMP"

export LD_LIBRARY_PATH="$GUEST_LIBGOMP:${LD_LIBRARY_PATH:-}"

cd /home/debian

if [[ ! -d "$NPB_ROOT" ]]; then
    if [[ -f "/mnt/hostshare/npb/$NPB_ARCHIVE" ]]; then
        echo "[+] copying $NPB_ARCHIVE from the host share..."
        cp "/mnt/hostshare/npb/$NPB_ARCHIVE" "$NPB_ARCHIVE"
    else
        echo "[+] $NPB_ARCHIVE not found on the share, downloading..."
        USER_AGENT="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        if command -v wget >/dev/null 2>&1; then
            wget --no-check-certificate --user-agent="$USER_AGENT" --tries=3 -O "$NPB_ARCHIVE" "$NPB_URL"
        elif command -v curl >/dev/null 2>&1; then
            curl -Lk --retry 3 -A "$USER_AGENT" -o "$NPB_ARCHIVE" "$NPB_URL"
        else
            echo "error: wget or curl is required" >&2
            exit 1
        fi
    fi
    tar -xzf "$NPB_ARCHIVE"
else
    echo "[+] $NPB_ROOT already exists, skipping download"
fi

cd "$NPB_DIR"

if [[ ! -f config/make.def ]]; then
    cp config/make.def.template config/make.def
fi

BINARY="./bin/cg.B.x"

if [[ -x "$BINARY" ]]; then
    echo "[+] $BINARY already built, skipping"
else
    make clean >/dev/null 2>&1 || true
    make cg CLASS=B
fi

echo "[+] libgomp linked into $BINARY:"
ldd "$BINARY" | grep -E 'libgomp\.so'

echo "[+] dop_decision.loader attached (pid $DOP_LOADER_PID, log: $HOME/dop_decision_loader.log)"
echo "[+] omp_thread_reg.loader attached (pinned /sys/fs/bpf/omp_threads_map, log: $HOME/omp_thread_reg.log)"
echo "[+] NAS CG.B ready at $NPB_DIR/$BINARY"


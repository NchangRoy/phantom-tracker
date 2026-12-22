#!/bin/bash
set -u

# always operate from this script's own directory, regardless of the caller's
# cwd — matches setup_vms.sh
cd "$(dirname "${BASH_SOURCE[0]}")"

exec > >(tee "$HOME/run_trace_1.log") 2>&1

# must match setup_vms.sh — kept in sync by hand since these are static and
# duplicating them keeps this script runnable on its own, repeatedly,
# without depending on any state left behind by setup_vms.sh
TARGET_VM_CID=3
NOISY_VM_CID=4

TARGET_SSH_PORT=2222
NOISY_SSH_PORT=2223

# port the trace-cmd agent listens on in each guest; passed to -A as @cid:port
TRACE_AGENT_PORT=823

# the host OS's own trace-cmd is newer than the Debian 12 guests' and isn't
# wire-compatible with them for multi-agent recording (see
# dev-tools/trace-cmd/README and setup_vms.sh, which builds this) — use the
# guest-matching one for the host side instead of whatever's on $PATH
TRACE_CMD_RELEASE="/root/trace-cmd-host"
TRACE_CMD_BIN="$TRACE_CMD_RELEASE/trace-cmd"
if [[ ! -x "$TRACE_CMD_BIN" ]]; then
    echo "error: $TRACE_CMD_BIN not found — run setup_vms.sh first" >&2
    exit 1
fi

STRESS_NG_VERSION=0.19.02
GUEST_STRESS="stress-ng-releases/$STRESS_NG_VERSION"

# number of dop_benchmark_pvsched.sh iterations; override with RUNS=N ./run_trace_1.sh
RUNS="${RUNS:-10}"

# noise stressor tuning — override with STRESS_LOAD=N / STRESS_DIST=type.
# STRESS_DIST deliberately defaults to a randomized distribution rather than
# "cluster" (the least randomized of stress-ng's four --workload-dist
# options); STRESS_SEED stays fixed by default so run_trace_1.sh (pvsched)
# and run_trace_2.sh (default) see the *same* noise pattern — a fair A/B
# comparison needs identical noise, not independently-random noise on each
# side. override STRESS_SEED too if you want a different pattern, but keep
# it identical between the two scripts for a given comparison.
STRESS_LOAD="${STRESS_LOAD:-70}"
STRESS_DIST="${STRESS_DIST:-random3}"
STRESS_SEED="${STRESS_SEED:-1234567890123456789}"

# STRESS_TYPE=workload (default) runs the seeded synthetic --workload
# stressor inside the noisy VM, as above. STRESS_TYPE=cpu instead runs a
# plain --cpu busy-loop, also inside the noisy VM — --cpu doesn't need a
# seed to be comparable across runs (no internal randomness to reproduce),
# unlike --workload's probabilistic access-pattern model. STRESS_CPU_WORKERS
# only applies to STRESS_TYPE=cpu; left empty by default so the launch
# command below resolves it against the noisy VM's own core count.
STRESS_TYPE="${STRESS_TYPE:-workload}"
STRESS_CPU_WORKERS="${STRESS_CPU_WORKERS:-}"

# trace-cmd's per-cpu temp files land in whatever directory record is run
# from and can run into the tens/hundreds of MB per guest — /root sits on
# the host's small root partition (easily driven to full alongside VM disk
# growth), so default to /tmp instead, which is its own much larger
# partition on Grid5000 nodes (confirmed: root ~30G vs /tmp ~375G).
TRACE_OUTPUT_DIR="${TRACE_OUTPUT_DIR:-/tmp/phantom-traces}"
mkdir -p "$TRACE_OUTPUT_DIR"
TRACE_FILE="$TRACE_OUTPUT_DIR/dop-pvsched-trace.dat"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes)
TARGET_SSH_CMD=(ssh -p "$TARGET_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost)
NOISY_SSH_CMD=(ssh -p "$NOISY_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost)

# stops everything this script starts: stress-ng, the host-side trace-cmd
# record (if still running, e.g. on Ctrl-C), and the trace-cmd agent on both
# guests — deliberately not the qemu vm processes, so re-running this script
# after a failure doesn't require tearing down and rebuilding the vms
TRACE_PID=""
cleanup() {
    echo "[+] Cleaning up..."
    if [[ -n "$TRACE_PID" ]] && kill -0 "$TRACE_PID" 2>/dev/null; then
        kill -INT "$TRACE_PID" 2>/dev/null
        wait "$TRACE_PID" 2>/dev/null
    fi
    "${TARGET_SSH_CMD[@]}" "sudo pkill -f 'trace-cmd agent'" 2>/dev/null
    "${NOISY_SSH_CMD[@]}" "sudo pkill -f 'trace-cmd agent'" 2>/dev/null
    "${NOISY_SSH_CMD[@]}" "sudo pkill -f stress-ng" 2>/dev/null
}
trap cleanup EXIT INT TERM

# trace-cmd isn't part of the cloud-init package list, install it on both vms
"${TARGET_SSH_CMD[@]}" "sudo apt-get install -y trace-cmd"
"${NOISY_SSH_CMD[@]}" "sudo apt-get install -y trace-cmd"

# ptp_kvm lets trace-cmd synchronize host/guest clocks when combining traces
# via -A below — without it record fails with "Failed to synchronize
# timestamps with guest" as soon as it attempts the sync handshake
"${TARGET_SSH_CMD[@]}" "sudo modprobe ptp_kvm"
"${NOISY_SSH_CMD[@]}" "sudo modprobe ptp_kvm"

# sched_stat_runtime etc. are gated behind schedstats, which the kernel
# disables by default for overhead reasons — without this the agent fails to
# enable those tracepoints and drops the connection entirely
"${TARGET_SSH_CMD[@]}" "sudo sysctl -w kernel.sched_schedstats=1"
"${NOISY_SSH_CMD[@]}" "sudo sysctl -w kernel.sched_schedstats=1"

# start the trace-cmd agent fresh on each guest (kill any stale one first —
# e.g. left running by a previous interrupted run of this script) and start
# the combined host-side record in the background, so the rest of this
# script can run unattended instead of waiting on a manual confirmation
echo "[+] starting trace-cmd agent on both guests (port $TRACE_AGENT_PORT)..."
# the pkill pattern must never appear anywhere else in the same remote
# command string, or it matches its own invoking shell's cmdline and kills
# it — including, if chained before another command with `;`, before that
# next command ever runs. kill and start as two separate ssh calls so a
# self-match (harmless on its own: the kill already fired, nothing else was
# queued to lose) can never swallow the start.
"${TARGET_SSH_CMD[@]}" "sudo pkill -f 'trace-cmd agent'" 2>/dev/null
"${NOISY_SSH_CMD[@]}" "sudo pkill -f 'trace-cmd agent'" 2>/dev/null
# -D (daemon mode) was also observed not to reliably persist in this guest
# environment (exited within ~1s even with no pkill involved) — ssh -f
# keeps a plain foreground `trace-cmd agent` alive instead, same pattern
# used for dop_decision.loader/omp_thread_reg.loader elsewhere.
ssh -f -p "$TARGET_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost "sudo trace-cmd agent -p $TRACE_AGENT_PORT"
ssh -f -p "$NOISY_SSH_PORT" "${SSH_OPTS[@]}" debian@localhost "sudo trace-cmd agent -p $TRACE_AGENT_PORT"
sleep 2

echo "[+] starting trace-cmd record on host -> $TRACE_FILE..."
# -o is rejected outright ("-o incompatible with agent recording") when
# combined with -A, regardless of trace-cmd version (confirmed on both
# 3.1.6 and 3.3.1) — control the output path via cwd and trace-cmd's
# default filename (trace.dat) instead, then rename it after the run
rm -f "$TRACE_FILE" "$TRACE_OUTPUT_DIR/trace.dat"
# exec inside the subshell so it's replaced by trace-cmd itself (same pid) —
# otherwise $! below would be the subshell's pid, and `kill -INT` on it
# wouldn't necessarily reach the actual trace-cmd process to stop it cleanly
(cd "$TRACE_OUTPUT_DIR" && exec env LD_LIBRARY_PATH="$TRACE_CMD_RELEASE:${LD_LIBRARY_PATH:-}" "$TRACE_CMD_BIN" record -e sched -v \
    -A @"$TARGET_VM_CID":"$TRACE_AGENT_PORT" --name vm1 \
    -e printk:console -e sys_enter_sched_setaffinity -e sys_enter_futex -e bpf_trace -e sched -v \
    -A @"$NOISY_VM_CID":"$TRACE_AGENT_PORT" --name vm2 \
    -e sched -v) &
TRACE_PID=$!

# give it time to negotiate the kvm time-sync protocol with both guests
# (two connections here vs. one for dop_benchmark_*.sh's own internal
# trace-cmd invocation, which only waits 2s)
sleep 5
if ! kill -0 "$TRACE_PID" 2>/dev/null; then
    echo "error: trace-cmd record exited early — check the output above" >&2
    exit 1
fi

# start noise with the container-built scheduler-workload stress-ng (see
# dev-tools/stress-ng/README) instead of the distro package — Debian 12's
# packaged 0.15.06 lacks the --workload stressor. setup_vms.sh builds,
# publishes and installs it to /usr/local/bin/stress-ng in this vm.
# evaluate.sh, which that README names as the canonical caller of these
# flags, doesn't exist in this repo yet, so the flags below are adapted from
# the Dockerfile's documented smoke-test parameters: --workload-threads is
# scaled to nproc (the smoke test uses 1, just to prove it runs), and
# --timeout/--verbose are dropped since this should run for the whole
# experiment, not a 1-second check — cleanup() pkills it on exit.
# launched via systemd-run into system.slice, not the plain debian ssh login
# user, for the same cgroup pids-controller reason documented in run_trace_1.sh
if [[ "$STRESS_TYPE" == "cpu" ]]; then
    "${NOISY_SSH_CMD[@]}" "sudo systemd-run --unit=stress-ng --slice=system.slice --collect \
        /usr/local/bin/stress-ng --cpu ${STRESS_CPU_WORKERS:-\$(nproc)} --cpu-load 100"
else
    "${NOISY_SSH_CMD[@]}" "sudo systemd-run --unit=stress-ng --slice=system.slice --collect \
        /usr/local/bin/stress-ng --workload 1 --workload-threads \$(nproc) \
        --workload-dist $STRESS_DIST --workload-method inc64 --workload-load $STRESS_LOAD \
        --workload-slice-us 100000 --workload-quanta-us 1000 \
        --seed $STRESS_SEED"
fi

# wait for sometime
sleep 10

# run the GOMP_DYNAMIC_POLICY=pvsched benchmark in target vm (blocks until it
# completes). SKIP_INTERNAL_TRACE tells it not to start its own trace-cmd
# record, since the host is already recording both guests via the manually-
# run trace-cmd record above.
"${TARGET_SSH_CMD[@]}" "SKIP_INTERNAL_TRACE=1 RUNS=$RUNS bash /mnt/hostshare/dynamic_dop/dop_benchmark_pvsched.sh"

echo "[+] Benchmark finished — stopping trace-cmd record..."
if kill -0 "$TRACE_PID" 2>/dev/null; then
    kill -INT "$TRACE_PID"
    wait "$TRACE_PID" 2>/dev/null
else
    echo "warning: trace-cmd record (pid $TRACE_PID) was no longer running — it" >&2
    echo "  likely died earlier (e.g. a vsock connection failure); the trace below" >&2
    echo "  may be incomplete or missing" >&2
fi
TRACE_PID=""
[[ -s "$TRACE_OUTPUT_DIR/trace.dat" ]] && mv "$TRACE_OUTPUT_DIR/trace.dat" "$TRACE_FILE"
if [[ -s "$TRACE_FILE" ]]; then
    echo "[+] Trace saved to $TRACE_FILE"
else
    echo "error: $TRACE_FILE is missing or empty — trace-cmd record did not" >&2
    echo "  produce usable output for this run" >&2
fi

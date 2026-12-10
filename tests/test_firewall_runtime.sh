#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/.." && pwd)
source "$project/scripts/lib/firewall_runtime.sh"

calls=()
checks=0
record() { calls+=("$1"); }
log() { :; }
fw_mode_enabled() { [ "$enabled" = true ]; }
prepare_ok=true
fw_apply_prepare_state() { record prepare; [ "$prepare_ok" = true ]; }
fw_mode_control_iface() { printf 'eth0\n'; }
invalidate_ok=true
quarantine_ok=true
isolation_ok=true
republish_ok=true
fw_lifecycle_invalidate() { record invalidate; [ "$invalidate_ok" = true ]; }
fw_lifecycle_become_firewall_ready() { record "install:$*"; [ "$quarantine_ok" = true ]; }
fw_apply_install_isolation() { record isolation; [ "$isolation_ok" = true ]; }
fw_lifecycle_integrity() { record integrity; [ "$integrity" = true ]; }
fw_mode_refresh() { record "refresh:$1"; }
fw_dns_start() { record "dns:$1"; [ "$dns" = true ]; }
fw_dns_stop() { record stop-dns; }
fw_dns_ready() { record dns-ready; }
fw_mode_is_tun() { [ "$1" = TUN ]; }
fw_mode_tunnel_iface() { printf 'tun0\n'; }
fw_lifecycle_workload_ready() { record "admit:$*"; }
fw_lifecycle_republish_ready() { record "publish:$1"; [ "$republish_ok" = true ]; }

expect() {
    local actual
    actual=$(IFS=,; printf '%s' "${calls[*]}")
    checks=$((checks + 1))
    if [ "$actual" != "$1" ]; then
        printf 'Expected %s, got %s\n' "$1" "$actual" >&2
        exit 1
    fi
    calls=()
}

failed() {
    checks=$((checks + 1))
    printf 'FAILED: %s\n' "$1" >&2
    exit 1
}

enabled=false
fw_runtime_shutdown
expect ''
enabled=true
fw_runtime_bootstrap
expect 'prepare,invalidate,install:BOOTSTRAP  eth0 lo'

# Bootstrap must not return before isolation when the state store cannot be
# prepared: PID 1 fails either way, but the kernel has to keep denying packets.
prepare_ok=false
if fw_runtime_bootstrap; then
    failed "bootstrap fails when the state store cannot be prepared"
fi
expect 'prepare,invalidate,install:BOOTSTRAP  eth0 lo'
prepare_ok=true
integrity=false
if fw_runtime_before_reconnect TUN; then failed "before_reconnect reports integrity loss"; fi
expect integrity
integrity=true
fw_runtime_before_reconnect TUN
expect 'integrity,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
dns=false
if fw_runtime_after_reconnect TUN; then failed "after_reconnect reports an incomplete activation"; fi
expect 'refresh:TUN,dns:TUN,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
dns=true
fw_runtime_after_reconnect TUN
expect 'refresh:TUN,dns:TUN,publish:TUN,dns-ready,admit:TUN tun0'

# An integrity failure must not skip isolation: the table may have been deleted
# or softened while shared-namespace workloads kept running.
integrity=false
if ! fw_runtime_shutdown; then
    failed "shutdown quarantines after integrity loss"
fi
expect 'integrity,invalidate,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
integrity=true

# A readiness record that cannot be invalidated must not block packet denial.
invalidate_ok=false
if ! fw_runtime_quarantine; then
    failed "quarantine installs even when invalidation fails"
fi
expect 'invalidate,install:BOOTSTRAP  eth0 lo'
invalidate_ok=true

# The mode/readiness path needs the state store.  When it fails, isolation must
# still reach the kernel through the state-independent path.
quarantine_ok=false
if ! fw_runtime_quarantine; then
    failed "quarantine falls back to kernel isolation when the mode path fails"
fi
expect 'invalidate,install:BOOTSTRAP  eth0 lo,isolation'
quarantine_ok=true
if ! fw_runtime_shutdown; then
    failed "shutdown confirms a fallback quarantine that reached the kernel"
fi
expect 'integrity,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'

# Only when the kernel isolation itself fails is the quarantine unconfirmed.
quarantine_ok=false
isolation_ok=false
if fw_runtime_shutdown; then
    failed "shutdown reports a quarantine that could not be installed"
fi
expect 'integrity,invalidate,install:BOOTSTRAP  eth0 lo,isolation,stop-dns'
quarantine_ok=true
isolation_ok=true

# A readiness publication failure on the activation path must isolate right
# away instead of waiting for a later install that can fail the same way.
republish_ok=false
if fw_runtime_after_reconnect TUN; then
    failed "after_reconnect reports a readiness publication failure"
fi
expect 'refresh:TUN,dns:TUN,publish:TUN,isolation,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
republish_ok=true

if ! fw_runtime_shutdown; then
    failed "shutdown confirms a successful quarantine"
fi
expect 'integrity,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'

printf 'firewall_runtime: %s passed\n' "$checks"

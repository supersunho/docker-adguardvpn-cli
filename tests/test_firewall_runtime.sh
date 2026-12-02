#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/.." && pwd)
source "$project/scripts/lib/firewall_runtime.sh"

calls=()
record() { calls+=("$1"); }
log() { :; }
fw_mode_enabled() { [ "$enabled" = true ]; }
fw_apply_prepare_state() { record prepare; }
fw_mode_control_iface() { printf 'eth0\n'; }
fw_lifecycle_invalidate() { record invalidate; }
fw_lifecycle_become_firewall_ready() { record "install:$*"; }
fw_lifecycle_integrity() { record integrity; [ "$integrity" = true ]; }
fw_mode_refresh() { record "refresh:$1"; }
fw_dns_start() { record "dns:$1"; [ "$dns" = true ]; }
fw_dns_stop() { record stop-dns; }
fw_dns_ready() { record dns-ready; }
fw_mode_is_tun() { [ "$1" = TUN ]; }
fw_mode_tunnel_iface() { printf 'tun0\n'; }
fw_lifecycle_workload_ready() { record "admit:$*"; }
fw_lifecycle_republish_ready() { record "publish:$1"; }

expect() {
    local actual
    actual=$(IFS=,; printf '%s' "${calls[*]}")
    if [ "$actual" != "$1" ]; then
        printf 'Expected %s, got %s\n' "$1" "$actual" >&2
        exit 1
    fi
    calls=()
}

enabled=false
fw_runtime_shutdown
expect ''
enabled=true
fw_runtime_bootstrap
expect 'prepare,invalidate,install:BOOTSTRAP  eth0 lo'
integrity=false
if fw_runtime_before_reconnect TUN; then exit 1; fi
expect integrity
integrity=true
fw_runtime_before_reconnect TUN
expect 'integrity,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
dns=false
if fw_runtime_after_reconnect TUN; then exit 1; fi
expect 'refresh:TUN,dns:TUN,invalidate,install:BOOTSTRAP  eth0 lo,stop-dns'
dns=true
fw_runtime_after_reconnect TUN
expect 'refresh:TUN,dns:TUN,publish:TUN,dns-ready,admit:TUN tun0'
printf 'firewall_runtime: 6 passed\n'

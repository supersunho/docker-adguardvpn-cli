#!/bin/bash

# The gateway owns the policy. Workloads enter through the host admission command.
fw_runtime_quarantine() {
    local control
    control=$(fw_mode_control_iface) || return 1
    fw_lifecycle_invalidate || return 1
    fw_lifecycle_become_firewall_ready BOOTSTRAP "" "$control" lo
}

fw_runtime_bootstrap() {
    fw_apply_prepare_state || return 1
    fw_runtime_quarantine
}

fw_runtime_dns_upstreams() {
    local file="$HOME/.local/share/adguardvpn-cli/firewall-dns.upstream"
    [ -z "${ADGUARD_FIREWALL_DOH:-}" ] || return 0
    [ "${ADGUARD_USE_CUSTOM_DNS:-true}" = false ] || return 0
    if [ -r "$file" ]; then
        FW_DNS_UPSTREAMS=$(cat -- "$file") || return 1
    else
        FW_DNS_UPSTREAMS=$(awk '$1 == "nameserver" && $2 !~ /^(127\.|::1$)/ {print $2}' /etc/resolv.conf) || return 1
    fi
    if [ -z "$FW_DNS_UPSTREAMS" ]; then
        log ERROR "Set a VPN-reachable resolver in firewall-dns.upstream when custom DNS is disabled and Docker DNS is the only resolver"
        return 1
    fi
    export FW_DNS_UPSTREAMS
}

fw_runtime_admit() {
    local mode="${1:-${ADGUARD_CONNECTION_TYPE}}" tunnel=""
    if fw_mode_is_tun "$mode"; then
        tunnel=$(fw_mode_tunnel_iface) || return 70
    fi
    fw_dns_ready || return 70
    fw_lifecycle_workload_ready "$mode" "$tunnel"
}

fw_runtime_activate() {
    local mode="$1"
    fw_mode_refresh "$mode" && fw_dns_start "$mode" && \
        fw_lifecycle_republish_ready "$mode" && fw_runtime_admit "$mode"
}

fw_runtime_before_reconnect() {
    fw_lifecycle_integrity && fw_runtime_quarantine && fw_dns_stop
}

fw_runtime_after_reconnect() {
    local mode="$1"
    if fw_runtime_activate "$mode"; then
        return 0
    fi
    fw_runtime_quarantine || log ERROR "Could not restore quarantine after reconnect"
    fw_dns_stop || log ERROR "Could not stop DNS listeners after reconnect failure"
    return 1
}

fw_runtime_check_integrity() {
    fw_mode_enabled || return 0
    if fw_lifecycle_integrity; then
        return 0
    fi
    fw_lifecycle_invalidate || log ERROR "Could not invalidate firewall readiness"
    return 1
}

fw_runtime_shutdown() {
    fw_mode_enabled || return 0
    fw_runtime_check_integrity || return 1
    fw_runtime_quarantine && fw_dns_stop
}

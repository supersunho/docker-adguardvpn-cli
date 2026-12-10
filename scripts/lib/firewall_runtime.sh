#!/bin/bash

# The gateway owns the policy. Workloads enter through the host admission command.

# fw_runtime_quarantine — install the pre-validated minimal drop policy.  This
# is the runtime's only isolation primitive: bootstrap, reconnect and every
# failure path end here, so packet denial must not depend on the readiness
# record being removable.  A failed invalidation is reported and the quarantine
# is installed anyway -- the install republishes the record, and skipping it
# would leave shared-namespace workloads running behind no policy at all.
#
# The mode/readiness path needs the state store and the mode layer.  When it
# fails (a broken state directory is the common case) the kernel-only isolation
# path is used instead: a state store that cannot be written must never be the
# reason the container keeps running without a policy.
fw_runtime_quarantine() {
    local control table chain
    control=$(fw_mode_control_iface) || control=""
    table="${FW_LIFECYCLE_TABLE:-${FW_MODE_TABLE:-adguardvpn_fw}}"
    chain="${FW_LIFECYCLE_CHAIN:-${FW_MODE_CHAIN:-output}}"

    fw_lifecycle_invalidate || log ERROR "Could not invalidate firewall readiness; installing the minimal drop policy anyway"

    if [ -n "$control" ] && fw_lifecycle_become_firewall_ready BOOTSTRAP "" "$control" lo; then
        return 0
    fi

    if declare -F fw_apply_install_isolation >/dev/null 2>&1 && \
       fw_apply_install_isolation "$table" "$chain"; then
        log WARN "Quarantine fell back to the state-independent isolation policy; admission stays closed"
        return 0
    fi
    log ERROR "Could not install the minimal drop policy in the kernel — the host must stop the workloads that share this network namespace"
    return 1
}

# fw_runtime_bootstrap — first start.  The state store is a convenience for the
# recorded generation; it must never decide whether the kernel gets a policy.
# When preparing the store fails (unwritable, symlinked or otherwise unusable)
# the minimal drop policy is still installed from the state-independent path and
# the bootstrap then fails: PID 1 must refuse to start a container that may have
# no policy, but it must not leave shared-namespace workloads unprotected while
# it does so.
fw_runtime_bootstrap() {
    if ! fw_apply_prepare_state; then
        log ERROR "Could not prepare the firewall state store; installing the minimal drop policy before failing bootstrap"
        fw_runtime_quarantine \
            || log ERROR "Could not install the minimal drop policy during bootstrap — the host must stop the workloads that share this network namespace"
        return 1
    fi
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

# fw_runtime_activate <mode> — install the service generation, start the DNS
# proxy, bind admission to that generation and admit the workload.
#
# The readiness record is the commit point of the transition.  When it cannot
# be republished the service generation is live and verified but no admission
# path can be bound to it, so isolation is installed immediately from the
# state-independent path.  Waiting for a later install is not enough: that
# install can fail for the very reason the publication failed (an unusable
# state store) and would leave the service policy applying with nobody able to
# prove what is installed.
fw_runtime_activate() {
    local mode="$1" table chain
    fw_mode_refresh "$mode" || return 1
    fw_dns_start "$mode" || return 1
    if ! fw_lifecycle_republish_ready "$mode"; then
        table="${FW_LIFECYCLE_TABLE:-${FW_MODE_TABLE:-adguardvpn_fw}}"
        chain="${FW_LIFECYCLE_CHAIN:-${FW_MODE_CHAIN:-output}}"
        if declare -F fw_apply_install_isolation >/dev/null 2>&1 && \
           fw_apply_install_isolation "$table" "$chain"; then
            log WARN "Readiness publication failed; the verified minimal isolation policy is live and admission stays closed"
        else
            log ERROR "Readiness publication failed and the isolation policy could not be installed — the host must stop the workloads that share this network namespace"
        fi
        return 1
    fi
    fw_runtime_admit "$mode"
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

# fw_runtime_shutdown — close the container.  Quarantine comes first, while the
# DNS listeners are still up, so the order is "deny packets, then stop
# endpoints".  An integrity failure is reported but never skips isolation: a
# table that was deleted or softened while shared-namespace workloads kept
# running is exactly the case quarantine exists for, and returning early would
# leave those workloads unisolated.
#
# The return code tracks the isolation outcome only: 0 means the minimal drop
# policy is installed and the listeners are stopped, non-zero means isolation
# could not be established and the host must stop the workloads itself.
fw_runtime_shutdown() {
    local rc=0
    fw_mode_enabled || return 0
    fw_runtime_check_integrity || log WARN "Firewall integrity check failed during shutdown; installing the minimal drop policy anyway"
    fw_runtime_quarantine || {
        log ERROR "Could not install the minimal drop policy during shutdown; stop the workloads that share this network namespace on the host"
        rc=1
    }
    fw_dns_stop || {
        log ERROR "Could not stop the DNS listeners during shutdown"
        rc=1
    }
    return "$rc"
}

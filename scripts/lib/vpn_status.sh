#!/bin/bash
## =============================================================================
## AdGuard VPN status parsing and the shared container-health predicate.
##
## check_adguard_vpn_status() is intentionally tolerant of adguardvpn-cli
## output drift: previous versions anchored on an exact prefix (`Status:`), so
## a localized or reworded status line (`Connection status: Connected`,
## `AdGuard VPN connected`, `VPN: Connected`) was misread as disconnected.
##
## A line counts as connected when it contains the standalone word
## `connected`.  The POSIX character classes replace GNU-only \b and also
## reject `Disconnected`, `NotConnected` and `Connecting`.  A line that
## negates or historicises the word (`not connected`, `not yet connected`,
## `no longer connected`, `previously connected`, `last connected`,
## `was connected`) is skipped instead, so the CLI's disconnected messages
## are not mistaken for a live tunnel.
## =============================================================================

check_adguard_vpn_status() {
    if ! command -v adguardvpn-cli >/dev/null 2>&1; then
        log ERROR "adguardvpn-cli not found"
        return 1
    fi

    local status
    status=$(run_startup_probe adguardvpn-cli status 2>/dev/null) || return 1

    local connected='(^|[^[:alpha:]])connected([^[:alpha:]]|$)'
    local absent='(^|[^[:alpha:]])(not|never|previously|last|was|no[[:space:]]+longer)([[:space:]]+[[:alpha:]]+){0,2}[[:space:]]+connected([^[:alpha:]]|$)'
    local line
    while IFS= read -r line; do
        line=${line,,}
        [[ $line =~ $connected ]] || continue
        if [[ $line =~ $absent ]]; then
            continue
        fi
        log DEBUG "VPN is connected"
        return 0
    done <<< "$status"

    log DEBUG "VPN is not connected"
    return 1
}

check_vpn_health() {
    if ! is_socks_mode; then
        check_adguard_vpn_status
        return $?
    fi
    if ! ks_socks_port_listening; then
        log ERROR "SOCKS5 proxy port is not listening"
        return 1
    fi
    local proxy_ip
    local _socks_probe_timeout_s=2
    if ! proxy_ip=$(ks_detect_ip_consistent 2>/dev/null) || ! _is_valid_ipv4 "$proxy_ip"; then
        log ERROR "SOCKS5 proxy egress probe failed"
        return 1
    fi
    log DEBUG "SOCKS5 proxy egress is healthy (${proxy_ip})"
}

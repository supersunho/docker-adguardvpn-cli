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

    local status timeout_s=5
    if declare -F rc_cli_run >/dev/null; then
        ## rc_cli_run already runs the CLI under GNU timeout; feed it the
        ## remaining startup budget instead of wrapping a shell function in
        ## another timeout.
        if (( _probe_deadline_us )); then
            timeout_s=$(startup_remaining 5) || return 1
            ## rc_cli_run accepts whole seconds only; round up so a sub-second
            ## budget still runs the check (bounded by the post-call deadline).
            timeout_s=${timeout_s%%.*}
            [ "$timeout_s" -ge 1 ] || timeout_s=1
        fi
        status=$(rc_cli_run "$timeout_s" status 2>/dev/null) || return 1
    else
        status=$(run_startup_probe adguardvpn-cli status 2>/dev/null) || return 1
    fi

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

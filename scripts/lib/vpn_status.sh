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
    if (( _probe_deadline_us )); then
        ## A startup deadline is live: give timeout(1) the exact fractional
        ## budget through run_startup_probe.  rc_cli_run takes whole seconds,
        ## so 1.9s became 1s and killed a CLI that answered at 1.5s; its 2s
        ## kill-after also let a TERM-ignoring CLI overshoot the grace.  The
        ## 5s cap keeps one hung status call from consuming a long grace.
        status=$(run_startup_probe --cap 5 adguardvpn-cli status 2>/dev/null) || return 1
    elif declare -F rc_cli_run >/dev/null; then
        status=$(rc_cli_run 5 status 2>/dev/null) || return 1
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

# Usage: check_vpn_health [socks_probe_timeout_seconds]
#   The optional bound applies to each SOCKS egress HTTP request (default 2s,
#   sized so the compose healthcheck's five services stay under its 15s
#   timeout). The steady-state supervisor passes a larger bound because it
#   ticks once a minute.
check_vpn_health() {
    local _socks_probe_timeout_s="${1:-2}"
    if ! is_socks_mode; then
        check_adguard_vpn_status
        return $?
    fi
    if ! ks_socks_port_listening; then
        log ERROR "SOCKS5 proxy port is not listening"
        return 1
    fi
    # Call directly and read KS_PROBE_IP rather than capturing stdout: a
    # command substitution would run the detector in a subshell, losing its
    # lock/fallback state and hiding its warnings.
    if ! ks_detect_ip_consistent >/dev/null || ! _is_valid_ipv4 "${KS_PROBE_IP:-}"; then
        log ERROR "SOCKS5 proxy egress probe failed"
        return 1
    fi
    log DEBUG "SOCKS5 proxy egress is healthy (${KS_PROBE_IP})"
}

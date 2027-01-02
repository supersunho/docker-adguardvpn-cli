#!/bin/bash
#
# AdGuard VPN -- Utility function loader
#
# This file is the single entry point for all utility functions.
# It sources the modular lib/ hierarchy.
#
# Existing callers (docker-entrypoint.sh, init.sh, killswitch.sh)
# continue to work unchanged by sourcing this file.

# =============================================================================
# Library loader
# =============================================================================

_UTILS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_LIB_DIR="${_UTILS_DIR}/lib"
if [ ! -d "$_LIB_DIR" ]; then
    _LIB_DIR="/opt/adguardvpn_cli/scripts/lib"
fi

# Source each module in dependency order.
# logging.sh must come first since other modules use log().
# error_handling.sh should be early since it provides die/try/retry.
# config.sh must come before killswitch_detector.sh because the
# detector snapshots config values at source time.
# dns_address.sh must come before firewall_dns.sh, which uses its canonical
# upstream address parser (scripts/firewall-dns-query.sh loads it directly
# because that worker never loads this loader).
# persistent_identity.sh is sourced unconditionally when present so its
# functions are always available to PID1, but the apply logic is opt-in via
# ADGUARD_PERSISTENT_IDENTITY.
for _module in \
    logging.sh \
    error_handling.sh \
    config.sh \
    persistent_identity.sh \
    network.sh \
    ip_detection.sh \
    vpn_status.sh \
    killswitch_state.sh \
    killswitch_detector.sh \
    killswitch_actions.sh \
    firewall_policy.sh \
    firewall_apply.sh \
    firewall_endpoints.sh \
    firewall_mode.sh \
    firewall_lifecycle.sh \
    reconnect.sh \
    cli_version.sh \
    dns_address.sh \
    firewall_dns.sh \
    firewall_runtime.sh \
; do
    _path="${_LIB_DIR}/${_module}"
    if [ -f "$_path" ]; then
        # shellcheck source=/dev/null
        source "$_path"
    fi
done

unset _module _path _UTILS_DIR _LIB_DIR

# =============================================================================
# Legacy compatibility — no-op
# =============================================================================
#
# The log() function in lib/logging.sh already handles both modern
# (log INFO "message") and legacy (log "message") calling conventions
# natively.  No wrapper needed here — callers that source this file
# get the correct behaviour directly.

#!/bin/bash
set -euo pipefail

# =============================================================================
# AdGuard VPN Container Entry Point Script
# =============================================================================

source /opt/adguardvpn_cli/scripts/utils.sh

# Bootstrap configuration before any side effects
config_bootstrap

setup_traps

# =============================================================================
# Signal handling
# =============================================================================

_cleanup_and_exit() {
    local exit_code="${1:-0}"
    log INFO "Shutting down..."

    if [ -n "${TAIL_PID:-}" ]; then
        kill "${TAIL_PID}" 2>/dev/null || true
        wait "${TAIL_PID}" 2>/dev/null || true
    fi

    if [ -n "${KILL_PID:-}" ]; then
        kill "${KILL_PID}" 2>/dev/null || true
        wait "${KILL_PID}" 2>/dev/null || true
    fi

    if [ -n "${SUPERVISE_PID:-}" ]; then
        kill "${SUPERVISE_PID}" 2>/dev/null || true
        wait "${SUPERVISE_PID}" 2>/dev/null || true
    fi

    exit "$exit_code"
}

# shellcheck disable=SC2329  # invoked via trap TERM/INT
_shutdown_handler() {
    _cleanup_and_exit 0
}

trap _shutdown_handler TERM INT

# =============================================================================
# VPN Supervisor (used when kill switch is disabled)
# =============================================================================

# Keep the container alive by periodically checking VPN status.
# Runs in the background so the container stays up even when
# ADGUARD_SHOW_LOG=false and ADGUARD_USE_KILL_SWITCH=false.
supervise_vpn() {
    # Tunnel establishment takes a few seconds after the connect child
    # spawns; treat early status checks as "still connecting" instead of
    # failing the supervisor and shutting the container down.
    # Cap each tick at 5s and the final wait at the remaining grace so a
    # user-supplied ADGUARD_VPN_STARTUP_GRACE_SECONDS=1 actually finishes in
    # ~1s rather than 5s, and grace=6 finishes in ~6s rather than 10s.
    local grace="${ADGUARD_VPN_STARTUP_GRACE_SECONDS:-30}"
    local _probe_deadline_us=0
    if (( grace > 0 )); then
        _probe_deadline_us=$(( $(startup_now_us) + grace * 1000000 ))
    fi
    local sleep_for
    while true; do
        if (( _probe_deadline_us )) && ! startup_remaining >/dev/null; then
            log ERROR "VPN startup grace period expired"
            return 1
        fi
        if check_vpn_health; then
            if (( _probe_deadline_us )) && ! startup_remaining >/dev/null; then
                log ERROR "VPN startup grace period expired"
                return 1
            fi
            _probe_deadline_us=0
            sleep_for=60
        elif (( _probe_deadline_us )); then
            if ! sleep_for=$(startup_remaining 5); then
                log ERROR "VPN startup grace period expired"
                return 1
            fi
        else
            log ERROR "VPN status check failed — supervisor exiting"
            return 1
        fi
        sleep "$sleep_for" &
        wait "$!"
    done
}

# Wait for the primary runtime process while treating log output as auxiliary.
# Bash 5.1+ is available in the supported Ubuntu base images.
wait_for_runtime() {
    if [ -n "${TAIL_PID:-}" ]; then
        local completed_pid=""

        set +e
        wait -n -p completed_pid "${SUPERVISE_PID}" "${TAIL_PID}"
        set -e

        if [ "$completed_pid" = "$SUPERVISE_PID" ]; then
            log WARN "VPN supervisor exited — container shutting down"
            _cleanup_and_exit 1
        fi

        log WARN "VPN log tail exited — continuing with VPN supervisor"
        TAIL_PID=""
    fi

    # Block on supervisor (returns when VPN status check fails).
    wait "${SUPERVISE_PID}" 2>/dev/null || true
    log WARN "VPN supervisor exited — container shutting down"
    _cleanup_and_exit 1
}

# Wait for the kill switch process directly.  The child exits as soon as it
# detects a VPN failure or IP leak, so polling it with a long sleep would leave
# the container alive after protection has already failed.
wait_for_kill_switch() {
    local kill_switch_exit_code=0

    if wait "${KILL_PID}"; then
        kill_switch_exit_code=0
    else
        kill_switch_exit_code=$?
    fi

    log WARN "Kill switch process exited (code: ${kill_switch_exit_code}) — container shutting down"
    _cleanup_and_exit 1
}

# =============================================================================
# Configuration Setup (bootstrapped above)
# =============================================================================

log INFO "AdGuard VPN Container Starting"
log INFO "Kill Switch: ${ADGUARD_USE_KILL_SWITCH}"
log INFO "Connection mode: ${ADGUARD_CONNECTION_TYPE}"

ensure_data_dir() {
    local data_dir="$1"

    if [ ! -d "$data_dir" ]; then
        if mkdir -p "$data_dir" 2>/dev/null; then
            log INFO "Created data directory: ${data_dir}"
        else
            log_force ERROR "Could not create data directory: ${data_dir}"
            log_force ERROR "Verify volume mount permissions in docker-compose.yml"
            exit 78
        fi
    fi

    # Fail fast to prevent silent OAuth loss.
    if [ ! -w "$data_dir" ]; then
        local current_uid current_gid
        current_uid=$(id -u)
        current_gid=$(id -g)
        log_force ERROR "Data directory is not writable: ${data_dir}"
        log_force ERROR "Run: sudo chown -R ${current_uid}:${current_gid} ${data_dir}"
        exit 78
    fi
}

DATA_DIR="${HOME}/.local/share/adguardvpn-cli"
# Export the mounted data root so the persistent_identity module and any child
# shells derive AUTH_* / DATA_DIR consistently.
export DATA_DIR
ensure_data_dir "$DATA_DIR"

# Apply the opt-in persistent container identity before any network or CLI
# startup side effect.  The helper preserves the original exit code (78 on
# failure) so OAuth/CLI side effects are never reached.  Default
# ADGUARD_PERSISTENT_IDENTITY=false makes this a no-op that does not touch
# the filesystem or call `ip` / `sudo`.
_persistent_identity_apply_main() {
    if persistent_identity_apply; then
        return 0
    fi
    log_force ERROR "Persistent container identity initialization failed"
    return 78
}

identity_rc=0
_persistent_identity_apply_main || identity_rc=$?
if [ "${identity_rc}" -ne 0 ]; then
    exit "${identity_rc}"
fi
unset identity_rc

# =============================================================================
# Permission Setup
#
# Moved here so persistent_identity_apply (above) can fail closed at
# exit 78 BEFORE any /dev/net/tun mode change.  When the opt-in identity
# fails, neither this block nor any subsequent step (IP detection,
# init.sh, OAuth/config/connect) runs.
# =============================================================================

if [ -c /dev/net/tun ]; then
    if chmod 666 /dev/net/tun 2>/dev/null; then
        log DEBUG "/dev/net/tun permissions set to 666"
    else
        log INFO "/dev/net/tun already accessible"
    fi
else
    log WARN "/dev/net/tun not found — VPN may not work. Ensure device is mapped in docker-compose.yml"
fi

LOG_FILE="${DATA_DIR}/app.log"

# =============================================================================
# Pre-VPN IP detection (for kill switch)
# =============================================================================

REAL_IP="ERROR"

if [ "${ADGUARD_USE_KILL_SWITCH,,}" = "true" ]; then
    log INFO "Detecting current IP before VPN..."
    # Retry IP detection up to 3 times with 5s delay to tolerate transient
    # network unavailability at container startup (e.g. Docker bridge not ready).
    REAL_IP="ERROR"
    baseline_probe=get_public_ip
    if is_socks_mode; then baseline_probe=get_public_ip_direct; fi
    for _attempt in 1 2 3; do
        if "$baseline_probe" >/dev/null 2>&1; then
            REAL_IP="$_IP_DETECTED_IP"
        fi
        if [ -n "$REAL_IP" ] && [ "$REAL_IP" != "ERROR" ]; then
            break
        fi
        [ "$_attempt" -lt 3 ] && sleep 5
    done

    if [ "$REAL_IP" = "ERROR" ] || [ -z "$REAL_IP" ]; then
        log ERROR "Failed to detect current IP before VPN connection (3 attempts)"
        log ERROR "Ensure network connectivity before starting VPN with kill switch"
        exit 1
    fi

    log INFO "Real IP recorded: ${REAL_IP}"
fi

# =============================================================================
# VPN Initialization
# =============================================================================

log INFO "Starting VPN connection..."
if /opt/adguardvpn_cli/scripts/init.sh; then
    INIT_EXIT_CODE=0
else
    INIT_EXIT_CODE=$?
fi

if [ "$INIT_EXIT_CODE" -ne 0 ]; then
    log ERROR "VPN initialization failed (exit code: ${INIT_EXIT_CODE})"
    exit "$INIT_EXIT_CODE"
fi

log INFO "VPN connected successfully"

# =============================================================================
# Log File Setup
# =============================================================================

follow_vpn_log() {
    local remaining="${ADGUARD_MAX_WAIT_TIME:-60}"
    log INFO "Waiting for AdGuard VPN log file..."
    while [ ! -f "$LOG_FILE" ] && [ "$remaining" -gt 0 ]; do
        sleep 1 &
        wait "$!"
        remaining=$((remaining - 1))
    done
    if [ -f "$LOG_FILE" ]; then
        log INFO "Log file ready"
        local cli_level="${ADGUARD_CLI_LOG_LEVEL:-${ADGUARD_SHOW_LOG_LEVEL:-INFO}}"
        if [ "${cli_level,,}" = "debug" ]; then
            exec tail -F --pid="$$" "$LOG_FILE"
        fi
        exec tail -F --pid="$$" "$LOG_FILE" > >(log_filter_stream)
    fi
    log WARN "Continuing without AdGuard VPN log tail"
}

# BEGIN ADGUARD_SHOW_LOG gate
if [ "${ADGUARD_SHOW_LOG,,}" = "true" ]; then
    follow_vpn_log &
    TAIL_PID=$!
fi
# END ADGUARD_SHOW_LOG gate

# =============================================================================
# Kill Switch Setup
# =============================================================================

if [ "${ADGUARD_USE_KILL_SWITCH,,}" = "true" ]; then
    log INFO "Activating Kill Switch..."
    ## The kill-switch process performs its own status/IP polling and waits
    ## for tunnel activation.  Do not add a blind grace sleep here: it leaves
    ## the container unmonitored after VPN connect and can be as long as the
    ## supervisor grace setting (up to 600 seconds).

    if [ "$REAL_IP" = "ERROR" ]; then
        log ERROR "Failed to get IP address for kill switch"
        _cleanup_and_exit 1
    fi

    if [ ! -f /opt/adguardvpn_cli/scripts/killswitch.sh ]; then
        log ERROR "Kill switch script not found"
        _cleanup_and_exit 1
    fi

    [ ! -x /opt/adguardvpn_cli/scripts/killswitch.sh ] && chmod +x /opt/adguardvpn_cli/scripts/killswitch.sh

    export REAL_IP_BEFORE_VPN="$REAL_IP"

    /opt/adguardvpn_cli/scripts/killswitch.sh "$REAL_IP" "$_IP_LAST_HTTP_ID" &
    KILL_PID=$!

    if ! kill -0 "${KILL_PID}" 2>/dev/null; then
        log ERROR "Kill switch failed to start"
        _cleanup_and_exit 1
    fi

    log INFO "Kill switch activated (PID: ${KILL_PID})"
    log INFO "Kill switch monitoring active"
    wait_for_kill_switch

else
    log WARN "Kill Switch DISABLED — supervising VPN health"

    # Start VPN supervisor in background to keep container alive
    supervise_vpn &
    SUPERVISE_PID=$!
    log INFO "VPN supervisor started (PID: ${SUPERVISE_PID})"

    wait_for_runtime
fi

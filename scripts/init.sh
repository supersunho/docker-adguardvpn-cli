#!/bin/bash
set -euo pipefail

# Import utility functions
source /opt/adguardvpn_cli/scripts/utils.sh

# Bootstrap configuration before any side effects
config_bootstrap

setup_traps

# =============================================================================
# Configuration defaults — all provided by config_bootstrap() above
# =============================================================================

# Derive ADGUARD_DEBUG_LOGGING from SHOW_LOG_LEVEL (internal, not user-set).
# When SHOW_LOG_LEVEL=DEBUG, enable AdGuard CLI debug logging.
if [ "${ADGUARD_SHOW_LOG_LEVEL:-INFO}" = "DEBUG" ]; then
    export ADGUARD_DEBUG_LOGGING="on"
else
    export ADGUARD_DEBUG_LOGGING="off"
fi

# =============================================================================
# OAuth / Web Authentication
# =============================================================================

DATA_DIR="${HOME}/.local/share/adguardvpn-cli"
AUTH_FAILURE_FILE="${DATA_DIR}/.auth-failures"

_authentication_is_available() {
    local status_output status_exit=0
    status_output="$(rc_cli_run 5 status 2>&1)" || status_exit=$?

    # If the CLI exited with an error, authentication is definitely unavailable.
    # Previously this function returned "authenticated" when exit code was non-zero
    # but output was non-empty (the OR condition), which broke when CLI error
    # messages changed and the grep missed them. Exit codes are more stable.
    [ "$status_exit" -eq 0 ] || return 1

    # Belt-and-suspenders: also check for known "not authenticated" patterns
    # in case a future CLI version exits 0 while unauthenticated.
    if printf '%s\n' "$status_output" | grep -qiE \
        'not logged in|authentication required|login required|unauthorized|session expired|invalid session'; then
        return 1
    fi

    return 0
}

_clear_auth_failures() {
    rm -f "$AUTH_FAILURE_FILE" 2>/dev/null || true
}

_clear_cli_auth_config() {
    if [ -z "$DATA_DIR" ] || [ "$DATA_DIR" = / ]; then
        log_force ERROR "Refusing to reset an unsafe authentication data path"
        return 1
    fi
    # CLI v1.8.3 stores its pending device code in this file. The wrapper
    # reapplies its managed CLI settings after login.
    if ! rm -f -- "$DATA_DIR/adguardvpn-cli.conf"; then
        log_force ERROR "Could not clear the CLI authentication configuration"
        return 1
    fi
}

_reset_auth_data() {
    _clear_cli_auth_config || return 1
    if ! rm -f -- "$DATA_DIR/session.json"; then
        log_force ERROR "Could not reset the saved VPN session"
        return 1
    fi
    if [ "${ADGUARD_PERSISTENT_IDENTITY:-false}" != true ] &&
       ! rm -rf -- "$DATA_DIR/identity"; then
        log_force ERROR "Could not remove the disabled persistent identity"
        return 1
    fi
    if ! rm -f -- "$AUTH_FAILURE_FILE"; then
        log_force ERROR "Could not clear the authentication failure count"
        return 1
    fi
    if [ "${ADGUARD_PERSISTENT_IDENTITY:-false}" = true ]; then
        log_force WARN "Authentication data reset; persistent identity preserved. Browser authentication is still required."
    else
        log_force WARN "Authentication data reset. A new browser authentication is required."
    fi
}

_record_auth_failure() {
    local failure_count=0

    if [ -f "$AUTH_FAILURE_FILE" ]; then
        read -r failure_count < "$AUTH_FAILURE_FILE" || failure_count=0
    fi

    if ! [[ "$failure_count" =~ ^[0-9]+$ ]]; then
        failure_count=0
    fi

    failure_count=$((failure_count + 1))

    # Atomically write the counter using temp-file-and-rename to prevent
    # partial or interleaved reads from concurrent processes.
    if ! printf '%s\n' "$failure_count" > "${AUTH_FAILURE_FILE}.tmp" 2>/dev/null; then
        log_force ERROR "Could not write auth failure count (disk full?)"
        return 1
    fi
    if ! mv -f "${AUTH_FAILURE_FILE}.tmp" "$AUTH_FAILURE_FILE"; then
        log_force ERROR "Could not commit the authentication failure count"
        return 1
    fi
    if [ "$failure_count" -ge "$ADGUARD_AUTH_RESET_AFTER_FAILURES" ]; then
        _reset_auth_data
        return $?
    fi

    log_force WARN "Authentication failure ${failure_count}/${ADGUARD_AUTH_RESET_AFTER_FAILURES}"
    return 0
}

_oauth_login_banner() {
    log_force INFO ""
    log_force INFO "=============================================="
    log_force INFO "      WEB AUTHENTICATION REQUIRED"
    log_force INFO "=============================================="
    log_force INFO ""
    log_force INFO "AdGuard VPN requires browser-based authentication."
    log_force INFO ""
    log_force INFO "The login command below will display a URL."
    log_force INFO "Open that URL in your browser, complete the"
    log_force INFO "authentication, and the process will continue"
    log_force INFO "automatically."
    log_force INFO ""
    log_force INFO "NOTE: ADGUARD_USERNAME/ADGUARD_PASSWORD are no"
    log_force INFO "longer used. Please authenticate via the URL."
    log_force INFO "=============================================="
    log_force INFO ""
}

_oauth_login_attempt() {
    local remaining="${1:-${ADGUARD_AUTH_TIMEOUT:-900}}"
    local temp_file
    temp_file="$(mktemp /tmp/adguard-login-XXXXXX 2>/dev/null)" || temp_file="/tmp/adguard-login-$$"

    adguardvpn-cli login > "$temp_file" 2>&1 &
    local login_pid=$!

    tail -f "$temp_file" 2>/dev/null &
    local tail_pid=$!

    sleep 3 &
    wait $! 2>/dev/null || true

    # Each attempt is bounded by the remaining overall budget so a retry
    # never extends the documented ADGUARD_AUTH_TIMEOUT wait.
    local timeout="$remaining"
    local elapsed=0
    local url_printed=false
    local timed_out=false

    while kill -0 "$login_pid" 2>/dev/null; do
        if [ "$url_printed" = false ] && \
           grep -qE 'https://auth\.adguard\.io/device_code' "$temp_file" 2>/dev/null; then
            local device_url
            device_url=$(grep -oE 'https://auth\.adguard\.io/device_code\?user_code=[A-Z0-9-]+' \
                         "$temp_file" 2>/dev/null | head -1)

            log_force INFO ""
            log_force INFO "=============================================="
            log_force INFO "  OPEN THIS LINK IN YOUR BROWSER:"
            log_force INFO ""
            log_force INFO "  ${device_url}"
            log_force INFO ""
            log_force INFO "  Authenticate in your browser, then wait here."
            log_force INFO "  The container will detect the login"
            log_force INFO "  automatically and continue."
            log_force INFO "=============================================="
            log_force INFO ""

            url_printed=true
        fi

        sleep 5 &
        wait $! 2>/dev/null || true
        elapsed=$((elapsed + 5))

        if [ "$elapsed" -ge "$timeout" ]; then
            timed_out=true
            log_force WARN "Login timed out after ${timeout}s"
            kill "$login_pid" 2>/dev/null || true
            break
        fi
    done

    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true

    local login_exit=0
    wait "$login_pid" 2>/dev/null && login_exit=$? || login_exit=$?

    local login_output=""
    login_output="$(cat "$temp_file" 2>/dev/null || true)"
    rm -f "$temp_file" 2>/dev/null || true

    if [ "$timed_out" = true ]; then
        if [[ "$login_output" == *https://auth.adguard.io/device_code\?user_code=* ]]; then
            log_force WARN "Device code expired after ${timeout}s; a new link is required."
            return 2
        fi
        return 3
    fi

    if [ "$login_exit" -ne 0 ]; then
        log_force WARN "adguardvpn-cli login failed (exit code: ${login_exit})"
        if [[ "$login_output" == *https://auth.adguard.io/device_code\?user_code=* ]]; then
            log_force WARN "Browser approval did not complete for the current device code."
            return 2
        fi
        return 3
    fi

    log_force INFO "Authentication completed successfully"
    _clear_auth_failures
    return 0
}

# Retry login within the overall timeout. Only attempts that issued a device
# code require dropping the CLI's cached code before requesting another one.
_oauth_login() {
    local total="${ADGUARD_AUTH_TIMEOUT:-900}"
    local window="${OAUTH_ATTEMPT_WINDOW:-180}"
    local max_attempts="${OAUTH_MAX_ATTEMPTS:-$((total / window + 1))}"
    local deadline=$((SECONDS + total)) attempt=0 remaining budget rc=0

    _oauth_login_banner
    while :; do
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -le 0 ]; then
            log_force ERROR "Authentication timed out after ${total}s"
            _record_auth_failure || log_force ERROR "Could not finish authentication failure recovery"
            return 1
        fi
        attempt=$((attempt + 1))
        budget=$((remaining < window ? remaining : window))
        rc=0
        _oauth_login_attempt "$budget" || rc=$?
        [ "$rc" -eq 0 ] && return 0
        [[ "$rc" == 2 || "$rc" == 3 ]] || return 1
        if [ "$attempt" -ge "$max_attempts" ]; then
            log_force ERROR "Authentication failed after ${attempt} attempts"
            _record_auth_failure || log_force ERROR "Could not finish authentication failure recovery"
            return 1
        fi
        if [ "$rc" -eq 2 ] && ! _clear_cli_auth_config; then
            _record_auth_failure || log_force ERROR "Could not finish authentication failure recovery"
            return 1
        fi
        log_force WARN "Login attempt ${attempt}/${max_attempts} ended; retrying"
        sleep 2 &
        wait $! 2>/dev/null || true
    done
}

# =============================================================================
# Authentication
# =============================================================================

if _authentication_is_available; then
    log_force INFO "Authentication credentials found. Using existing session."
else
    log_force INFO "No authentication credentials found."
    if ! _oauth_login; then
        log_force ERROR "Authentication failed. Container cannot connect to VPN."
        exit 1
    fi
fi

# =============================================================================
# Auto-update
# =============================================================================

if [ "${ADGUARD_AUTO_UPDATE,,}" = "true" ]; then
    log INFO "Updating AdGuard VPN CLI..."
    rc_cli_run 120 update -y
fi

# =============================================================================
# Configuration
# =============================================================================

log INFO "Configuring AdGuard VPN..."

# Each config command has individual error handling so a single deprecated
# or rejected option does not abort the entire initialization under set -e.
# Exit codes are caught with || true and a WARN is logged instead.
#
# Exception: a rejected tun-routing-mode is a security-relevant silent no-op
# (the configured mode would not be applied), so _config_set_required fails
# closed with exit 78 instead of warning and continuing.
_config_set() {
    local option="$1" value="$2"
    rc_cli_run 10 config set-"${option}" "${value}" 2>/dev/null || \
        log WARN "Config '${option}' rejected (adguardvpn-cli may have deprecated this option)"
}

_config_set_required() {
    local option="$1" value="$2"
    if ! rc_cli_run 10 config set-"${option}" "${value}" 2>/dev/null; then
        log_force ERROR "Config '${option}' rejected for value '${value}' — refusing to continue"
        exit 78
    fi
}

_config_set "mode" "${ADGUARD_CONNECTION_TYPE,,}"
_config_set "update-channel" "$ADGUARD_UPDATE_CHANNEL"
_config_set "show-hints" "$ADGUARD_SHOW_HINTS"
_config_set "debug-logging" "$ADGUARD_DEBUG_LOGGING"
_config_set "show-notifications" "$ADGUARD_SHOW_NOTIFICATIONS"
if [ "$ADGUARD_PROTOCOL" = TCP ]; then
    _config_set "protocol" http2
else
    _config_set "protocol" "${ADGUARD_PROTOCOL,,}"
fi
_config_set "post-quantum" "$ADGUARD_POST_QUANTUM"
_config_set "telemetry" "$([ "${ADGUARD_TELEMETRY,,}" = true ] && echo "on" || echo "off")"
_config_set_required "tun-routing-mode" "$ADGUARD_TUN_ROUTING_MODE"

if [ -n "$ADGUARD_BOUND_IF_OVERRIDE" ] && [ "$ADGUARD_BOUND_IF_OVERRIDE" != "" ]; then
    _config_set "bound-if-override" "$ADGUARD_BOUND_IF_OVERRIDE"
else
    _config_set "bound-if-override" ""
fi

if [ "${ADGUARD_USE_CUSTOM_DNS,,}" = "true" ]; then
    _config_set "dns" "$ADGUARD_CUSTOM_DNS"
fi

if [ "${ADGUARD_SET_SYSTEM_DNS,,}" = false ]; then
    log INFO "Disabling system DNS changes"
    rc_cli_run 10 config set-change-system-dns off
fi

if [ "${ADGUARD_SEND_REPORTS,,}" = false ]; then
    log INFO "Disabling crash reporting"
    rc_cli_run 10 config set-crash-reporting off
fi

# =============================================================================
# SOCKS5 setup (only in SOCKS mode)
# =============================================================================

_validate_socks_configuration() {
    # Validate SOCKS credentials — warn if defaults are in use (empty after fix).
    # Upgrade to ERROR when binding to all interfaces (0.0.0.0) without auth.
    local _socks_host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
    local _socks_port="${ADGUARD_SOCKS5_PORT:-1080}"

    if [ -z "${ADGUARD_SOCKS5_USERNAME:-}" ] || [ -z "${ADGUARD_SOCKS5_PASSWORD:-}" ]; then
        local _lvl="WARN"
        if [ "$_socks_host" = "0.0.0.0" ]; then
            _lvl="ERROR"
            log_force ERROR "SOCKS5 proxy bound to 0.0.0.0 WITHOUT authentication!"
        fi
        log "${_lvl}" "SOCKS5 proxy running without authentication — set ADGUARD_SOCKS5_USERNAME"
        log "${_lvl}" "and ADGUARD_SOCKS5_PASSWORD to enable proxy authentication."
        log "${_lvl}" "The SOCKS listener is bound to ${_socks_host}:${_socks_port}."
        log "${_lvl}" "Do not expose port ${_socks_port} publicly without authentication."
    fi
}

if [ "${ADGUARD_CONNECTION_TYPE,,}" = "socks" ]; then
    _validate_socks_configuration
    network_init_socks
fi

# =============================================================================
# Connect
# =============================================================================

log INFO "Connecting to VPN (location: ${ADGUARD_CONNECTION_LOCATION})..."
rc_cli_run 60 connect -l "$ADGUARD_CONNECTION_LOCATION"

log INFO "VPN connection established"
rc_cli_run 5 status

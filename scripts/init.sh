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

# Derive ADGUARD_DEBUG_LOGGING from the forwarded CLI level (internal, not
# user-set). ADGUARD_CLI_LOG_LEVEL takes precedence; when it is empty it
# inherits ADGUARD_SHOW_LOG_LEVEL.
if [ "${ADGUARD_CLI_LOG_LEVEL:-${ADGUARD_SHOW_LOG_LEVEL:-INFO}}" = "DEBUG" ]; then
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
    status_output="$(adguardvpn-cli status 2>&1)" || status_exit=$?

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

_reset_auth_data() {
    if [ -z "$DATA_DIR" ] || [ "$DATA_DIR" = "/" ]; then
        log_force ERROR "Refusing to reset an unsafe authentication data path"
        return 1
    fi

    # When the opt-in persistent identity is enabled, preserve the
    # DATA_DIR/identity subtree (mode 0700/0600) so the container keeps
    # its MAC identity across auth resets.  Browser re-authentication is
    # still required because OAuth/CLI session data is removed below.
    local identity_preserved=false
    if [ "${ADGUARD_PERSISTENT_IDENTITY:-false}" = "true" ] && \
       [ -e "${DATA_DIR}/identity" ]; then
        local identity_stash
        identity_stash="$(mktemp -d)" || identity_stash=""
        if [ -n "$identity_stash" ] && \
           mv "${DATA_DIR}/identity" "${identity_stash}/identity"; then
            identity_preserved=true
        else
            log_force WARN "Could not stash persistent identity for preservation; reset will remove it"
            [ -n "$identity_stash" ] && rm -rf "$identity_stash"
        fi
    fi

    if ! find "$DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
        log_force ERROR "Could not reset authentication data in ${DATA_DIR}"
        # Best-effort restore of stashed identity before bailing out.
        if [ "$identity_preserved" = true ] && [ -n "${identity_stash:-}" ]; then
            mv "${identity_stash}/identity" "${DATA_DIR}/identity" 2>/dev/null || true
            rm -rf "$identity_stash" 2>/dev/null || true
        fi
        return 1
    fi

    if [ "$identity_preserved" = true ] && [ -n "${identity_stash:-}" ]; then
        if ! mv "${identity_stash}/identity" "${DATA_DIR}/identity"; then
            log_force ERROR "Could not restore persistent identity after reset"
            rm -rf "$identity_stash" 2>/dev/null || true
            return 1
        fi
        rm -rf "$identity_stash" 2>/dev/null || true
        log_force WARN "Authentication data reset; persistent identity preserved. Browser authentication is still required."
    else
        log_force WARN "Authentication data reset. A new browser authentication is required."
    fi
    return 0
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

    if [ "$failure_count" -ge "$ADGUARD_AUTH_RESET_AFTER_FAILURES" ]; then
        _reset_auth_data
        return $?
    fi

    # Atomically write the counter using temp-file-and-rename to prevent
    # partial or interleaved reads from concurrent processes.
    if ! printf '%s\n' "$failure_count" > "${AUTH_FAILURE_FILE}.tmp" 2>/dev/null; then
        log_force ERROR "Could not write auth failure count (disk full?)"
        return 1
    fi
    mv -f "${AUTH_FAILURE_FILE}.tmp" "$AUTH_FAILURE_FILE" 2>/dev/null || true

    log_force WARN "Authentication failure ${failure_count}/${ADGUARD_AUTH_RESET_AFTER_FAILURES}"
    return 0
}

# util-linux script(1) can run the CLI under a pseudo-terminal.  Without a TTY
# the CLI's console reader fails and logs "get_char" warnings in a tight loop
# for the whole device-code window (100% CPU and tens of MB of rotated logs),
# even though the browser flow itself still completes.  Probe once: BSD/macOS
# script(1) has incompatible flags and falls back to a direct run.
_AUTH_LOGIN_PTY=""
_auth_login_pty_supported() {
    if [ -z "${_AUTH_LOGIN_PTY:-}" ]; then
        if command -v script >/dev/null 2>&1 && \
           script -qec true /dev/null >/dev/null 2>&1; then
            _AUTH_LOGIN_PTY=true
        else
            _AUTH_LOGIN_PTY=false
        fi
    fi
    [ "$_AUTH_LOGIN_PTY" = true ]
}

# One browser-login attempt.
# Usage: _oauth_login_attempt <attempt-number> <total-attempts>
# Returns: 0 authenticated, 1 CLI failure, 2 timeout
_oauth_login_attempt() {
    local attempt="$1" total="$2"
    local temp_file
    temp_file="$(mktemp /tmp/adguard-login-XXXXXX 2>/dev/null)" || temp_file="/tmp/adguard-login-$$"

    if _auth_login_pty_supported; then
        script -qec "adguardvpn-cli login" /dev/null > "$temp_file" 2>&1 &
    else
        adguardvpn-cli login > "$temp_file" 2>&1 &
    fi
    local login_pid=$!

    tail -f "$temp_file" 2>/dev/null &
    local tail_pid=$!

    sleep 3 &
    wait $! 2>/dev/null || true

    # Device-code OAuth URLs typically expire after 900s (15 minutes).
    # Default matches the upstream expiration; allow override via env var.
    local timeout="${ADGUARD_AUTH_TIMEOUT:-900}"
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
            if [ "$total" -gt 1 ]; then
                log_force INFO "  (login attempt ${attempt}/${total})"
            fi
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
        log_force ERROR "Authentication timed out after ${timeout}s"
        if [ "$url_printed" = true ]; then
            _record_auth_failure || true
        fi
        return 2
    fi

    if [ "$login_exit" -ne 0 ]; then
        log_force ERROR "adguardvpn-cli login failed (exit code: ${login_exit})"
        ## Count the failure against the persisted reset threshold once, after
        ## the final in-run attempt, so a successful retry leaves no trace.
        if [ "$attempt" -ge "$total" ]; then
            if [ "$url_printed" = true ] || printf '%s\n' "$login_output" | grep -qiE \
                'not logged in|authentication required|login required|unauthorized|session expired|invalid session'; then
                _record_auth_failure || true
            fi
        fi
        return 1
    fi

    return 0
}

# Browser login with a bounded in-run retry.  The CLI occasionally drops a
# device-code poll on a transient timeout (~70s) long before the window
# closes; exiting the container and relying on the restart policy for that is
# wasteful, so retry a few times before giving up.
_oauth_login() {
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

    local total_attempts=3
    local attempt=1
    local rc=0

    while [ "$attempt" -le "$total_attempts" ]; do
        if [ "$attempt" -gt 1 ]; then
            log_force WARN "Retrying browser login (attempt ${attempt}/${total_attempts})..."
        fi

        rc=0
        _oauth_login_attempt "$attempt" "$total_attempts" || rc=$?

        if [ "$rc" -eq 0 ]; then
            log_force INFO "Authentication completed successfully"
            _clear_auth_failures
            return 0
        fi

        ## A timeout means the operator had the full window; leave recovery to
        ## the restart policy so a fresh device code is issued.
        if [ "$rc" -eq 2 ]; then
            return 1
        fi

        attempt=$((attempt + 1))
        if [ "$attempt" -le "$total_attempts" ]; then
            sleep 5 &
            wait $! 2>/dev/null || true
        fi
    done

    return 1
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
    adguardvpn-cli update -y
fi

# =============================================================================
# Configuration
# =============================================================================

log INFO "Configuring AdGuard VPN..."

# Each config command has individual error handling so a single deprecated
# or rejected option does not abort the entire initialization under set -e.
# Exit codes are caught with || true and a WARN is logged instead.
_config_set() {
    local option="$1" value="$2"
    adguardvpn-cli config set-"${option}" "${value}" 2>/dev/null || \
        log WARN "Config '${option}' rejected (adguardvpn-cli may have deprecated this option)"
}

_config_set "mode" "${ADGUARD_CONNECTION_TYPE,,}"
_config_set "update-channel" "$ADGUARD_UPDATE_CHANNEL"
_config_set "show-hints" "$ADGUARD_SHOW_HINTS"
_config_set "debug-logging" "$ADGUARD_DEBUG_LOGGING"
_config_set "show-notifications" "$ADGUARD_SHOW_NOTIFICATIONS"
_config_set "protocol" "$ADGUARD_PROTOCOL"
_config_set "post-quantum" "$ADGUARD_POST_QUANTUM"
_config_set "telemetry" "$([ "${ADGUARD_TELEMETRY,,}" = true ] && echo "on" || echo "off")"
_config_set "tun-routing-mode" "$ADGUARD_TUN_ROUTING_MODE"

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
    adguardvpn-cli config set-change-system-dns off
fi

if [ "${ADGUARD_SEND_REPORTS,,}" = false ]; then
    log INFO "Disabling crash reporting"
    adguardvpn-cli config set-crash-reporting off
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
adguardvpn-cli connect -l "$ADGUARD_CONNECTION_LOCATION"

log INFO "VPN connection established"
adguardvpn-cli status

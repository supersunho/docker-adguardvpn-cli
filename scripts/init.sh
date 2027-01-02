#!/bin/bash
set -euo pipefail

# Import utility functions
source /opt/adguardvpn_cli/scripts/utils.sh

# Bootstrap configuration before any side effects
config_bootstrap

setup_traps

# =============================================================================
# CLI deadline and process-group identity
# =============================================================================
#
# rc_cli_run (lib/reconnect.sh) runs the CLI under GNU timeout.  GNU timeout
# moves itself into a new process group: that is what lets its own deadline
# collect the CLI's descendants, but it also hides the CLI from PID 1's stop
# path, which signals init's group.  This wrapper keeps GNU timeout's group
# semantics (deadline cleans the CLI and its descendants) and records the
# timeout PID — the CLI's process-group id — so docker-entrypoint.sh can
# signal that group during shutdown.  The wrapper itself stays in init's
# group, so the stop path reaches it too.
_cli_group_file() {
    printf '%s/.cli-group.%s' "${DATA_DIR:-${HOME:-/tmp}/.local/share/adguardvpn-cli}" "$$"
}

_cli_timeout_with_group() {
    local group_file rc=0 child_pid

    group_file="$(_cli_group_file)"

    "$_REAL_TIMEOUT" "$@" &
    child_pid=$!
    # GNU timeout calls setpgid(0,0) itself, so child_pid is the CLI's PGID.
    printf '%s\n' "$child_pid" > "$group_file" 2>/dev/null || true

    # The 2>/dev/null keeps bash's "Killed" job notice (GNU timeout's -k
    # signal reaches timeout itself) out of the caller's captured output.
    if wait "$child_pid" 2>/dev/null; then
        rc=0
    else
        rc=$?
    fi

    rm -f "$group_file" 2>/dev/null || true
    return "$rc"
}

# Install the wrapper only when a timeout binary exists, so rc_cli_run's
# `command -v timeout` probe keeps its original meaning on a host without it.
_install_cli_timeout_wrapper() {
    if ! command -v timeout >/dev/null 2>&1; then
        return 0
    fi

    _REAL_TIMEOUT="$(command -v timeout)"
    # shellcheck disable=SC2317  # called through the timeout name in rc_cli_run
    timeout() {
        _cli_timeout_with_group "$@"
    }
}

_install_cli_timeout_wrapper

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

# -----------------------------------------------------------------------------
# Signal handling for the OAuth wait
# -----------------------------------------------------------------------------
#
# PID 1 forwards TERM here on `docker stop`.  The login CLI and the log relay
# are background children of this script, so they must be stopped and reaped
# explicitly: an orphaned `adguardvpn-cli login` would keep the OAuth link alive
# while the container is already shutting down.
#
# shellcheck disable=SC2329  # invoked via trap TERM/INT
_init_shutdown() {
    trap - TERM INT
    log_force WARN "VPN initialization interrupted — stopping OAuth children"

    local _pid
    for _pid in $(jobs -p 2>/dev/null); do
        # A job that leads its own group (the CLI under timeout) takes its
        # descendants with it; the fallback covers plain background children.
        kill -TERM -- "-${_pid}" 2>/dev/null || kill -TERM "${_pid}" 2>/dev/null || true
    done

    # One short, signal-responsive grace before force-stopping stragglers.
    sleep 1 &
    wait $! 2>/dev/null || true

    for _pid in $(jobs -p 2>/dev/null); do
        kill -KILL -- "-${_pid}" 2>/dev/null || kill -KILL "${_pid}" 2>/dev/null || true
    done

    exit 143
}

trap _init_shutdown TERM INT

# =============================================================================
# CLI version
# =============================================================================

# Runs before the first CLI use, so that login and configuration use the
# selected version.  Neither installing nor `update` needs a login.  With the
# preventive firewall, the quarantine installed by PID 1 already allows the
# gateway's own TCP/UDP egress.
cli_version_select || exit $?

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

# Advance the session-reset counter only for an explicit authentication
# denial: the CLI stated that the credentials, device approval or session were
# rejected.  Everything else — a network failure, a local timeout, a device
# code that was issued but never approved — is a retry or reissue reason and
# must never delete a valid session.  The reset this counter triggers deletes
# the saved session and the CLI configuration.
#
# Returns non-zero only when an explicit denial could not be recorded.
_record_explicit_auth_denial() {
    local denied="${1:-false}"

    if [ "$denied" != true ]; then
        log_force WARN "Authentication did not complete (network/CLI/timeout); keeping the saved session"
        return 0
    fi

    _record_auth_failure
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

# True when CLI output contains a transient network/CLI failure marker.
_login_output_reports_transient_error() {
    local output="${1:-}"
    [ -n "$output" ] || return 1
    printf '%s\n' "$output" | grep -qiE \
        'network|connection (failed|error|refused|reset|closed)|connect(ing)? (failed|error|timeout|timed out)|timeout|timed out|temporar|unreachable|no such host|i/o timeout|EOF|broken pipe|TLS|handshake|proxy|resolv|lookup'
}

# True only for an explicit authentication denial in the CLI output.
#
# A denial phrase alone is not enough: the CLI has no structured denial result,
# and a network failure may mention "authentication error" in passing.  If any
# transient-failure marker appears in the output, the safe direction is to keep
# the session: a missed denial only delays the automatic reset, while a false
# denial deletes a valid session.
_login_output_reports_auth_error() {
    local output="${1:-}"

    [ -n "$output" ] || return 1

    # A transient failure anywhere in the output wins over a denial phrase.
    if _login_output_reports_transient_error "$output"; then
        return 1
    fi

    printf '%s\n' "$output" | grep -qiE \
        'authentication failed|authentication error|access denied|invalid credentials|unauthorized|session expired|invalid session'
}

# util-linux script(1) runs the CLI under a pseudo-terminal.  Without a TTY
# the CLI's console reader fails and logs "get_char" warnings in a tight loop
# for the whole device-code window (100% CPU and tens of MB of rotated logs),
# even though the browser flow itself still completes.  Probe once; hosts whose
# script(1) lacks util-linux flags fall back to a direct run.
# Cached tri-state probe result: empty = not probed yet, true = util-linux
# script(1) available, false = direct fallback.
_AUTH_LOGIN_PTY_SUPPORTED=""
_auth_login_pty_supported() {
    if [ -z "${_AUTH_LOGIN_PTY_SUPPORTED:-}" ]; then
        if command -v script >/dev/null 2>&1 && \
           command timeout -s KILL "${1:-5}" script -qec true /dev/null </dev/null >/dev/null 2>&1; then
            _AUTH_LOGIN_PTY_SUPPORTED=true
        else
            _AUTH_LOGIN_PTY_SUPPORTED=false
        fi
    fi
    [ "$_AUTH_LOGIN_PTY_SUPPORTED" = true ]
}

# One login attempt within the remaining total budget ($1).  $2 is the link of
# a kept device code.  Returns 0 on success, 2 when a link was shown but not
# approved, 3 without a link; OAUTH_ATTEMPT_* report details.  A timeout never
# proves denial.
#
# OAUTH_ATTEMPT_WINDOW limits an attempt only until it shows a link with a known
# lifetime; it then waits for approval until the code expires or the budget ends.
_oauth_login_attempt() {
    local budget="${1:-${ADGUARD_AUTH_TIMEOUT:-900}}" pending="${2:-}"
    local start=$SECONDS timed_out="" running=true limit
    local deadline=$((SECONDS + budget)) window_end=$((SECONDS + ${OAUTH_ATTEMPT_WINDOW:-180}))
    local stop_signal=TERM grace_end login_pid tail_pid login_exit=0 login_output=""
    local temp_file line device_url lifetime seen=""
    local url_re='https://auth\.adguard\.io/device_code\?user_code=[A-Z0-9-]+'
    temp_file="$(mktemp /tmp/adguard-login-XXXXXX 2>/dev/null)" || temp_file="/tmp/adguard-login-$$"

    OAUTH_ATTEMPT_AUTH_DENIED=false OAUTH_ATTEMPT_RAPID=false OAUTH_ATTEMPT_TRANSIENT=false
    OAUTH_ATTEMPT_URL="" OAUTH_ATTEMPT_EXPIRES_AT=""

    if _auth_login_pty_supported; then
        # script(1) exits 0 on TERM whatever the CLI did, so stop it with KILL
        # to keep status 0 meaningful.  That closes the PTY: the CLI gets HUP.
        # A CLI ignoring both TERM and HUP survives until the container exits.
        stop_signal=KILL
        script -qec "adguardvpn-cli login" /dev/null > "$temp_file" 2>&1 &
    else
        adguardvpn-cli login > "$temp_file" 2>&1 &
    fi
    login_pid=$!

    tail -f "$temp_file" 2>/dev/null &
    tail_pid=$!

    while :; do
        # Link and lifetime come from the same line; the last link line wins.
        line="$(LC_ALL=C sed $'s/\r//g; s|\x1b\\[[0-9:;<=>?]*[ -/]*[@-~]||g' "$temp_file" 2>/dev/null |
            grep -aE "$url_re" | tail -n 1)" || line=""
        if [[ "$line" =~ $url_re ]]; then
            device_url="${BASH_REMATCH[0]}" lifetime=""
            if [[ "$line" =~ .*available[[:space:]]+for[[:space:]]+([0-9]+)[[:space:]]+seconds? ]]; then
                lifetime="${BASH_REMATCH[1]}"
            fi
            # A new link starts with an unknown expiry.  Only a new readable
            # lifetime moves it: not a re-read line, nor one without a lifetime.
            if [ "$device_url" != "$OAUTH_ATTEMPT_URL" ]; then
                OAUTH_ATTEMPT_EXPIRES_AT="" seen=""
            fi
            if [[ "$lifetime" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$lifetime" -le 86400 ] &&
               [ "$lifetime" != "$seen" ]; then
                seen="$lifetime" OAUTH_ATTEMPT_EXPIRES_AT=$((SECONDS + lifetime))
            fi
            if [ "$device_url" != "$OAUTH_ATTEMPT_URL" ]; then
                OAUTH_ATTEMPT_URL="$device_url"
                log_force INFO ""
                log_force INFO "=============================================="
                log_force INFO "  OPEN THIS LINK IN YOUR BROWSER:"
                log_force INFO ""
                log_force INFO "  ${device_url}"
                log_force INFO ""
                if [ "$device_url" = "$pending" ] && [ "$((${OAUTH_ATTEMPT_EXPIRES_AT:-0} - SECONDS))" -gt 30 ]; then
                    log_force INFO "  The same link is still valid."
                    log_force INFO ""
                fi
                log_force INFO "  Authenticate in your browser, then wait here."
                log_force INFO "  The container will detect the login"
                log_force INFO "  automatically and continue."
                log_force INFO "=============================================="
                log_force INFO ""
            fi
        fi
        [ "$running" = true ] || break

        limit=${OAUTH_ATTEMPT_EXPIRES_AT:-$window_end}
        [ "$limit" -lt "$deadline" ] || limit=$deadline
        if ! kill -0 "$login_pid" 2>/dev/null; then
            running=false # read the complete output once more
        elif [ "$SECONDS" -lt "$limit" ]; then
            sleep 1 &
            wait $! 2>/dev/null || true
        else
            timed_out=$((SECONDS - start)) running=false
            # Only this unreaped child is signalled: TERM (KILL for script),
            # a 2s grace, then KILL.  A CLI still handling script's HUP can
            # outlive this and, if another attempt follows (no usable link, or
            # code expiry), write stale state into the CLI configuration.
            kill "-$stop_signal" "$login_pid" 2>/dev/null || true
            grace_end=$((SECONDS + 2))
            while kill -0 "$login_pid" 2>/dev/null && [ "$SECONDS" -lt "$grace_end" ]; do
                sleep 1 &
                wait $! 2>/dev/null || true
            done
            kill -KILL "$login_pid" 2>/dev/null || true
        fi
    done

    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true

    wait "$login_pid" 2>/dev/null || login_exit=$?
    login_output="$(cat "$temp_file" 2>/dev/null || true)"
    rm -f "$temp_file" 2>/dev/null || true

    # The exit status decides first: a login that completed at the deadline or
    # during cleanup is a success, not a timeout.
    if [ "$login_exit" -eq 0 ]; then
        log_force INFO "Authentication completed successfully"
        _clear_auth_failures
        return 0
    fi

    if [ -n "$timed_out" ]; then
        log_force WARN "Login timed out after ${timed_out}s"
    else
        if [ "$((SECONDS - start))" -lt 10 ]; then OAUTH_ATTEMPT_RAPID=true; fi
        log_force WARN "adguardvpn-cli login failed (exit code: ${login_exit})"
        if _login_output_reports_auth_error "$login_output"; then
            log_force WARN "adguardvpn-cli reported an explicit authentication error"
            OAUTH_ATTEMPT_AUTH_DENIED=true
        fi
        if _login_output_reports_transient_error "$login_output"; then
            OAUTH_ATTEMPT_TRANSIENT=true
        fi
    fi

    if [ -n "$OAUTH_ATTEMPT_URL" ]; then
        log_force WARN "Browser approval did not complete for the current device code."
        return 2
    fi
    return 3
}

# Retry within ADGUARD_AUTH_TIMEOUT.  A pending device code is kept, across
# early CLI exits and restarts, while more than 30s of it remain.  It is cleared
# on explicit denial, unknown lifetime, near-expiry, or three consecutive rapid
# attempts with neither a link nor a transient error.  Only explicit denial
# advances ADGUARD_AUTH_RESET_AFTER_FAILURES.
_oauth_login() {
    local total="${ADGUARD_AUTH_TIMEOUT:-900}"
    local max_attempts="${OAUTH_MAX_ATTEMPTS:-}"
    local deadline=$((SECONDS + total)) attempt=0 remaining rc reason failure delay
    local pending_url="" expires_at=0 pending_delay=2 rapid=0 no_link=0 auth_denied=false

    # Probe once, in this shell; a hung probe is bounded and uses the budget.
    _auth_login_pty_supported "$((total < 5 ? total : 5))" 2>/dev/null || true
    _oauth_login_banner
    while :; do
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -le 0 ]; then
            failure="Authentication timed out after ${total}s"
            break
        fi
        attempt=$((attempt + 1))
        rc=0
        _oauth_login_attempt "$remaining" "$pending_url" || rc=$?
        [ "$rc" -eq 0 ] && return 0
        [[ "$rc" == 2 || "$rc" == 3 ]] || return 1

        reason=""
        if [ "${OAUTH_ATTEMPT_AUTH_DENIED:-false}" = true ]; then
            auth_denied=true reason="Authentication was denied"
        elif [ "$rc" -eq 2 ]; then
            no_link=0
            if [ -z "${OAUTH_ATTEMPT_EXPIRES_AT:-}" ]; then
                reason="Device code lifetime is unknown"
            else
                pending_url="${OAUTH_ATTEMPT_URL}" expires_at="${OAUTH_ATTEMPT_EXPIRES_AT}"
            fi
        elif [ -n "$pending_url" ] && [ "${OAUTH_ATTEMPT_RAPID:-false}" = true ] &&
             [ "${OAUTH_ATTEMPT_TRANSIENT:-false}" != true ]; then
            no_link=$((no_link + 1))
            [ "$no_link" -lt 3 ] || reason="The cached device code failed immediately"
        else
            no_link=0
        fi
        if [ -z "$reason" ] && [ -n "$pending_url" ] && [ "$((expires_at - SECONDS))" -le 30 ]; then
            reason="Device code expired or is about to expire"
        fi
        if [ -n "$reason" ]; then
            log_force WARN "${reason}; clearing the cached device code"
            _clear_cli_auth_config || return 1
            pending_url="" no_link=0
        fi

        if [ -n "$max_attempts" ] && [ "$attempt" -ge "$max_attempts" ]; then
            failure="Authentication failed after ${attempt} attempts"
            break
        fi
        if [ -n "$pending_url" ]; then
            delay=$pending_delay rapid=0
            pending_delay=$((pending_delay < 5 ? pending_delay * 2 : 10))
        elif [ "${OAUTH_ATTEMPT_RAPID:-false}" = true ]; then
            rapid=$((rapid + 1)) pending_delay=2
            if [ "$rapid" -ge 6 ]; then
                failure="Authentication failed after ${attempt} attempts"
                break
            fi
            delay=$((rapid < 5 ? 1 << rapid : 30))
        else
            delay=2 rapid=0 pending_delay=2
        fi

        remaining=$((deadline - SECONDS))
        [ "$delay" -le "$remaining" ] || delay=$((remaining > 0 ? remaining : 0))
        log_force WARN "Login attempt ${attempt}${max_attempts:+/${max_attempts}} ended; retrying"
        sleep "$delay" &
        wait $! 2>/dev/null || true
        # The delay may have used up the margin of the kept code.
        if [ -n "$pending_url" ] && [ "$((expires_at - SECONDS))" -le 30 ]; then
            log_force WARN "Device code expired or is about to expire; clearing the cached device code"
            _clear_cli_auth_config || return 1
            pending_url=""
        fi
    done
    log_force ERROR "$failure"
    _record_explicit_auth_denial "$auth_denied" || \
        log_force ERROR "Could not finish authentication failure recovery"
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
# Configuration
# =============================================================================

log INFO "Configuring AdGuard VPN..."

# Each config command has individual error handling so a single deprecated
# or rejected option does not abort the entire initialization under set -e.
# Exit codes are caught with || true and a WARN is logged instead.
#
# Exception: tun-routing-mode is fail-closed, but only when routes actually
# matter (TUN mode or the preventive firewall).  A rejected value there means
# the configured route ownership was silently not applied.  In SOCKS mode the
# CLI routing option is irrelevant, so a rejection must not stop startup —
# main's warn-and-continue behavior is preserved for that path.
_config_supported() {
    cli_supports "set-$1" && return 0
    log WARN "Config '$1' is not supported by this AdGuard VPN CLI version; skipping"
    return 1
}

_config_set() {
    local option="$1" value="$2"
    _config_supported "$option" || return 0
    rc_cli_run 10 config set-"${option}" "${value}" 2>/dev/null || \
        log WARN "Config '${option}' rejected by adguardvpn-cli; continuing"
}

_config_set_required() {
    local option="$1" value="$2"
    if ! _config_supported "$option" || ! rc_cli_run 10 config set-"${option}" "${value}" 2>/dev/null; then
        log_force ERROR "Config '${option}' rejected for value '${value}' — refusing to continue"
        exit 78
    fi
}

# Routing configuration is load-bearing when the kernel tunnel owns routes
# (TUN) or when the preventive firewall programs mode-specific paths
# (ADGUARD_PREVENTIVE_FIREWALL=true).
_routing_mode_is_required() {
    if [ "${ADGUARD_CONNECTION_TYPE,,}" = "tun" ]; then
        return 0
    fi
    if declare -F fw_mode_enabled >/dev/null 2>&1; then
        if fw_mode_enabled; then
            return 0
        fi
    elif [ "${ADGUARD_PREVENTIVE_FIREWALL:-false}" = "true" ]; then
        return 0
    fi
    return 1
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

if _routing_mode_is_required; then
    _config_set_required "tun-routing-mode" "$ADGUARD_TUN_ROUTING_MODE"
else
    _config_set "tun-routing-mode" "$ADGUARD_TUN_ROUTING_MODE"
fi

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
    if _config_supported change-system-dns; then
        rc_cli_run 10 config set-change-system-dns off
    fi
fi

if [ "${ADGUARD_SEND_REPORTS,,}" = false ]; then
    log INFO "Disabling crash reporting"
    if _config_supported crash-reporting; then
        rc_cli_run 10 config set-crash-reporting off
    fi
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

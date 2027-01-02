#!/bin/bash
#
# AdGuard VPN -- Configuration schema, defaults, and validation
#
# Central registry for all environment variables.  Every variable the
# container uses is declared here with its type, default, and description.
# Validation is optional (call config_validate after sourcing).
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/config.sh
#   config_export_defaults   # export all defaults into the environment
#   config_validate           # check types / ranges, die on error

# =============================================================================
# Schema entry format  (associative arrays, populated below)
# =============================================================================
#
# _CONFIG_KEYS ordered list of key names
# _CONFIG_TYPE[key]       type: bool|port|positive_int|bounded_int|non_negative_int|ip|dns|enum|cli_version|string
# _CONFIG_DEFAULT[key]    default value
# _CONFIG_DESC[key]       human-readable description
# _CONFIG_ENUM[key]       comma-separated valid values (for type=enum) or "lo,hi" for type=bounded_int
#
# =============================================================================

# ---- Schema population ------------------------------------------------------
# (called once at import time)
_config_define_schema() {
    # ---------- Connection ----------
    _config_add "ADGUARD_CONNECTION_LOCATION" \
        "string" "JP" \
        "VPN server location code (e.g. JP, US, SG, NL)"

    _config_add "ADGUARD_CONNECTION_TYPE" \
        "enum" "TUN" \
        "Connection mode: TUN (kernel-level tunnel) or SOCKS (SOCKS5 proxy)" \
        "TUN,SOCKS"

    _config_add "ADGUARD_AUTH_RESET_AFTER_FAILURES" \
        "positive_int" "3" \
        "Consecutive authentication failures before resetting the data directory"

    _config_add "ADGUARD_AUTH_TIMEOUT" \
        "positive_int" "900" \
        "Device-code OAuth timeout in seconds"

    _config_add "ADGUARD_PERSISTENT_IDENTITY" \
        "bool" "false" \
        "Persist and reapply the container primary-interface MAC before VPN startup"

    # ---------- SOCKS proxy ----------
    # NOTE: Defaults are intentionally empty to force explicit user configuration.
    #       The review finding (CRITICAL) flagged hardcoded "username"/"password"
    #       defaults as trivially guessable credentials.
    _config_add "ADGUARD_SOCKS5_USERNAME" \
        "string" "" \
        "SOCKS5 proxy username (optional on localhost; set with a password before exposing the proxy)"

    _config_add "ADGUARD_SOCKS5_PASSWORD" \
        "string" "" \
        "SOCKS5 proxy password (optional on localhost; set with a username before exposing the proxy)"

    _config_add "ADGUARD_SOCKS5_HOST" \
        "ip" "127.0.0.1" \
        "SOCKS5 proxy host address"

    _config_add "ADGUARD_SOCKS5_PORT" \
        "port" "1080" \
        "SOCKS5 proxy port"

    # ---------- Kill switch ----------
    _config_add "ADGUARD_USE_KILL_SWITCH" \
        "bool" "true" \
        "Enable kill-switch IP/leak monitoring; when false, use the status supervisor instead"

    _config_add "ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL" \
        "positive_int" "8" \
        "Kill switch check interval in seconds"

    _config_add "ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL" \
        "positive_int" "8" \
        "Kill switch check interval in seconds when ADGUARD_CONNECTION_TYPE=SOCKS (leave unset to inherit ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL)" \
        "" "true"

    _config_add "ADGUARD_MAX_LEAK_TOLERANCE" \
        "non_negative_int" "0" \
        "Number of leak detections before termination (0 = immediate termination on first leak)"

    _config_add "ADGUARD_LEAK_WARNING_ONLY" \
        "bool" "false" \
        "Only warn on leaks, do not terminate"

    _config_add "ADGUARD_MAX_IP_DETECTION_RETRIES" \
        "positive_int" "3" \
        "Maximum retry attempts for each kill-switch public-IP check"

    _config_add "ADGUARD_IP_DETECTION_RETRY_DELAY" \
        "positive_int" "10" \
        "Delay in seconds between kill-switch public-IP retries"

    # ---------- DNS ----------
    _config_add "ADGUARD_USE_CUSTOM_DNS" \
        "bool" "true" \
        "Use a custom DNS server instead of the system default"

    _config_add "ADGUARD_CUSTOM_DNS" \
        "dns" "1.1.1.1" \
        "Custom DNS server address"

    _config_add "ADGUARD_SET_SYSTEM_DNS" \
        "bool" "false" \
        "Allow AdGuard VPN to change the system DNS configuration"

    # ---------- Privacy & reporting ----------
    _config_add "ADGUARD_SEND_REPORTS" \
        "bool" "false" \
        "Send crash reports to AdGuard"

    _config_add "ADGUARD_TELEMETRY" \
        "bool" "false" \
        "Send anonymous telemetry data"

    # ---------- Application ----------
    _config_add "ADGUARD_CLI_VERSION" \
        "cli_version" "" \
        "Exact AdGuard VPN CLI version to run, e.g. v1.8.3 (empty = the version built into the image, or the newest with ADGUARD_AUTO_UPDATE=true)" \
        "" "true"

    _config_add "ADGUARD_AUTO_UPDATE" \
        "bool" "false" \
        "Update AdGuard VPN CLI to the newest version at each start (ignored when ADGUARD_CLI_VERSION is set)"

    _config_add "ADGUARD_UPDATE_CHANNEL" \
        "enum" "release" \
        "Update channel: release, beta, or nightly" \
        "release,beta,nightly"

    _config_add "ADGUARD_SHOW_HINTS" \
        "enum" "on" \
        "Show CLI usage hints (on/off)" \
        "on,off"

    _config_add "ADGUARD_SHOW_NOTIFICATIONS" \
        "enum" "on" \
        "Show desktop notifications (on/off)" \
        "on,off"

    _config_add "ADGUARD_PROTOCOL" \
        "enum" "auto" \
        "VPN protocol (auto, TCP, QUIC)" \
        "auto,TCP,QUIC"

    _config_add "ADGUARD_POST_QUANTUM" \
        "enum" "off" \
        "Post-quantum encryption (on/off)" \
        "on,off"

    _config_add "ADGUARD_TUN_ROUTING_MODE" \
        "enum" "AUTO" \
        "TUN routing mode (AUTO, SCRIPT, NONE)" \
        "AUTO,SCRIPT,NONE"

    _config_add "ADGUARD_BOUND_IF_OVERRIDE" \
        "string" "" \
        "Override bound network interface for VPN (empty = auto)"

    # ---------- Logging ----------
    _config_add "ADGUARD_SHOW_LOG" \
        "bool" "true" \
        "Master switch for container log output (false = silent, except critical messages like OAuth URL)"

    _config_add "ADGUARD_SHOW_SUMMARY" \
        "bool" "true" \
        "Show kill switch periodic summary in container logs"

    _config_add "ADGUARD_SHOW_LOG_LEVEL" \
        "enum" "INFO" \
        "Log level filter for container logs (OAuth URL always shown)" \
        "DEBUG,INFO,WARN,ERROR"

    _config_add "ADGUARD_CLI_LOG_LEVEL" \
        "enum" "" \
        "Log level filter for forwarded AdGuard VPN CLI app.log (empty = inherit ADGUARD_SHOW_LOG_LEVEL)" \
        "DEBUG,INFO,WARN,ERROR" "true"

    _config_add "ADGUARD_MAX_WAIT_TIME" \
        "positive_int" "60" \
        "Maximum wait in seconds for kill-switch tunnel activation and, when ADGUARD_SHOW_LOG=true, the background log file wait; the tunnel deadline includes CLI checks, IP probes and polling delays, and monitoring starts without waiting for logs"

    _config_add "ADGUARD_VPN_STARTUP_GRACE_SECONDS" \
        "bounded_int" "30" \
        "Status-supervisor startup grace period when the kill switch is disabled (ignored when it is enabled); includes CLI and HTTP probe time, 0 performs one immediate check and then checks every minute after the first success" \
        "0,600"

    _config_add "ADGUARD_PREVENTIVE_FIREWALL" \
        "bool" "false" \
        "Enable the preventive nftables firewall (default off; existing reactive kill-switch behavior is preserved)"

    _config_add "ADGUARD_FIREWALL_ENDPOINTS" \
        "string" "" \
        "Comma-separated additional trusted IPv4/IPv6 VPN endpoint addresses (empty = discover CLI peers)" \
        "" "true"

    _config_add "ADGUARD_FIREWALL_DOH" \
        "string" "" \
        "Optional preventive firewall DoH upstream as https://host/path#bootstrap-IP" \
        "" "true"

    _config_add "ADGUARD_AUTO_RECONNECT" \
        "bool" "false" \
        "Enable bounded automatic reconnect on transient VPN failures (default off; leak and integrity failures never retry)"

    _config_add "ADGUARD_RECONNECT_MAX_ATTEMPTS" \
        "bounded_int" "3" \
        "Maximum reconnect attempts before the container fails closed" \
        "1,10"

    _config_add "ADGUARD_RECONNECT_BACKOFF_SECONDS" \
        "bounded_int" "5" \
        "Base backoff in seconds between reconnect attempts (doubles each attempt, capped at 60)" \
        "1,60"
}

# ---- Internal helpers -------------------------------------------------------

declare -A _CONFIG_TYPE
declare -A _CONFIG_DEFAULT
declare -A _CONFIG_DESC
declare -A _CONFIG_ENUM
declare -A _CONFIG_OPTIONAL
_CONFIG_KEYS=()

_config_add() {
    local key="$1" type="$2" default="$3" desc="$4" enum="${5:-}" optional="${6:-false}"
    _CONFIG_KEYS+=("$key")
    _CONFIG_TYPE["$key"]="$type"
    _CONFIG_DEFAULT["$key"]="$default"
    _CONFIG_DESC["$key"]="$desc"
    if [ -n "$enum" ]; then
        _CONFIG_ENUM["$key"]="$enum"
    fi
    if [ "$optional" = "true" ]; then
        _CONFIG_OPTIONAL["$key"]=1
    fi
}

# ---- Initialisation (runs once at import) -----------------------------------

if [ ${#_CONFIG_KEYS[@]} -eq 0 ]; then
    _config_define_schema
fi

# ---- Public: config_export_defaults -----------------------------------------

# Export every variable with its default if not already set.
# Optional keys (see _config_add's 6th argument) are skipped when unset so
# the value can be inherited from a parent process or stay genuinely unset
# for downstream fallback logic.
config_export_defaults() {
    local key
    for key in "${_CONFIG_KEYS[@]}"; do
        if [ -z "${!key:-}" ]; then
            if [ -n "${_CONFIG_OPTIONAL[$key]:-}" ]; then
                # Leave the variable unset on purpose. The unset state is
                # meaningful: it lets consumers (e.g. the kill switch
                # detector) fall back to a different source.
                continue
            fi
            export "${key}=${_CONFIG_DEFAULT[$key]}"
        fi
    done
}

# ---- Public: config_normalize ------------------------------------------------

# Canonicalize case-insensitive values (booleans → true/false, enums → exact case).
# Must not modify user-visible secret values.
# Returns non-zero on invalid input.
config_normalize() {
    local key val err=0

    for key in "${_CONFIG_KEYS[@]}"; do
        val="${!key:-}"

        # Optional keys: if unset, leave the variable unset so consumers
        # can apply their own fallback semantics. Validation is also
        # skipped for the empty case.
        if [ -z "$val" ] && [ -n "${_CONFIG_OPTIONAL[$key]:-}" ]; then
            continue
        fi

        [ -z "$val" ] && val="${_CONFIG_DEFAULT[$key]}"

        case "${_CONFIG_TYPE[$key]}" in
            bool)
                case "${val,,}" in
                    true|false) export "${key}=${val,,}" ;;
                    *) log ERROR "${key}: must be true or false (got '${val}')"; err=1 ;;
                esac
                ;;
            enum)
                local found=false IFS=,
                local canonical=""
                for e in ${_CONFIG_ENUM[$key]}; do
                    if [ "${val,,}" = "${e,,}" ]; then
                        found=true
                        canonical="$e"
                        break
                    fi
                done
                if [ "$found" = true ]; then
                    export "${key}=${canonical}"
                elif [ "$key" = ADGUARD_TUN_ROUTING_MODE ] &&
                    [[ ${val^^} = TUN_ONLY || ${val^^} = PROXY_ONLY ]]; then
                    # Upgrade compatibility: TUN_ONLY/PROXY_ONLY are wrapper-era
                    # values.  AdGuard VPN CLI v1.8.x rejects both and silently
                    # keeps its own default routing, so existing .env files have
                    # effectively been running on the CLI default (AUTO) since
                    # then.  Mapping them to AUTO preserves that observed
                    # behavior and keeps startup working.  SCRIPT would require a
                    # user-provided route script and NONE would stop route
                    # management, so both would change behavior on upgrade
                    # rather than preserve it.  Unmappable values still fail.
                    export "${key}=AUTO"
                    log_force WARN "${key}: legacy value '${val}' is no longer supported by AdGuard VPN CLI; using AUTO (the CLI default this deployment already used). Migration: set ADGUARD_TUN_ROUTING_MODE=AUTO (or SCRIPT/NONE) in .env and recreate the container — see README 'TUN routing mode migration'."
                elif [ "$key" = ADGUARD_UPDATE_CHANNEL ] && [ "${val,,}" = dev ]; then
                    # The CLI rejects "dev"; nightly is its development channel.
                    export "${key}=nightly"
                    log_force WARN "${key}: legacy value '${val}' is not accepted by AdGuard VPN CLI; using nightly. Set ADGUARD_UPDATE_CHANNEL=nightly, beta or release in .env."
                else
                    log ERROR "${key}: must be one of ${_CONFIG_ENUM[$key]} (got '${val}')"
                    err=1
                fi
                ;;
        esac
    done

    return $err
}

# ---- Public: config_validate -------------------------------------------------

# Validate currently-set configuration.  Dies on first error.
config_validate() {
    local key val err=0

    for key in "${_CONFIG_KEYS[@]}"; do
        val="${!key:-}"

        # Optional keys: skip validation entirely when the value is
        # empty so an unset SOCKS_CHECK_INTERVAL (intended to inherit
        # the global interval) does not fail the bootstrap.
        if [ -z "$val" ] && [ -n "${_CONFIG_OPTIONAL[$key]:-}" ]; then
            continue
        fi

        [ -z "$val" ] && val="${_CONFIG_DEFAULT[$key]}"

        case "${_CONFIG_TYPE[$key]}" in
            bool)
                case "${val,,}" in
                    true|false) ;;
                    *) log ERROR "${key}: must be true or false (got '${val}')"; err=1 ;;
                esac
                ;;
            port)
                if ! [[ $val =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log ERROR "${key}: must be a port number 1-65535 (got '${val}')"
                    err=1
                fi
                ;;
            positive_int)
                if ! [[ $val =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ]; then
                    log ERROR "${key}: must be a positive integer (got '${val}')"
                    err=1
                fi
                ;;
            bounded_int)
                local lo hi
                IFS=, read -r lo hi <<< "${_CONFIG_ENUM[$key]:-,}"
                if ! [[ $val =~ ^[0-9]+$ ]] || [ "$val" -lt "$lo" ] || [ "$val" -gt "$hi" ]; then
                    log ERROR "${key}: must be an integer in ${lo}-${hi} (got '${val}')"
                    err=1
                fi
                ;;
            non_negative_int)
                if ! [[ $val =~ ^[0-9]+$ ]] || [ "$val" -lt 0 ]; then
                    log ERROR "${key}: must be a non-negative integer (got '${val}')"
                    err=1
                fi
                ;;
            ip)
                if ! [[ $val =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                    log ERROR "${key}: must be a valid IPv4 address (got '${val}')"
                    err=1
                fi
                ;;
            dns)
                # Accept IPv4 or hostname (simple check)
                if ! [[ $val =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && \
                   ! [[ $val =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]]; then
                    log ERROR "${key}: must be a valid DNS server (got '${val}')"
                    err=1
                fi
                ;;
            enum)
                local valid=false IFS=,
                for e in ${_CONFIG_ENUM[$key]}; do
                    if [ "$val" = "$e" ]; then valid=true; break; fi
                done
                if [ "$valid" = false ]; then
                    log ERROR "${key}: must be one of ${_CONFIG_ENUM[$key]} (got '${val}')"
                    err=1
                fi
                ;;
            cli_version)
                if ! [[ $val =~ ^v?[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(-release)?$ ]]; then
                    # %q keeps the rejected value on one line, control characters escaped.
                    local shown
                    printf -v shown '%q' "$val"
                    log ERROR "${key}: must be empty or X.Y.Z with an optional v prefix (got ${shown}); to run the newest version set ADGUARD_AUTO_UPDATE=true instead"
                    err=1
                fi
                ;;
            string)
                # Any value is acceptable
                ;;
            *)
                log WARN "${key}: unknown type '${_CONFIG_TYPE[$key]}'"
                ;;
        esac
    done

    return $err
}

# ---- Public: config_bootstrap ------------------------------------------------

# Full bootstrap: export defaults, normalize, then validate.
# Call this before any side effects (network, OAuth, VPN commands).
config_bootstrap() {
    config_export_defaults
    config_normalize
    config_validate
}

# ---- Public: config_get (read a single config value) -------------------------

config_get() {
    local key="$1"
    local val="${!key:-}"
    echo "${val:-${_CONFIG_DEFAULT[$key]:-}}"
}

# ---- Public: config_generate_dotenv ------------------------------------------

# Print a .env file (key=value with comments) based on the schema.
config_generate_dotenv() {
    local key desc line last_key rendered_default
    local prev_category=""
    last_key="${_CONFIG_KEYS[${#_CONFIG_KEYS[@]} - 1]}"

    for key in "${_CONFIG_KEYS[@]}"; do
        desc="${_CONFIG_DESC[$key]}"

        # Optional keys print an empty value so the resulting .env leaves
        # the variable unset and the consumer can fall back to the parent
        # (e.g. SOCKS check interval inheriting the global one).
        if [ -n "${_CONFIG_OPTIONAL[$key]:-}" ]; then
            rendered_default=""
        else
            rendered_default="${_CONFIG_DEFAULT[$key]}"
        fi

        # Insert a blank line + category comment on category transitions
        # (derived from the first word of the description when it changes
        #  pattern; this is a simple heuristic.)
        echo "# ${desc}"
        echo "${key}=${rendered_default}"
        if [ "$key" != "$last_key" ]; then
            echo ""
        fi
    done
}

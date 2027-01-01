#!/bin/bash
#
# AdGuard VPN -- Logging utilities
#
# Provides leveled logging with ISO-8601 timestamps. All output is in English.
# Supports DEBUG, INFO, WARN, ERROR levels, controlled by ADGUARD_SHOW_LOG_LEVEL.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/logging.sh
#   log INFO "Container starting"
#   log DEBUG "IP detection attempt 1/3"
#   log ERROR "VPN connection failed"
#
# Default level is INFO when ADGUARD_SHOW_LOG_LEVEL is unset or empty.

# =============================================================================
# Configuration
# =============================================================================

# Log level names and their numeric values (higher = more verbose)
readonly LOG_LEVEL_DEBUG=0
readonly LOG_LEVEL_INFO=1
readonly LOG_LEVEL_WARN=2
readonly LOG_LEVEL_ERROR=3

# Mapping from name to numeric value
# NOTE: Uses echo (not return) because return codes 1/2/3 are treated as
# failures by set -e, causing the shell to abort.
_log_name_to_level() {
    local level="${1:-info}"
    case "${level,,}" in
        debug) echo 0 ;;
        info)  echo 1 ;;
        warn)  echo 2 ;;
        error) echo 3 ;;
        *)     echo 1 ;;  # default: INFO
    esac
}

# =============================================================================
# Core logging function — implementation
# =============================================================================

# Internal implementation.  Public entry point is log() below.
_log_real() {
    local level="${1:-INFO}"
    local message="${2:-}"

    # Shift arguments so the rest is the message
    shift 2 2>/dev/null || true
    if [ $# -gt 0 ]; then
        message="$*"
    fi

    local level_upper
    level_upper="$(echo "$level" | tr '[:lower:]' '[:upper:]')"

    # Get effective log level from environment with safe default
    local configured_level="${ADGUARD_SHOW_LOG_LEVEL:-INFO}"

    # Check if this message should be shown
    local msg_num
    local cfg_num
    msg_num=$(_log_name_to_level "$level_upper")
    cfg_num=$(_log_name_to_level "$configured_level")

    if [ "$msg_num" -lt "$cfg_num" ]; then
        return 0  # Message level too low, skip
    fi

    # ADGUARD_SHOW_LOG=false suppresses all container output.
    # Use safe default (true) when unset so logging works before config initialisation.
    local show_log="${ADGUARD_SHOW_LOG:-true}"
    if [ "${show_log,,}" = "false" ]; then
        return 0  # Log output disabled
    fi

    # Build timestamp
    local timestamp
    timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '0000-00-00T00:00:00Z')"

    # Determine caller script name (basename without .sh)
    local caller_name
    caller_name="$(basename "${BASH_SOURCE[2]:-$0}" .sh 2>/dev/null || echo 'unknown')"

    # Print to stderr so stdout stays clean for pipe consumers
    echo "[${timestamp}] [${level_upper}] [${caller_name}] ${message}" >&2
}

# =============================================================================
# Public log function  —  handles both modern and legacy calling conventions.
# =============================================================================
#
# Modern:  log INFO "message"
#          log ERROR "Something went wrong"
# Legacy:  log "message"           (treated as INFO)
#
# The legacy-compatibility detection lives here (inside the function itself)
# so that existing scripts calling log "message" continue to work without
# a separate wrapper — and without recursion risk.

log() {
    # If the first argument is a recognised log level, pass through as-is.
    case "${1,,}" in
        debug|info|warn|error)
            _log_real "$@"
            ;;
        *)
            # Bare message without a level — treat as INFO (legacy compat).
            _log_real INFO "$@"
            ;;
    esac
}

# Shorthand aliases (optional, for scripting convenience)
log_info()  { log INFO  "$@"; }
log_warn()  { log WARN  "$@"; }
log_error() { log ERROR "$@"; }
log_debug() { log DEBUG "$@"; }

# Force-print a message, bypassing ADGUARD_SHOW_LOG.
# Use ONLY for critical output that must always be visible (e.g. OAuth URL).
# Usage: log_force <level> <message>
log_force() {
    local level="${1:-INFO}"
    local message="${2:-}"
    shift 2 2>/dev/null || true
    [ $# -gt 0 ] && message="$*"

    local level_upper
    level_upper="$(echo "$level" | tr '[:lower:]' '[:upper:]')"

    local timestamp
    timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '0000-00-00T00:00:00Z')"

    local caller_name
    caller_name="$(basename "${BASH_SOURCE[2]:-$0}" .sh 2>/dev/null || echo 'unknown')"

    echo "[${timestamp}] [${level_upper}] [${caller_name}] ${message}" >&2
}

# =============================================================================
# AdGuard VPN CLI log-stream filter
# =============================================================================
#
# The official AdGuard VPN CLI writes its own app.log.  docker-entrypoint.sh
# tails that file into the container output, so the forwarded stream's level
# must be applied to the CLI's level field, not to the text of a line.  The
# optional ADGUARD_CLI_LOG_LEVEL selects that threshold; when unset it inherits
# ADGUARD_SHOW_LOG_LEVEL.  This filter reads the stream line by line and writes
# only the records that pass.
#
# Verified header format (AdGuard VPN CLI v1.8.3):
#   DD.MM.YYYY HH:MM:SS.ffffff LEVEL [pid] MODULE ...
# e.g. "13.12.2026 05:00:12.375660 INFO  [10] NETWORK_MONITORING ..."
#
# Policy:
#   - Known level header: show when its level >= the threshold.
#     TRACE/DEBUG=0, INFO=1, WARN/WARNING=2, ERROR=3, FATAL/CRITICAL=4.
#     Level tokens are compared case-insensitively.
#   - Header-like line with an unknown level token, or a timestamped line in a
#     format this filter does not recognize (date-only or date-time prefixes
#     such as DD.MM.YYYY, YYYY-MM-DD, YYYY/MM/DD, DD-MM-YYYY, month-name
#     timestamps, and 10-13 digit epoch timestamps, with optional leading '['
#     and whitespace or ANSI CSI): fail open (show it and treat its following
#     lines as shown) so a new CLI format is never hidden.  The patterns are
#     prefix-based, so ordinary indented INFO body text still inherits the
#     previous record's decision.
#   - Any other line is a continuation of the previous record and inherits its
#     show/hide decision.  This keeps multi-line error bodies together and
#     hides multi-line INFO bodies.  An orphan line before any header is shown.
#   - One harmless CLI failure is hidden below the DEBUG/TRACE threshold: an
#     ERROR record from component UDP_SOCKET, function udp_socket_create_inner,
#     connection tag http3-conn-<digits>, with a bracketed global unicast IPv6
#     destination (2000::/3, no dots) and a message ending in
#     "Failed to set socket destination: Network unreachable (101)".  It is
#     logged when the CLI tries an IPv6 endpoint without an IPv6 route and the
#     VPN keeps working.  Only that single anchored header line is hidden; the
#     record's level still decides its continuation lines, so following
#     headerless lines stay visible.  IPv4 destinations, IPv4-mapped, loopback,
#     link-local, ULA and NAT64 IPv6 destinations, other connection tags, other
#     errno values, other components, other levels and trailing text stay
#     visible.  At DEBUG/TRACE the line is shown like any other record.
#   - ANSI CSI sequences (including ':' parameters) and a trailing CR are
#     ignored for matching only; the original line bytes are written unchanged.
#   - The final partial line (no trailing newline) is emitted without adding a
#     newline.  EOF is normal and always returns 0.
#
# Usage:
#   log_filter_stream [threshold]
#     threshold: optional level name; defaults to ADGUARD_CLI_LOG_LEVEL, then
#                ADGUARD_SHOW_LOG_LEVEL, then INFO.  stdin is the CLI app.log
#                stream; stdout receives the original lines that pass.  The
#                source file is never modified.
#     Called as: tail -F ... | log_filter_stream
#     or:        tail -F ... > >(log_filter_stream)
#
# The body uses Bash builtins only (no per-line grep/awk or command
# substitution), so it keeps up with a live tail and adds no buffering delay
# beyond line assembly.  The level mapping is inlined deliberately: a subshell
# per header made a 20k-line stream take ~26s instead of under a second.

log_filter_stream() {
    # The forwarded CLI stream has its own optional level.  When it is unset
    # (the default), inherit the container log level for backward compatibility.
    local threshold_raw="${1:-${ADGUARD_CLI_LOG_LEVEL:-${ADGUARD_SHOW_LOG_LEVEL:-INFO}}}"
    local threshold

    # Map the threshold once, before the read loop.
    case "${threshold_raw,,}" in
        trace|debug)    threshold=0 ;;
        info)           threshold=1 ;;
        warn|warning)   threshold=2 ;;
        error)          threshold=3 ;;
        fatal|critical) threshold=4 ;;
        *)              threshold=1 ;;
    esac

    # Kept in variables: the ERE contains ';' and brackets that are awkward
    # to inline in [[ =~ ]].
    local header_re='^[[:space:]]*[0-9]{2}\.[0-9]{2}\.[0-9]{4}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}[[:space:]]+([A-Za-z]+)[[:space:]]+\[[0-9]+\]'
    local header_like_re='^[[:space:]]*(\[?([0-9]{4}[-/.][0-9]{2}[-/.][0-9]{2}|[0-9]{2}[-/.][0-9]{2}[-/.][0-9]{4})([T[:space:]][0-9]{2}:[0-9]{2}:[0-9]{2})?|\[?(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[[:space:]]+[0-9]{1,2}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}|\[?[0-9]{10,13}(\.[0-9]+)?\]?([[:space:]]|\[))'
    # Anchored whole-line match for the harmless IPv6 "Network unreachable
    # (101)" UDP_SOCKET error.  Timestamp, pid, connection number, id, IPv6
    # address and port are variable.  The destination must be a bracketed
    # global unicast IPv6 address (2000::/3: four hex digits starting with 2
    # or 3, then ':' and only hex digits/colons, no dots), so IPv4-mapped,
    # loopback, link-local, ULA and NAT64 destinations stay visible.  The
    # connection tag must be "http3-conn-" followed by digits.
    local ipv6_unreachable_re='^[[:space:]]*[0-9]{2}\.[0-9]{2}\.[0-9]{4}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}[[:space:]]+[Ee][Rr][Rr][Oo][Rr][[:space:]]+\[[0-9]+\][[:space:]]+UDP_SOCKET[[:space:]]+udp_socket_create_inner:[[:space:]]+\[http3-conn-[0-9]+\][[:space:]]+\[id=[0-9]+/\[[23][0-9A-Fa-f]{3}:[0-9A-Fa-f:]+\]:[0-9]+\][[:space:]]+Failed to set socket destination: Network unreachable \(101\)$'
    local ansi_re=$'\x1b\\[[0-9:;<=>?]*[ -/]*[@-~]'

    local line="" match="" token="" level=99
    local show=1            # fail open before the first record
    local suppress=0        # hide only the matched IPv6 error header line
    local had_newline=1

    while true; do
        if IFS= read -r line; then
            had_newline=1
        elif [ -n "$line" ]; then
            # Final partial line: process it without inventing a newline.
            had_newline=0
        else
            break
        fi

        # Strip ANSI CSI sequences and a trailing CR for matching only.
        # The cheap CR/ESC tests avoid the ANSI regex on ordinary lines.
        match="$line"
        if [[ "$match" == *$'\r' ]]; then
            match="${match%$'\r'}"
        fi
        if [[ "$match" == *$'\x1b'* ]]; then
            while [[ "$match" =~ $ansi_re ]]; do
                match="${match/"${BASH_REMATCH[0]}"/}"
            done
        fi

        suppress=0

        if [[ "$match" =~ $header_re ]]; then
            token="${BASH_REMATCH[1]}"
            case "${token,,}" in
                trace|debug)    level=0 ;;
                info)           level=1 ;;
                warn|warning)   level=2 ;;
                error)          level=3 ;;
                fatal|critical) level=4 ;;
                *)              level=99 ;;  # unknown level: fail open
            esac
            if [ "$level" -ge "$threshold" ]; then
                show=1
            else
                show=0
            fi
            # Suppress only this single ERROR header line, and only below
            # DEBUG/TRACE.  show keeps its level-based value so later
            # headerless lines follow the normal inheritance rule.
            if [ "$threshold" -gt 0 ] && [ "$level" -eq 3 ] && \
               [[ "$match" =~ $ipv6_unreachable_re ]]; then
                suppress=1
            fi
        elif [[ "$match" =~ $header_like_re ]]; then
            # Timestamped line in a format this filter does not recognize:
            # fail open rather than silently dropping a new CLI format.
            show=1
        fi

        if [ "$show" -eq 1 ] && [ "$suppress" -eq 0 ]; then
            if [ "$had_newline" -eq 1 ]; then
                printf '%s\n' "$line"
            else
                printf '%s' "$line"
            fi
        fi
    done

    return 0
}

#!/bin/bash
#
# AdGuard VPN -- Smart Reconnect (single-owner, bounded, fail-closed).
#
# Reconnect is a *transient* failure recovery: connect / listener / egress /
# timeout.  Leak and integrity failures are NEVER retried -- the container
# terminates instead.  Only one reconnect decision owner exists at a time, and
# the attempt budget is bounded, so a broken VPN cannot loop forever.
#
# Default state is disabled (ADGUARD_AUTO_RECONNECT=false), so the existing
# kill-switch termination behavior is the baseline.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/reconnect.sh
#   rc_reconnect_should_retry connect   # classify a failure
#   rc_reconnect_run <mode> <location>

# Fixed internal deadlines (seconds).  Deliberately NOT ADGUARD_* settings:
# reconnect must stay bounded even when the container environment is wrong.
# Worst case per attempt = connect + kill-after + status + kill-after = 20s.
RC_SEQUENCE_LIMIT=120
RC_ATTEMPT_LIMIT=20
RC_CONNECT_TIMEOUT=12
RC_STATUS_TIMEOUT=4
RC_KILL_AFTER=2
# The requested location is retried once; later attempts use the CLI's own
# supported --fastest selector.  No location list is ever invented here.
RC_LOCATION_ATTEMPTS=2

# Default lock lives in the unprivileged appuser's private state directory.
# /var/run is root-owned, so the old default made reconnect unusable for the
# appuser that runs the kill switch.
if [ -z "${RC_RECONNECT_LOCK:-}" ]; then
    if [ -n "${XDG_STATE_HOME:-}" ]; then
        RC_RECONNECT_LOCK="${XDG_STATE_HOME%/}/adguardvpn-cli/reconnect.lock"
    elif [ -n "${HOME:-}" ]; then
        RC_RECONNECT_LOCK="${HOME%/}/.local/state/adguardvpn-cli/reconnect.lock"
    else
        RC_RECONNECT_LOCK="/tmp/adguardvpn-cli-$(id -u)/reconnect.lock"
    fi
fi
RC_BACKOFF_CAP="${RC_BACKOFF_CAP:-60}"
case "$RC_BACKOFF_CAP" in
    ''|*[!0-9]*) RC_BACKOFF_CAP=60 ;;
esac
[ "$RC_BACKOFF_CAP" -ge 1 ] || RC_BACKOFF_CAP=1

_rc_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

# _rc_normalize_decimal <value> — canonical base-10 text for a non-negative
# integer, non-zero when the value is not one.
#
# Config validation accepts a leading zero (ADGUARD_RECONNECT_BACKOFF_SECONDS=08
# passes ^[0-9]+$), but bash reads that form as an invalid octal literal inside
# $(( ... )), so `delay=$(( base * (1 << (attempt-1)) ))` failed with "value too
# great for base" and the caller carried on with an empty delay.  The digits are
# therefore re-read as base 10 at the point of use, instead of trusting the
# schema, and never as an arithmetic operand of their own.
_rc_normalize_decimal() {
    local v="${1:-}"
    case "$v" in
        ''|*[!0-9]*) return 1 ;;
    esac
    while :; do
        case "$v" in
            0?*) v="${v#0}" ;;
            *) break ;;
        esac
    done
    # Anything this long only ever clamps to a cap, and comparing it would
    # overflow; the cap is applied by the caller.
    [ "${#v}" -le 6 ] || return 1
    printf '%s' "$v"
}

# _rc_decimal_clamped <raw> <fallback> <min> <max> — normalise then clamp a
# decimal setting.  Always succeeds so a bad environment cannot abort the
# caller under `set -e`.
_rc_decimal_clamped() {
    local raw="${1:-}" fallback="${2:-0}" min="${3:-0}" max="${4:-0}" v
    v=$(_rc_normalize_decimal "$raw") || v="$fallback"
    [ "${#v}" -le "${#max}" ] || v="$max"
    [ "$v" -ge "$min" ] || v="$min"
    [ "$v" -le "$max" ] || v="$max"
    printf '%s' "$v"
}

# rc_reconnect_enabled — true only when explicitly on.
rc_reconnect_enabled() {
    [ "${ADGUARD_AUTO_RECONNECT:-false}" = "true" ]
}

# rc_reconnect_max_attempts / rc_reconnect_backoff — bounded config reads.
rc_reconnect_max_attempts() {
    _rc_decimal_clamped "${ADGUARD_RECONNECT_MAX_ATTEMPTS:-3}" 3 1 10
}

rc_reconnect_backoff() {
    _rc_decimal_clamped "${ADGUARD_RECONNECT_BACKOFF_SECONDS:-5}" 5 1 60
}

# rc_reconnect_classify <failure> — print the failure class.
#   transient : connect / listener / egress / timeout  -> may retry
#   fatal     : leak / integrity / auth                -> never retry
rc_reconnect_classify() {
    case "${1:-}" in
        connect|listener|egress|timeout) printf 'transient' ;;
        leak|integrity|auth|unknown) printf 'fatal' ;;
        *) printf 'fatal' ;;
    esac
}

# rc_reconnect_should_retry <failure> — non-zero when retry is allowed.
rc_reconnect_should_retry() {
    rc_reconnect_enabled || return 1
    [ "$(rc_reconnect_classify "$1")" = "transient" ] || return 1
    return 0
}

# rc_reconnect_backoff_for <attempt> — exponential, capped.  Non-zero when the
# delay cannot be computed: a caller must fail closed instead of sleeping for an
# empty value.
rc_reconnect_backoff_for() {
    local attempt="${1:-1}" base delay
    base=$(rc_reconnect_backoff) || return 1
    case "$base" in
        ''|*[!0-9]*) return 1 ;;
    esac
    attempt=$(_rc_normalize_decimal "$attempt") || attempt=1
    [ "$attempt" -ge 1 ] || attempt=1
    # 1 << 31 already exceeds any supported cap; a larger shift would overflow.
    [ "$attempt" -le 31 ] || attempt=31
    delay=$(( base * (1 << (attempt - 1)) )) || return 1
    case "$delay" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$delay" -le "$RC_BACKOFF_CAP" ] || delay="$RC_BACKOFF_CAP"
    printf '%s' "$delay"
}

# rc_cli_run <seconds> <CLI args...> — run adguardvpn-cli under a hard deadline.
# TERM is sent at the deadline and KILL after RC_KILL_AFTER seconds, so a hung
# daemon cannot wedge the sequence.  Runs as the current (unprivileged) user.
# Arguments are never logged: connect commands may carry credentials.
rc_cli_run() {
    local seconds="${1:-}" rc=0 pid waited
    shift || true

    case "$seconds" in
        ''|*[!0-9]*) return 2 ;;
    esac
    seconds=$(_rc_normalize_decimal "$seconds") || return 2
    [ "$seconds" -ge 1 ] || return 2
    command -v adguardvpn-cli >/dev/null 2>&1 || return 127

    if command -v timeout >/dev/null 2>&1; then
        # 9>&- keeps a daemonized CLI from inheriting the reconnect lock fd.
        timeout -k "$RC_KILL_AFTER" "$seconds" adguardvpn-cli "$@" 9>&- || rc=$?
        return "$rc"
    fi

    # Minimal rootless fallback for hosts without coreutils timeout.
    adguardvpn-cli "$@" 9>&- &
    pid=$!
    waited=0
    while kill -0 "$pid" 2>/dev/null; do
        [ "$waited" -lt "$seconds" ] || break
        sleep 1 9>&- &
        wait "$!" 2>/dev/null || true
        waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep "$RC_KILL_AFTER" 9>&- &
        wait "$!" 2>/dev/null || true
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 124
    fi
    wait "$pid" || rc=$?
    return "$rc"
}

# _rc_firewall_enabled — authoritative firewall gate when the mode policy is
# loaded, otherwise the same opt-in flag it reads.
_rc_firewall_enabled() {
    if declare -F fw_mode_enabled >/dev/null 2>&1; then
        if fw_mode_enabled; then
            return 0
        fi
        return 1
    fi
    [ "${ADGUARD_PREVENTIVE_FIREWALL:-false}" = "true" ]
}

# _rc_vpn_connected <seconds> — bounded, real CLI status proof.
_rc_vpn_connected() {
    local timeout="${1:-$RC_STATUS_TIMEOUT}" out out_lc rc=0
    out=$(rc_cli_run "$timeout" status 2>/dev/null) || rc=$?
    [ "$rc" -eq 0 ] || return 1
    out_lc=$(printf '%s' "$out" | tr '[:upper:]' '[:lower:]')
    # Reject the explicit disconnected phrases before the word-boundary match;
    # a bare substring test would also match "disconnected".
    case "$out_lc" in
        *"not connected"*) return 1 ;;
    esac
    if [[ $out_lc =~ (^|[^[:alpha:]])connected([^[:alpha:]]|$) ]]; then
        return 0
    fi
    return 1
}

# _rc_sleep <seconds> — interruptible bounded backoff wait.
_rc_sleep() {
    local seconds="${1:-0}"
    [ "$seconds" -ge 1 ] || return 0
    sleep "$seconds" 9>&- &
    wait "$!" 2>/dev/null || true
}

# rc_reconnect_lock_stale — retained API.  Kernel flock locks are released by
# the kernel when their owner exits, so a flock lock is never stale.
rc_reconnect_lock_stale() {
    return 1
}

# _rc_open_lock_fd <path> / _rc_close_lock_fd — descriptor 9 only.
#
# `exec` without a command applies its redirections to the current shell for the
# rest of its life, so the old `exec 9>>"$lock" 2>/dev/null` also sent every
# later recovery, integrity and kill-switch ERROR log to /dev/null.  The braces
# scope 2>/dev/null to the group; fd 9 still outlives them, which is what the
# kernel flock needs.
_rc_open_lock_fd() {
    { exec 9>>"$1"; } 2>/dev/null
}

_rc_close_lock_fd() {
    { exec 9>&-; } 2>/dev/null || true
}

# rc_reconnect_acquire — single-owner kernel flock.  Non-zero when another
# owner holds it or when flock is unavailable; the caller must fail closed
# instead of racing.  No portable mkdir fallback is retained: it cannot publish
# an owner atomically and a stale reclaim could steal a freshly published lock.
rc_reconnect_acquire() {
    local lock="$RC_RECONNECT_LOCK" dir

    # flock on an already-held descriptor succeeds again, so an in-process
    # second acquire must be refused explicitly: one owner at a time.
    if [ -n "${RC_RECONNECT_KIND:-}" ]; then
        return 1
    fi

    dir="${lock%/*}"
    [ "$dir" = "$lock" ] && dir="."
    if [ ! -d "$dir" ]; then
        (umask 077; mkdir -p "$dir") 2>/dev/null || return 1
    fi

    # `command flock` bypasses functions and aliases.  util-linux flock is the
    # authoritative lock on Ubuntu; there is no unsafe directory fallback.
    if ! command -v flock >/dev/null 2>&1; then
        _rc_log ERROR "flock unavailable — refusing an unsafe reconnect lock"
        return 1
    fi

    if [ ! -e "$lock" ]; then
        (umask 077; : >>"$lock") 2>/dev/null || return 1
    fi

    _rc_open_lock_fd "$lock" || return 1
    if command flock -n 9 2>/dev/null; then
        RC_RECONNECT_FD=9
        RC_RECONNECT_KIND="flock"
        return 0
    fi
    _rc_close_lock_fd
    return 1
}

# rc_reconnect_release — release only the lock descriptor this process owns.
# The lock file is intentionally never unlinked: another process may be
# waiting on the same inode, and deleting it would break mutual exclusion.
rc_reconnect_release() {
    if [ "${RC_RECONNECT_KIND:-}" = "flock" ]; then
        command flock -u "${RC_RECONNECT_FD:-9}" 2>/dev/null || true
        _rc_close_lock_fd
    fi
    RC_RECONNECT_FD=""
    RC_RECONNECT_KIND=""
    return 0
}

# _rc_reconnect_sequence <mode> <location> — bounded attempts while the lock is
# held by the caller.  Returns 0 only after a real Connected status and, when
# the preventive firewall is enabled, a successful after-reconnect callback.
_rc_reconnect_sequence() {
    local mode="$1" location="$2"
    local start max delay attempt=1 remaining budget attempt_start
    local connect_rc status_timeout

    start=$SECONDS
    max=$(rc_reconnect_max_attempts)

    if ! command -v adguardvpn-cli >/dev/null 2>&1; then
        _rc_log ERROR "adguardvpn-cli not found — cannot reconnect"
        return 1
    fi

    # Firewall-aware runtimes close workload admission before disrupting the
    # tunnel and refresh endpoints/mode/DNS only after Connected.  A missing or
    # failing callback is a fail-closed error, never a silent skip.
    if _rc_firewall_enabled; then
        if ! declare -F fw_runtime_before_reconnect >/dev/null 2>&1; then
            _rc_log ERROR "firewall enabled but fw_runtime_before_reconnect is missing — failing closed"
            return 1
        fi
        if ! fw_runtime_before_reconnect "$mode"; then
            _rc_log ERROR "fw_runtime_before_reconnect failed — failing closed"
            return 1
        fi
    fi

    while [ "$attempt" -le "$max" ]; do
        remaining=$((RC_SEQUENCE_LIMIT - (SECONDS - start)))
        [ "$remaining" -gt "$RC_KILL_AFTER" ] || break

        delay=$(rc_reconnect_backoff_for "$attempt") || {
            _rc_log ERROR "could not compute the reconnect backoff for attempt ${attempt} — failing closed"
            return 1
        }
        [ -n "$delay" ] || {
            _rc_log ERROR "empty reconnect backoff for attempt ${attempt} — failing closed"
            return 1
        }
        # Never start a backoff that cannot finish inside the sequence budget.
        if [ "$delay" -ge "$remaining" ]; then
            _rc_log WARN "reconnect budget exhausted before attempt ${attempt}"
            break
        fi
        _rc_log INFO "Reconnect attempt ${attempt}/${max} in ${delay}s (${mode}, ${location})"
        _rc_sleep "$delay"

        remaining=$((RC_SEQUENCE_LIMIT - (SECONDS - start)))
        [ "$remaining" -gt "$RC_KILL_AFTER" ] || break

        # Leave room for the TERM->KILL grace in every CLI deadline so the
        # whole sequence still fits RC_SEQUENCE_LIMIT.
        budget=$((remaining - RC_KILL_AFTER))
        [ "$budget" -le "$RC_CONNECT_TIMEOUT" ] || budget=$RC_CONNECT_TIMEOUT
        [ "$budget" -ge 1 ] || break

        attempt_start=$SECONDS
        connect_rc=0
        if [ "$attempt" -le "$RC_LOCATION_ATTEMPTS" ]; then
            rc_cli_run "$budget" connect -l "$location" >/dev/null 2>&1 || connect_rc=$?
        else
            # Supported CLI failover selector; never a synthesized location.
            rc_cli_run "$budget" connect --fastest >/dev/null 2>&1 || connect_rc=$?
        fi

        if [ "$connect_rc" -eq 0 ]; then
            remaining=$((RC_SEQUENCE_LIMIT - (SECONDS - start)))
            budget=$((RC_ATTEMPT_LIMIT - (SECONDS - attempt_start)))
            [ "$budget" -le "$RC_STATUS_TIMEOUT" ] || budget=$RC_STATUS_TIMEOUT
            [ "$budget" -le $((remaining - RC_KILL_AFTER)) ] || budget=$((remaining - RC_KILL_AFTER))
            status_timeout=$budget
            if [ "$status_timeout" -ge 1 ] && _rc_vpn_connected "$status_timeout"; then
                if _rc_firewall_enabled; then
                    if ! declare -F fw_runtime_after_reconnect >/dev/null 2>&1; then
                        _rc_log ERROR "firewall enabled but fw_runtime_after_reconnect is missing — failing closed"
                        return 1
                    fi
                    if ! fw_runtime_after_reconnect "$mode"; then
                        _rc_log ERROR "fw_runtime_after_reconnect failed — failing closed"
                        return 1
                    fi
                fi
                _rc_log INFO "Reconnect succeeded on attempt ${attempt}"
                return 0
            fi
        fi

        _rc_log WARN "reconnect attempt ${attempt} did not restore a connected VPN"
        attempt=$((attempt + 1))
    done

    _rc_log ERROR "Reconnect budget exhausted (limit ${max} attempts) — failing closed"
    return 1
}

# rc_reconnect_run <mode> <location> — one bounded reconnect sequence.
# Returns 0 when the VPN is connected again, non-zero when the budget is
# exhausted or the failure is fatal.  Never retries a leak or integrity fault.
# The owner lock is released on every return path; kernel flock also releases
# it if the process dies by signal.
rc_reconnect_run() {
    local mode="${1:-TUN}" location="${2:-${ADGUARD_CONNECTION_LOCATION:-JP}}"
    local rc=1

    rc_reconnect_enabled || {
        _rc_log DEBUG "reconnect disabled"
        return 1
    }

    rc_reconnect_acquire || {
        _rc_log ERROR "another reconnect owner is active — failing closed"
        return 1
    }

    if _rc_reconnect_sequence "$mode" "$location"; then
        rc=0
    fi
    rc_reconnect_release
    return "$rc"
}

RC_RECONNECT_FD=""
RC_RECONNECT_KIND=""

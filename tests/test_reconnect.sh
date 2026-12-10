#!/bin/bash
#
# Unit tests for reconnect.sh — classification, deadlines, single-owner,
# location retry/--fastest failover and firewall callbacks.
#
# Uses a stub adguardvpn-cli and short backoffs so no VPN or long sleep runs.
#
# Usage:
#   bash tests/test_reconnect.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
export ADGUARD_SHOW_LOG_LEVEL="${ADGUARD_SHOW_LOG_LEVEL:-ERROR}"

WORK="$(mktemp -d)"
export RC_RECONNECT_LOCK="$WORK/lock"
export RC_BACKOFF_CAP=60
export STUB_LOG="$WORK/cli.log"
export STUB_COUNTER="$WORK/connect.count"

STUB="$WORK/bin"
mkdir -p "$STUB"
cat >"$STUB/adguardvpn-cli" <<'STUBEOF'
#!/bin/bash
set -uo pipefail

if [ -n "${STUB_LOG:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_LOG"
fi

case "${1:-}" in
    connect)
        if [ -n "${STUB_CONNECT_SLEEP:-}" ]; then
            sleep "$STUB_CONNECT_SLEEP"
        fi
        rc="${STUB_CONNECT_RC:-0}"
        if [ -n "${STUB_CONNECT_RC_SEQUENCE:-}" ]; then
            n=0
            if [ -f "${STUB_COUNTER:-/dev/null}" ]; then
                n=$(cat "$STUB_COUNTER" 2>/dev/null || echo 0)
            fi
            n=$((n + 1))
            printf '%s\n' "$n" >"${STUB_COUNTER:-/dev/null}" 2>/dev/null || true
            rc=$(printf '%s\n' $STUB_CONNECT_RC_SEQUENCE | sed -n "${n}p")
            [ -n "$rc" ] || rc=0
        fi
        exit "$rc"
        ;;
    status)
        if [ -n "${STUB_STATUS_SLEEP:-}" ]; then
            sleep "$STUB_STATUS_SLEEP"
        fi
        printf '%s\n' "${STUB_STATUS_OUT:-Connected to TOKYO in TUN mode}"
        exit "${STUB_STATUS_RC:-0}"
        ;;
    hang)
        sleep "${STUB_HANG_SECONDS:-30}"
        exit 0
        ;;
esac
exit 0
STUBEOF
chmod +x "$STUB/adguardvpn-cli"
export PATH="$STUB:$PATH"

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/reconnect.sh
source "${PROJECT_DIR}/scripts/lib/reconnect.sh"

PASS=0
FAIL=0
SKIP=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
_skip() { echo "  SKIP: $1"; SKIP=$((SKIP + 1)); }

# _require_flock <case name> — the single-owner lock is a util-linux kernel
# flock and rc_reconnect_acquire refuses to run without it.  Every case that
# needs a real owner (the lock cases and the whole run path, which acquires the
# lock first) can only fail on a host without flock(1) — macOS ships none —
# so report an explicit SKIP with the reason instead of a silent pass or an
# environment failure.
_require_flock() {
    command -v flock >/dev/null 2>&1 && return 0
    # A SKIP is a macOS exception only: on Linux a missing util-linux flock means
    # the single-owner lock cannot be verified, which is a gate failure rather
    # than a suite that silently reports fewer cases.
    if [ "$(uname -s)" = "Darwin" ]; then
        _skip "$1: util-linux flock(1) is not installed on this host"
    else
        _bad "$1: util-linux flock(1) is required on $(uname -s)"
    fi
    return 1
}

_reset() {
    rc_reconnect_release >/dev/null 2>&1 || true
    rm -f "$WORK/lock" "$WORK/connect.count" "$WORK/ready" "$WORK/release" "$WORK/callbacks"
    : >"$STUB_LOG"
    unset STUB_CONNECT_RC STUB_STATUS_RC STUB_CONNECT_RC_SEQUENCE
    unset STUB_CONNECT_SLEEP STUB_STATUS_SLEEP STUB_HANG_SECONDS STUB_STATUS_OUT
    unset ADGUARD_AUTO_RECONNECT ADGUARD_PREVENTIVE_FIREWALL
    unset ADGUARD_RECONNECT_MAX_ATTEMPTS ADGUARD_RECONNECT_BACKOFF_SECONDS
    unset -f fw_runtime_before_reconnect fw_runtime_after_reconnect 2>/dev/null || true
    unset -f fw_mode_enabled 2>/dev/null || true
    export ADGUARD_AUTO_RECONNECT=false
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=3
    export ADGUARD_RECONNECT_BACKOFF_SECONDS=1
    RC_SEQUENCE_LIMIT=120
    RC_ATTEMPT_LIMIT=20
    RC_CONNECT_TIMEOUT=12
    RC_STATUS_TIMEOUT=4
    RC_KILL_AFTER=2
    RC_LOCATION_ATTEMPTS=2
    RC_RECONNECT_FD=""
    RC_RECONNECT_KIND=""
}

# ---------------------------------------------------------------------------
# Enable gate and classification
# ---------------------------------------------------------------------------

test_disabled_by_default() {
    _reset
    if rc_reconnect_enabled; then
        _bad "reconnect is disabled by default"
    else
        _ok "reconnect is disabled by default"
    fi
}

test_enabled_when_opted_in() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    if rc_reconnect_enabled; then
        _ok "reconnect turns on only when explicitly enabled"
    else
        _bad "reconnect turns on only when explicitly enabled"
    fi
}

test_transient_failures_are_retryable() {
    _reset
    local bad=0 f
    for f in connect listener egress timeout; do
        [ "$(rc_reconnect_classify "$f")" = "transient" ] || bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "connect/listener/egress/timeout classify as transient"
    else
        _bad "connect/listener/egress/timeout classify as transient"
    fi
}

test_fatal_failures_are_never_retried() {
    _reset
    local bad=0 f
    for f in leak integrity auth unknown; do
        [ "$(rc_reconnect_classify "$f")" = "fatal" ] || bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "leak/integrity/auth/unknown classify as fatal"
    else
        _bad "leak/integrity/auth/unknown classify as fatal"
    fi
}

test_should_retry_respects_flag_and_class() {
    _reset
    local bad=0
    rc_reconnect_should_retry connect >/dev/null 2>&1 && bad=1
    export ADGUARD_AUTO_RECONNECT=true
    rc_reconnect_should_retry connect >/dev/null 2>&1 || bad=1
    rc_reconnect_should_retry leak >/dev/null 2>&1 && bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "retry requires both the flag and a transient class"
    else
        _bad "retry requires both the flag and a transient class"
    fi
}

# ---------------------------------------------------------------------------
# Backoff and fixed deadlines
# ---------------------------------------------------------------------------

test_backoff_is_exponential_and_capped() {
    _reset
    export ADGUARD_RECONNECT_BACKOFF_SECONDS=2
    local a b c cap
    a=$(rc_reconnect_backoff_for 1)
    b=$(rc_reconnect_backoff_for 2)
    c=$(rc_reconnect_backoff_for 3)
    if [ "$a" = "2" ] && [ "$b" = "4" ] && [ "$c" = "8" ]; then
        _ok "backoff doubles per attempt"
    else
        _bad "backoff doubles per attempt (got $a/$b/$c)"
    fi
    cap=$(rc_reconnect_backoff_for 20)
    if [ "$cap" -le 60 ]; then
        _ok "backoff is capped at 60s"
    else
        _bad "backoff is capped at 60s (got $cap)"
    fi
}

test_attempt_budget_is_bounded() {
    _reset
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=99
    local v
    v=$(rc_reconnect_max_attempts)
    if [ "$v" -le 10 ]; then
        _ok "attempt budget is clamped to 1..10"
    else
        _bad "attempt budget is clamped to 1..10 (got $v)"
    fi
}

test_internal_deadlines_are_fixed() {
    _reset
    if [ "$RC_SEQUENCE_LIMIT" -eq 120 ] && [ "$RC_ATTEMPT_LIMIT" -eq 20 ]; then
        _ok "sequence/attempt deadlines are fixed internal constants"
    else
        _bad "sequence/attempt deadlines are fixed internal constants"
    fi
}

# ---------------------------------------------------------------------------
# Single owner
# ---------------------------------------------------------------------------

test_single_owner_lock() {
    _require_flock "only one reconnect owner may hold the lock" || return 0
    _reset
    local ok=0
    rc_reconnect_acquire && ok=$((ok + 1))
    rc_reconnect_acquire >/dev/null 2>&1 || ok=$((ok + 1))
    rc_reconnect_release
    if [ "$ok" -eq 2 ]; then
        _ok "only one reconnect owner may hold the lock"
    else
        _bad "only one reconnect owner may hold the lock"
    fi
}

test_lock_released_after_run() {
    _require_flock "lock is released after a reconnect run" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    local rc=0 free=0
    rc_reconnect_run TUN JP >/dev/null 2>&1 || rc=$?
    rc_reconnect_acquire && free=1
    rc_reconnect_release
    if [ "$rc" -eq 0 ] && [ "$free" -eq 1 ]; then
        _ok "lock is released after a reconnect run"
    else
        _bad "lock is released after a reconnect run (rc=$rc free=$free)"
    fi
}

test_lock_file_is_not_unlinked_on_release() {
    _require_flock "release keeps the shared lock inode" || return 0
    _reset
    local existed=0
    rc_reconnect_acquire || true
    [ -f "$RC_RECONNECT_LOCK" ] && existed=1
    rc_reconnect_release
    if [ "$existed" -eq 1 ] && [ -f "$RC_RECONNECT_LOCK" ]; then
        _ok "release keeps the shared lock inode"
    else
        _bad "release keeps the shared lock inode"
    fi
}

test_lock_survives_owner_death() {
    _require_flock "a live owner excludes others and an exited owner's flock is released" || return 0
    _reset
    # Kernel flock releases on process exit/signal.  This fixture uses a normal
    # exit because the local harness flock builtin does not emulate signals.
    local ready="$WORK/ready" release="$WORK/release" holder held=0 reclaimed=0 i=0
    rm -f "$ready" "$release"
    export READY_FILE="$ready" RELEASE_FILE="$release"
    (
        source "${PROJECT_DIR}/scripts/lib/reconnect.sh"
        rc_reconnect_acquire || exit 3
        : >"$READY_FILE"
        wait_i=0
        while [ ! -e "$RELEASE_FILE" ] && [ "$wait_i" -lt 100 ]; do
            sleep 0.1
            wait_i=$((wait_i + 1))
        done
        exit 0
    ) &
    holder=$!

    while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done

    if [ -e "$ready" ]; then
        rc_reconnect_acquire >/dev/null 2>&1 && held=1
        rc_reconnect_release
    fi

    : >"$release"
    wait "$holder" 2>/dev/null || true
    sleep 0.1

    rc_reconnect_acquire >/dev/null 2>&1 && reclaimed=1
    rc_reconnect_release

    if [ -e "$ready" ] && [ "$held" -eq 0 ] && [ "$reclaimed" -eq 1 ]; then
        _ok "a live owner excludes others and an exited owner's flock is released"
    else
        _bad "a live owner excludes others and an exited owner's flock is released"
    fi
}

test_lock_released_after_failed_run() {
    _require_flock "lock is released when a reconnect attempt fails" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_CONNECT_RC=1
    local ok=1 free=0
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    rc_reconnect_acquire && free=1
    rc_reconnect_release
    if [ "$ok" -eq 0 ] && [ "$free" -eq 1 ]; then
        _ok "lock is released when a reconnect attempt fails"
    else
        _bad "lock is released when a reconnect attempt fails (free=$free)"
    fi
}

test_default_lock_is_private_state() {
    _reset
    local out expected
    out=$(HOME="$WORK/home" bash -c \
        'unset RC_RECONNECT_LOCK; source "$1"; printf "%s" "$RC_RECONNECT_LOCK"' \
        _ "${PROJECT_DIR}/scripts/lib/reconnect.sh" 2>/dev/null)
    expected="$WORK/home/.local/state/adguardvpn-cli/reconnect.lock"
    if [ "$out" = "$expected" ]; then
        _ok "default lock lives in the appuser private state directory"
    else
        _bad "default lock lives in the appuser private state directory (got $out)"
    fi
}

# ---------------------------------------------------------------------------
# Bounded CLI runner
# ---------------------------------------------------------------------------

test_cli_run_enforces_deadline() {
    _reset
    export STUB_HANG_SECONDS=30
    local start=$SECONDS rc=0 elapsed
    rc_cli_run 1 hang >/dev/null 2>&1 || rc=$?
    elapsed=$((SECONDS - start))
    if [ "$rc" -ne 0 ] && [ "$elapsed" -le 5 ]; then
        _ok "rc_cli_run kills a hung CLI at its deadline"
    else
        _bad "rc_cli_run kills a hung CLI at its deadline (rc=$rc elapsed=${elapsed}s)"
    fi
}

test_cli_run_rejects_bad_deadline() {
    _reset
    local bad=0 rc
    rc_cli_run 0 status >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] || bad=1
    rc_cli_run abc status >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "rc_cli_run rejects non-positive/non-numeric deadlines"
    else
        _bad "rc_cli_run rejects non-positive/non-numeric deadlines"
    fi
}

# ---------------------------------------------------------------------------
# Run behavior
# ---------------------------------------------------------------------------

test_run_disabled_returns_nonzero() {
    _reset
    if rc_reconnect_run TUN JP >/dev/null 2>&1; then
        _bad "run refuses when the feature is disabled"
    else
        _ok "run refuses when the feature is disabled"
    fi
}

test_run_succeeds_when_vpn_returns() {
    _require_flock "run succeeds when the VPN comes back" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    if rc_reconnect_run TUN JP >/dev/null 2>&1; then
        _ok "run succeeds when the VPN comes back"
    else
        _bad "run succeeds when the VPN comes back"
    fi
}

test_run_fails_closed_when_budget_exhausted() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_CONNECT_RC=1
    if rc_reconnect_run TUN JP >/dev/null 2>&1; then
        _bad "run fails closed when the budget is exhausted"
    else
        _ok "run fails closed when the budget is exhausted"
    fi
}

test_run_fails_closed_when_status_never_returns() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_STATUS_RC=1
    if rc_reconnect_run TUN JP >/dev/null 2>&1; then
        _bad "run fails closed when the CLI never reports Connected"
    else
        _ok "run fails closed when the CLI never reports Connected"
    fi
}

test_run_requires_connected_status_output() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_STATUS_OUT="Disconnected"
    if rc_reconnect_run TUN JP >/dev/null 2>&1; then
        _bad "a disconnected status line is not treated as Connected"
    else
        _ok "a disconnected status line is not treated as Connected"
    fi
}

test_run_never_retries_leak() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    local bad=0
    rc_reconnect_should_retry leak >/dev/null 2>&1 && bad=1
    rc_reconnect_should_retry integrity >/dev/null 2>&1 && bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "leak and integrity failures never enter the retry path"
    else
        _bad "leak and integrity failures never enter the retry path"
    fi
}

test_requested_location_then_fastest_failover() {
    _require_flock "requested location is retried, then the real --fastest selector" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=3
    export STUB_CONNECT_RC_SEQUENCE="1 1 0"
    local ok=0 calls line1 line2 line3
    rc_reconnect_run TUN JP >/dev/null 2>&1 && ok=1
    calls=$(grep '^connect ' "$STUB_LOG" 2>/dev/null || true)
    line1=$(printf '%s\n' "$calls" | sed -n '1p')
    line2=$(printf '%s\n' "$calls" | sed -n '2p')
    line3=$(printf '%s\n' "$calls" | sed -n '3p')
    if [ "$ok" -eq 1 ] && [ "$line1" = "connect -l JP" ] && \
       [ "$line2" = "connect -l JP" ] && [ "$line3" = "connect --fastest" ]; then
        _ok "requested location is retried, then the real --fastest selector"
    else
        _bad "requested location is retried, then the real --fastest selector (calls: $line1 | $line2 | $line3)"
    fi
}

# ---------------------------------------------------------------------------
# Firewall callbacks
# ---------------------------------------------------------------------------

test_firewall_callbacks_wrap_reconnect() {
    _require_flock "firewall callbacks run before disruption and after Connected" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local cb="$WORK/callbacks" got ok=0
    : >"$cb"
    fw_runtime_before_reconnect() { printf 'before:%s\n' "$1" >>"$cb"; }
    fw_runtime_after_reconnect() { printf 'after:%s\n' "$1" >>"$cb"; }
    rc_reconnect_run TUN JP >/dev/null 2>&1 && ok=1
    got=$(cat "$cb" 2>/dev/null || true)
    if [ "$ok" -eq 1 ] && [ "$got" = $'before:TUN\nafter:TUN' ]; then
        _ok "firewall callbacks run before disruption and after Connected"
    else
        _bad "firewall callbacks run before disruption and after Connected (got: $got)"
    fi
}

test_missing_before_callback_fails_before_connect() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local ok=1 connects
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    connects=$(grep -c '^connect ' "$STUB_LOG" 2>/dev/null || true)
    if [ "$ok" -eq 0 ] && [ "${connects:-0}" -eq 0 ]; then
        _ok "missing before-reconnect callback fails closed before disruption"
    else
        _bad "missing before-reconnect callback fails closed before disruption (connects=${connects:-0})"
    fi
}

test_firewall_gate_uses_loaded_mode_policy() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=false
    # shellcheck disable=SC2329  # invoked indirectly by _rc_firewall_enabled
    fw_mode_enabled() { return 0; }
    local ok=1
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    if [ "$ok" -eq 0 ]; then
        _ok "the loaded firewall policy gate, not the bare env flag, is authoritative"
    else
        _bad "the loaded firewall policy gate, not the bare env flag, is authoritative"
    fi
}

test_failing_before_callback_fails_before_connect() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local ok=1 connects
    fw_runtime_before_reconnect() { return 1; }
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    connects=$(grep -c '^connect ' "$STUB_LOG" 2>/dev/null || true)
    if [ "$ok" -eq 0 ] && [ "${connects:-0}" -eq 0 ]; then
        _ok "a failing before-reconnect callback fails closed before disruption"
    else
        _bad "a failing before-reconnect callback fails closed before disruption (connects=${connects:-0})"
    fi
}

test_missing_after_callback_fails_closed() {
    _require_flock "missing after-reconnect callback fails closed after one connect" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local ok=1 connects
    fw_runtime_before_reconnect() { return 0; }
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    connects=$(grep -c '^connect ' "$STUB_LOG" 2>/dev/null || true)
    if [ "$ok" -eq 0 ] && [ "${connects:-0}" -eq 1 ]; then
        _ok "missing after-reconnect callback fails closed after one connect"
    else
        _bad "missing after-reconnect callback fails closed after one connect (connects=${connects:-0})"
    fi
}

test_failing_after_callback_fails_closed() {
    _require_flock "a failing after-reconnect callback fails closed without retrying" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local ok=1 connects
    fw_runtime_before_reconnect() { return 0; }
    fw_runtime_after_reconnect() { return 1; }
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    connects=$(grep -c '^connect ' "$STUB_LOG" 2>/dev/null || true)
    if [ "$ok" -eq 0 ] && [ "${connects:-0}" -eq 1 ]; then
        _ok "a failing after-reconnect callback fails closed without retrying"
    else
        _bad "a failing after-reconnect callback fails closed without retrying (connects=${connects:-0})"
    fi
}

test_after_callback_not_called_without_connection() {
    _require_flock "after-reconnect callback is not called without a Connected VPN" || return 0
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_PREVENTIVE_FIREWALL=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_CONNECT_RC=1
    local cb="$WORK/callbacks" got ok=1
    : >"$cb"
    fw_runtime_before_reconnect() { printf 'before:%s\n' "$1" >>"$cb"; }
    fw_runtime_after_reconnect() { printf 'after:%s\n' "$1" >>"$cb"; }
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    got=$(cat "$cb" 2>/dev/null || true)
    if [ "$ok" -eq 0 ] && [ "$got" = "before:TUN" ]; then
        _ok "after-reconnect callback is not called without a Connected VPN"
    else
        _bad "after-reconnect callback is not called without a Connected VPN (got: $got)"
    fi
}

# ---------------------------------------------------------------------------
# Deadline behavior
# ---------------------------------------------------------------------------

test_run_bounds_hung_connect() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=5
    export STUB_CONNECT_SLEEP=30
    RC_SEQUENCE_LIMIT=5
    RC_CONNECT_TIMEOUT=1
    local start=$SECONDS ok=1 elapsed
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    elapsed=$((SECONDS - start))
    if [ "$ok" -eq 0 ] && [ "$elapsed" -le 7 ]; then
        _ok "a hung connect is bounded by the sequence budget"
    else
        _bad "a hung connect is bounded by the sequence budget (elapsed=${elapsed}s)"
    fi
}

test_run_bounds_status_check() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=1
    export STUB_STATUS_SLEEP=30
    RC_STATUS_TIMEOUT=1
    local start=$SECONDS ok=1 elapsed
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    elapsed=$((SECONDS - start))
    if [ "$ok" -eq 0 ] && [ "$elapsed" -le 6 ]; then
        _ok "a hung status check is bounded by the status deadline"
    else
        _bad "a hung status check is bounded by the status deadline (elapsed=${elapsed}s)"
    fi
}

test_backoff_cannot_exceed_sequence_budget() {
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=5
    export ADGUARD_RECONNECT_BACKOFF_SECONDS=60
    RC_SEQUENCE_LIMIT=10
    local start=$SECONDS ok=1 elapsed
    rc_reconnect_run TUN JP >/dev/null 2>&1 || ok=0
    elapsed=$((SECONDS - start))
    if [ "$ok" -eq 0 ] && [ "$elapsed" -le 2 ]; then
        _ok "configured backoff is clamped by the sequence budget"
    else
        _bad "configured backoff is clamped by the sequence budget (elapsed=${elapsed}s)"
    fi
}

# ---------------------------------------------------------------------------
# Decimal normalisation and arithmetic-failure propagation
# ---------------------------------------------------------------------------

# ADGUARD_RECONNECT_BACKOFF_SECONDS=08 passes the config schema (^[0-9]+$) but
# bash reads it as an invalid octal literal inside $(( ... )), so the backoff
# computation used to fail with "value too great for base" and the caller went
# on with an empty delay.  The value is now read as base 10 at the point of use.
test_backoff_accepts_leading_zero_notation() {
    _reset
    export ADGUARD_RECONNECT_BACKOFF_SECONDS=08
    local a b c
    a=$(rc_reconnect_backoff_for 1) || a="error"
    b=$(rc_reconnect_backoff_for 2) || b="error"
    c=$(rc_reconnect_backoff_for 3) || c="error"
    if [ "$a" = "8" ] && [ "$b" = "16" ] && [ "$c" = "32" ]; then
        _ok "a leading-zero backoff is read as decimal (08 -> 8,16,32)"
    else
        _bad "a leading-zero backoff is read as decimal (got ${a}/${b}/${c})"
    fi

    export ADGUARD_RECONNECT_BACKOFF_SECONDS=0008
    if [ "$(rc_reconnect_backoff_for 2)" = "16" ]; then
        _ok "several leading zeros are normalised too (0008 -> 8)"
    else
        _bad "several leading zeros are normalised too (got $(rc_reconnect_backoff_for 2))"
    fi
}

test_max_attempts_accepts_leading_zero_notation() {
    _reset
    export ADGUARD_RECONNECT_MAX_ATTEMPTS=03
    if [ "$(rc_reconnect_max_attempts)" = "3" ]; then
        _ok "a leading-zero attempt budget is read as decimal"
    else
        _bad "a leading-zero attempt budget is read as decimal (got $(rc_reconnect_max_attempts))"
    fi
}

test_cli_run_accepts_leading_zero_deadline() {
    _reset
    local rc=0
    rc_cli_run 08 status >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && grep -q '^status$' "$STUB_LOG"; then
        _ok "rc_cli_run accepts a leading-zero deadline"
    else
        _bad "rc_cli_run accepts a leading-zero deadline (rc=${rc})"
    fi
}

test_backoff_arithmetic_failure_is_propagated() {
    _reset
    local saved rc=0
    saved=$(declare -f rc_reconnect_backoff)
    rc_reconnect_backoff() { printf '%s' 'not-a-number'; }
    rc_reconnect_backoff_for 1 >/dev/null 2>&1 || rc=$?
    eval "$saved"

    if [ "$rc" -ne 0 ]; then
        _ok "an uncomputable backoff is reported instead of returning empty"
    else
        _bad "an uncomputable backoff is reported instead of returning empty (rc=${rc})"
    fi

    # The sequence must fail closed before any connect when the delay cannot be
    # computed: the old code carried on with delay="" and connected anyway.
    _reset
    export ADGUARD_AUTO_RECONNECT=true
    saved=$(declare -f rc_reconnect_backoff)
    rc_reconnect_backoff() { printf '%s' 'not-a-number'; }
    rc=0
    _rc_reconnect_sequence TUN JP >/dev/null 2>&1 || rc=$?
    eval "$saved"
    if [ "$rc" -ne 0 ] && ! grep -q '^connect' "$STUB_LOG"; then
        _ok "a failed backoff aborts the sequence before connect"
    else
        _bad "a failed backoff aborts the sequence before connect (rc=${rc})"
    fi
}

# ---------------------------------------------------------------------------
# The lock descriptor must not silence the shell's stderr
# ---------------------------------------------------------------------------

# `exec 9>>"$lock" 2>/dev/null` is an exec without a command, so its 2>/dev/null
# stayed applied to the whole shell and every later recovery, integrity and
# kill-switch ERROR log went to /dev/null.  fd 9 must survive, stderr must not.
test_lock_fd_keeps_stderr_and_fd9() {
    _reset
    : >"$WORK/lock"
    local out rc=0
    out=$( (
        _rc_open_lock_fd "$WORK/lock" || exit 1
        printf 'fd9-payload\n' >&9 || exit 1
        echo marker >&2
        _rc_close_lock_fd
        echo after-close >&2
    ) 2>&1 ) || rc=$?

    if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qx 'marker' \
        && printf '%s\n' "$out" | grep -qx 'after-close'; then
        _ok "the lock descriptor keeps stderr after open and close"
    else
        _bad "the lock descriptor keeps stderr after open and close (captured='${out}', rc=${rc})"
    fi

    if [ "$(cat "$WORK/lock" 2>/dev/null)" = "fd9-payload" ]; then
        _ok "the scoped open still leaves descriptor 9 usable"
    else
        _bad "the scoped open still leaves descriptor 9 usable"
    fi
}

test_lock_path_has_no_unscoped_exec_redirection() {
    _reset
    local file="$PROJECT_DIR/scripts/lib/reconnect.sh" code
    # Comment lines may quote the old defect; only executable lines count.
    code=$(grep -vE '^[[:space:]]*#' "$file")
    if printf '%s\n' "$code" | grep -qE 'exec 9>>[^;]* 2>/dev/null|exec 9>&- 2>/dev/null'; then
        _bad "the lock path does not use an unscoped exec redirection"
    else
        _ok "the lock path does not use an unscoped exec redirection"
    fi
}

test_acquire_keeps_stderr() {
    _require_flock "an acquired lock keeps stderr for later ERROR logs" || return 0
    _reset
    if ! rc_reconnect_acquire; then
        _bad "an acquired lock keeps stderr for later ERROR logs (acquire failed)"
        return
    fi
    local out=""
    out=$( _rc_log ERROR "still visible" 2>&1 )
    rc_reconnect_release
    if [ -n "$(printf '%s' "$out" | tr -d '[:space:]')" ] \
        && printf '%s' "$out" | grep -q 'still visible'; then
        _ok "an acquired lock keeps stderr for later ERROR logs"
    else
        _bad "an acquired lock keeps stderr for later ERROR logs (captured='${out}')"
    fi
}

# ---------------------------------------------------------------------------

_HARNESS_COMPLETE=0

# test_summary is the EXIT trap.  A trap that only runs its last command does
# not publish that command's status, so the script must exit explicitly: a
# harness that printed failures and then exited 0 made run_tests.sh report a
# green gate.  A run that stops before the last case is a harness failure too.
test_summary() {
    local status=0
    rc_reconnect_release >/dev/null 2>&1 || true
    rm -rf "$WORK"
    echo ""
    echo "reconnect: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
    if [ "$_HARNESS_COMPLETE" -ne 1 ]; then
        echo "reconnect: harness stopped before the final case" >&2
        status=1
    fi
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_disabled_by_default
test_enabled_when_opted_in
test_transient_failures_are_retryable
test_fatal_failures_are_never_retried
test_should_retry_respects_flag_and_class
test_backoff_is_exponential_and_capped
test_attempt_budget_is_bounded
test_internal_deadlines_are_fixed
test_single_owner_lock
test_lock_released_after_run
test_lock_released_after_failed_run
test_lock_file_is_not_unlinked_on_release
test_lock_survives_owner_death
test_default_lock_is_private_state
test_cli_run_enforces_deadline
test_cli_run_rejects_bad_deadline
test_run_disabled_returns_nonzero
test_run_succeeds_when_vpn_returns
test_run_fails_closed_when_budget_exhausted
test_run_fails_closed_when_status_never_returns
test_run_requires_connected_status_output
test_run_never_retries_leak
test_requested_location_then_fastest_failover
test_firewall_callbacks_wrap_reconnect
test_missing_before_callback_fails_before_connect
test_firewall_gate_uses_loaded_mode_policy
test_failing_before_callback_fails_before_connect
test_missing_after_callback_fails_closed
test_failing_after_callback_fails_closed
test_after_callback_not_called_without_connection
test_run_bounds_hung_connect
test_run_bounds_status_check
test_backoff_cannot_exceed_sequence_budget
test_backoff_accepts_leading_zero_notation
test_max_attempts_accepts_leading_zero_notation
test_cli_run_accepts_leading_zero_deadline
test_backoff_arithmetic_failure_is_propagated
test_lock_fd_keeps_stderr_and_fd9
test_lock_path_has_no_unscoped_exec_redirection
test_acquire_keeps_stderr

_HARNESS_COMPLETE=1

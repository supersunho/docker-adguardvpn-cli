#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0

assert_equals() {
    local label="$1"
    local expected="$2"
    local actual="$3"

    if [ "$expected" = "$actual" ]; then
        echo "  PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${label}"
        echo "    expected: ${expected}"
        echo "    actual:   ${actual}"
        FAIL=$((FAIL + 1))
    fi
}

test_auth_failures_reset_data_on_threshold() {
    local test_dir
    test_dir=$(mktemp -d)
    local data_dir="${test_dir}/data"
    mkdir -p "$data_dir"
    printf '%s\n' 'session' > "${data_dir}/session.json"
    printf '%s\n' 'CLI configuration fixture' > "${data_dir}/adguardvpn-cli.conf"
    printf '%s\n' '192.0.2.53' > "${data_dir}/firewall-dns.upstream"
    printf '%s\n' '192.168.1.0/24' > "${data_dir}/firewall-lan.allow"
    printf '%s\n' 'curl' > "${data_dir}/ip_method.txt"
    printf '%s\n' 'custom setting' > "${data_dir}/custom.conf"

    export DATA_DIR="$data_dir"
    export AUTH_FAILURE_FILE="${data_dir}/.auth-failures"
    export ADGUARD_AUTH_RESET_AFTER_FAILURES=3
    export ADGUARD_SHOW_LOG=false

    source "${PROJECT_DIR}/scripts/lib/logging.sh"
    # shellcheck disable=SC1090
    source <(sed -n '/^_clear_cli_auth_config() {/,/^}/p; /^_reset_auth_data() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")
    # shellcheck disable=SC1090
    source <(sed -n '/^_record_auth_failure() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")

    _record_auth_failure
    assert_equals "first authentication failure is recorded" "1" "$(cat "$AUTH_FAILURE_FILE")"
    _record_auth_failure
    assert_equals "second authentication failure is recorded" "2" "$(cat "$AUTH_FAILURE_FILE")"
    _record_auth_failure

    assert_equals "threshold removes CLI session" "absent" "$([[ -e $DATA_DIR/session.json ]] && echo present || echo absent)"
    assert_equals "threshold removes CLI auth configuration" "absent" "$([[ -e $DATA_DIR/adguardvpn-cli.conf ]] && echo present || echo absent)"
    assert_equals "threshold clears the failure counter" "absent" "$([[ -e $AUTH_FAILURE_FILE ]] && echo present || echo absent)"
    assert_equals "DNS upstream survives reset" '192.0.2.53' "$(cat "$DATA_DIR/firewall-dns.upstream" 2>/dev/null || true)"
    assert_equals "LAN allowlist survives reset" '192.168.1.0/24' "$(cat "$DATA_DIR/firewall-lan.allow" 2>/dev/null || true)"
    assert_equals "IP detection setting survives reset" curl "$(cat "$DATA_DIR/ip_method.txt" 2>/dev/null || true)"
    assert_equals "other persisted settings survive reset" 'custom setting' "$(cat "$DATA_DIR/custom.conf" 2>/dev/null || true)"

    rm -rf "$test_dir"
}

test_oauth_retry_keeps_settings_and_counter() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    if (
        DATA_DIR="$test_dir"; AUTH_FAILURE_FILE="$DATA_DIR/.auth-failures"
        ADGUARD_AUTH_TIMEOUT=20; OAUTH_ATTEMPT_WINDOW=10; OAUTH_MAX_ATTEMPTS=3
        ADGUARD_AUTH_RESET_AFTER_FAILURES=3; ADGUARD_PERSISTENT_IDENTITY=false
        mkdir "$DATA_DIR/identity"
        printf '1\n' > "$AUTH_FAILURE_FILE"
        touch "$DATA_DIR/adguardvpn-cli.conf" "$DATA_DIR/session.json" \
            "$DATA_DIR/firewall-dns.upstream" "$DATA_DIR/identity/mac"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_auth_failures() {/,/^_oauth_login_banner() {/p' "$PROJECT_DIR/scripts/init.sh" | sed '$d')
        # shellcheck disable=SC1090
        source <(sed -n '/^_oauth_login() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_banner() { :; }
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_attempt() {
            if [ ! -f "$DATA_DIR/attempt" ]; then
                printf '1\n' > "$DATA_DIR/attempt"
                return 3
            fi
            if [ "$(cat "$DATA_DIR/attempt")" = 1 ]; then
                [ -f "$DATA_DIR/adguardvpn-cli.conf" ] || return 99
                printf '2\n' > "$DATA_DIR/attempt"
                return 2
            fi
            [[ ! -e $DATA_DIR/adguardvpn-cli.conf && -f $DATA_DIR/session.json &&
                -f $DATA_DIR/firewall-dns.upstream && -f $DATA_DIR/identity/mac &&
                $(cat "$AUTH_FAILURE_FILE") == 1 ]] || return 99
            touch "$DATA_DIR/retry-verified"
            return 2
        }
        if _oauth_login; then exit 99; fi
        # Device-code retries clear the cached code only; they no longer
        # advance the session-reset counter, so the seeded 1 must not move.
        [[ -f $DATA_DIR/retry-verified && $(cat "$AUTH_FAILURE_FILE" 2>/dev/null) == 1 ]]
    ); then :; else rc=$?; fi
    assert_equals "device-code retry clears only the cached code and keeps the counter" 0 "$rc"
    rm -rf "$test_dir"
}

test_oauth_retry_stops_if_code_cleanup_fails() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    if (
        DATA_DIR="$test_dir"; AUTH_FAILURE_FILE="$DATA_DIR/.auth-failures"
        ADGUARD_AUTH_TIMEOUT=20; OAUTH_ATTEMPT_WINDOW=10; OAUTH_MAX_ATTEMPTS=2
        ADGUARD_AUTH_RESET_AFTER_FAILURES=1
        mkdir "$DATA_DIR/adguardvpn-cli.conf"
        printf 'session\n' > "$DATA_DIR/session.json"
        touch "$DATA_DIR/firewall-lan.allow"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_auth_failures() {/,/^_oauth_login_banner() {/p' "$PROJECT_DIR/scripts/init.sh" | sed '$d')
        # shellcheck disable=SC1090
        source <(sed -n '/^_oauth_login() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_banner() { :; }
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_attempt() { printf 'attempt\n' >> "$DATA_DIR/attempts"; return 2; }
        if _oauth_login; then exit 99; fi
        # A local cleanup failure is not an authentication denial: the retry
        # stops, the session survives and the reset counter is not touched.
        [[ $(cat "$DATA_DIR/attempts") == attempt && ! -e $AUTH_FAILURE_FILE &&
            -f $DATA_DIR/session.json && -f $DATA_DIR/firewall-lan.allow ]]
    ); then :; else rc=$?; fi
    assert_equals "failed code cleanup stops retry without counting an auth failure" 0 "$rc"
    rm -rf "$test_dir"
}

test_auth_detection_does_not_use_runtime_pid_file() {
    if grep -q 'vpn\.pid' "${PROJECT_DIR}/scripts/init.sh"; then
        echo "  FAIL: authentication detection still uses the VPN runtime PID file"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: authentication detection does not use the VPN runtime PID file"
        PASS=$((PASS + 1))
    fi
}

test_init_does_not_clear_socks_auth_before_configuration() {
    if grep -q 'config clear-socks-auth' "${PROJECT_DIR}/scripts/init.sh"; then
        echo "  FAIL: init.sh clears SOCKS authentication before the safe setup helper"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: init.sh delegates SOCKS authentication setup to the helper"
        PASS=$((PASS + 1))
    fi
}

# =============================================================================
# Persistent identity preservation during auth reset (option C)
# =============================================================================

test_persistent_identity_preserved_on_optin_reset() {
    local test_dir
    test_dir=$(mktemp -d)
    local data_dir="${test_dir}/data"
    mkdir -p "${data_dir}/identity"
    printf '%s\n' '02:34:56:78:9a:bc' > "${data_dir}/identity/mac"
    chmod 600 "${data_dir}/identity/mac"
    chmod 700 "${data_dir}/identity"
    printf '%s\n' 'session' > "${data_dir}/session.json"

    DATA_DIR="$data_dir" \
    ADGUARD_SHOW_LOG=false \
    ADGUARD_PERSISTENT_IDENTITY=true \
    bash -c "
        source '${PROJECT_DIR}/scripts/lib/logging.sh'
        AUTH_FAILURE_FILE=\"\$DATA_DIR/.auth-failures\"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_cli_auth_config() {/,/^}/p; /^_reset_auth_data() {/,/^}/p' '${PROJECT_DIR}/scripts/init.sh')
        _reset_auth_data
    "
    local rc=$?

    if [ "$rc" -ne 0 ]; then
        echo "  FAIL: opt-in reset returned non-zero ($rc)"
        FAIL=$((FAIL + 1))
        rm -rf "$test_dir"
        return
    fi

    if [ -f "${data_dir}/identity/mac" ] && \
       [ "$(cat "${data_dir}/identity/mac")" = "02:34:56:78:9a:bc" ] && \
       [ ! -e "${data_dir}/session.json" ]; then
        echo "  PASS: opt-in reset preserves identity/mac and removes session"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: opt-in reset did not preserve identity or removed it incorrectly"
        echo "    identity/mac present: $([ -f "${data_dir}/identity/mac" ] && echo yes || echo no)"
        echo "    identity/mac content: $(cat "${data_dir}/identity/mac" 2>/dev/null || echo missing)"
        echo "    session.json present: $([ -e "${data_dir}/session.json" ] && echo yes || echo no)"
        FAIL=$((FAIL + 1))
    fi

    rm -rf "$test_dir"
    unset DATA_DIR ADGUARD_PERSISTENT_IDENTITY
}

test_persistent_identity_removed_on_optout_reset() {
    local test_dir
    test_dir=$(mktemp -d)
    local data_dir="${test_dir}/data"
    mkdir -p "${data_dir}/identity"
    printf '%s\n' '02:34:56:78:9a:bc' > "${data_dir}/identity/mac"
    chmod 600 "${data_dir}/identity/mac"
    chmod 700 "${data_dir}/identity"

    DATA_DIR="$data_dir" \
    ADGUARD_SHOW_LOG=false \
    ADGUARD_PERSISTENT_IDENTITY=false \
    bash -c "
        source '${PROJECT_DIR}/scripts/lib/logging.sh'
        AUTH_FAILURE_FILE=\"\$DATA_DIR/.auth-failures\"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_cli_auth_config() {/,/^}/p; /^_reset_auth_data() {/,/^}/p' '${PROJECT_DIR}/scripts/init.sh')
        _reset_auth_data
    "
    local rc=$?

    if [ "$rc" -ne 0 ]; then
        echo "  FAIL: opt-out reset returned non-zero ($rc)"
        FAIL=$((FAIL + 1))
        rm -rf "$test_dir"
        return
    fi

    if [ ! -e "${data_dir}/identity" ] && [ ! -e "${data_dir}/identity/mac" ]; then
        echo "  PASS: opt-out reset removes identity subtree (legacy behavior)"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: opt-out reset kept identity subtree (expected removal)"
        FAIL=$((FAIL + 1))
    fi

    rm -rf "$test_dir"
    unset DATA_DIR ADGUARD_PERSISTENT_IDENTITY
}

test_init_references_persistent_identity_in_reset_log() {
    # The opt-in branch must log the explicit "preserved" message so operators
    # do not mistakenly assume the MAC was rotated.
    if grep -q 'persistent identity preserved' "${PROJECT_DIR}/scripts/init.sh"; then
        echo "  PASS: init.sh _reset_auth_data logs the preserved-identity message"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: init.sh _reset_auth_data missing preserved-identity log line"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Explicit denial vs transient authentication failures (auth-reset safety)
#
# The reset deletes the saved session and the CLI configuration. Only an
# explicit authentication denial may advance ADGUARD_AUTH_RESET_AFTER_FAILURES.
# A network failure, a local timeout or a device code that was never approved
# only drives retry/reissue and must leave a valid session untouched.
# =============================================================================

# Write a mock adguardvpn-cli that prints a device code, optionally prints an
# extra line, waits, then exits.
_make_login_stub() {
    local bin_dir="$1" delay="$2" exit_code="$3" extra="${4:-}"
    local extra_line=""
    if [ -n "$extra" ]; then
        extra_line="printf '%s\\n' '${extra}'"
    fi

    cat > "${bin_dir}/adguardvpn-cli" << STUB
#!/bin/bash
case "\${1:-}" in
    login)
        printf '%s\n' 'You need to authorize in your browser.'
        printf '%s\n' 'The following link will be available for 1799 seconds: https://auth.adguard.io/device_code?user_code=TEST-CODE'
        ${extra_line}
        sleep ${delay}
        exit ${exit_code}
        ;;
    *) exit 0 ;;
esac
STUB
    chmod +x "${bin_dir}/adguardvpn-cli"
}

test_transient_oauth_failures_preserve_session() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    mkdir -p "${test_dir}/bin"
    # Keep the retry backoff fast without touching production code.
    printf '%s\n' '#!/bin/bash' 'exit 0' > "${test_dir}/bin/sleep"
    chmod +x "${test_dir}/bin/sleep"

    if (
        # shellcheck disable=SC2030,SC2031  # intentional subshell-local PATH
        PATH="${test_dir}/bin:${PATH}"
        DATA_DIR="$test_dir"; AUTH_FAILURE_FILE="$DATA_DIR/.auth-failures"
        ADGUARD_AUTH_TIMEOUT=10; OAUTH_ATTEMPT_WINDOW=5; OAUTH_MAX_ATTEMPTS=2
        ADGUARD_AUTH_RESET_AFTER_FAILURES=1; ADGUARD_PERSISTENT_IDENTITY=false
        mkdir -p "$DATA_DIR"
        printf 'session\n' > "$DATA_DIR/session.json"
        printf 'cli config\n' > "$DATA_DIR/adguardvpn-cli.conf"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_auth_failures() {/,/^_oauth_login_banner() {/p' "$PROJECT_DIR/scripts/init.sh" | sed '$d')
        # shellcheck disable=SC1090
        source <(sed -n '/^_oauth_login() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_banner() { :; }
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_attempt() { return 3; }
        if _oauth_login; then exit 99; fi
        [[ -f $DATA_DIR/session.json && -f $DATA_DIR/adguardvpn-cli.conf &&
            ! -e $AUTH_FAILURE_FILE ]]
    ); then :; else rc=$?; fi

    assert_equals "transient CLI/network failures do not reset a valid session" 0 "$rc"
    rm -rf "$test_dir"
}

test_explicit_auth_denial_is_counted() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    mkdir -p "${test_dir}/bin"
    printf '%s\n' '#!/bin/bash' 'exit 0' > "${test_dir}/bin/sleep"
    chmod +x "${test_dir}/bin/sleep"

    if (
        # shellcheck disable=SC2030,SC2031  # intentional subshell-local PATH
        PATH="${test_dir}/bin:${PATH}"
        DATA_DIR="$test_dir"; AUTH_FAILURE_FILE="$DATA_DIR/.auth-failures"
        ADGUARD_AUTH_TIMEOUT=10; OAUTH_ATTEMPT_WINDOW=5; OAUTH_MAX_ATTEMPTS=1
        ADGUARD_AUTH_RESET_AFTER_FAILURES=1; ADGUARD_PERSISTENT_IDENTITY=false
        mkdir -p "$DATA_DIR"
        printf 'session\n' > "$DATA_DIR/session.json"
        printf 'cli config\n' > "$DATA_DIR/adguardvpn-cli.conf"
        # shellcheck disable=SC1090
        source <(sed -n '/^_clear_auth_failures() {/,/^_oauth_login_banner() {/p' "$PROJECT_DIR/scripts/init.sh" | sed '$d')
        # shellcheck disable=SC1090
        source <(sed -n '/^_oauth_login() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_banner() { :; }
        # An explicit denial counts even though the attempt reports it
        # through return code 3 (no device code was issued).
        # shellcheck disable=SC2329  # Called by the sourced login loop.
        _oauth_login_attempt() { OAUTH_ATTEMPT_AUTH_DENIED=true; return 3; }
        if _oauth_login; then exit 99; fi
        [[ ! -e $DATA_DIR/session.json && ! -e $DATA_DIR/adguardvpn-cli.conf &&
            ! -e $AUTH_FAILURE_FILE ]]
    ); then :; else rc=$?; fi

    assert_equals "explicit authentication errors still advance the reset counter" 0 "$rc"
    rm -rf "$test_dir"
}

test_login_output_auth_error_classification() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    cat > "${test_dir}/runner.sh" << RUNNER
#!/bin/bash
set -uo pipefail
source <(sed -n '/^_login_output_reports_transient_error() {/,/^}/p; /^_login_output_reports_auth_error() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")
_login_output_reports_auth_error 'Error: authentication failed (401)' || exit 1
_login_output_reports_auth_error 'Invalid credentials' || exit 2
_login_output_reports_auth_error 'dial tcp: network is unreachable' && exit 3
_login_output_reports_auth_error '' && exit 4
_login_output_reports_auth_error 'network error: authentication error while contacting the server' && exit 5
_login_output_reports_auth_error 'authentication failed: connection reset by peer' && exit 6
_login_output_reports_auth_error 'authentication failed' || exit 7
exit 0
RUNNER
    chmod +x "${test_dir}/runner.sh"
    if bash "${test_dir}/runner.sh" >/dev/null 2>&1; then :; else rc=$?; fi
    rm -rf "$test_dir"

    assert_equals "explicit auth errors are classified, network errors are not" 0 "$rc"
}

test_login_attempt_does_not_sleep_past_budget() {
    local test_dir rc=0 output
    test_dir=$(mktemp -d)
    mkdir -p "${test_dir}/bin"
    # The CLI prints a device code and hangs; the attempt budget is 1s.
    _make_login_stub "${test_dir}/bin" 30 1

    cat > "${test_dir}/runner.sh" << RUNNER
#!/bin/bash
set -uo pipefail
export PATH="${test_dir}/bin:\${PATH}"
export ADGUARD_SHOW_LOG=false
source "${PROJECT_DIR}/scripts/lib/logging.sh"
source <(sed -n '/^_login_output_reports_transient_error() {/,/^}/p; /^_login_output_reports_auth_error() {/,/^}/p; /^_oauth_login_attempt() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")
_clear_auth_failures() { :; }
start=\$SECONDS
_oauth_login_attempt 1
rc=\$?
printf 'RC=%s\n' "\$rc"
printf 'ELAPSED=%s\n' "\$((SECONDS - start))"
printf 'DENIED=%s\n' "\${OAUTH_ATTEMPT_AUTH_DENIED:-unset}"
RUNNER
    chmod +x "${test_dir}/runner.sh"
    if output=$(bash "${test_dir}/runner.sh" 2>&1); then :; else rc=$?; fi

    local elapsed
    elapsed=$(printf '%s\n' "$output" | sed -n 's/^ELAPSED=\([0-9]*\)$/\1/p')
    if [ "$rc" -eq 0 ] && printf '%s\n' "$output" | grep -q '^RC=2$' && \
       printf '%s\n' "$output" | grep -q '^DENIED=false$' && \
       [ -n "$elapsed" ] && [ "$elapsed" -lt 5 ]; then
        echo "  PASS: login attempt stops at its budget (elapsed=${elapsed}s, rc=2)"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: login attempt overran its budget or lost the device-code result"
        echo "   Output: ${output}"
        FAIL=$((FAIL + 1))
    fi
    rm -rf "$test_dir"
}

test_login_success_during_final_wait_is_not_timeout() {
    local test_dir rc=0 output
    test_dir=$(mktemp -d)
    mkdir -p "${test_dir}/bin"
    # Approval at 2s of a 4s budget: the whole-second clock may end an attempt up
    # to 1s early.  Exit 0 after the limit is reached is covered by
    # test_success_during_cleanup_is_success in test_login_link_reuse.sh.
    _make_login_stub "${test_dir}/bin" 2 0

    cat > "${test_dir}/runner.sh" << RUNNER
#!/bin/bash
set -uo pipefail
export PATH="${test_dir}/bin:\${PATH}"
export ADGUARD_SHOW_LOG=false
source "${PROJECT_DIR}/scripts/lib/logging.sh"
source <(sed -n '/^_login_output_reports_transient_error() {/,/^}/p; /^_login_output_reports_auth_error() {/,/^}/p; /^_oauth_login_attempt() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")
_clear_auth_failures() { :; }
start=\$SECONDS
_oauth_login_attempt 4
rc=\$?
printf 'RC=%s\n' "\$rc"
printf 'ELAPSED=%s\n' "\$((SECONDS - start))"
RUNNER
    chmod +x "${test_dir}/runner.sh"
    if output=$(bash "${test_dir}/runner.sh" 2>&1); then :; else rc=$?; fi

    if [ "$rc" -eq 0 ] && printf '%s\n' "$output" | grep -q '^RC=0$'; then
        echo "  PASS: a login that succeeds during the final wait reports success"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: a late successful login was reported as a timeout"
        echo "   Output: ${output}"
        FAIL=$((FAIL + 1))
    fi
    rm -rf "$test_dir"
}

# Run the real _oauth_login against a mock CLI and assert that the saved
# session survives and the reset counter holds the expected value.
# Arguments: label, mock delay, mock exit code, expected counter (0 = no file),
# optional extra CLI output line, optional expected CLI config state
# (present by default; explicit denials clear the cached device code).
_assert_oauth_run_keeps_session() {
    local label="$1" delay="$2" exit_code="$3" expected_counter="$4" extra="${5:-}"
    local expected_conf="${6:-present}"
    local test_dir rc=0
    test_dir=$(mktemp -d)
    mkdir -p "${test_dir}/bin"
    _make_login_stub "${test_dir}/bin" "$delay" "$exit_code" "$extra"

    cat > "${test_dir}/runner.sh" << RUNNER
#!/bin/bash
set -uo pipefail
export PATH="${test_dir}/bin:\${PATH}"
export ADGUARD_SHOW_LOG=false
export DATA_DIR="${test_dir}"
export AUTH_FAILURE_FILE="\${DATA_DIR}/.auth-failures"
export ADGUARD_AUTH_TIMEOUT=1 OAUTH_ATTEMPT_WINDOW=1 OAUTH_MAX_ATTEMPTS=1
export ADGUARD_AUTH_RESET_AFTER_FAILURES=5 ADGUARD_PERSISTENT_IDENTITY=false
mkdir -p "\$DATA_DIR"
printf 'session\n' > "\$DATA_DIR/session.json"
printf 'cli config\n' > "\$DATA_DIR/adguardvpn-cli.conf"
source "${PROJECT_DIR}/scripts/lib/logging.sh"
source <(sed -n '/^_clear_auth_failures() {/,/^_oauth_login_banner() {/p' "${PROJECT_DIR}/scripts/init.sh" | sed '\$d')
source <(sed -n '/^_login_output_reports_transient_error() {/,/^}/p; /^_login_output_reports_auth_error() {/,/^}/p; /^_oauth_login_attempt() {/,/^}/p; /^_oauth_login() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")
_oauth_login_banner() { :; }
_oauth_login || true
[ -f "\$DATA_DIR/session.json" ] || exit 10
if [ "${expected_conf}" = absent ]; then
    [ ! -e "\$DATA_DIR/adguardvpn-cli.conf" ] || exit 11
else
    [ -f "\$DATA_DIR/adguardvpn-cli.conf" ] || exit 11
fi
if [ -e "\$AUTH_FAILURE_FILE" ]; then
    [ "\$(cat "\$AUTH_FAILURE_FILE")" = "${expected_counter}" ] || exit 12
elif [ "${expected_counter}" != "0" ]; then
    exit 13
fi
exit 0
RUNNER
    chmod +x "${test_dir}/runner.sh"
    if bash "${test_dir}/runner.sh" >/dev/null 2>&1; then :; else rc=$?; fi
    rm -rf "$test_dir"
    assert_equals "$label" 0 "$rc"
}

test_device_code_network_failure_does_not_reset_session() {
    _assert_oauth_run_keeps_session \
        "a network failure after the device code keeps the session and counter" 0.2 1 0
}

test_device_code_timeout_does_not_reset_session() {
    _assert_oauth_run_keeps_session \
        "a local timeout after the device code keeps the session and counter" 30 1 0
}

test_explicit_denial_after_device_code_is_counted() {
    _assert_oauth_run_keeps_session \
        "an explicit denial counts even when a device code was issued" 0.2 1 1 \
        'authentication failed: access denied' absent
}

test_mixed_network_auth_error_does_not_reset_session() {
    _assert_oauth_run_keeps_session \
        "a network error that mentions authentication error keeps the session" 0.2 1 0 \
        'network error: authentication error while contacting the server'
}

# =============================================================================
# init.sh startup configuration — routing mode is only fail-closed when routes
# actually matter (TUN mode or the preventive firewall). In SOCKS mode a CLI
# rejection must warn and continue, as it did on main.
# =============================================================================

test_routing_mode_required_conditionally() {
    local test_dir rc=0
    test_dir=$(mktemp -d)
    cat > "${test_dir}/runner.sh" << RUNNER
#!/bin/bash
set -uo pipefail
source <(sed -n '/^_routing_mode_is_required() {/,/^}/p' "${PROJECT_DIR}/scripts/init.sh")

ADGUARD_CONNECTION_TYPE=SOCKS
ADGUARD_PREVENTIVE_FIREWALL=false
_routing_mode_is_required && exit 1

ADGUARD_CONNECTION_TYPE=TUN
ADGUARD_PREVENTIVE_FIREWALL=false
_routing_mode_is_required || exit 2

ADGUARD_CONNECTION_TYPE=SOCKS
ADGUARD_PREVENTIVE_FIREWALL=true
_routing_mode_is_required || exit 3

# The firewall module's helper takes precedence when it is loaded.
fw_mode_enabled() { return 0; }
ADGUARD_CONNECTION_TYPE=SOCKS
ADGUARD_PREVENTIVE_FIREWALL=false
_routing_mode_is_required || exit 4

exit 0
RUNNER
    chmod +x "${test_dir}/runner.sh"
    if bash "${test_dir}/runner.sh" >/dev/null 2>&1; then :; else rc=$?; fi
    rm -rf "$test_dir"

    assert_equals "routing mode is required only for TUN or the preventive firewall" 0 "$rc"
}

test_routing_dispatch_is_guarded() {
    local init_sh="${PROJECT_DIR}/scripts/init.sh"
    local guarded=0

    # shellcheck disable=SC2016  # patterns intentionally match literal shell syntax
    if grep -q 'if _routing_mode_is_required; then' "$init_sh" && \
       grep -A1 'if _routing_mode_is_required; then' "$init_sh" | \
           grep -q '_config_set_required "tun-routing-mode"' && \
       grep -q '^    _config_set "tun-routing-mode" "\$ADGUARD_TUN_ROUTING_MODE"$' "$init_sh"; then
        guarded=1
    fi

    assert_equals "rejected routing mode is fatal only in the guarded branch" 1 "$guarded"
}

test_init_installs_term_trap_for_oauth_children() {
    local init_sh="${PROJECT_DIR}/scripts/init.sh"
    local trapped=0

    # shellcheck disable=SC2016  # patterns intentionally match literal shell syntax
    if grep -q '^trap _init_shutdown TERM INT$' "$init_sh" && \
       grep -q 'for _pid in \$(jobs -p' "$init_sh"; then
        trapped=1
    fi

    assert_equals "init.sh stops its OAuth children on TERM" 1 "$trapped"
}

echo "=========================================="
echo " Authentication Recovery Tests"
echo "=========================================="
echo ""

test_auth_failures_reset_data_on_threshold
test_oauth_retry_keeps_settings_and_counter
test_oauth_retry_stops_if_code_cleanup_fails
test_auth_detection_does_not_use_runtime_pid_file
test_init_does_not_clear_socks_auth_before_configuration
test_persistent_identity_preserved_on_optin_reset
test_persistent_identity_removed_on_optout_reset
test_init_references_persistent_identity_in_reset_log
test_transient_oauth_failures_preserve_session
test_explicit_auth_denial_is_counted
test_login_output_auth_error_classification
test_login_attempt_does_not_sleep_past_budget
test_login_success_during_final_wait_is_not_timeout
test_device_code_network_failure_does_not_reset_session
test_device_code_timeout_does_not_reset_session
test_explicit_denial_after_device_code_is_counted
test_mixed_network_auth_error_does_not_reset_session
test_routing_mode_required_conditionally
test_routing_dispatch_is_guarded
test_init_installs_term_trap_for_oauth_children

echo ""
echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

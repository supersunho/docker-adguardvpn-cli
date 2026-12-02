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

test_oauth_retry_keeps_settings_and_failure_count() {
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
        [[ -f $DATA_DIR/retry-verified && $(cat "$AUTH_FAILURE_FILE" 2>/dev/null) == 2 ]]
    ); then :; else rc=$?; fi
    assert_equals "retry clears only session and counts one total failure" 0 "$rc"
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
        [[ $(cat "$DATA_DIR/attempts") == attempt && $(cat "$AUTH_FAILURE_FILE") == 1 &&
            -f $DATA_DIR/firewall-lan.allow ]]
    ); then :; else rc=$?; fi
    assert_equals "failed code cleanup stops retry and preserves threshold count" 0 "$rc"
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

echo "=========================================="
echo " Authentication Recovery Tests"
echo "=========================================="
echo ""

test_auth_failures_reset_data_on_threshold
test_oauth_retry_keeps_settings_and_failure_count
test_oauth_retry_stops_if_code_cleanup_fails
test_auth_detection_does_not_use_runtime_pid_file
test_init_does_not_clear_socks_auth_before_configuration
test_persistent_identity_preserved_on_optin_reset
test_persistent_identity_removed_on_optout_reset
test_init_references_persistent_identity_in_reset_log

echo ""
echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

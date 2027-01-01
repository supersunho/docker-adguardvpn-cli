#!/bin/bash
set -uo pipefail

# Test: browser-login PTY usage and bounded retry.
#
# Exercises the real _oauth_login / _oauth_login_attempt /
# _auth_login_pty_supported functions extracted from scripts/init.sh:
#   - util-linux script(1) runs the login under a PTY (console spin fix)
#   - a host whose script(1) lacks util-linux flags falls back to a direct run
#   - a transient CLI failure is retried and can succeed
#   - a login-window timeout is not retried
#   - the OAuth URL/banner remains visible with ADGUARD_SHOW_LOG=false and
#     ADGUARD_SHOW_LOG_LEVEL=ERROR (log_force bypasses quiet logging)
#   - scripts/init.sh still routes the OAuth banner and URL through log_force
#
# Usage: bash tests/test_oauth_login.sh

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_HOME="$(mktemp -d /tmp/agvpn-login-test-XXXXXX)"
trap 'rm -rf "$TEST_HOME"' EXIT

export HOME="$TEST_HOME"
export PATH="$TEST_HOME/bin:$PATH"
export ADGUARD_SHOW_LOG=false
export ADGUARD_SHOW_LOG_LEVEL=ERROR
export ADGUARD_AUTH_TIMEOUT=300

mkdir -p "$TEST_HOME/bin"

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"

# shellcheck disable=SC1090
source <(sed -n \
    -e '/^_auth_login_pty_supported() {/,/^}/p' \
    -e '/^_oauth_login_banner() {/,/^}/p' \
    -e '/^_oauth_login_attempt() {/,/^}/p' \
    -e '/^_oauth_login() {/,/^}/p' \
    "${PROJECT_DIR}/scripts/init.sh")

_record_auth_failure() { printf 'failure\n' >> "$HOME/failures"; }
_clear_auth_failures() { :; }

# Shorten the poll sleeps so the test is fast but still lets the mock process
# start and exit.  The mock CLI is a separate process and keeps real sleeps.
sleep() { command sleep 0.05; }

cat > "$TEST_HOME/bin/adguardvpn-cli" <<'BASH'
#!/bin/bash
echo login >> "$HOME/login_calls"
case "${LOGIN_MODE:-success}" in
    fail_once)
        if [ "$(wc -l < "$HOME/login_calls")" -eq 1 ]; then
            exit 11
        fi
        exit 0
        ;;
    hang)
        exec sleep 60
        ;;
    url)
        echo 'Open this link: https://auth.adguard.io/device_code?user_code=TEST-CODE'
        sleep 2
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
BASH
chmod +x "$TEST_HOME/bin/adguardvpn-cli"

install_script_stub() {
    local mode="$1"
    if [ "$mode" = "util-linux" ]; then
        cat > "$TEST_HOME/bin/script" <<'BASH'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/script_calls"
if [ "${1:-}" = "-qec" ]; then
    bash -c "$2"
    exit $?
fi
exit 1
BASH
    else
        cat > "$TEST_HOME/bin/script" <<'BASH'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/script_calls"
exit 1
BASH
    fi
    chmod +x "$TEST_HOME/bin/script"
}

PASS=0
FAIL=0

begin_case() {
    _AUTH_LOGIN_PTY_SUPPORTED=""
    : > "$HOME/login_calls"
    : > "$HOME/script_calls"
    rm -f "$HOME/failures"
}

test_uses_pty_when_available() {
    begin_case
    install_script_stub util-linux

    if LOGIN_MODE=success _oauth_login >/dev/null 2>&1 && \
       grep -qx -- '-qec adguardvpn-cli login /dev/null' "$HOME/script_calls"; then
        echo "  PASS: util-linux script(1) runs the login under a PTY"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: login was not started through script(1)"
        FAIL=$((FAIL + 1))
    fi
}

test_falls_back_without_util_linux() {
    begin_case
    install_script_stub incompatible

    if LOGIN_MODE=success _oauth_login >/dev/null 2>&1 && \
       ! grep -q 'adguardvpn-cli login' "$HOME/script_calls" && \
       [ "$(wc -l < "$HOME/login_calls")" -eq 1 ]; then
        echo "  PASS: incompatible script(1) falls back to a direct run"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: fallback path did not run the CLI directly"
        FAIL=$((FAIL + 1))
    fi
}

test_retries_transient_failure() {
    begin_case
    install_script_stub util-linux

    if LOGIN_MODE=fail_once _oauth_login >/dev/null 2>&1 && \
       [ "$(wc -l < "$HOME/login_calls")" -eq 2 ]; then
        echo "  PASS: transient login failure is retried and succeeds"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: transient login failure was not retried"
        FAIL=$((FAIL + 1))
    fi
}

test_timeout_is_not_retried() {
    begin_case
    install_script_stub incompatible
    local rc=0

    ADGUARD_AUTH_TIMEOUT=10 LOGIN_MODE=hang _oauth_login >/dev/null 2>&1 || rc=$?

    if [ "$rc" -ne 0 ] && [ "$(wc -l < "$HOME/login_calls")" -eq 1 ]; then
        echo "  PASS: an expired login window ends the run without retrying"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: timeout retried or returned success (rc=${rc})"
        FAIL=$((FAIL + 1))
    fi
}

# The device-code URL is critical output: it must survive
# ADGUARD_SHOW_LOG=false and ADGUARD_SHOW_LOG_LEVEL=ERROR.  This drives the
# real _oauth_login_attempt/_oauth_login/_oauth_login_banner code with a mock
# CLI that prints a URL, so it exercises log_force() rather than a test-only
# banner.
test_oauth_url_visible_with_logs_disabled() {
    begin_case
    install_script_stub incompatible
    local out="$HOME/oauth_url_out"
    local rc=0

    LOGIN_MODE=url _oauth_login > "$out" 2>&1 || rc=$?

    # A normal log() call must still be suppressed by the same settings,
    # including ERROR: ADGUARD_SHOW_LOG=false is the master switch.
    log INFO "oauth-test-hidden-info" >> "$out" 2>&1
    log ERROR "oauth-test-hidden-error" >> "$out" 2>&1

    # The raw `tail -f` relay also prints the CLI's URL line, so require the
    # wrapper-prefixed log_force() line specifically: the timestamp, INFO
    # level, caller tag and three-space indent before the URL.
    if [ "$rc" -eq 0 ] && \
       grep -Fq 'OPEN THIS LINK IN YOUR BROWSER:' "$out" && \
       grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] \[INFO\] \[[^]]+\]   https://auth\.adguard\.io/device_code\?user_code=TEST-CODE$' "$out" && \
       grep -Fq 'WEB AUTHENTICATION REQUIRED' "$out" && \
       ! grep -Fq 'oauth-test-hidden-info' "$out" && \
       ! grep -Fq 'oauth-test-hidden-error' "$out"; then
        echo "  PASS: OAuth URL/banner is visible under quiet logging"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: OAuth URL/banner was hidden under quiet logging (rc=${rc})"
        echo "   Output: $(tr '\n' '|' < "$out")"
        FAIL=$((FAIL + 1))
    fi
}

# Direct log_force() check, independent of the login flow.
test_log_force_bypasses_quiet_logging() {
    local out="$HOME/log_force_out"

    (
        ADGUARD_SHOW_LOG=false
        ADGUARD_SHOW_LOG_LEVEL=ERROR
        log INFO "log-force-test-hidden"
        log_force INFO "log-force-test-visible"
    ) > "$out" 2>&1

    if grep -Fq 'log-force-test-visible' "$out" && \
       ! grep -Fq 'log-force-test-hidden' "$out"; then
        echo "  PASS: log_force() bypasses quiet logging"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: log_force() did not bypass quiet logging"
        FAIL=$((FAIL + 1))
    fi
}

# Level filtering with the master switch on: INFO hidden at ERROR, ERROR shown,
# and log_force() still bypasses the level filter.
test_log_level_matrix_with_master_switch() {
    local out="$HOME/log_level_matrix_out"

    (
        ADGUARD_SHOW_LOG=true
        ADGUARD_SHOW_LOG_LEVEL=ERROR
        log INFO "level-test-hidden-info"
        log ERROR "level-test-visible-error"
        log_force INFO "level-test-forced-info"
    ) > "$out" 2>&1

    if grep -Fq 'level-test-visible-error' "$out" && \
       grep -Fq 'level-test-forced-info' "$out" && \
       ! grep -Fq 'level-test-hidden-info' "$out"; then
        echo "  PASS: ERROR level shows ERROR, hides INFO, keeps log_force"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ERROR level matrix changed"
        FAIL=$((FAIL + 1))
    fi
}

# Structural guard: the real OAuth output in scripts/init.sh must keep using
# log_force, otherwise a future refactor could silently hide the URL.
test_init_oauth_output_uses_log_force() {
    local init="${PROJECT_DIR}/scripts/init.sh"

    # shellcheck disable=SC2016 # literal source pattern, not shell expansion
    if grep -Fq 'log_force INFO "  OPEN THIS LINK IN YOUR BROWSER:"' "$init" && \
       grep -Fq 'log_force INFO "  ${device_url}"' "$init" && \
       grep -Fq 'log_force INFO "      WEB AUTHENTICATION REQUIRED"' "$init"; then
        echo "  PASS: init.sh routes the OAuth banner/URL through log_force"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: init.sh OAuth banner/URL is not routed through log_force"
        FAIL=$((FAIL + 1))
    fi
}

echo "=========================================="
echo " Browser login tests"
echo "=========================================="
echo ""
test_uses_pty_when_available
test_falls_back_without_util_linux
test_retries_transient_failure
test_timeout_is_not_retried
test_oauth_url_visible_with_logs_disabled
test_log_force_bypasses_quiet_logging
test_log_level_matrix_with_master_switch
test_init_oauth_output_uses_log_force
echo ""
echo " Results: ${PASS} passed, ${FAIL} failed (oauth login)"
echo "=========================================="
echo ""

[ "$FAIL" -eq 0 ]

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

echo "=========================================="
echo " Browser login tests"
echo "=========================================="
echo ""
test_uses_pty_when_available
test_falls_back_without_util_linux
test_retries_transient_failure
test_timeout_is_not_retried
echo ""
echo " Results: ${PASS} passed, ${FAIL} failed (oauth login)"
echo "=========================================="
echo ""

[ "$FAIL" -eq 0 ]

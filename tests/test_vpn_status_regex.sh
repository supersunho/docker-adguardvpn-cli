#!/bin/bash
## =============================================================================
## Test: check_adguard_vpn_status() regex tolerates adguardvpn-cli output drift.
##
## The previous regex `Connected.*mode` was too strict and broke whenever the
## daemon emitted a status line without the literal word "mode" (localized
## builds, output changes between minor versions, etc.).  The new regex is
## POSIX ERE-compatible (works in both bash [[ =~ ]] and grep -E) and anchors
## `Connected` on word boundaries using character classes instead of `\b`,
## which is not portable to bash 3.2 (default on macOS).
##
## Usage: bash tests/test_vpn_status_regex.sh
## =============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEST_HOME="$(mktemp -d /tmp/vpn-status-test-XXXXXX)"
export HOME="$TEST_HOME"

# Disable persistent identity / auto-update side effects
export ADGUARD_PERSISTENT_IDENTITY=false
export ADGUARD_AUTO_UPDATE=false
export ADGUARD_LOG_LEVEL=ERROR
export ADGUARD_LOG_FILE=/dev/null

# Stub the real adguardvpn-cli binary on PATH.
STUB_BIN="${TEST_HOME}/bin"
mkdir -p "$STUB_BIN"
cat > "${STUB_BIN}/adguardvpn-cli" <<'STUB'
#!/bin/bash
case "${1:-}" in
    status)
        printf '%s\n' "${ADGUARD_TEST_STATUS:-}"
        exit "${ADGUARD_TEST_EXIT:-0}"
        ;;
    *)
        exit 0
        ;;
esac
STUB
chmod +x "${STUB_BIN}/adguardvpn-cli"

source "${PROJECT_DIR}/scripts/utils.sh"

failures=0
total=0

assert_vpn_connected_for() {
    local label="$1"
    local status_line="$2"
    local expected="$3"  ## 0 = connected, 1 = not connected

    total=$((total + 1))
    if PATH="${STUB_BIN}:${PATH}" \
       ADGUARD_TEST_STATUS="$status_line" \
       check_adguard_vpn_status; then
        actual=0
    else
        actual=1
    fi

    if [ "$actual" = "$expected" ]; then
        printf '  PASS: %-50s status=%q expected=%s\n' "$label" "$status_line" "$expected"
    else
        printf '  FAIL: %-50s status=%q expected=%s got=%s\n' "$label" "$status_line" "$expected" "$actual"
        failures=$((failures + 1))
    fi
}

echo ""
echo "== check_adguard_vpn_status() -- connected (return 0) =="
assert_vpn_connected_for "canonical tun mode"     "Connected in tun mode"          0
assert_vpn_connected_for "canonical socks mode"   "Connected in socks mode"        0
assert_vpn_connected_for "bare Connected word"    "Connected"                      0
assert_vpn_connected_for "VPN Connected"          "VPN Connected"                  0
assert_vpn_connected_for "lowercase connected"    "vpn connected in tun mode"      0
assert_vpn_connected_for "title case"             "VPN Is Connected (TUN)"        0
assert_vpn_connected_for "leading banner line"    "Status update: Connected"       0
assert_vpn_connected_for "trailing Connected"     "Status: Connected"              0
assert_vpn_connected_for "connection status"      "Connection status: Connected"   0
assert_vpn_connected_for "brand prefix"           "AdGuard VPN connected"          0
assert_vpn_connected_for "colon separator"        "VPN: Connected"                 0

echo ""
echo "== check_adguard_vpn_status() -- NOT connected (return 1) =="
assert_vpn_connected_for "negative" "Not connected" 1
assert_vpn_connected_for "negative status" "VPN is NOT connected in tun mode" 1
assert_vpn_connected_for "negative adverb" "VPN is not currently connected" 1
assert_vpn_connected_for "historical status" "Previously connected to server" 1
assert_vpn_connected_for "historical last" "Last connected: 2024-01-01" 1
assert_vpn_connected_for "historical was" "VPN was connected" 1
assert_vpn_connected_for "no longer" "No longer connected" 1
ADGUARD_TEST_EXIT=1 assert_vpn_connected_for "failed CLI" "Connected" 1
assert_vpn_connected_for "Not connected (variant)" "NotConnected"                   1
assert_vpn_connected_for "Disconnected"           "Disconnected"                   1
assert_vpn_connected_for "Disconnected in mode"   "Disconnected in tun mode"       1
assert_vpn_connected_for "empty status"           ""                               1
assert_vpn_connected_for "unrelated text"         "Connecting..."                  1
assert_vpn_connected_for "Connecting word"        "Connecting to server"           1
assert_vpn_connected_for "error line"             "Error: not logged in"           1
assert_vpn_connected_for "subword Connection"     "Connection refused"             1

echo ""
echo "== check_adguard_vpn_status() -- preserve caller nocasematch option =="
assert_nocasematch_preserved_for() {
    local label="$1"
    local expected_state="$2"
    local actual_state
    local result=0

    total=$((total + 1))
    if [ "$expected_state" = "set" ]; then
        shopt -s nocasematch
    else
        shopt -u nocasematch
    fi

    PATH="${STUB_BIN}:${PATH}" \
       ADGUARD_TEST_STATUS="CONNECTED" \
       check_adguard_vpn_status >/dev/null 2>&1 || result=$?

    if shopt -q nocasematch; then
        actual_state="set"
    else
        actual_state="unset"
    fi

    if [ "$result" -eq 0 ] && [ "$actual_state" = "$expected_state" ]; then
        printf '  PASS: %-50s expected=%s\n' "$label" "$expected_state"
    else
        printf '  FAIL: %-50s expected=%s got=%s (return=%s)\n' \
            "$label" "$expected_state" "$actual_state" "$result"
        failures=$((failures + 1))
    fi
}

assert_nocasematch_preserved_for "nocasematch initially set"   "set"
assert_nocasematch_preserved_for "nocasematch initially unset" "unset"

echo ""
echo "== docker-compose.yml uses the shared healthcheck helper =="
total=$((total + 1))
if grep -q '/opt/adguardvpn_cli/scripts/healthcheck.sh' \
       "${PROJECT_DIR}/docker-compose.yml" && \
   grep -q 'healthcheck_main' "${PROJECT_DIR}/scripts/healthcheck.sh" && \
   grep -q 'check_vpn_health' "${PROJECT_DIR}/scripts/healthcheck.sh" && \
   grep -q 'ks_socks_port_listening' "${PROJECT_DIR}/scripts/lib/vpn_status.sh"; then
    echo "  PASS: Compose uses the mode-aware healthcheck helper"
else
    echo "  FAIL: Compose does not use the mode-aware healthcheck helper"
    failures=$((failures + 1))
fi

echo ""
echo "=========================================="
echo " Results: $((total - failures)) passed, $failures failed"
echo "=========================================="

rm -rf "$TEST_HOME"

[ "$failures" -eq 0 ]

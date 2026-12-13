#!/bin/bash
set -euo pipefail

# Unit tests for the mode-aware container healthcheck.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEST_HOME="$(mktemp -d /tmp/adguard-healthcheck-test-XXXXXX)"
export HOME="$TEST_HOME"
export ADGUARD_SHOW_LOG=false
export ADGUARD_SHOW_LOG_LEVEL=ERROR

# shellcheck source=../scripts/healthcheck.sh
source "${PROJECT_DIR}/scripts/healthcheck.sh"

PASS=0
FAIL=0

# SOCKS health probes must fit inside the compose healthcheck timeout: five
# services, each capped by --max-time, plus overhead.
if (
    ADGUARD_CONNECTION_TYPE=SOCKS
    cat > "$TEST_HOME/timeout-probes.sh" <<'BASH'
    ks_socks_port_listening() { return 0; }
    curl() {
        while [[ $# -gt 1 && $1 != --max-time ]]; do shift; done
        echo "$2" >> "$HOME/timeouts"
        if [[ $(wc -l < "$HOME/timeouts") -eq ${#_IP_HTTP_SERVICES[@]} ]]; then
            echo 198.51.100.20
        else
            return 1
        fi
    }
BASH
    source "$TEST_HOME/timeout-probes.sh"
    healthcheck_main || exit 1
    budget=$(awk '/timeout:/ {print int($2); exit}' "$PROJECT_DIR/docker-compose.yml")
    awk -v budget="$budget" '{total += $1} END {exit !(total > 0 && total < budget)}' "$HOME/timeouts"
); then
    echo "  PASS: SOCKS health probes fit inside the compose healthcheck timeout"
    PASS=$((PASS + 1))
else
    echo "  FAIL: SOCKS health probes can exceed the compose healthcheck timeout"
    FAIL=$((FAIL + 1))
fi

cat > "$TEST_HOME/probes.sh" <<'BASH'
check_adguard_vpn_status() { [[ $ADGUARD_CONNECTION_TYPE == TUN ]]; }
ks_socks_port_listening() { [[ $listener == open && ! -f "$HOME/slept" ]]; }
ks_detect_ip_consistent() { KS_PROBE_IP="$egress"; echo "$egress"; [[ $egress != ERROR ]]; }
BASH
source "$TEST_HOME/probes.sh"

test_tun_uses_status() {
    ADGUARD_CONNECTION_TYPE=TUN
    if healthcheck_main; then
        echo "  PASS: TUN healthcheck uses CLI status"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: TUN healthcheck rejected connected status"
        FAIL=$((FAIL + 1))
    fi
}

test_socks_requires_listener() {
    ADGUARD_CONNECTION_TYPE=SOCKS
    listener=closed
    egress=198.51.100.20
    if healthcheck_main; then
        echo "  FAIL: SOCKS healthcheck accepted a closed listener"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: SOCKS healthcheck fails when listener is closed"
        PASS=$((PASS + 1))
    fi
}

test_socks_requires_proxy_egress() {
    ADGUARD_CONNECTION_TYPE=SOCKS
    listener=open
    egress=ERROR
    if healthcheck_main; then
        echo "  FAIL: SOCKS healthcheck accepted a failed egress probe"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: SOCKS healthcheck fails when proxy egress is unavailable"
        PASS=$((PASS + 1))
    fi
}

test_socks_accepts_proxy_egress() {
    ADGUARD_CONNECTION_TYPE=SOCKS
    listener=open
    egress=198.51.100.20
    if healthcheck_main; then
        echo "  PASS: SOCKS healthcheck accepts a valid proxy egress response"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: SOCKS healthcheck rejected a valid proxy egress response"
        FAIL=$((FAIL + 1))
    fi
}

echo "=========================================="
echo " Healthcheck Tests"
echo "=========================================="
echo ""
test_tun_uses_status
test_socks_requires_listener
test_socks_requires_proxy_egress
test_socks_accepts_proxy_egress
cat > "$TEST_HOME/supervisor.sh" <<'BASH'
set -euo pipefail
source "$1/scripts/utils.sh"
source "$HOME/probes.sh"
ADGUARD_CONNECTION_TYPE=SOCKS
ADGUARD_VPN_STARTUP_GRACE_SECONDS=5
listener=open
egress=198.51.100.20
sleep() { echo "$1" >> "$HOME/slept"; }
BASH
sed -n '/^supervise_vpn() {/,/^}/p' "$PROJECT_DIR/scripts/docker-entrypoint.sh" >> "$TEST_HOME/supervisor.sh"
echo 'if supervise_vpn; then exit 1; fi' >> "$TEST_HOME/supervisor.sh"
if bash "$TEST_HOME/supervisor.sh" "$PROJECT_DIR" && [[ $(cat "$HOME/slept") == 60 ]]; then
    PASS=$((PASS + 1))
else
    echo "  FAIL: SOCKS supervisor disagrees with healthcheck"
    FAIL=$((FAIL + 1))
fi
echo ""
echo "Results: $PASS passed, $FAIL failed (healthcheck)"

rm -rf "$TEST_HOME"
exit $(( FAIL > 0 ? 1 : 0 ))

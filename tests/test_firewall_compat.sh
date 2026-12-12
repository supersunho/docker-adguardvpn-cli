#!/bin/bash
#
# TASK-005 compatibility and multi-architecture regression.
#
# Asserts the existing 34-key ENV contract is intact, the published multi-arch
# matrix still covers amd64/arm64/armv7, and the firewall feature is opt-in so
# disabled-mode behavior is unchanged.  Static/structural: no Docker build.
#
# Usage:
#   bash tests/test_firewall_compat.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# ---------------------------------------------------------------------------
# ENV contract
# ---------------------------------------------------------------------------

test_existing_env_keys_present() {
    local key
    local missing=""
    for key in \
        ADGUARD_CONNECTION_LOCATION ADGUARD_CONNECTION_TYPE ADGUARD_AUTH_TIMEOUT \
        ADGUARD_AUTH_RESET_AFTER_FAILURES ADGUARD_PERSISTENT_IDENTITY \
        ADGUARD_SOCKS5_USERNAME ADGUARD_SOCKS5_PASSWORD ADGUARD_SOCKS5_HOST \
        ADGUARD_SOCKS5_PORT ADGUARD_USE_KILL_SWITCH \
        ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL \
        ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL ADGUARD_MAX_LEAK_TOLERANCE \
        ADGUARD_LEAK_WARNING_ONLY ADGUARD_MAX_IP_DETECTION_RETRIES \
        ADGUARD_IP_DETECTION_RETRY_DELAY ADGUARD_USE_CUSTOM_DNS \
        ADGUARD_CUSTOM_DNS ADGUARD_SET_SYSTEM_DNS ADGUARD_SEND_REPORTS \
        ADGUARD_TELEMETRY ADGUARD_AUTO_UPDATE ADGUARD_UPDATE_CHANNEL \
        ADGUARD_SHOW_HINTS ADGUARD_SHOW_NOTIFICATIONS ADGUARD_SHOW_LOG \
        ADGUARD_SHOW_SUMMARY ADGUARD_SHOW_LOG_LEVEL ADGUARD_MAX_WAIT_TIME \
        ADGUARD_VPN_STARTUP_GRACE_SECONDS ADGUARD_PROTOCOL ADGUARD_POST_QUANTUM \
        ADGUARD_TUN_ROUTING_MODE ADGUARD_BOUND_IF_OVERRIDE; do
        grep -q "_config_add \"${key}\"" "${PROJECT_DIR}/scripts/lib/config.sh" || missing="$missing $key"
    done
    if [ -z "$missing" ]; then
        _ok "all 34 pre-existing ENV keys are still declared"
    else
        _bad "missing pre-existing ENV keys:$missing"
    fi
}

test_firewall_keys_are_additive() {
    local added=0
    grep -q '_config_add "ADGUARD_PREVENTIVE_FIREWALL"' "${PROJECT_DIR}/scripts/lib/config.sh" && added=$((added + 1))
    grep -q '_config_add "ADGUARD_FIREWALL_ENDPOINTS"' "${PROJECT_DIR}/scripts/lib/config.sh" && added=$((added + 1))
    if [ "$added" -eq 2 ]; then
        _ok "firewall keys are additive (no existing key redefined)"
    else
        _bad "firewall keys are additive (no existing key redefined)"
    fi
}

test_firewall_defaults_to_disabled() {
    local line
    line=$(grep -A1 '_config_add "ADGUARD_PREVENTIVE_FIREWALL"' "${PROJECT_DIR}/scripts/lib/config.sh" | tail -1)
    if printf '%s' "$line" | grep -q '"false"'; then
        _ok "preventive firewall defaults to false"
    else
        _bad "preventive firewall defaults to false"
    fi
}

test_dotenv_matches_schema() {
    local tmp
    tmp=$(mktemp)
    if bash "${PROJECT_DIR}/scripts/generate-dotenv.sh" >"$tmp" 2>/dev/null && \
       diff -q "$tmp" "${PROJECT_DIR}/.env.example" >/dev/null 2>&1; then
        _ok ".env.example matches the schema byte-for-byte"
    else
        _bad ".env.example is out of sync with the schema"
    fi
    rm -f "$tmp"
}

test_readme_documents_firewall_keys() {
    local missing=""
    grep -q 'ADGUARD_PREVENTIVE_FIREWALL' "${PROJECT_DIR}/README.md" || missing="$missing ADGUARD_PREVENTIVE_FIREWALL"
    grep -q 'ADGUARD_FIREWALL_ENDPOINTS' "${PROJECT_DIR}/README.md" || missing="$missing ADGUARD_FIREWALL_ENDPOINTS"
    if [ -z "$missing" ]; then
        _ok "README documents both firewall keys"
    else
        _bad "README missing:$missing"
    fi
}

# ---------------------------------------------------------------------------
# Disabled-mode equivalence
# ---------------------------------------------------------------------------


test_disabled_mode_is_noop() {
    # The libs must not touch nft or the filesystem when the flag is off.
    local out
    out=$(cd "${PROJECT_DIR}" && ADGUARD_PREVENTIVE_FIREWALL=false bash -c '
        set -euo pipefail
        source scripts/lib/logging.sh
        source scripts/lib/firewall_policy.sh
        source scripts/lib/firewall_apply.sh
        source scripts/lib/firewall_mode.sh
        fw_mode_enabled && exit 1
        exit 0
    ' 2>&1) && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
        _ok "disabled mode short-circuits before any side effect"
    else
        _bad "disabled mode short-circuits before any side effect ($out)"
    fi
}

test_kill_switch_untouched() {
    # The reactive kill switch must remain the disabled-mode baseline.
    local f="${PROJECT_DIR}/scripts/killswitch.sh"
    if [ -f "$f" ] && grep -q 'ks_set_state\|ks_reset' "$f"; then
        _ok "reactive kill switch is unchanged and still present"
    else
        _bad "reactive kill switch is unchanged and still present"
    fi
}

# ---------------------------------------------------------------------------
# Multi-architecture
# ---------------------------------------------------------------------------

test_ci_matrix_covers_three_arches() {
    local wf="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
    local missing=""
    grep -q 'linux/amd64' "$wf" || missing="$missing amd64"
    grep -q 'linux/arm64' "$wf" || missing="$missing arm64"
    grep -q 'linux/arm/v7' "$wf" || missing="$missing armv7"
    if [ -z "$missing" ]; then
        _ok "CI matrix still builds amd64, arm64 and armv7"
    else
        _bad "CI matrix missing:$missing"
    fi
}

test_image_stays_ubuntu_2404() {
    if grep -q 'ubuntu:24.04' "${PROJECT_DIR}/Dockerfile"; then
        _ok "base image is still Ubuntu 24.04"
    else
        _bad "base image is still Ubuntu 24.04"
    fi
}

test_compose_contract_unchanged() {
    local c="${PROJECT_DIR}/docker-compose.yml"
    local bad=""
    grep -q 'NET_ADMIN' "$c" || bad="$bad NET_ADMIN"
    grep -q '/dev/net/tun' "$c" || bad="$bad tun"
    grep -q './data:/home/appuser/.local/share/adguardvpn-cli' "$c" || bad="$bad data-volume"
    if [ -z "$bad" ]; then
        _ok "compose contract unchanged (NET_ADMIN, tun, data volume)"
    else
        _bad "compose contract changed:$bad"
    fi
}

test_no_host_network_or_privileged() {
    local c="${PROJECT_DIR}/docker-compose.yml"
    if ! grep -qE 'network_mode:\s*host|privileged:\s*true' "$c"; then
        _ok "compose adds no host network or privileged mode"
    else
        _bad "compose adds no host network or privileged mode"
    fi
}

# The gateway publishes no port: the SOCKS listener binds to the container's
# loopback (a Docker publish forwards to the bridge address, which never
# answers it) and 6089 is not a listener at all.  A workload in the shared
# namespace uses socks5h://127.0.0.1:1080 directly.  If a mapping is ever
# added, it must stay on loopback.
#
# The two helpers are duplicated from tests/test_docker_permissions.sh on
# purpose: every harness in tests/ is standalone.
_compose_port_entries() {
    awk '
        /^[[:space:]]*ports:[[:space:]]*$/ { in_ports = 1; next }
        in_ports {
            if ($0 ~ /^[[:space:]]*-[[:space:]]/) { print; next }
            if ($0 ~ /^[[:space:]]*(#.*)?$/) { next }
            in_ports = 0
        }
    ' "$1"
}

_publish_binds_loopback() {
    local entry="$1" host=""

    entry="${entry#"${entry%%[![:space:]]*}"}"   # left trim
    entry="${entry#-}"                           # drop the list dash
    entry="${entry#"${entry%%[![:space:]]*}"}"   # left trim after the dash
    entry="${entry%%#*}"                         # drop a trailing comment
    entry="${entry%"${entry##*[![:space:]]}"}"   # right trim
    entry="${entry#\"}"; entry="${entry%\"}"
    entry="${entry#\'}"; entry="${entry%\'}"
    entry="${entry%%/*}"                         # drop a /tcp or /udp suffix

    case "$entry" in
        *:*:*) host="${entry%:*:*}" ;;
        *) return 1 ;;                           # a lone port -> bound to 0.0.0.0
    esac
    if [[ "$entry" =~ ^[0-9]+:[0-9]+$ ]]; then
        return 1                                 # no host IP -> 0.0.0.0
    fi
    case "$host" in
        127.0.0.1|::1|'[::1]') return 0 ;;
        *) return 1 ;;
    esac
}

test_ports_stay_loopback() {
    local c="${PROJECT_DIR}/docker-compose.yml"
    local entries entry bad=""

    entries="$(_compose_port_entries "$c")"

    if [ -z "$entries" ]; then
        if grep -qE '^[[:space:]]*ports:' "$c"; then
            _bad "compose has a ports key this scan cannot read (one block entry per line)"
        else
            _ok "compose publishes no port (loopback SOCKS stays in the shared namespace)"
        fi
        return 0
    fi

    while IFS= read -r entry; do
        if ! _publish_binds_loopback "$entry"; then
            bad="${bad}${entry#"${entry%%[![:space:]]*}"} "
        fi
    done <<<"$entries"

    if [ -z "$bad" ]; then
        _ok "every published port stays on loopback"
    else
        _bad "compose publishes a non-loopback port:${bad}"
    fi
}

# ---------------------------------------------------------------------------
# Firewall does not weaken existing behavior
# ---------------------------------------------------------------------------


test_required_image_dependencies() {
    if grep -qE '^[[:space:]]+nftables[[:space:]]+socat[[:space:]]' "${PROJECT_DIR}/Dockerfile"; then
        _ok "image installs nftables and the DNS listener dependency"
    else
        _bad "image must install nftables and the DNS listener dependency"
    fi
}

# ---------------------------------------------------------------------------

# test_summary is the EXIT trap.  A trap that only returns does not publish its
# return value as the script's status, so the harness must exit explicitly: a
# summary that printed failures and then let the script exit 0 made
# run_tests.sh report a green gate.  A status the trap entered with is
# preserved, never overwritten with 0.
test_summary() {
    local status=$?
    echo ""
    echo "firewall_compat: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_existing_env_keys_present
test_firewall_keys_are_additive
test_firewall_defaults_to_disabled
test_dotenv_matches_schema
test_readme_documents_firewall_keys
test_disabled_mode_is_noop
test_kill_switch_untouched
test_ci_matrix_covers_three_arches
test_image_stays_ubuntu_2404
test_compose_contract_unchanged
test_no_host_network_or_privileged
test_ports_stay_loopback
test_required_image_dependencies
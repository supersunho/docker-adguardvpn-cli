#!/bin/bash
set -euo pipefail

# Test: Configuration initialization safety
#
# Proves that config_export_defaults initializes all ADGUARD_*
# variables before strict-mode code paths read them.
#
# Usage:  bash tests/test_config.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"

# These tests assert *defaults*.  A developer shell that sourced .env (or a
# parent process that exported ADGUARD_*) must not leak values in, or the
# suite goes red depending on the terminal it was started from.
while IFS= read -r _exported; do
    case "$_exported" in
        ADGUARD_*) unset "$_exported" ;;
    esac
done < <(compgen -e)
unset _exported

source "${PROJECT_DIR}/scripts/lib/logging.sh"
source "${PROJECT_DIR}/scripts/lib/error_handling.sh"
source "${PROJECT_DIR}/scripts/lib/config.sh"

# This suite asserts schema defaults, so an ADGUARD_* variable exported by the
# caller's shell must not leak in and silently replace the value under test
# (e.g. ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL=15 in the environment made the
# "default is 8" assertion fail on a correct implementation). Start from the
# schema's own key list and let config_export_defaults re-derive every value.
for _schema_key in "${_CONFIG_KEYS[@]}"; do
    unset "$_schema_key"
done
unset _schema_key

test_unset_logging_variables_are_initialized() {
    unset ADGUARD_SHOW_LOG ADGUARD_SHOW_SUMMARY ADGUARD_SHOW_LOG_LEVEL
    unset ADGUARD_CLI_LOG_LEVEL

    config_export_defaults

    assertEquals "ADGUARD_SHOW_LOG default should be true" \
        "true" "${ADGUARD_SHOW_LOG}"
    assertEquals "ADGUARD_SHOW_SUMMARY default should be true" \
        "true" "${ADGUARD_SHOW_SUMMARY}"
    assertEquals "ADGUARD_SHOW_LOG_LEVEL default should be INFO" \
        "INFO" "${ADGUARD_SHOW_LOG_LEVEL}"
    if [ -z "${ADGUARD_CLI_LOG_LEVEL+x}" ]; then
        assertTrue "ADGUARD_CLI_LOG_LEVEL optional default must stay unset" true
    else
        assertTrue "ADGUARD_CLI_LOG_LEVEL leaked: '${ADGUARD_CLI_LOG_LEVEL}'" false
    fi
}

test_config_bootstrap_completes() {
    unset ADGUARD_SHOW_LOG ADGUARD_SHOW_SUMMARY ADGUARD_SHOW_LOG_LEVEL
    unset ADGUARD_CONNECTION_LOCATION ADGUARD_CONNECTION_TYPE
    unset ADGUARD_MAX_LEAK_TOLERANCE ADGUARD_LEAK_WARNING_ONLY

    config_export_defaults

    assertEquals "ADGUARD_CONNECTION_LOCATION default" \
        "JP" "${ADGUARD_CONNECTION_LOCATION}"
    assertEquals "ADGUARD_MAX_LEAK_TOLERANCE default" \
        "0" "${ADGUARD_MAX_LEAK_TOLERANCE}"
    assertEquals "ADGUARD_LEAK_WARNING_ONLY default" \
        "false" "${ADGUARD_LEAK_WARNING_ONLY}"
    assertEquals "ADGUARD_AUTH_TIMEOUT default" \
        "900" "${ADGUARD_AUTH_TIMEOUT}"
    assertEquals "kill switch check interval default" \
        "8" "${ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL}"
}

test_auth_timeout_requires_positive_integer() {
    export ADGUARD_AUTH_TIMEOUT=0
    if config_validate; then
        assertTrue "ADGUARD_AUTH_TIMEOUT=0 must fail validation" false
    else
        assertTrue "ADGUARD_AUTH_TIMEOUT=0 must fail validation" true
    fi
    unset ADGUARD_AUTH_TIMEOUT
}

test_lowercase_expansion_does_not_crash() {
    unset ADGUARD_SHOW_LOG ADGUARD_SHOW_LOG_LEVEL

    local show_log="${ADGUARD_SHOW_LOG:-true}"
    local log_level="${ADGUARD_SHOW_LOG_LEVEL:-INFO}"

    if [ "${show_log,,}" = "true" ]; then
        : # ok
    fi

    assertEquals "show_log lowercased" "true" "${show_log,,}"
}

test_normalize_canonicalizes_values() {
    export ADGUARD_SHOW_LOG="TRUE"
    export ADGUARD_SHOW_SUMMARY="false"
    export ADGUARD_SHOW_LOG_LEVEL="debug"
    export ADGUARD_CONNECTION_TYPE="socks"
    export ADGUARD_MAX_LEAK_TOLERANCE="0"

    config_normalize

    assertEquals "SHOW_LOG normalized to lowercase" \
        "true" "${ADGUARD_SHOW_LOG}"
    assertEquals "SHOW_SUMMARY normalized to lowercase" \
        "false" "${ADGUARD_SHOW_SUMMARY}"
    assertEquals "LOG_LEVEL canonicalized to schema case" \
        "DEBUG" "${ADGUARD_SHOW_LOG_LEVEL}"
    assertEquals "CONNECTION_TYPE canonicalized to schema case" \
        "SOCKS" "${ADGUARD_CONNECTION_TYPE}"
}

test_cli_log_level_is_optional_and_normalized() {
    unset ADGUARD_CLI_LOG_LEVEL
    config_export_defaults

    if [ -z "${ADGUARD_CLI_LOG_LEVEL+x}" ]; then
        assertTrue "ADGUARD_CLI_LOG_LEVEL must stay unset when empty" true
    else
        assertTrue "ADGUARD_CLI_LOG_LEVEL leaked a default" false
    fi

    export ADGUARD_CLI_LOG_LEVEL="warn"
    config_normalize
    assertEquals "CLI_LOG_LEVEL canonicalized to schema case" \
        "WARN" "${ADGUARD_CLI_LOG_LEVEL}"
    unset ADGUARD_CLI_LOG_LEVEL
}

test_cli_log_level_rejects_invalid_value() {
    export ADGUARD_CLI_LOG_LEVEL="verbose"
    if config_validate; then
        assertTrue "invalid ADGUARD_CLI_LOG_LEVEL must fail validation" false
    else
        assertTrue "invalid ADGUARD_CLI_LOG_LEVEL rejected" true
    fi
    unset ADGUARD_CLI_LOG_LEVEL
}

test_cli_debug_logging_follows_cli_level() {
    local block out
    block=$(sed -n '/^# Derive ADGUARD_DEBUG_LOGGING/,/^fi$/p' \
        "${PROJECT_DIR}/scripts/init.sh")

    out=$(ADGUARD_SHOW_LOG_LEVEL=INFO ADGUARD_CLI_LOG_LEVEL=DEBUG \
        bash -c "${block}"$'\nprintf "%s" "${ADGUARD_DEBUG_LOGGING}"')
    assertEquals "CLI DEBUG enables CLI debug logging" "on" "$out"

    out=$(ADGUARD_SHOW_LOG_LEVEL=DEBUG ADGUARD_CLI_LOG_LEVEL=WARN \
        bash -c "${block}"$'\nprintf "%s" "${ADGUARD_DEBUG_LOGGING}"')
    assertEquals "CLI WARN overrides container DEBUG" "off" "$out"

    out=$(env -u ADGUARD_CLI_LOG_LEVEL ADGUARD_SHOW_LOG_LEVEL=DEBUG \
        bash -c "${block}"$'\nprintf "%s" "${ADGUARD_DEBUG_LOGGING}"')
    assertEquals "empty CLI level inherits container DEBUG" "on" "$out"
}

# =============================================================================
# Legacy TUN routing values — upgrade compatibility
#
# TUN_ONLY / PROXY_ONLY are wrapper-era values that the AdGuard VPN CLI
# rejects (it kept its own AUTO default instead). An existing .env must be
# mapped with a visible warning, not turned into a startup failure. Truly
# unknown values must still be rejected.
# =============================================================================

test_legacy_tun_routing_values_map_to_auto() {
    local previous="${ADGUARD_TUN_ROUTING_MODE:-AUTO}"
    local value output rc mapped_warning readme_hint outfile
    # config_normalize must run in this shell (not a command substitution) so
    # the assertion sees the value it exported.
    outfile=$(mktemp)

    for value in TUN_ONLY PROXY_ONLY tun_only proxy_only; do
        export ADGUARD_TUN_ROUTING_MODE="$value"
        rc=0
        config_normalize > "$outfile" 2>&1 || rc=$?
        output="$(cat "$outfile")"

        assertEquals "legacy ${value} does not fail normalization" 0 "$rc"
        assertEquals "legacy ${value} maps to AUTO" "AUTO" "${ADGUARD_TUN_ROUTING_MODE}"

        case "$output" in
            *"legacy value '${value}'"*"using AUTO"*) mapped_warning=true ;;
            *) mapped_warning=false ;;
        esac
        assertTrue "legacy ${value} warning names the old and effective value" "$mapped_warning"

        case "$output" in
            *"TUN routing mode migration"*) readme_hint=true ;;
            *) readme_hint=false ;;
        esac
        assertTrue "legacy ${value} warning points at the README migration" "$readme_hint"
    done

    rm -f "$outfile"
    export ADGUARD_TUN_ROUTING_MODE="$previous"
}

test_mapped_routing_value_passes_validation() {
    local previous="${ADGUARD_TUN_ROUTING_MODE:-AUTO}"
    local rc=0

    export ADGUARD_TUN_ROUTING_MODE="TUN_ONLY"
    config_normalize >/dev/null 2>&1 || true
    config_validate >/dev/null 2>&1 || rc=$?
    assertEquals "mapped routing value passes validation" 0 "$rc"

    export ADGUARD_TUN_ROUTING_MODE="$previous"
}

test_unknown_routing_value_is_still_rejected() {
    local previous="${ADGUARD_TUN_ROUTING_MODE:-AUTO}"
    local rc=0

    export ADGUARD_TUN_ROUTING_MODE="TUN_AND_PROXY"
    config_normalize >/dev/null 2>&1 || rc=$?
    assertEquals "unknown routing value is still rejected" 1 "$rc"

    export ADGUARD_TUN_ROUTING_MODE="$previous"
}

# =============================================================================
# Persistent identity (opt-in) — config-level defaults and validation
# =============================================================================

test_persistent_identity_default_is_false() {
    unset ADGUARD_PERSISTENT_IDENTITY

    config_export_defaults

    assertEquals "ADGUARD_PERSISTENT_IDENTITY default should be false" \
        "false" "${ADGUARD_PERSISTENT_IDENTITY}"
}

test_persistent_identity_normalize_case_insensitive() {
    export ADGUARD_PERSISTENT_IDENTITY="True"
    config_normalize
    assertEquals "True normalizes to true" \
        "true" "${ADGUARD_PERSISTENT_IDENTITY}"

    export ADGUARD_PERSISTENT_IDENTITY="FALSE"
    config_normalize
    assertEquals "FALSE normalizes to false" \
        "false" "${ADGUARD_PERSISTENT_IDENTITY}"
}

test_persistent_identity_invalid_value_rejected() {
    export ADGUARD_PERSISTENT_IDENTITY="yes"
    if config_validate; then
        assertTrue "ADGUARD_PERSISTENT_IDENTITY=yes must fail validation" false
    else
        assertTrue "ADGUARD_PERSISTENT_IDENTITY=yes rejected" true
    fi
    unset ADGUARD_PERSISTENT_IDENTITY
}

# =============================================================================
# ADGUARD_VPN_STARTUP_GRACE_SECONDS — bounded_int validation
# =============================================================================

test_startup_grace_default_is_30() {
    unset ADGUARD_VPN_STARTUP_GRACE_SECONDS
    config_export_defaults
    assertEquals "grace default should be 30" \
        "30" "${ADGUARD_VPN_STARTUP_GRACE_SECONDS}"
}

test_startup_grace_boundaries_accepted() {
    export ADGUARD_VPN_STARTUP_GRACE_SECONDS=0
    if config_validate; then
        assertTrue "0 should be valid" true
    else
        assertTrue "0 should be valid" false
    fi

    export ADGUARD_VPN_STARTUP_GRACE_SECONDS=600
    if config_validate; then
        assertTrue "600 should be valid" true
    else
        assertTrue "600 should be valid" false
    fi

    unset ADGUARD_VPN_STARTUP_GRACE_SECONDS
}

test_startup_grace_rejects_out_of_range() {
    export ADGUARD_VPN_STARTUP_GRACE_SECONDS=-1
    if config_validate; then
        assertTrue "-1 must fail" false
    else
        assertTrue "-1 rejected" true
    fi

    export ADGUARD_VPN_STARTUP_GRACE_SECONDS=601
    if config_validate; then
        assertTrue "601 must fail" false
    else
        assertTrue "601 rejected" true
    fi

    export ADGUARD_VPN_STARTUP_GRACE_SECONDS=abc
    if config_validate; then
        assertTrue "non-integer must fail" false
    else
        assertTrue "non-integer rejected" true
    fi

    export ADGUARD_VPN_STARTUP_GRACE_SECONDS="3.14"
    if config_validate; then
        assertTrue "fractional must fail" false
    else
        assertTrue "fractional rejected" true
    fi

    unset ADGUARD_VPN_STARTUP_GRACE_SECONDS
}

# =============================================================================
# Optional keys: config_export_defaults / config_normalize / config_validate
# must leave an unset optional variable genuinely unset, and a non-empty
# value must be validated and exported normally. This is the regression that
# keeps ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL able to inherit
# ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL through process boundaries.
# =============================================================================

test_optional_key_stays_unset_after_export_defaults() {
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
    config_export_defaults

    # The variable must be empty (not "8") so a child process can detect
    # the unset state and apply the global fallback.
    if [ -z "${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL+x}" ]; then
        assertTrue "ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL must stay unset" true
    else
        assertTrue "leaked default value: '${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL}'" false
    fi
}

test_optional_key_stays_unset_after_normalize() {
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
    config_normalize

    if [ -z "${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL+x}" ]; then
        assertTrue "normalize must not export an unset optional key" true
    else
        assertTrue "normalize leaked: '${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL}'" false
    fi
}

test_optional_key_validates_when_empty() {
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
    if config_validate; then
        assertTrue "empty optional key must pass validation" true
    else
        assertTrue "empty optional key must NOT fail validation" false
    fi
}

test_optional_key_validates_when_set() {
    export ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL=15
    if config_validate; then
        assertTrue "non-empty optional key with valid value must pass" true
    else
        assertTrue "valid value 15 was rejected" false
    fi
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
}

test_optional_key_rejects_invalid_value() {
    export ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL=abc
    if config_validate; then
        assertTrue "invalid value must fail" false
    else
        assertTrue "invalid value rejected" true
    fi
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
}

# Parent -> child inheritance simulation: this is the production failure
# mode the review caught. With global=30, ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
# unset, and config_bootstrap run, a child process must see the variable
# as unset so the kill switch detector applies its global fallback.
test_optional_key_survives_parent_child_boundary() {
    # Simulate the PID-1 -> kill switch child boundary.
    # Parent runs config_bootstrap (as docker-entrypoint does); the child
    # inherits the parent's environment and sources killswitch_detector.sh.
    local child_effective_interval
    child_effective_interval=$( \
        ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL=30 \
        bash -c '
            set +u
            export HOME="${HOME:-/tmp}"
            unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
            # Parent step: run the same bootstrap the entrypoint runs.
            source "'"${PROJECT_DIR}"'/scripts/lib/logging.sh" 2>/dev/null
            source "'"${PROJECT_DIR}"'/scripts/lib/error_handling.sh" 2>/dev/null
            source "'"${PROJECT_DIR}"'/scripts/lib/config.sh" 2>/dev/null
            config_export_defaults >/dev/null 2>&1
            config_normalize >/dev/null 2>&1
            # Confirm the parent did not leak a default.
            if [ -n "${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL+x}" ]; then
                printf "LEAKED_%s" "${ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL}"
                exit 0
            fi
            # Child step: source the detector under the inherited env and
            # read the resolved SOCKS interval. It should fall back to 30.
            source "'"${PROJECT_DIR}"'/scripts/lib/network.sh" 2>/dev/null
            source "'"${PROJECT_DIR}"'/scripts/lib/vpn_status.sh" 2>/dev/null
            source "'"${PROJECT_DIR}"'/scripts/lib/killswitch_detector.sh" 2>/dev/null
            printf "%s" "${KS_SOCKS_CHECK_INTERVAL}"
        ')

    assertEquals "child must resolve SOCKS interval from global (30)" \
        "30" "$child_effective_interval"
    unset ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL
    unset ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL
}

SHUNIT2="${SCRIPT_DIR}/lib/shunit2"
if [ ! -f "$SHUNIT2" ]; then
    mkdir -p "${SCRIPT_DIR}/lib"
    curl -fsSL -o "$SHUNIT2" \
        "https://raw.githubusercontent.com/kward/shunit2/master/shunit2"
    chmod +x "$SHUNIT2"
fi
# shellcheck source=/dev/null
source "$SHUNIT2"

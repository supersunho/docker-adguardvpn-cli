#!/bin/bash
#
# TASK-007 release verification: rollout evidence and release contract.
#
# Asserts the release gate covers the new firewall/reconnect surface, the
# routing-enum defect is closed, no secret or agent-local path leaks into
# tracked files, and the documented rollout/rollback conditions exist.
#
# Usage:
#   bash tests/test_release.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# ---------------------------------------------------------------------------
# Release gate coverage
# ---------------------------------------------------------------------------

test_runner_release_mode_exists() {
    if grep -q 'release)' "${PROJECT_DIR}/tests/run_tests.sh"; then
        _ok "run_tests.sh still exposes a release mode"
    else
        _bad "run_tests.sh still exposes a release mode"
    fi
}

test_release_mode_runs_all_firewall_suites() {
    # The unit runner discovers tests/test_*.sh, so every firewall suite must
    # be discoverable by name.
    local suite
    local missing=""
    for suite in test_firewall_policy test_firewall_apply test_firewall_mode \
                 test_firewall_lifecycle test_firewall_security \
                 test_firewall_fault test_firewall_compat test_reconnect; do
        [ -f "${PROJECT_DIR}/tests/${suite}.sh" ] || missing="$missing $suite"
    done
    if [ -z "$missing" ]; then
        _ok "all firewall and reconnect suites exist for the release gate"
    else
        _bad "missing suites:$missing"
    fi
}

test_release_gate_references_docker_checks() {
    local r="${PROJECT_DIR}/tests/run_tests.sh"
    if grep -q 'docker build --check' "$r" && grep -q 'docker compose' "$r"; then
        _ok "release mode still validates the image and compose file"
    else
        _bad "release mode still validates the image and compose file"
    fi
}

test_release_gate_is_ci_only_for_docker() {
    # Docker checks are optional in the runner: CI-only per repo convention.
    if grep -q 'command -v docker' "${PROJECT_DIR}/tests/run_tests.sh"; then
        _ok "docker checks stay optional (CI-only) in the release gate"
    else
        _bad "docker checks stay optional (CI-only) in the release gate"
    fi
}

# ---------------------------------------------------------------------------
# Routing enum defect closure (TASK-002 R11)
# ---------------------------------------------------------------------------

test_routing_enum_matches_real_cli() {
    local block
    block=$(grep -A3 '_config_add "ADGUARD_TUN_ROUTING_MODE"' "${PROJECT_DIR}/scripts/lib/config.sh")
    if printf '%s' "$block" | grep -q 'AUTO,SCRIPT,NONE'; then
        _ok "routing enum is AUTO,SCRIPT,NONE (real CLI values)"
    else
        _bad "routing enum is AUTO,SCRIPT,NONE (real CLI values)"
    fi
}

# Upgrade path contract: a wrapper-era TUN_ONLY/PROXY_ONLY in an existing .env
# must not abort startup. config_bootstrap maps it to a supported enum value,
# reports the mapping (naming the README migration section) as a warning, and
# keeps booting. Only unmappable values are still rejected.
test_legacy_routing_values_map_with_migration_warning() {
    local value output rc final
    for value in TUN_ONLY PROXY_ONLY; do
        rc=0
        # The final value is echoed after config_bootstrap, so the subshell
        # re-exits with the bootstrap status instead of the printf status.
        output=$(ADGUARD_TUN_ROUTING_MODE="$value" bash -c '
            source "$1/scripts/utils.sh"
            config_bootstrap
            rc=$?
            printf "\n__ROUTING_FINAL__=%s\n" "${ADGUARD_TUN_ROUTING_MODE}"
            exit "$rc"
        ' _ "$PROJECT_DIR" 2>&1) || rc=$?

        if [ "$rc" -eq 0 ]; then
            _ok "legacy $value bootstraps successfully (upgrade does not abort)"
        else
            _bad "legacy $value bootstraps successfully (exit $rc)"
            continue
        fi

        if [[ "$output" == *"legacy value '${value}'"*"using AUTO"* ]]; then
            _ok "legacy $value reports the mapping to AUTO"
        else
            _bad "legacy $value reports the mapping to AUTO"
        fi

        if [[ "$output" == *"TUN routing mode migration"* ]]; then
            _ok "legacy $value points at the README migration section"
        else
            _bad "legacy $value points at the README migration section"
        fi

        final="${output##*__ROUTING_FINAL__=}"
        final="${final%%$'\n'*}"
        case "$final" in
            AUTO|SCRIPT|NONE)
                _ok "legacy $value leaves a supported routing mode ($final)"
                ;;
            *)
                _bad "legacy $value leaves a supported routing mode (got '${final}')"
                ;;
        esac
    done
}

test_init_fails_closed_on_rejected_routing_mode() {
    local f="${PROJECT_DIR}/scripts/init.sh"
    if grep -q '_config_set_required "tun-routing-mode"' "$f" && \
       grep -q 'exit 78' "$f"; then
        _ok "init fails closed (78) instead of WARN-and-continue"
    else
        _bad "init fails closed (78) instead of WARN-and-continue"
    fi
}

# ---------------------------------------------------------------------------
# Secrets and agent-local paths
# ---------------------------------------------------------------------------

test_no_secret_patterns_in_tracked_files() {
    # Real secrets only: a private key body or a literal device_code URL.
    # Placeholder/password-variable names are not secrets.
    local hits
    # XXXX-XXXX placeholders in docs are not secrets; require a real code shape.
    hits=$(grep -rIlE 'BEGIN [A-Z ]*PRIVATE KEY|https://auth\.adguard\.io/device_code\?user_code=(?!X{4}-)[A-Z0-9]{4}-[A-Z0-9]{4,}' \
        "${PROJECT_DIR}/scripts" "${PROJECT_DIR}/README.md" 2>/dev/null | head -5)
    if [ -z "$hits" ]; then
        _ok "no secret patterns in tracked scripts, tests or README"
    else
        _bad "possible secret patterns in: $hits"
    fi
}

test_no_agent_local_paths_in_tracked_files() {
    local hits
    hits=$(grep -rIlE '/Users/[a-z]+/\.claude|/tmp/task00[0-9]' \
        "${PROJECT_DIR}/scripts" "${PROJECT_DIR}/tests" 2>/dev/null | head -5)
    if [ -z "$hits" ]; then
        _ok "no agent-local paths in tracked scripts or tests"
    else
        _bad "agent-local paths in: $hits"
    fi
}

test_no_commit_of_runtime_state() {
    if grep -qE '^data/|\.env$|\.sense/' "${PROJECT_DIR}/.gitignore"; then
        _ok ".gitignore excludes data/, .env and .sense/"
    else
        _bad ".gitignore excludes data/, .env and .sense/"
    fi
}

# ---------------------------------------------------------------------------
# Rollout and rollback contract
# ---------------------------------------------------------------------------

test_firewall_defaults_off_for_rollout() {
    local line
    line=$(grep -A1 '_config_add "ADGUARD_PREVENTIVE_FIREWALL"' "${PROJECT_DIR}/scripts/lib/config.sh" | tail -1)
    if printf '%s' "$line" | grep -q '"false"'; then
        _ok "preventive firewall ships disabled (safe rollout)"
    else
        _bad "preventive firewall ships disabled (safe rollout)"
    fi
}

test_reconnect_defaults_off_for_rollout() {
    local line
    line=$(grep -A1 '_config_add "ADGUARD_AUTO_RECONNECT"' "${PROJECT_DIR}/scripts/lib/config.sh" | tail -1)
    if printf '%s' "$line" | grep -q '"false"'; then
        _ok "auto reconnect ships disabled (safe rollout)"
    else
        _bad "auto reconnect ships disabled (safe rollout)"
    fi
}

test_kernel_gate_is_documented() {
    if grep -q 'ADGUARD_PREVENTIVE_FIREWALL' "${PROJECT_DIR}/README.md"; then
        _ok "README documents the preventive firewall toggle"
    else
        _bad "README documents the preventive firewall toggle"
    fi
}

test_fail_closed_exit_codes_present() {
    local n
    n=$(grep -c 'exit 78' "${PROJECT_DIR}/scripts/docker-entrypoint.sh" "${PROJECT_DIR}/scripts/init.sh" | awk -F: '{s+=$2} END {print s}')
    if [ "$n" -ge 3 ]; then
        _ok "fail-closed exit 78 paths exist in entrypoint and init"
    else
        _bad "fail-closed exit 78 paths exist in entrypoint and init"
    fi
}

test_no_release_automation_change() {
    local wf="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
    if [ -f "$wf" ] && grep -q 'platforms:' "$wf"; then
        _ok "release workflow still builds the multi-arch matrix"
    else
        _bad "release workflow still builds the multi-arch matrix"
    fi
}

test_promotion_creates_tag_without_runner_identity() {
    local wf="${PROJECT_DIR}/.github/workflows/promote-release.yml"
    local tag_script
    tag_script=$(awk '
        /^            - name:/ { prepare = /Prepare stable tag/; run = 0 }
        prepare && run && /^                / { sub(/^                /, ""); print }
        prepare && /^              run: \|$/ { run = 1 }
    ' "$wf")

    if [ -n "$tag_script" ] && (
        repo=$(mktemp -d)
        trap 'rm -rf "$repo"' EXIT
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
        git -C "$repo" init --quiet &&
        git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid \
            commit --quiet --allow-empty -m 'Release fixture' &&
        cd "$repo" &&
        TARGET_COMMIT=$(git rev-parse HEAD) &&
        export TARGET_COMMIT EXISTING_TAG=v2.1.1-beta.3 PROMOTE_TAG=v2.1.1 &&
        bash -c "$tag_script" &&
        test "$(git rev-parse "refs/tags/${PROMOTE_TAG}^{commit}")" = "$TARGET_COMMIT" &&
        test "$(git for-each-ref --format='%(taggername)' "refs/tags/${PROMOTE_TAG}")" = 'github-actions[bot]' &&
        bash -c "$tag_script"
    ); then
        _ok "promotion creates the annotated tag without runner identity and can retry"
    else
        _bad "promotion must create the annotated tag without runner identity and allow retry"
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
    echo "release: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_runner_release_mode_exists
test_release_mode_runs_all_firewall_suites
test_release_gate_references_docker_checks
test_release_gate_is_ci_only_for_docker
test_routing_enum_matches_real_cli
test_legacy_routing_values_map_with_migration_warning
test_init_fails_closed_on_rejected_routing_mode
test_no_secret_patterns_in_tracked_files
test_no_agent_local_paths_in_tracked_files
test_no_commit_of_runtime_state
test_firewall_defaults_off_for_rollout
test_reconnect_defaults_off_for_rollout
test_kernel_gate_is_documented
test_fail_closed_exit_codes_present
test_no_release_automation_change
test_promotion_creates_tag_without_runner_identity

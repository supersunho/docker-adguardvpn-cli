#!/bin/bash
#
# AdGuard VPN CLI — Test runner
#
# Runs all unit tests and shell checks.
#
# Usage:
#   bash tests/run_tests.sh           # run all tests
#   bash tests/run_tests.sh unit      # run unit tests only
#   bash tests/run_tests.sh shellcheck # run shellcheck only

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PASS=0
FAIL=0

echo "=========================================="
echo " AdGuard VPN CLI — Test Suite"
echo "=========================================="
echo ""

# --- ShellCheck -------------------------------------------------------------

run_shellcheck() {
    if ! command -v shellcheck &>/dev/null; then
        echo "[SKIP] ShellCheck not installed (install via apt/brew: 'brew install shellcheck')"
        return 0
    fi

    echo "[CHECK] Running ShellCheck on all shell scripts..."
    local errors=0

    while IFS= read -r -d '' script; do
        # Older ShellCheck versions need the CI severity on the command line.
        if shellcheck --severity=error -x -P "$(dirname "$script")" "$script" 2>&1; then
            echo "  OK: ${script}"
        else
            echo "  FAIL: ${script}"
            errors=$((errors + 1))
        fi
    done < <(find "$PROJECT_DIR" -name '*.sh' -print0)

    if [ "$errors" -eq 0 ]; then
        echo "[PASS] ShellCheck: all scripts pass"
        PASS=$((PASS + 1))
    else
        echo "[FAIL] ShellCheck: ${errors} script(s) have issues"
        FAIL=$((FAIL + 1))
    fi
}

# --- Unit tests -------------------------------------------------------------

# run_test_file <path> <name> — run one test file, keep all of its output and
# return its real exit status.  The previous `bash file | tail -5` both dropped
# the exit status (the pipeline status came from tail) and cut the FAIL lines a
# gate log needs to diagnose the failure.
run_test_file() {
    local test_file="$1" test_name="$2" log rc=0 skips=0
    log="$(mktemp "${TEST_LOG_DIR:-${TMPDIR:-/tmp}}/adguardvpn-${test_name}.XXXXXX")" || {
        echo "  ERROR: cannot create a log file for ${test_name}"
        return 1
    }

    bash "$test_file" >"$log" 2>&1 || rc=$?

    skips=$(grep -cE '^[[:space:]]*SKIP:' "$log" 2>/dev/null || true)
    skips="${skips:-0}"

    if [ "$rc" -eq 0 ]; then
        # An explicit SKIP is not a pass: keep the reason in the gate log.
        grep -E '^[[:space:]]*SKIP:' "$log" | sed 's/^/    /' || true
        tail -n 3 "$log" | sed 's/^/    /'
        rm -f "$log"
        [ "$skips" -eq 0 ] || echo "  SKIP: ${test_name} (${skips} case(s) skipped)"
        return 0
    fi

    echo "  exit status: ${rc}"
    # Print everything: the gate log must keep the FAIL lines and their detail.
    sed 's/^/    /' "$log"
    echo "  --- failing cases: ${test_name} ---"
    grep -E '^[[:space:]]*(FAIL|SKIP):' "$log" | sed 's/^[[:space:]]*/    /' || true
    echo "  --- full output kept in ${log} ---"
    return "$rc"
}

run_unit_tests() {
    echo "[TEST] Running unit tests (shunit2)..."
    local errors=0

    while IFS= read -r -d '' test_file; do
        local test_name
        test_name="$(basename "$test_file")"
        echo "  Running: ${test_name}..."

        if run_test_file "$test_file" "$test_name"; then
            echo "  PASS: ${test_name}"
        else
            echo "  FAIL: ${test_name}"
            errors=$((errors + 1))
        fi
    done < <(find "$SCRIPT_DIR" -name 'test_*.sh' -not -name 'run_tests.sh' -print0)

    if [ "$errors" -eq 0 ]; then
        echo "[PASS] All unit tests pass"
        PASS=$((PASS + 1))
    else
        echo "[FAIL] ${errors} test(s) failed"
        FAIL=$((FAIL + 1))
    fi
}

# --- Main -------------------------------------------------------------------

case "${1:-all}" in
    unit)
        run_unit_tests
        ;;
    shellcheck)
        run_shellcheck
        ;;
    all)
        run_shellcheck
        run_unit_tests
        ;;
    release)
        run_shellcheck
        run_unit_tests

        # Optional: actionlint
        if command -v actionlint &>/dev/null; then
            echo "[CHECK] Running actionlint..."
            if actionlint "${PROJECT_DIR}/.github/workflows/"*.yml; then
                echo "[PASS] actionlint passed"
                PASS=$((PASS + 1))
            else
                echo "[FAIL] actionlint found issues"
                FAIL=$((FAIL + 1))
            fi
        fi

        # Optional: Dockerfile check
        if command -v docker &>/dev/null; then
            echo "[CHECK] Validating Dockerfile..."
            if docker build --check "${PROJECT_DIR}" 2>&1; then
                echo "[PASS] Dockerfile validation passed"
                PASS=$((PASS + 1))
            else
                echo "[FAIL] Dockerfile validation failed"
                FAIL=$((FAIL + 1))
            fi
        fi

        # Optional: Compose config check
        if command -v docker &>/dev/null; then
            echo "[CHECK] Validating docker-compose.yml..."
            compose_check_dir=$(mktemp -d)
            cp "${PROJECT_DIR}/docker-compose.yml" "${compose_check_dir}/docker-compose.yml"
            cp "${PROJECT_DIR}/.env.example" "${compose_check_dir}/.env"
            if docker compose --project-directory "$compose_check_dir" \
                --env-file "${compose_check_dir}/.env" \
                -f "${compose_check_dir}/docker-compose.yml" config --quiet 2>&1; then
                echo "[PASS] Compose configuration is valid"
                PASS=$((PASS + 1))
            else
                echo "[FAIL] Compose configuration is invalid"
                FAIL=$((FAIL + 1))
            fi
            rm -rf "$compose_check_dir"
        fi
        ;;
    *)
        echo "Usage: $0 [unit|shellcheck|all|release]"
        exit 1
        ;;
esac

echo ""
echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

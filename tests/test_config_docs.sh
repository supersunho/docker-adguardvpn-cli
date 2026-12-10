#!/bin/bash
set -euo pipefail

# Test: Configuration documentation drift
#
# Validates that:
#   - scripts/generate-dotenv.sh produces .env.example byte-for-byte
#   - No deprecated variable names exist in docs or .env.example
#   - ADGUARD_SHOW_LOG_LEVEL and ADGUARD_MAX_WAIT_TIME are documented
#   - The README environment table matches the config schema by name and
#     default (structural, not a per-variable grep)
#   - Backup artifacts are removed
#   - .gitignore covers *.bak and *.bak2
#
# Usage:  bash tests/test_config_docs.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0

# =============================================================================
# Test 1: generate-dotenv.sh output matches .env.example byte-for-byte
# =============================================================================

test_dotenv_generated_exact() {
    local tmpfile
    tmpfile=$(mktemp)
    # shellcheck disable=SC2064  # intentional: expand tmpfile now (local var)
    trap "rm -f '${tmpfile}'" RETURN

    if ! command -v diff &>/dev/null; then
        echo "  SKIP: diff not available"
        PASS=$((PASS + 1))
        return
    fi

    bash "${PROJECT_DIR}/scripts/generate-dotenv.sh" > "$tmpfile" 2>/dev/null

    if diff "$tmpfile" "${PROJECT_DIR}/.env.example" >/dev/null 2>&1; then
        echo "  PASS: generate-dotenv.sh output matches .env.example byte-for-byte"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: .env.example is out of sync with schema (run scripts/generate-dotenv.sh > .env.example)"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 2: No ADGUARD_LOG_LEVEL (old name) in README or .env.example
# =============================================================================

test_no_deprecated_log_level() {
    local found=0

    if grep -q 'ADGUARD_LOG_LEVEL' "${PROJECT_DIR}/README.md" 2>/dev/null; then
        echo "  FAIL: README.md still references ADGUARD_LOG_LEVEL (should be ADGUARD_SHOW_LOG_LEVEL)"
        found=1
    fi

    if grep -q 'ADGUARD_LOG_LEVEL' "${PROJECT_DIR}/.env.example" 2>/dev/null; then
        echo "  FAIL: .env.example still references ADGUARD_LOG_LEVEL (should be ADGUARD_SHOW_LOG_LEVEL)"
        found=1
    fi

    if [ "$found" -eq 0 ]; then
        echo "  PASS: No deprecated ADGUARD_LOG_LEVEL in docs"
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + found))
    fi
}

# =============================================================================
# Test 3: No ADGUARD_DEBUG_LOGGING in README or .env.example
# =============================================================================

test_no_deprecated_debug_logging() {
    local found=0

    if grep -q 'ADGUARD_DEBUG_LOGGING' "${PROJECT_DIR}/README.md" 2>/dev/null; then
        echo "  FAIL: README.md still references ADGUARD_DEBUG_LOGGING"
        found=1
    fi

    if grep -q 'ADGUARD_DEBUG_LOGGING' "${PROJECT_DIR}/.env.example" 2>/dev/null; then
        echo "  FAIL: .env.example still references ADGUARD_DEBUG_LOGGING"
        found=1
    fi

    if [ "$found" -eq 0 ]; then
        echo "  PASS: No deprecated ADGUARD_DEBUG_LOGGING in docs"
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + found))
    fi
}

# =============================================================================
# Test 4: ADGUARD_SHOW_LOG_LEVEL is documented in README
# =============================================================================

test_show_log_level_documented() {
    if grep -q 'ADGUARD_SHOW_LOG_LEVEL' "${PROJECT_DIR}/README.md" 2>/dev/null; then
        echo "  PASS: ADGUARD_SHOW_LOG_LEVEL is documented in README"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ADGUARD_SHOW_LOG_LEVEL missing from README"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 5: ADGUARD_MAX_WAIT_TIME is documented in README and .env.example
# =============================================================================

test_max_wait_time_documented() {
    local found_readme=false
    local found_dotenv=false

    if grep -q 'ADGUARD_MAX_WAIT_TIME' "${PROJECT_DIR}/README.md" 2>/dev/null; then
        found_readme=true
    fi

    if grep -q 'ADGUARD_MAX_WAIT_TIME' "${PROJECT_DIR}/.env.example" 2>/dev/null; then
        found_dotenv=true
    fi

    if [ "$found_readme" = true ] && [ "$found_dotenv" = true ]; then
        echo "  PASS: ADGUARD_MAX_WAIT_TIME is in README and .env.example"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ADGUARD_MAX_WAIT_TIME missing from $([ $found_readme = false ] && echo 'README ')$([ $found_dotenv = false ] && echo '.env.example')"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 6: No PUID/PGID in .env.example (build-time only)
# =============================================================================

test_no_puid_pgid_in_dotenv() {
    local found=0

    if grep -q '^PUID=' "${PROJECT_DIR}/.env.example" 2>/dev/null; then
        echo "  FAIL: .env.example contains PUID (should be build-time only)"
        found=1
    fi

    if grep -q '^PGID=' "${PROJECT_DIR}/.env.example" 2>/dev/null; then
        echo "  FAIL: .env.example contains PGID (should be build-time only)"
        found=1
    fi

    if [ "$found" -eq 0 ]; then
        echo "  PASS: No PUID/PGID in .env.example"
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + found))
    fi
}

# =============================================================================
# Test 7: Backup files are removed
# =============================================================================

test_backup_files_removed() {
    local found=0

    if [ -f "${PROJECT_DIR}/scripts/lib/killswitch_detector.sh.bak" ]; then
        echo "  FAIL: killswitch_detector.sh.bak still exists"
        found=1
    fi

    if [ -f "${PROJECT_DIR}/scripts/lib/killswitch_detector.sh.bak2" ]; then
        echo "  FAIL: killswitch_detector.sh.bak2 still exists"
        found=1
    fi

    if [ "$found" -eq 0 ]; then
        echo "  PASS: Backup files (.bak) have been removed"
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + found))
    fi
}

# =============================================================================
# Test 8: .gitignore covers *.bak and *.bak2
# =============================================================================

test_gitignore_covers_backups() {
    local gitignore="${PROJECT_DIR}/.gitignore"

    if grep -q '^\*\.bak$' "$gitignore" 2>/dev/null && grep -q '^\*\.bak2$' "$gitignore" 2>/dev/null; then
        echo "  PASS: .gitignore covers *.bak and *.bak2"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: .gitignore missing *.bak or *.bak2 entries"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 9: PUID/PGID removed from config schema
# =============================================================================

test_puid_pgid_not_in_schema() {
    local config="${PROJECT_DIR}/scripts/lib/config.sh"

    if grep -q '_config_add "PUID"' "$config" 2>/dev/null; then
        echo "  FAIL: PUID still in config schema (should be Docker build-arg only)"
        FAIL=$((FAIL + 1))
    elif grep -q '_config_add "PGID"' "$config" 2>/dev/null; then
        echo "  FAIL: PGID still in config schema (should be Docker build-arg only)"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: PUID/PGID removed from config schema"
        PASS=$((PASS + 1))
    fi
}

# =============================================================================
# Test 10: README environment table matches the config schema
# =============================================================================
#
# The README table is the user-facing source for names and defaults, and the
# config schema is the source of truth.  Compare both directions so a deleted
# row, a stale row, or a changed default fails here instead of drifting.

test_readme_env_table_matches_schema() {
    local tmpdir
    tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064  # intentional: expand tmpdir now (local var)
    trap "rm -rf '${tmpdir}'" RETURN

    local schema_rows="${tmpdir}/schema.tsv"
    local readme_rows="${tmpdir}/readme.tsv"
    local report="${tmpdir}/report.tsv"

    if ! (
        # shellcheck source=../scripts/lib/config.sh
        source "${PROJECT_DIR}/scripts/lib/config.sh"
        for key in "${_CONFIG_KEYS[@]}"; do
            default="${_CONFIG_DEFAULT[$key]}"
            # Optional keys render as an empty value in .env.example, so the
            # documented default is empty rather than the schema fallback.
            if [ -n "${_CONFIG_OPTIONAL[$key]:-}" ]; then
                default=""
            fi
            printf '%s\t%s\n' "$key" "$default"
        done
    ) > "$schema_rows" 2>/dev/null; then
        echo "  FAIL: could not read the config schema from scripts/lib/config.sh"
        FAIL=$((FAIL + 1))
        return
    fi

    if [ ! -s "$schema_rows" ]; then
        echo "  FAIL: scripts/lib/config.sh declares no config keys"
        FAIL=$((FAIL + 1))
        return
    fi

    if ! grep -qF '| Variable | Description | Default | Allowed values |' "${PROJECT_DIR}/README.md" 2>/dev/null; then
        echo "  FAIL: README.md environment reference table not found (expected header '| Variable | Description | Default | Allowed values |')"
        FAIL=$((FAIL + 1))
        return
    fi

    awk -F'|' '
        /^\| Variable \| Description \| Default \| Allowed values \|/ { in_table = 1; next }
        in_table && /^[[:space:]]*$/ { in_table = 0 }
        in_table && /^<\/details>/ { in_table = 0 }
        in_table {
            var = $2
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", var)
            if (var !~ /^`ADGUARD_[A-Z0-9_]+`$/) next
            gsub(/`/, "", var)
            def = $4
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", def)
            if (def == "_(empty)_") {
                def = ""
            } else {
                gsub(/`/, "", def)
            }
            printf "%s\t%s\n", var, def
        }
    ' "${PROJECT_DIR}/README.md" > "$readme_rows"

    if [ ! -s "$readme_rows" ]; then
        echo "  FAIL: README.md environment table has no parsable ADGUARD_* rows"
        FAIL=$((FAIL + 1))
        return
    fi

    awk -F'\t' '
        function shown(value) { return value == "" ? "_(empty)_" : value }
        FNR == NR { schema[$1] = $2; order[++count] = $1; next }
        {
            if ($1 in seen) {
                printf "DUPLICATE\t%s\t-\t-\n", $1
                next
            }
            seen[$1] = 1
            if (!($1 in schema)) {
                printf "EXTRA\t%s\t-\t-\n", $1
                next
            }
            if ($2 != schema[$1]) {
                printf "DEFAULT\t%s\t%s\t%s\n", $1, shown(schema[$1]), shown($2)
            }
        }
        END {
            for (i = 1; i <= count; i++) {
                if (!(order[i] in seen)) {
                    printf "MISSING\t%s\t%s\t-\n", order[i], shown(schema[order[i]])
                }
            }
        }
    ' "$schema_rows" "$readme_rows" > "$report"

    local failures=0 kind var expected actual
    while IFS=$'\t' read -r kind var expected actual; do
        case "$kind" in
            MISSING)
                printf '  FAIL: README.md environment table is missing %s (schema default %s)\n' \
                    "$var" "$expected"
                failures=$((failures + 1))
                ;;
            EXTRA)
                printf '  FAIL: README.md environment table documents %s, which is not in scripts/lib/config.sh\n' "$var"
                failures=$((failures + 1))
                ;;
            DEFAULT)
                printf '  FAIL: README.md default for %s is %s, schema default is %s\n' \
                    "$var" "$actual" "$expected"
                failures=$((failures + 1))
                ;;
            DUPLICATE)
                printf '  FAIL: README.md environment table documents %s more than once\n' "$var"
                failures=$((failures + 1))
                ;;
        esac
    done < "$report"

    if [ "$failures" -eq 0 ]; then
        echo "  PASS: README.md environment table matches the schema ($(wc -l < "$schema_rows" | tr -d ' ') variables, names and defaults)"
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + failures))
    fi
}

# =============================================================================
# Main
# =============================================================================

echo "=========================================="
echo " Config Documentation Drift Tests"
echo "=========================================="
echo ""

test_dotenv_generated_exact
echo ""
test_no_deprecated_log_level
echo ""
test_no_deprecated_debug_logging
echo ""
test_show_log_level_documented
echo ""
test_max_wait_time_documented
echo ""
test_no_puid_pgid_in_dotenv
echo ""
test_backup_files_removed
echo ""
test_gitignore_covers_backups
echo ""
test_puid_pgid_not_in_schema
echo ""
test_readme_env_table_matches_schema
echo ""

echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

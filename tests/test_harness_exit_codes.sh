#!/bin/bash
#
# Harness exit-code regression: a test file that prints its summary from an
# EXIT trap must publish a failing run as a non-zero exit.
#
# Bash does not take an EXIT trap handler's return value as the script's exit
# status, so a handler that only returns (or ends with `[ "$FAIL" -eq 0 ]`)
# leaves the status at whatever the last test function returned: failures exit
# 0 anyway and run_tests.sh records a green gate.  The three ways of getting
# this wrong are all rejected here:
#
#   * no exit at all (the historic bug)            -> ends with ... instead of exit
#   * an unconditional exit 0                      -> exit of a literal, not a status
#   * an early return, an unconditional status, or
#     no test of the failure counter before exit   -> returns before the exit /
#                                                     never tests $FAIL / ...
#
# The failure counter is discovered from each file's `_bad` helper (`FAIL` in
# every harness at the time of writing, incremented as `FAIL=$((FAIL + 1))`),
# so the rule is not tied to one hard-coded name.  The check is structural, not
# a shell parser: it proves the shape the gate depends on, and the live section
# runs copies of real harnesses with one injected failing case to prove that
# shape has the behaviour.
#
# Usage:
#   bash tests/test_harness_exit_codes.sh

# The generated self-check harnesses are literal text written with echo, so
# ${...} inside single quotes is intentional here, not an expansion mistake.
# shellcheck disable=SC2016

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0
SELF_DIR=""

_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# A repository that silently lost its harnesses would make the static scan pass
# by doing nothing, so the scan must keep finding at least this many handlers.
MIN_HARNESSES=8

# Live check: cheap structural harnesses, run from a throwaway copy of the
# repository with one failing case appended.  They are static checks (no
# nft/docker/network) and do not use git.
LIVE_HARNESSES=(test_firewall_compat.sh test_release.sh)
LIVE_MARK="harness-exit-codes-live-injection"

# ---------------------------------------------------------------------------
# Structural helpers
# ---------------------------------------------------------------------------

# _summary_handlers <file>: print the handler name of every `trap <name> EXIT`.
_summary_handlers() {
    sed -n 's/^[[:space:]]*trap[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]\{1,\}EXIT[[:space:]]*$/\1/p' "$1"
}

# _handler_body <file> <handler>: print the statements inside the handler's
# braces (a one-line `name() { ...; }` definition is printed whole).
_handler_body() {
    awk -v want="$2()" '
        !inside && substr($0, 1, length(want)) == want {
            if ($0 ~ /\}[[:space:]]*$/) { print; exit }
            inside = 1
            next
        }
        inside {
            if ($0 == "}") { exit }
            print
        }
    ' "$1"
}

# _failure_counter <file>: the variable the `_bad` helper increments, or empty
# when the file has no such helper.  A different helper name is tried too so a
# harness that renames `_bad` is not silently exempted.
_failure_counter() {
    local body
    body="$(_handler_body "$1" _bad)"
    [ -n "$body" ] || body="$(_handler_body "$1" _fail)"
    [ -n "$body" ] || return 0
    printf '%s\n' "$body" |
        sed -n 's/.*\$(([[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\).*/\1/p' |
        head -1
}

# _handler_verdict <file> <handler> <counter>: print why the handler cannot
# publish a failing run, or nothing when it can.
_handler_verdict() {
    local file="$1" handler="$2" counter="$3"
    local body last statusvar exit_re counter_re cmp_line assign_line assign_text assign_value

    body="$(_handler_body "$file" "$handler")"
    if [ -z "$body" ]; then
        printf 'is not defined'
        return 0
    fi

    # R2: the last statement must be `exit "$var"` (or exit $var).  A literal
    # `exit 0` and a trailing `return "$status"` both fail here.
    last="$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*(#.*)?$' | tail -n 1)"
    exit_re="^[[:space:]]*exit[[:space:]]+[\"']?\\\$[A-Za-z_][A-Za-z0-9_]*[\"']?[[:space:]]*$"
    if ! printf '%s' "$last" | grep -qE "$exit_re"; then
        printf "ends with '%s' instead of an exit of the status variable" \
            "$(printf '%s' "$last" | sed 's/^[[:space:]]*//')"
        return 0
    fi
    statusvar="$(printf '%s' "$last" | sed -n 's/.*\$\([A-Za-z_][A-Za-z0-9_]*\).*/\1/p')"

    # R3: a return inside the handler can skip the exit on a failing path.
    if printf '%s\n' "$body" | grep -qE '^[[:space:]]*return([[:space:]]|$)'; then
        printf 'returns from the handler, so the exit can be skipped on a failure'
        return 0
    fi

    # R4/R5: the failure counter must be tested against a non-zero value.
    if [ -z "$counter" ]; then
        printf 'has no failure counter to test (no _bad helper incrementing one)'
        return 0
    fi
    counter_re="\\\$\\{?${counter}\\}?"
    cmp_line="$(printf '%s\n' "$body" |
        grep -nE "$counter_re" |
        grep -E '(-ne|-gt|!=)[[:space:]]*0|-eq[[:space:]]*0.*\|\|' |
        head -1 | cut -d: -f1)"
    if [ -z "$cmp_line" ]; then
        printf 'never tests $%s, so a failing run cannot change its status' "$counter"
        return 0
    fi

    # R6: the last assignment to the status variable must be a non-zero literal
    # and must be reached after that test.  This rejects a counter test whose
    # branch never sets the status, and a later `status=0` that undoes it.
    assign_line="$(printf '%s\n' "$body" |
        grep -nE "^[[:space:]]*(local[[:space:]]+)?${statusvar}=" |
        tail -1 | cut -d: -f1)"
    assign_text="$(printf '%s\n' "$body" |
        grep -E "^[[:space:]]*(local[[:space:]]+)?${statusvar}=" |
        tail -1)"
    assign_value="${assign_text#*=}"
    if ! printf '%s' "$assign_value" | grep -qE '^[1-9][0-9]*[[:space:]]*$'; then
        printf 'never leaves %s at a non-zero value for a failing run' "$statusvar"
        return 0
    fi
    if [ "$assign_line" -le "$cmp_line" ]; then
        printf 'sets %s to non-zero before testing $%s' "$statusvar" "$counter"
        return 0
    fi

    return 0
}

# ---------------------------------------------------------------------------
# Static: every EXIT-trap summary handler must publish a failing run
# ---------------------------------------------------------------------------

echo "[harness] scanning EXIT-trap summary handlers"

checked=0
for file in "$SCRIPT_DIR"/test_*.sh; do
    [ -f "$file" ] || continue
    rel="${file#"$SCRIPT_DIR"/}"
    handlers="$(_summary_handlers "$file")"
    [ -n "$handlers" ] || continue
    counter="$(_failure_counter "$file")"
    while IFS= read -r handler; do
        [ -n "$handler" ] || continue
        checked=$((checked + 1))
        reason="$(_handler_verdict "$file" "$handler" "$counter")"
        if [ -z "$reason" ]; then
            _ok "${rel}: '${handler}' exits with the failing status (counter ${counter:-none})"
        else
            _bad "${rel}: '${handler}' ${reason}"
        fi
    done <<<"$handlers"
done

if [ "$checked" -lt "$MIN_HARNESSES" ]; then
    _bad "discovered only ${checked} EXIT-trap handler(s), expected at least ${MIN_HARNESSES}"
else
    _ok "discovered ${checked} EXIT-trap handler(s)"
fi

# ---------------------------------------------------------------------------
# Synthetic self-check: the rule must predict real bash behaviour, and must
# reject each wrong shape on its own.  The harnesses are generated here so the
# check does not depend on any repository file.
# ---------------------------------------------------------------------------

echo "[harness] self-checking the rule against generated harnesses"

SELF_DIR="$(mktemp -d "${TMPDIR:-/tmp}/harness-exit-codes-XXXXXX")"

# _write_fake_harness <path> <kind> <failing-cases>
_write_fake_harness() {
    local path="$1" kind="$2" failures="$3"
    {
        echo 'set -uo pipefail'
        echo 'PASS=0'
        echo 'FAIL=0'
        echo '_ok() { PASS=$((PASS + 1)); }'
        echo '_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }'
        echo 'test_summary() {'
        case "$kind" in
            legacy)
                echo '    echo "fake: ${PASS} passed, ${FAIL} failed"'
                echo '    [ "$FAIL" -eq 0 ]'
                ;;
            return-status)
                echo '    local status=$?'
                echo '    echo "fake: ${PASS} passed, ${FAIL} failed"'
                echo '    if [ "$FAIL" -ne 0 ]; then'
                echo '        status=1'
                echo '    fi'
                echo '    return "$status"'
                ;;
            exit-zero)
                echo '    echo "fake: ${PASS} passed, ${FAIL} failed"'
                echo '    exit 0'
                ;;
            no-counter)
                echo '    local status=$?'
                echo '    echo "fake: ${PASS} passed, ${FAIL} failed"'
                echo '    exit "$status"'
                ;;
            fixed)
                echo '    local status=$?'
                echo '    echo "fake: ${PASS} passed, ${FAIL} failed"'
                echo '    if [ "$FAIL" -ne 0 ]; then'
                echo '        status=1'
                echo '    fi'
                echo '    exit "$status"'
                ;;
        esac
        echo '}'
        echo 'trap test_summary EXIT'
        echo '_ok "passing case"'
        if [ "$failures" -gt 0 ]; then
            echo '_bad "injected failing case"'
        fi
    } >"$path"
}

# _fake_exit <kind> <failing-cases>: write the harness and return its exit code.
_fake_exit() {
    local path="$SELF_DIR/$1.sh" rc=0
    _write_fake_harness "$path" "$1" "$2"
    bash "$path" >/dev/null 2>&1 || rc=$?
    printf '%s' "$rc"
}

# _fake_verdict <kind>: the static rule's verdict for that generated harness.
_fake_verdict() {
    _handler_verdict "$SELF_DIR/$1.sh" test_summary "$(_failure_counter "$SELF_DIR/$1.sh")"
}

# The wrong shapes really do exit 0, so the rule is not guarding a non-issue.
for kind in legacy return-status exit-zero no-counter; do
    rc="$(_fake_exit "$kind" 1)"
    if [ "$rc" -eq 0 ]; then
        _ok "${kind} harness really swallows a failing case (exit 0)"
    else
        _bad "${kind} harness exited ${rc}; the bug it models did not reproduce"
    fi
done

rc="$(_fake_exit fixed 1)"
if [ "$rc" -eq 1 ]; then
    _ok "fixed harness reports a failing case as exit 1"
else
    _bad "fixed harness exited ${rc}, expected 1"
fi

rc="$(_fake_exit fixed 0)"
if [ "$rc" -eq 0 ]; then
    _ok "fixed harness still exits 0 when every case passes"
else
    _bad "fixed harness exited ${rc} on a passing run, expected 0"
fi

# Each rule must reject its own case, and accept the fixed harness.
for kind in legacy return-status exit-zero no-counter; do
    if [ -n "$(_fake_verdict "$kind")" ]; then
        _ok "the rule rejects the ${kind} harness"
    else
        _bad "the rule accepted the ${kind} harness"
    fi
done

if [ -z "$(_fake_verdict fixed)" ]; then
    _ok "the rule accepts the fixed harness"
else
    _bad "the rule rejects the fixed harness it must accept"
fi

# ---------------------------------------------------------------------------
# Live: an injected failing case in copies of real harnesses must reach the
# exit status.  The copies live in a throwaway repository copy; the working
# tree is never touched.
# ---------------------------------------------------------------------------

echo "[harness] running injected copies of real harnesses"

if cp -a "$REPO_ROOT" "$SELF_DIR/repo" 2>"$SELF_DIR/cp.err"; then
    rm -rf "$SELF_DIR/repo/.git"
    _ok "copied the repository for the live harness check"
else
    _bad "could not copy the repository: $(tail -n 1 "$SELF_DIR/cp.err")"
fi

for live in "${LIVE_HARNESSES[@]}"; do
    if [ ! -f "$SCRIPT_DIR/$live" ]; then
        _bad "live harness ${live} is missing"
        continue
    fi
    if ! cp -p "$SCRIPT_DIR/$live" "$SELF_DIR/repo/tests/$live"; then
        _bad "could not stage the live copy of ${live}"
        continue
    fi
    printf '\n_bad "%s"\n' "$LIVE_MARK" >>"$SELF_DIR/repo/tests/$live"
    live_rc=0
    # Run from the copy's root: these harnesses resolve repository paths from
    # the working directory, so the copy must look like a checkout.
    ( cd "$SELF_DIR/repo" && bash "tests/$live" ) >"$SELF_DIR/${live}.log" 2>&1 || live_rc=$?
    if ! grep -q "$LIVE_MARK" "$SELF_DIR/${live}.log" 2>/dev/null; then
        _bad "${live}: the injected case never ran, so its exit code proves nothing"
    elif [ "$live_rc" -eq 0 ]; then
        _bad "${live}: an injected failing case still exited 0 (the gate would read green)"
    else
        _ok "${live}: an injected failing case exits ${live_rc}"
    fi
done

# ---------------------------------------------------------------------------

# A trap that only returns does not publish its status, so the summary must
# exit explicitly.  $? is preserved: an earlier non-zero status is never reset
# to 0.  Cleaning the scratch directory first keeps the previous behaviour.
test_summary() {
    local status=$?
    if [ -n "$SELF_DIR" ]; then
        rm -rf "$SELF_DIR"
    fi
    echo ""
    echo "harness_exit_codes: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

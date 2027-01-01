#!/bin/bash
set -uo pipefail

# Test: the wrapper keeps the browser device-code link while its code is valid,
# and bounds login attempts.
#
# Runs the real OAuth functions from scripts/init.sh against a mock CLI that
# keeps its pending code in DATA_DIR/adguardvpn-cli.conf.  Each MOCK value is
# the shell code one login call runs after loading that code.
#
# Usage: bash tests/test_login_link_reuse.sh [test_function ...]
# INIT_SH=<path> runs the suite against another copy of init.sh.

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PROJECT_DIR
export INIT_SH="${INIT_SH:-${PROJECT_DIR}/scripts/init.sh}"
ROOT="$(mktemp -d /tmp/agvpn-link-test-XXXXXX)"

PASS=0
FAIL=0
T="" RC=0 OUT="" BG_PID=""

cleanup() {
    local f pid
    [ -z "$BG_PID" ] || kill -KILL -- "-$BG_PID" 2>/dev/null
    for f in "$ROOT"/*/pids; do
        [ -f "$f" ] || continue
        while read -r pid; do kill -KILL "$pid" 2>/dev/null; done < "$f"
    done
    rm -rf "$ROOT"
}
trap 'cleanup' EXIT # cleanup only; the summary below sets the exit status

check() {
    local label="$1"
    shift
    if "$@"; then
        echo "  PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${label}"
        printf '%s\n' "$OUT" | tail -n 25 | sed 's/^/    | /'
        FAIL=$((FAIL + 1))
    fi
}
has() { grep -qF -- "$1" <<< "$OUT"; }
lacks() { ! has "$1"; }
is() { [ "$1" = "$2" ] || { echo "    expected '$2', got '$1'"; return 1; }; }

conf() { cat "$T/data/adguardvpn-cli.conf" 2>/dev/null || echo absent; }
calls() { wc -l < "$T/calls" 2>/dev/null | tr -d ' '; }
delays() { tr '\n' ' ' < "$T/delays" 2>/dev/null; }
elapsed() { cat "$T/elapsed" 2>/dev/null || echo 999; }
# The link on a wrapper (log_force) line, not the raw CLI relay.
shown() { grep -cE "\] \[INFO\] \[[^]]+\]   https://auth\.adguard\.io/device_code\?user_code=$1\$" "$T/out"; }
untouched() {
    [ "$(cat "$T/data/session.json")" = session ] && [ "$(cat "$T/data/.auth-failures")" = 1 ]
}
live() {
    local state
    state="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
    [ -n "$state" ] && [ "${state#Z}" = "$state" ]
}
all_dead() {
    local pid
    [ -s "$T/pids" ] || { echo "    no pid recorded"; return 1; }
    sleep 0.5
    while read -r pid; do
        ! live "$pid" || { echo "    live pid $pid"; return 1; }
    done < "$T/pids"
}

new_case() {
    T="$(mktemp -d "$ROOT/case-XXXXXX")"
    mkdir -p "$T/bin" "$T/data"
    echo session > "$T/data/session.json"
    echo 1 > "$T/data/.auth-failures"

    cat > "$T/bin/adguardvpn-cli" <<'MOCK'
#!/bin/bash
[ "${1:-}" = login ] || exit 0
echo x >> "$T/calls"
n=$(wc -l < "$T/calls" | tr -d ' ')
conf="$DATA_DIR/adguardvpn-cli.conf"
[ -s "$conf" ] || echo "LINK-$n" > "$conf"
code=$(cat "$conf")
link() {
    printf 'The following link will be available for %s seconds: https://auth.adguard.io/device_code?user_code=%s\n' \
        "${1:-1799}" "${2:-$code}"
}
record() { echo $$ >> "$T/pids"; }
eval "${MOCK:-link; exit 11}"
MOCK
    chmod +x "$T/bin/adguardvpn-cli"

    cat > "$T/runner.sh" <<'RUNNER'
#!/bin/bash
set -uo pipefail
export PATH="$T/bin:$PATH" DATA_DIR="$T/data" AUTH_FAILURE_FILE="$T/data/.auth-failures"
export ADGUARD_PERSISTENT_IDENTITY=false ADGUARD_AUTH_RESET_AFTER_FAILURES=5
export ADGUARD_SHOW_LOG=false ADGUARD_SHOW_LOG_LEVEL=ERROR
source "$PROJECT_DIR/scripts/lib/logging.sh"
source <(sed -n '/^_clear_auth_failures() {/,/^# Authentication$/p' "$INIT_SH")
source <(sed -n '/^_init_shutdown() {/,/^}/p' "$INIT_SH")
trap _init_shutdown TERM INT
_oauth_login_banner() { :; }
[ "${NO_PTY:-0}" = 0 ] || _AUTH_LOGIN_PTY_SUPPORTED=false
if [ "${REAL_SLEEP:-0}" = 0 ]; then
    # Polls and retry delays are shortened; delays are recorded.
    sleep() {
        if [ "$1" -ge 2 ]; then
            echo "$1" >> "$T/delays"
            [ "$1" -lt "${REAL_DELAY_FROM:-999}" ] || exec sleep "$1"
            command sleep "${DELAY:-0.05}"
        else
            command sleep 0.05
        fi
    }
fi
if [ "${LATE_URL:-0}" = 1 ]; then
    # The CLI prints its link only after the last poll has read the output.
    kill() {
        if [ "$1" = -0 ] && [ ! -e "$T/late-done" ]; then
            : > "$T/late-go"
            while [ ! -e "$T/late-done" ]; do command sleep 0.01; done
            command sleep 0.1
            return 1
        fi
        builtin kill "$@"
    }
fi
start=$SECONDS
rc=0
_oauth_login > "$T/out" 2>&1 || rc=$?
echo "$((SECONDS - start))" > "$T/elapsed"
exit "$rc"
RUNNER
}

start() {
    set -m
    env T="$T" "$@" bash "$T/runner.sh" 2>/dev/null &
    BG_PID=$!
    set +m
}

# Bounded wait for the runner; sets RC and OUT.  124 means it had to be killed.
finish() {
    local waited=0 limit="${1:-150}"
    while live "$BG_PID" && [ "$waited" -lt "$limit" ]; do
        sleep 0.1
        waited=$((waited + 1))
    done
    if live "$BG_PID"; then
        kill -KILL -- "-$BG_PID" 2>/dev/null
        wait "$BG_PID" 2>/dev/null
        RC=124
    else
        RC=0
        wait "$BG_PID" || RC=$?
    fi
    BG_PID=""
    OUT="$(cat "$T/out" 2>/dev/null)"
}

run() { start "$@"; finish; }

wait_for() {
    local i
    for ((i = 0; i < 80; i++)); do
        grep -qF -- "$1" "$2" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}

test_same_link_across_early_exit_and_restart() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=3
    check "early exit 11 is retried" is "$(calls)" 3
    check "the same link is shown on every attempt" is "$(shown LINK-1)" 3
    check "no replacement link is requested" lacks "user_code=LINK-2"
    check "reuse is announced" has "The same link is still valid."
    check "pending code is kept when the run ends" is "$(conf)" LINK-1
    check "session and counter are untouched" untouched

    run ADGUARD_AUTH_TIMEOUT=10 MOCK='link; exit 0'
    check "restart with the same data succeeds" is "$RC" 0
    check "restart shows the pending link" has "user_code=LINK-1"
}

test_retries_continue_until_the_budget_is_spent() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=60 MOCK='link; [ $n -lt 8 ] && exit 11; exit 0'
    check "no default attempt cap while a code is pending" is "$(calls)" 8
    check "a later attempt can still succeed" is "$RC" 0

    new_case
    run ADGUARD_AUTH_TIMEOUT=3
    check "ends at the total budget" has "Authentication timed out after 3s"
    check "code is kept at the budget limit" is "$(conf)" LINK-1
}

test_new_link_from_the_cli_is_shown() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=2 \
        MOCK='echo LINK-$n > "$conf"; link 1799 LINK-$n; exit 11'
    check "first link shown" has "user_code=LINK-1"
    check "different link shown" has "user_code=LINK-2"
    check "a different link is not called the same" lacks "The same link is still valid."
}

# check_code <label> <kept|cleared> <reason or empty> <mock>
check_code() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=1 MOCK="$4"
    if [ "$2" = kept ]; then
        check "$1: code kept" is "$(conf)" "${3:-LINK-1}"
    else
        check "$1: code cleared" is "$(conf)" absent
        check "$1: reason logged" has "$3; clearing the cached device code"
        check "$1: summary does not claim the configuration was kept" lacks "CLI configuration"
    fi
    check "$1: session and counter untouched" untouched
}

test_lifetime_decides_whether_the_code_is_kept() {
    local unknown="Device code lifetime is unknown"
    local expiring="Device code expired or is about to expire"
    local url='https://auth.adguard.io/device_code?user_code='
    check_code "30s left" cleared "$expiring" 'link 30; exit 11'
    check_code "40s left" kept "" 'link 40; exit 11'
    check_code "86400s" kept "" 'link 86400; exit 11'
    check_code "86401s" cleared "$unknown" 'link 86401; exit 11'
    check_code "leading zero" cleared "$unknown" 'link 01799; exit 11'
    check_code "no lifetime" cleared "$unknown" "echo '${url}LINK-1'; exit 11"
    check_code "lifetime on another line" cleared "$unknown" \
        "echo 'available for 1799 seconds:'; echo '${url}LINK-1'; exit 11"
    check_code "unrelated later lifetime" kept "" \
        'link; echo "Another prompt is available for 5 seconds."; exit 11'
    check_code "CR and ANSI inside the code" kept "" \
        "printf 'available for 1799 seconds: ${url}LI\\033[1mNK\\033[0m-1\\r\\n'; exit 11"
    check "ANSI does not truncate the shown link" is "$(shown LINK-1)" 1
}

test_reuse_note_needs_a_usable_lifetime() {
    local second
    for second in "echo https://auth.adguard.io/device_code?user_code=\$code" "link 20"; do
        new_case
        run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=2 \
            MOCK="if [ \$n = 1 ]; then link; else $second; fi; exit 11"
        check "no same-link note for: ${second%% *}" lacks "The same link is still valid."
        check "that code is cleared" is "$(conf)" absent
    done
}

test_code_expiring_during_the_delay_is_replaced() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=2 DELAY=3 MOCK='link 32; exit 11'
    check "margin used up by the delay gives a new link" has "user_code=LINK-2"
}

test_explicit_denial_clears_code_and_counts() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=1 \
        MOCK='link; echo "authentication failed: access denied"; exit 11'
    check "code cleared" is "$(conf)" absent
    check "reason logged" has "Authentication was denied; clearing the cached device code"
    check "counter advances" is "$(cat "$T/data/.auth-failures")" 2
    check "session kept below the threshold" [ -f "$T/data/session.json" ]
}

test_repeatedly_dead_code_is_replaced() {
    local dead='if [ $n != 1 ] && [ $n != 5 ]; then exit 11; fi; link; [ $n = 5 ] && exit 0; exit 11'
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 MOCK="$dead"
    check "recovers with a new link" is "$RC" 0
    check "three dead attempts, then the new link" has "user_code=LINK-5"
    check "reason logged" has "The cached device code failed immediately"

    # A transient error between dead attempts breaks the run of three.
    new_case
    run ADGUARD_AUTH_TIMEOUT=30 OAUTH_MAX_ATTEMPTS=5 \
        MOCK='[ $n = 1 ] && link; [ $n = 3 ] && echo "network is unreachable"; exit 11'
    check "transient error keeps the code" is "$(conf)" LINK-1
    check "no dead-code clearing" lacks "failed immediately"
    check "session and counter untouched" untouched
}

test_retry_delays() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=60 OAUTH_MAX_ATTEMPTS=6
    check "pending code: 2s to 10s" is "$(delays)" "2 4 8 10 10 "
    check "explicit attempt cap is strict" is "$(calls)" 6

    new_case
    run ADGUARD_AUTH_TIMEOUT=900 MOCK='exit 11'
    check "no code: exponential to 30s" is "$(delays)" "2 4 8 16 30 "
    check "stops after six rapid failures" has "Authentication failed after 6 attempts"
    check "session and counter untouched" untouched
}

test_link_printed_after_the_last_poll_is_shown() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=10 NO_PTY=1 LATE_URL=1 \
        MOCK='while [ ! -e "$T/late-go" ]; do sleep 0.01; done; link; : > "$T/late-done"; exit 0'
    check "late link attempt succeeds" is "$RC" 0
    check "late link is shown" is "$(shown LINK-1)" 1
}

# Deadline bound: total + 2s cleanup grace + 1s.
test_term_resistant_cli_is_bounded() {
    local no_pty signals
    for no_pty in 0 1; do
        # Under a PTY a CLI ignoring both TERM and HUP can outlive script(1).
        signals=TERM
        [ "$no_pty" = 0 ] || signals='TERM HUP'
        new_case
        run ADGUARD_AUTH_TIMEOUT=4 REAL_SLEEP=1 NO_PTY="$no_pty" \
            MOCK="trap '' $signals; record; link; exec sleep 300"
        check "NO_PTY=$no_pty: fails at the deadline" has "Authentication timed out after 4s"
        check "NO_PTY=$no_pty: within the bound ($(elapsed)s)" [ "$(elapsed)" -le 7 ]
        check "NO_PTY=$no_pty: one attempt" is "$(calls)" 1
        check "NO_PTY=$no_pty: CLI is gone" all_dead
        check "NO_PTY=$no_pty: session and counter untouched" untouched
    done
}

test_success_during_cleanup_is_success() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=10 OAUTH_ATTEMPT_WINDOW=3 REAL_SLEEP=1 NO_PTY=1 \
        MOCK='trap ": > \"$T/termed\"; exit 0" TERM; while :; do sleep 0.1; done'
    check "the CLI was stopped at the window" [ -e "$T/termed" ]
    check "exit status 0 wins over the timeout" is "$RC" 0
    check "no timeout is logged for a success" lacks "Login timed out"
}

test_valid_link_is_not_cut_at_the_window() {
    local no_pty
    for no_pty in 0 1; do
        new_case
        run ADGUARD_AUTH_TIMEOUT=20 OAUTH_ATTEMPT_WINDOW=3 REAL_SLEEP=1 NO_PTY="$no_pty" \
            MOCK='link; sleep 5; exit 0'
        check "NO_PTY=$no_pty: approved after the window" is "$RC" 0
        check "NO_PTY=$no_pty: in the same process" is "$(calls)" 1
        check "NO_PTY=$no_pty: not stopped" lacks "Login timed out"
    done
}

test_attempt_without_usable_link_is_cut_at_the_window() {
    local output
    for output in ':' 'echo https://auth.adguard.io/device_code?user_code=$code'; do
        new_case
        run ADGUARD_AUTH_TIMEOUT=20 OAUTH_ATTEMPT_WINDOW=1 OAUTH_MAX_ATTEMPTS=1 REAL_SLEEP=1 \
            MOCK="$output; exec sleep 30"
        check "${output%% *}: cut at the window" has "Login timed out"
        check "${output%% *}: well before the budget ($(elapsed)s)" [ "$(elapsed)" -le 5 ]
    done
}

test_repeated_link_without_lifetime_keeps_the_expiry() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=20 OAUTH_ATTEMPT_WINDOW=3 REAL_SLEEP=1 \
        MOCK='link; sleep 2; echo https://auth.adguard.io/device_code?user_code=$code; sleep 3; exit 0'
    check "approved past the window" is "$RC" 0
    check "in the same process" is "$(calls)" 1
    check "not stopped" lacks "Login timed out"
    check "code is not cleared" is "$(conf)" LINK-1
}

# Also shows that re-reading one line on each poll does not move the expiry.
test_attempt_ends_when_the_code_expires() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=20 OAUTH_MAX_ATTEMPTS=1 REAL_SLEEP=1 MOCK='link 3; exec sleep 30'
    check "cut at code expiry ($(elapsed)s)" [ "$(elapsed)" -le 7 ]
    check "expired code is cleared" is "$(conf)" absent
}

test_later_lifetime_for_the_same_link_updates_the_expiry() {
    new_case
    run ADGUARD_AUTH_TIMEOUT=20 OAUTH_MAX_ATTEMPTS=1 REAL_SLEEP=1 \
        MOCK='link; sleep 2; link 2; exec sleep 30'
    check "cut at the shorter expiry ($(elapsed)s)" [ "$(elapsed)" -le 8 ]
    check "that code is cleared" is "$(conf)" absent
    check "the link is not announced again" is "$(shown LINK-1)" 1
}

# Real script(1) exits 0 on TERM even though the login did not succeed.
test_stopped_pty_attempt_is_not_success() {
    new_case
    cat > "$T/bin/script" <<'STUB'
#!/bin/bash
[ "$2" = true ] && exit 0
trap 'exit 0' TERM
while :; do sleep 0.1; done
STUB
    chmod +x "$T/bin/script"
    run ADGUARD_AUTH_TIMEOUT=10 OAUTH_ATTEMPT_WINDOW=1 OAUTH_MAX_ATTEMPTS=1 REAL_SLEEP=1
    check "a timed-out PTY attempt fails" is "$RC" 1
    check "the timeout is logged" has "Login timed out"
    check "no success is reported" lacks "completed successfully"
}

test_slow_pty_probe_and_startup_stay_in_bound() {
    new_case
    printf '#!/bin/bash\nexec sleep 30\n' > "$T/bin/script"
    chmod +x "$T/bin/script"
    run ADGUARD_AUTH_TIMEOUT=2 REAL_SLEEP=1
    check "hung probe: ends within the bound ($(elapsed)s)" [ "$(elapsed)" -le 5 ]
    check "hung probe: reports the timeout" has "Authentication timed out after 2s"

    new_case
    printf '#!/bin/bash\nsleep 2\nexit 1\n' > "$T/bin/script"
    chmod +x "$T/bin/script"
    run ADGUARD_AUTH_TIMEOUT=5 REAL_SLEEP=1 MOCK='sleep 1; link; exec sleep 300'
    check "slow probe and CLI startup: link shown" has "user_code=LINK-1"
    check "slow probe and CLI startup: within the bound ($(elapsed)s)" [ "$(elapsed)" -le 8 ]
}

# check_stopped <label> <limit in tenths>
check_stopped() {
    kill -TERM "$BG_PID"
    finish "$2"
    check "$1: exits with 143" is "$RC" 143
}

test_sigterm_during_attempt() {
    new_case
    start ADGUARD_AUTH_TIMEOUT=60 REAL_SLEEP=1 MOCK="trap '' TERM; record; link; exec sleep 300"
    check "attempt started" wait_for "user_code=LINK-1" "$T/out"
    check_stopped "during an attempt" 30
    check "during an attempt: CLI is gone" all_dead
}

test_sigterm_during_retry_delay() {
    local group
    new_case
    start ADGUARD_AUTH_TIMEOUT=60 REAL_DELAY_FROM=8 MOCK='exit 11'
    check "8s retry delay reached" wait_for 8 "$T/delays"
    group="$BG_PID"
    check_stopped "during a retry delay" 30
    check "during a retry delay: no process left" \
        [ -z "$(ps -eo pgid=,stat= | awk -v g="$group" '$1 == g && $2 !~ /^Z/')" ]
}

echo "=========================================="
echo " Login Link Reuse Tests"
echo "=========================================="
echo ""

if [ "$#" -eq 0 ]; then
    # shellcheck disable=SC2046  # one function name per word
    set -- $(declare -F | awk '$3 ~ /^test_/ {print $3}')
fi
for _test_name in "$@"; do
    echo "# ${_test_name}"
    "$_test_name"
done

echo ""
echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

#!/bin/bash
set -uo pipefail

# Test: AdGuard VPN CLI app.log stream level filter.
#
# Exercises log_filter_stream() from scripts/lib/logging.sh (U1-U20):
#   - DEBUG/INFO/WARN/ERROR threshold matrix (including TRACE/WARNING/FATAL)
#   - CLI-specific ADGUARD_CLI_LOG_LEVEL override and inheritance
#   - substring safety: words like debug/trace/info inside a message do not
#     decide visibility; the header level does
#   - multi-line record inheritance (error bodies stay, INFO bodies hide)
#   - unknown level tokens, orphan lines, ISO/general date-separator
#     timestamps, leading whitespace, and colon-parameter ANSI CSI variants
#     fail open
#   - ANSI CSI prefixes, CRLF, blank lines and final partial lines
#   - the harmless IPv6 UDP_SOCKET "Network unreachable (101)" ERROR is hidden
#     below DEBUG, only as a single line, with near misses left visible
#   - real AdGuard VPN CLI sample fixture, byte-preserving output
#   - no per-line delay (FIFO line appears before EOF)
#   - the source app.log is never modified
#   - throughput correctness, throughput performance, set -e, and
#     log()/log_force() regressions
#
# Usage: bash tests/test_log_filter.sh

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="${PROJECT_DIR}/tests/fixtures/issue22_app_log_sample.log"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/agvpn-log-filter-test-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"

# A caller's optional CLI-specific level must not leak into the matrix.
unset ADGUARD_CLI_LOG_LEVEL

PASS=0
FAIL=0

pass() {
    echo "  PASS: $1"
    PASS=$((PASS + 1))
}

fail() {
    echo "  FAIL: $1"
    FAIL=$((FAIL + 1))
}

# Run the filter with an explicit threshold and compare stdout byte-for-byte.
# A nonzero exit or any stderr output fails the case.
assert_filter() {
    local name="$1" threshold="$2" input="$3" expected="$4"
    local out="${TMP}/out" err="${TMP}/err"
    local rc=0

    ADGUARD_SHOW_LOG_LEVEL="$threshold" log_filter_stream "$threshold" \
        < "$input" > "$out" 2> "$err" || rc=$?

    if [ "$rc" -ne 0 ]; then
        fail "${name} (exit ${rc})"
        return
    fi
    if [ -s "$err" ]; then
        fail "${name} (unexpected stderr)"
        return
    fi
    if cmp -s "$expected" "$out"; then
        pass "$name"
    else
        fail "$name"
        diff -u "$expected" "$out" | sed -n '1,20p' || true
    fi
}

# Build a canonical record header.  Keeps the padding used by the real CLI
# (INFO/WARN have two spaces after the token, ERROR/DEBUG one).
hdr() {
    local ts="$1" level="$2" module="$3"
    printf '13.12.2026 %s %-5s [10] %s ' "$ts" "$level" "$module"
}

echo "=========================================="
echo " AdGuard VPN log filter tests"
echo "=========================================="
echo ""

# =============================================================================
# U1-U4: threshold matrix
# =============================================================================

D_LINE="$(hdr '05:00:00.000001' DEBUG MOD)debug message"
T_LINE="$(hdr '05:00:00.000002' TRACE MOD)trace message"
I_LINE="$(hdr '05:00:00.000003' INFO MOD)info message"
W_LINE="$(hdr '05:00:00.000004' WARN MOD)warn message"
WN_LINE="$(hdr '05:00:00.000005' WARNING MOD)warning message"
E_LINE="$(hdr '05:00:00.000006' ERROR MOD)error message"
F_LINE="$(hdr '05:00:00.000007' FATAL MOD)fatal message"
C_LINE="$(hdr '05:00:00.000008' CRITICAL MOD)critical message"

printf '%s\n' "$D_LINE" "$T_LINE" "$I_LINE" "$W_LINE" "$WN_LINE" "$E_LINE" "$F_LINE" "$C_LINE" > "${TMP}/matrix.in"

printf '%s\n' "$D_LINE" "$T_LINE" "$I_LINE" "$W_LINE" "$WN_LINE" "$E_LINE" "$F_LINE" "$C_LINE" > "${TMP}/matrix.debug.expected"
printf '%s\n' "$I_LINE" "$W_LINE" "$WN_LINE" "$E_LINE" "$F_LINE" "$C_LINE" > "${TMP}/matrix.info.expected"
printf '%s\n' "$W_LINE" "$WN_LINE" "$E_LINE" "$F_LINE" "$C_LINE" > "${TMP}/matrix.warn.expected"
printf '%s\n' "$E_LINE" "$F_LINE" "$C_LINE" > "${TMP}/matrix.error.expected"

assert_filter "U1 DEBUG shows all levels" DEBUG "${TMP}/matrix.in" "${TMP}/matrix.debug.expected"
assert_filter "U2 INFO hides DEBUG/TRACE" INFO "${TMP}/matrix.in" "${TMP}/matrix.info.expected"
assert_filter "U3 WARN hides INFO and below" WARN "${TMP}/matrix.in" "${TMP}/matrix.warn.expected"
assert_filter "U4 ERROR hides WARN and below" ERROR "${TMP}/matrix.in" "${TMP}/matrix.error.expected"

# =============================================================================
# U5: level-token extensions and case-insensitive tokens
# =============================================================================

{
    printf '%s\n' "$T_LINE" "$D_LINE"
    printf '13.12.2026 05:00:00.000009 info  [10] MOD lowercase info\n'
    printf '%s\n' "$WN_LINE" "$E_LINE" "$F_LINE" "$C_LINE"
} > "${TMP}/tokens.in"

sed -n '4,7p' "${TMP}/tokens.in" > "${TMP}/tokens.warn.expected"
sed -n '5,7p' "${TMP}/tokens.in" > "${TMP}/tokens.error.expected"

assert_filter "U5 WARN accepts WARNING/FATAL/CRITICAL tokens" WARN "${TMP}/tokens.in" "${TMP}/tokens.warn.expected"
assert_filter "U5 ERROR accepts FATAL/CRITICAL tokens" ERROR "${TMP}/tokens.in" "${TMP}/tokens.error.expected"

printf '13.12.2026 05:00:00.000009 info  [10] MOD lowercase info\n' > "${TMP}/lower-token.in"
printf '13.12.2026 05:00:00.000009 info  [10] MOD lowercase info\n' > "${TMP}/lower-token.expected"
assert_filter "U5 lowercase token passes its own level" INFO "${TMP}/lower-token.in" "${TMP}/lower-token.expected"

# =============================================================================
# U6: substring safety
# =============================================================================

{
    printf '%s\n' "$E_LINE"
    printf 'error body mentions debug trace info and must stay\n'
    printf '%s\n' "$I_LINE"
    printf 'info body mentions debug trace info and must hide\n'
} > "${TMP}/substring.in"

sed -n '1,2p' "${TMP}/substring.in" > "${TMP}/substring.error.expected"
assert_filter "U6 ERROR body with debug/trace/info words stays" ERROR "${TMP}/substring.in" "${TMP}/substring.error.expected"
assert_filter "U6 WARN hides INFO body with those words" WARN "${TMP}/substring.in" "${TMP}/substring.error.expected"

# =============================================================================
# U7: multi-line record inheritance
# =============================================================================

{
    printf '%s\n' "$I_LINE"
    printf 'info continuation\n'
    printf '\n'
    printf '%s\n' "$E_LINE"
    printf 'error continuation\n'
    printf '\n'
} > "${TMP}/multi.in"

sed -n '4,6p' "${TMP}/multi.in" > "${TMP}/multi.warn.expected"
cp "${TMP}/multi.in" "${TMP}/multi.info.expected"

assert_filter "U7 WARN keeps ERROR body and hides INFO body" WARN "${TMP}/multi.in" "${TMP}/multi.warn.expected"
assert_filter "U7 INFO keeps both multi-line records" INFO "${TMP}/multi.in" "${TMP}/multi.info.expected"

# =============================================================================
# U8: unknown level and orphan line fail open
# =============================================================================

{
    printf 'orphan line before any record\n'
    printf '13.12.2026 05:00:00.000010 NOTALEVEL [10] MOD unknown-level\n'
    printf 'body inherited from unknown level\n'
    printf '%s\n' "$D_LINE"
} > "${TMP}/unknown.in"

sed -n '1,3p' "${TMP}/unknown.in" > "${TMP}/unknown.expected"
assert_filter "U8 unknown level and orphan line fail open" ERROR "${TMP}/unknown.in" "${TMP}/unknown.expected"

{
    printf '13.12.2026 05:00:00.000 [10] MOD future-format\n'
    printf 'future-format body\n'
} > "${TMP}/future.in"
cp "${TMP}/future.in" "${TMP}/future.expected"
assert_filter "U8 unrecognized timestamped header format fails open" ERROR "${TMP}/future.in" "${TMP}/future.expected"

# A hidden INFO record must not swallow a following unknown-level record.
{
    printf '%s\n' "$I_LINE"
    printf 'hidden-info-body\n'
    printf '13.12.2026 05:00:00.000011 NOTALEVEL [10] MOD unknown-after-info\n'
    printf 'unknown-after-info body\n'
} > "${TMP}/unknown-after-info.in"
sed -n '3,4p' "${TMP}/unknown-after-info.in" > "${TMP}/unknown-after-info.expected"
assert_filter "U8 unknown header/body after hidden INFO stays visible" WARN "${TMP}/unknown-after-info.in" "${TMP}/unknown-after-info.expected"

# =============================================================================
# U9: ANSI CSI prefix is parsed, original bytes preserved
# =============================================================================

RED=$'\033[31m'
GREEN=$'\033[32m'
RESET=$'\033[0m'

printf '%s\n' "${RED}${I_LINE}${RESET}" "${GREEN}${W_LINE}${RESET}" > "${TMP}/ansi.in"
printf '%s\n' "${GREEN}${W_LINE}${RESET}" > "${TMP}/ansi.expected"
assert_filter "U9 ANSI-prefixed INFO hides, WARN prints original bytes" WARN "${TMP}/ansi.in" "${TMP}/ansi.expected"

# =============================================================================
# U10: CRLF parsed, CR preserved on output
# =============================================================================

printf '%s\r\n%s\r\n' "$I_LINE" "$W_LINE" > "${TMP}/crlf.in"
printf '%s\r\n' "$W_LINE" > "${TMP}/crlf.expected"
assert_filter "U10 CRLF line is parsed and printed unchanged" WARN "${TMP}/crlf.in" "${TMP}/crlf.expected"

# =============================================================================
# U11: blank lines and final partial line
# =============================================================================

printf '%s\n\npartial-final-line' "$W_LINE" > "${TMP}/partial.in"
printf '%s\n\npartial-final-line' "$W_LINE" > "${TMP}/partial.expected"
assert_filter "U11 final partial line is emitted without a newline" WARN "${TMP}/partial.in" "${TMP}/partial.expected"

printf '\n' > "${TMP}/blank.in"
printf '\n' > "${TMP}/blank.expected"
assert_filter "U11 orphan blank line is shown" ERROR "${TMP}/blank.in" "${TMP}/blank.expected"

# =============================================================================
# U12: default threshold and lowercase threshold argument
# =============================================================================

printf '%s\n' "$D_LINE" "$I_LINE" "$W_LINE" "$E_LINE" > "${TMP}/default.in"
printf '%s\n' "$I_LINE" "$W_LINE" "$E_LINE" > "${TMP}/default.info.expected"
printf '%s\n' "$W_LINE" "$E_LINE" > "${TMP}/default.warn.expected"

(
    unset ADGUARD_SHOW_LOG_LEVEL
    log_filter_stream < "${TMP}/default.in" > "${TMP}/default.out" 2> "${TMP}/default.err"
) || true
if cmp -s "${TMP}/default.info.expected" "${TMP}/default.out" && [ ! -s "${TMP}/default.err" ]; then
    pass "U12 unset threshold defaults to INFO"
else
    fail "U12 unset threshold defaults to INFO"
fi

ADGUARD_SHOW_LOG_LEVEL=ERROR log_filter_stream warn \
    < "${TMP}/default.in" > "${TMP}/lower-warn.out" 2> "${TMP}/lower-warn.err" || true
if cmp -s "${TMP}/default.warn.expected" "${TMP}/lower-warn.out" && [ ! -s "${TMP}/lower-warn.err" ]; then
    pass "U12 lowercase 'warn' argument overrides env"
else
    fail "U12 lowercase 'warn' argument overrides env"
fi

# =============================================================================
# U19: forwarded CLI-specific level (ADGUARD_CLI_LOG_LEVEL)
# =============================================================================

# The CLI-specific level overrides the container level for the forwarded stream.
ADGUARD_SHOW_LOG_LEVEL=INFO ADGUARD_CLI_LOG_LEVEL=WARN log_filter_stream \
    < "${TMP}/default.in" > "${TMP}/cli-warn.out" 2> "${TMP}/cli-warn.err" || true
if cmp -s "${TMP}/default.warn.expected" "${TMP}/cli-warn.out" && \
   [ ! -s "${TMP}/cli-warn.err" ]; then
    pass "U19 ADGUARD_CLI_LOG_LEVEL=WARN overrides container INFO"
else
    fail "U19 ADGUARD_CLI_LOG_LEVEL=WARN overrides container INFO"
fi

# Empty optional value inherits ADGUARD_SHOW_LOG_LEVEL.
ADGUARD_SHOW_LOG_LEVEL=WARN ADGUARD_CLI_LOG_LEVEL="" log_filter_stream \
    < "${TMP}/default.in" > "${TMP}/cli-inherit.out" 2> "${TMP}/cli-inherit.err" || true
if cmp -s "${TMP}/default.warn.expected" "${TMP}/cli-inherit.out" && \
   [ ! -s "${TMP}/cli-inherit.err" ]; then
    pass "U19 empty ADGUARD_CLI_LOG_LEVEL inherits container WARN"
else
    fail "U19 empty ADGUARD_CLI_LOG_LEVEL inherits container WARN"
fi

# The CLI-specific level can also re-enable DEBUG while container logs stay quiet.
ADGUARD_SHOW_LOG_LEVEL=ERROR ADGUARD_CLI_LOG_LEVEL=DEBUG log_filter_stream \
    < "${TMP}/default.in" > "${TMP}/cli-debug.out" 2> "${TMP}/cli-debug.err" || true
if cmp -s "${TMP}/default.in" "${TMP}/cli-debug.out" && \
   [ ! -s "${TMP}/cli-debug.err" ]; then
    pass "U19 ADGUARD_CLI_LOG_LEVEL=DEBUG overrides container ERROR"
else
    fail "U19 ADGUARD_CLI_LOG_LEVEL=DEBUG overrides container ERROR"
fi

# An explicit argument still wins over the CLI-specific environment value.
ADGUARD_CLI_LOG_LEVEL=ERROR log_filter_stream warn \
    < "${TMP}/default.in" > "${TMP}/cli-arg.out" 2> "${TMP}/cli-arg.err" || true
if cmp -s "${TMP}/default.warn.expected" "${TMP}/cli-arg.out" && \
   [ ! -s "${TMP}/cli-arg.err" ]; then
    pass "U19 explicit threshold argument overrides ADGUARD_CLI_LOG_LEVEL"
else
    fail "U19 explicit threshold argument overrides ADGUARD_CLI_LOG_LEVEL"
fi

# =============================================================================
# U13: empty input
# =============================================================================

: > "${TMP}/empty.in"
: > "${TMP}/empty.expected"
assert_filter "U13 empty input yields no output and rc 0" ERROR "${TMP}/empty.in" "${TMP}/empty.expected"

# =============================================================================
# U14: real AdGuard VPN CLI sample fixture
# =============================================================================

if [ -f "$FIXTURE" ]; then
    cp "$FIXTURE" "${TMP}/fixture.debug.expected"
    sed -e '4d' -e '6d' -e '7d' "$FIXTURE" > "${TMP}/fixture.info.expected"
    sed -n '3p;8,12p' "$FIXTURE" > "${TMP}/fixture.warn.expected"
    sed -n '8,12p' "$FIXTURE" > "${TMP}/fixture.error.expected"

    assert_filter "U14 real fixture DEBUG shows every line" DEBUG "$FIXTURE" "${TMP}/fixture.debug.expected"
    assert_filter "U14 real fixture INFO hides DEBUG and the IPv6 UDP_SOCKET error" INFO "$FIXTURE" "${TMP}/fixture.info.expected"
    assert_filter "U14 real fixture WARN keeps WARN/ERROR + error body (hides IPv6 noise)" WARN "$FIXTURE" "${TMP}/fixture.warn.expected"
    assert_filter "U14 real fixture ERROR keeps ERROR + error body (hides IPv6 noise)" ERROR "$FIXTURE" "${TMP}/fixture.error.expected"
else
    fail "U14 fixture missing: ${FIXTURE}"
fi

# =============================================================================
# U15: no output delay (line appears while the writer is still open)
# =============================================================================

if mkfifo "${TMP}/fifo" 2>/dev/null; then
    log_filter_stream WARN < "${TMP}/fifo" > "${TMP}/latency.out" 2> "${TMP}/latency.err" &
    filter_pid=$!
    exec 3> "${TMP}/fifo"
    printf '%s\n' "$I_LINE" >&3
    printf '%s\n' "$W_LINE" >&3

    seen=0
    for _ in {1..40}; do
        if grep -q 'warn message' "${TMP}/latency.out" 2>/dev/null; then
            seen=1
            break
        fi
        sleep 0.05
    done

    exec 3>&-
    rc=0
    wait "$filter_pid" || rc=$?

    if [ "$seen" -eq 1 ] && [ "$rc" -eq 0 ] && [ ! -s "${TMP}/latency.err" ]; then
        pass "U15 line is emitted before EOF (no output delay)"
    else
        fail "U15 line was delayed or filter failed (seen=${seen}, rc=${rc})"
    fi
else
    fail "U15 could not create a FIFO"
fi

# =============================================================================
# U16: source file is never modified
# =============================================================================

if [ -f "$FIXTURE" ]; then
    before="$(cksum < "$FIXTURE")"
    log_filter_stream WARN < "$FIXTURE" > /dev/null 2>&1 || true
    after="$(cksum < "$FIXTURE")"
    if [ "$before" = "$after" ]; then
        pass "U16 source app.log checksum is unchanged"
    else
        fail "U16 source app.log was modified"
    fi
else
    fail "U16 fixture missing: ${FIXTURE}"
fi

# =============================================================================
# U17a/U17b: throughput correctness and performance
# =============================================================================
#
# U17a checks the output of a 5,000-line WARN run.  U17b checks a separate
# 20,000-line run with a deliberately loose 5s bound: the old implementation
# forked a command substitution for every header and took ~26s here, while the
# current one takes well under a second.  SECONDS is a Bash builtin, so the
# check works on macOS and Linux without the timeout(1) command.

generate_mixed_log() {
    local file="$1" count="$2" expected="${3:-}" i level
    for ((i = 0; i < count; i++)); do
        case $((i % 4)) in
            0) level=INFO ;;
            1) level=WARN ;;
            2) level=ERROR ;;
            *) level=DEBUG ;;
        esac
        printf '13.12.2026 05:00:%02d.%06d %-5s [%d] MODULE message %d\n' \
            "$((i % 60))" "$((i % 1000000))" "$level" "$((i % 100))" "$i"
    done > "$file"

    if [ -n "$expected" ]; then
        awk '$3 == "WARN" || $3 == "ERROR"' "$file" > "$expected"
    fi
}

THROUGHPUT_IN="${TMP}/throughput.in"
THROUGHPUT_OUT="${TMP}/throughput.out"
THROUGHPUT_ERR="${TMP}/throughput.err"
THROUGHPUT_EXPECTED="${TMP}/throughput.expected"

generate_mixed_log "$THROUGHPUT_IN" 5000 "$THROUGHPUT_EXPECTED"
ADGUARD_SHOW_LOG_LEVEL=WARN log_filter_stream WARN \
    < "$THROUGHPUT_IN" > "$THROUGHPUT_OUT" 2> "$THROUGHPUT_ERR"
throughput_rc=$?
throughput_lines="$(wc -l < "$THROUGHPUT_OUT" 2>/dev/null || echo 0)"

if [ "$throughput_rc" -ne 0 ]; then
    fail "U17a 5,000-line WARN run failed (exit ${throughput_rc})"
elif [ -s "$THROUGHPUT_ERR" ]; then
    fail "U17a 5,000-line WARN run wrote stderr"
elif [ "$throughput_lines" -ne 2500 ]; then
    fail "U17a output ${throughput_lines} lines, expected 2500"
elif ! cmp -s "$THROUGHPUT_OUT" "$THROUGHPUT_EXPECTED"; then
    fail "U17a output differs from the expected WARN/ERROR-only stream"
else
    pass "U17a 5,000-line WARN output is correct (2500 lines, byte-identical, rc 0)"
fi

PERF_IN="${TMP}/perf.in"
PERF_OUT="${TMP}/perf.out"
PERF_ERR="${TMP}/perf.err"

generate_mixed_log "$PERF_IN" 20000
SECONDS=0
ADGUARD_SHOW_LOG_LEVEL=WARN log_filter_stream WARN \
    < "$PERF_IN" > "$PERF_OUT" 2> "$PERF_ERR"
perf_rc=$?
perf_elapsed=$SECONDS
perf_lines="$(wc -l < "$PERF_OUT" 2>/dev/null || echo 0)"

if [ "$perf_rc" -ne 0 ]; then
    fail "U17b 20,000-line WARN run failed (exit ${perf_rc})"
elif [ -s "$PERF_ERR" ]; then
    fail "U17b 20,000-line WARN run wrote stderr"
elif [ "$perf_lines" -ne 10000 ]; then
    fail "U17b output ${perf_lines} lines, expected 10000"
elif [ "$perf_elapsed" -lt 5 ]; then
    pass "U17b 20,000-line WARN filter completed in ${perf_elapsed}s (<5s)"
else
    fail "U17b 20,000-line WARN filter took ${perf_elapsed}s (>=5s)"
fi

# =============================================================================
# U18: each nonstandard ERROR variant is independent after a hidden INFO
# =============================================================================
#
# Every case starts with its own hidden INFO record, so a previous variant
# cannot flip show=1 and let the next one pass as a continuation.  The nine
# variants cover leading whitespace, colon CSI, ISO, slash dates, bracket ISO,
# DD-MM-YYYY, date-only, month-name, and epoch timestamps.  Their original
# bytes (including leading space and CSI) are compared byte-for-byte.  A
# leading-space standard INFO must stay hidden.

CSI_COLON=$'\033[38:5:1m'

assert_error_variant() {
    local slug="$1" label="$2" variant="$3" body="$4"
    local input="${TMP}/u18-${slug}.in"
    local expected="${TMP}/u18-${slug}.expected"

    {
        printf '%s\n' "$I_LINE"
        printf 'u18-hidden-info-body\n'
        printf '%s\n' "$variant"
        printf '%s\n' "$body"
    } > "$input"
    printf '%s\n' "$variant" "$body" > "$expected"
    assert_filter "U18 ${label}" WARN "$input" "$expected"
}

assert_error_variant "leading-space" "leading-space ERROR survives hidden INFO" \
    ' 13.12.2026 05:00:00.000020 ERROR [1] MOD leading-error' \
    'u18-leading-body'
assert_error_variant "colon-csi" "colon-CSI ERROR survives hidden INFO" \
    "${CSI_COLON}13.12.2026 05:00:00.000021 ERROR [1] MOD csi-error${RESET}" \
    'u18-csi-body'
assert_error_variant "iso" "ISO ERROR survives hidden INFO" \
    '2026-12-13T05:00:00.000022 ERROR [1] MOD iso-error' \
    'u18-iso-body'
assert_error_variant "slash-date" "slash-date ERROR survives hidden INFO" \
    '2026/12/13 05:00:00 ERROR [1] MOD slash-error' \
    'u18-slash-body'
assert_error_variant "bracket-iso" "bracket-ISO ERROR survives hidden INFO" \
    '[2026-12-13T05:00:00Z] ERROR [1] MOD bracket-error' \
    'u18-bracket-body'
assert_error_variant "dd-mm-yyyy" "DD-MM-YYYY ERROR survives hidden INFO" \
    '13-12-2026 05:00:00 ERROR [1] MOD dash-error' \
    'u18-dash-body'
assert_error_variant "date-only" "date-only ERROR survives hidden INFO" \
    '2026-12-13 ERROR [1] MOD date-only-error' \
    'u18-date-only-body'
assert_error_variant "month-name" "month-name ERROR survives hidden INFO" \
    'Dec 13 05:00:00 ERROR [1] MOD month-name-error' \
    'u18-month-name-body'
assert_error_variant "epoch" "epoch ERROR survives hidden INFO" \
    '1734066000 ERROR [1] MOD epoch-error' \
    'u18-epoch-body'

{
    printf ' 13.12.2026 05:00:00.000023 INFO  [1] MOD leading-info\n'
    printf 'u18-leading-info-body\n'
} > "${TMP}/u18-leading-info.in"
: > "${TMP}/u18-leading-info.expected"
assert_filter "U18 leading-space INFO is hidden" WARN \
    "${TMP}/u18-leading-info.in" "${TMP}/u18-leading-info.expected"

# =============================================================================
# U20: harmless IPv6 UDP_SOCKET "Network unreachable (101)" error is hidden
# =============================================================================
#
# The CLI logs this ERROR when it tries an IPv6 endpoint on a network without
# an IPv6 route.  Only that anchored header line is hidden below DEBUG/TRACE.
# Timestamp, pid, connection number, id, address and port vary between records;
# the second line exercises those variable parts.

SPAM_LINE='01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'
SPAM_LINE2='02.02.2027 23:59:59.999999 ERROR [9] UDP_SOCKET udp_socket_create_inner: [http3-conn-17] [id=42/[2001:db8:0:1::7]:8443] Failed to set socket destination: Network unreachable (101)'
: > "${TMP}/u20-empty.expected"

{
    printf '%s\n' "$I_LINE" "$SPAM_LINE" "$E_LINE" "$SPAM_LINE2"
} > "${TMP}/u20-context.in"

cp "${TMP}/u20-context.in" "${TMP}/u20-context.debug.expected"
printf '%s\n' "$I_LINE" "$E_LINE" > "${TMP}/u20-context.info.expected"
printf '%s\n' "$E_LINE" > "${TMP}/u20-context.warn.expected"
printf '%s\n' "$E_LINE" > "${TMP}/u20-context.error.expected"

assert_filter "U20 DEBUG shows the IPv6 UDP_SOCKET error" DEBUG "${TMP}/u20-context.in" "${TMP}/u20-context.debug.expected"
assert_filter "U20 TRACE shows the IPv6 UDP_SOCKET error" TRACE "${TMP}/u20-context.in" "${TMP}/u20-context.debug.expected"
assert_filter "U20 INFO hides the IPv6 UDP_SOCKET error" INFO "${TMP}/u20-context.in" "${TMP}/u20-context.info.expected"
assert_filter "U20 WARN hides the IPv6 UDP_SOCKET error" WARN "${TMP}/u20-context.in" "${TMP}/u20-context.warn.expected"
assert_filter "U20 ERROR hides the IPv6 UDP_SOCKET error" ERROR "${TMP}/u20-context.in" "${TMP}/u20-context.error.expected"

# Default thresholds (both unset) behave like INFO.
(
    unset ADGUARD_SHOW_LOG_LEVEL ADGUARD_CLI_LOG_LEVEL
    log_filter_stream < "${TMP}/u20-context.in" > "${TMP}/u20-default.out" 2> "${TMP}/u20-default.err"
) || true
if cmp -s "${TMP}/u20-context.info.expected" "${TMP}/u20-default.out" && \
   [ ! -s "${TMP}/u20-default.err" ]; then
    pass "U20 unset threshold hides the IPv6 UDP_SOCKET error by default"
else
    fail "U20 unset threshold did not hide the IPv6 UDP_SOCKET error by default"
fi

# Effective CLI level DEBUG (environment, no argument) shows it again.
ADGUARD_SHOW_LOG_LEVEL=INFO ADGUARD_CLI_LOG_LEVEL=DEBUG log_filter_stream \
    < "${TMP}/u20-context.in" > "${TMP}/u20-cli-debug.out" 2> "${TMP}/u20-cli-debug.err" || true
if cmp -s "${TMP}/u20-context.debug.expected" "${TMP}/u20-cli-debug.out" && \
   [ ! -s "${TMP}/u20-cli-debug.err" ]; then
    pass "U20 ADGUARD_CLI_LOG_LEVEL=DEBUG shows the IPv6 UDP_SOCKET error"
else
    fail "U20 ADGUARD_CLI_LOG_LEVEL=DEBUG did not show the IPv6 UDP_SOCKET error"
fi

# Near misses must stay visible even at ERROR.  A WARN-level copy is checked at
# WARN, where its own level keeps it visible.
assert_line_shown() {
    local name="$1" threshold="$2" line="$3"
    printf '%s\n' "$line" > "${TMP}/u20-shown.in"
    printf '%s\n' "$line" > "${TMP}/u20-shown.expected"
    assert_filter "$name" "$threshold" "${TMP}/u20-shown.in" "${TMP}/u20-shown.expected"
}

assert_line_shown "U20 near miss: IPv4 bracketed destination stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[142.250.196.78]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: IPv4 plain destination stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/142.250.196.78:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: different errno stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (113)'
assert_line_shown "U20 near miss: different component stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] NETWORK_MONITORING udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: different function stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_bind: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: WARN level stays (WARN)" WARN \
    '01.01.2027 07:25:03.180660 WARN  [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: trailing text stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101) extra'

# IPv4-mapped, loopback, link-local, ULA and NAT64 destinations are not global
# unicast IPv6 (2000::/3) and must stay visible.
assert_line_shown "U20 near miss: dotted IPv4-mapped IPv6 (lower) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[::ffff:192.0.2.1]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: dotted IPv4-mapped IPv6 (upper) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[::FFFF:192.0.2.1]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: hex IPv4-mapped IPv6 (lower) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[::ffff:c000:0201]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: hex IPv4-mapped IPv6 (upper) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[::FFFF:C000:0201]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: expanded IPv4-mapped IPv6 (lower) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[0:0:0:0:0:ffff:c000:0201]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: expanded IPv4-mapped IPv6 (upper) stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[0:0:0:0:0:FFFF:C000:0201]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: loopback ::1 stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[::1]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: link-local fe80:: stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[fe80::1]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: ULA fd00:: stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[fd00::1]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: NAT64 64:ff9b:: stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[64:ff9b::c000:201]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: quic-conn tag stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [quic-conn-4] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'
assert_line_shown "U20 near miss: http3-conn non-numeric tag stays (ERROR)" ERROR \
    '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-X] [id=1/[2606:4700::6812:13ac]:443] Failed to set socket destination: Network unreachable (101)'

# Global unicast (2000::/3) destinations with real-looking 2606:, 2a06: and
# 3xxx: prefixes are hidden like the reported line.
{
    printf '%s\n' \
        '01.01.2027 07:25:03.180660 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-4] [id=1/[2606:4700:4700::1111]:443] Failed to set socket destination: Network unreachable (101)' \
        '01.01.2027 07:25:03.180661 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-5] [id=1/[2a06:98c1:3121::3]:443] Failed to set socket destination: Network unreachable (101)' \
        '01.01.2027 07:25:03.180662 ERROR [1200] UDP_SOCKET udp_socket_create_inner: [http3-conn-6] [id=1/[3fff:dead:beef::1]:443] Failed to set socket destination: Network unreachable (101)'
} > "${TMP}/u20-global-unicast.in"
assert_filter "U20 2606:/2a06:/3xxx: global unicast IPv6 errors are hidden (INFO)" INFO \
    "${TMP}/u20-global-unicast.in" "${TMP}/u20-empty.expected"
assert_filter "U20 2606:/2a06:/3xxx: global unicast IPv6 errors are hidden (ERROR)" ERROR \
    "${TMP}/u20-global-unicast.in" "${TMP}/u20-empty.expected"

# Only the matched header line is hidden; following headerless lines are shown
# instead of inheriting the suppression.
{
    printf '%s\n' "$SPAM_LINE"
    printf 'headerless line after hidden IPv6 error\n'
    printf 'second headerless line\n'
} > "${TMP}/u20-headerless.in"
printf 'headerless line after hidden IPv6 error\nsecond headerless line\n' > "${TMP}/u20-headerless.expected"
assert_filter "U20 headerless lines after hidden error stay visible (INFO)" INFO "${TMP}/u20-headerless.in" "${TMP}/u20-headerless.expected"
assert_filter "U20 headerless lines after hidden error stay visible (WARN)" WARN "${TMP}/u20-headerless.in" "${TMP}/u20-headerless.expected"
assert_filter "U20 headerless lines after hidden error stay visible (ERROR)" ERROR "${TMP}/u20-headerless.in" "${TMP}/u20-headerless.expected"

# ANSI CSI and CRLF variants match on the stripped text and hide the same way.
printf '%s\n' "${RED}${SPAM_LINE}${RESET}" > "${TMP}/u20-ansi.in"
assert_filter "U20 ANSI-colored IPv6 error is hidden (INFO)" INFO "${TMP}/u20-ansi.in" "${TMP}/u20-empty.expected"
printf '%s\r\n' "$SPAM_LINE" > "${TMP}/u20-crlf.in"
assert_filter "U20 CRLF IPv6 error is hidden (INFO)" INFO "${TMP}/u20-crlf.in" "${TMP}/u20-empty.expected"
printf '%s\r\n' "${CSI_COLON}${SPAM_LINE}${RESET}" > "${TMP}/u20-ansi-crlf.in"
assert_filter "U20 colon-CSI + CRLF IPv6 error is hidden (ERROR)" ERROR "${TMP}/u20-ansi-crlf.in" "${TMP}/u20-empty.expected"

# =============================================================================
# Additional safety: set -e, log()/log_force() regressions
# =============================================================================

set_e_out="${TMP}/set-e.out"
set_e_rc=0
bash -euo pipefail -c '
    source "$1"
    printf "%s\n" "$2" | log_filter_stream ERROR > /dev/null
    echo "SET_E_OK"
' _ "${PROJECT_DIR}/scripts/lib/logging.sh" "$I_LINE" > "$set_e_out" 2>&1 || set_e_rc=$?
if [ "$set_e_rc" -eq 0 ] && grep -qx 'SET_E_OK' "$set_e_out"; then
    pass "filter returns 0 under set -e at EOF"
else
    fail "filter failed under set -e (exit ${set_e_rc})"
fi

log_out="${TMP}/log.out"
(
    ADGUARD_SHOW_LOG=true
    ADGUARD_SHOW_LOG_LEVEL=WARN
    log INFO "hidden-info-line"
    log WARN "visible-warn-line"
) > "$log_out" 2>&1 || true
if grep -q 'visible-warn-line' "$log_out" && ! grep -q 'hidden-info-line' "$log_out"; then
    pass "log() level filtering is unchanged"
else
    fail "log() level filtering changed"
fi

force_out="${TMP}/force.out"
(
    ADGUARD_SHOW_LOG=false
    ADGUARD_SHOW_LOG_LEVEL=ERROR
    log INFO "hidden-info-line"
    log_force INFO "forced-visible-line"
) > "$force_out" 2>&1 || true
if grep -q 'forced-visible-line' "$force_out" && ! grep -q 'hidden-info-line' "$force_out"; then
    pass "log_force() still bypasses quiet logging"
else
    fail "log_force() visibility changed"
fi

echo ""
echo " Results: ${PASS} passed, ${FAIL} failed (log filter)"
echo "=========================================="
echo ""

[ "$FAIL" -eq 0 ]

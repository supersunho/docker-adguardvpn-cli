#!/bin/bash
#
# TASK-005 fault injection: nft apply/update/integrity failure handling.
#
# Drives a fault-injectable stub nft(8) so every failure boundary is exercised
# without root, a kernel or a network.  The invariant under test is always the
# same: a failed operation leaves the previous good generation intact and the
# feature fail-closed, while a stale-context rollback is refused before any
# nft invocation.
#
# Usage:
#   bash tests/test_firewall_fault.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

command -v jq >/dev/null 2>&1 || {
    echo "jq is required for firewall_fault tests" >&2
    exit 1
}

WORK="$(mktemp -d)"
export HOME="$WORK/home"
mkdir -p "$HOME"

STUB="$WORK/nft"
cat >"$STUB" <<'STUBEOF'
#!/bin/bash
set -uo pipefail
STORE="${STUB_STORE:-/tmp/nonexistent}"
LOG="${STUB_LOG:-/tmp/nonexistent}"
printf '%s\n' "$*" >>"$LOG"
cmd="$1"
[ "$cmd" = "-s" ] && cmd="$2"
case "$cmd" in
    -c)
        [ "${STUB_CHECK_RC:-0}" -eq 0 ] || exit "$STUB_CHECK_RC"
        exit 0
        ;;
    -f)
        # Faults: fail before consuming stdin (old table must survive).
        [ "${STUB_APPLY_RC:-0}" -eq 0 ] || exit "$STUB_APPLY_RC"
        # Fault: partial write then failure (mid-transaction crash).
        if [ "${STUB_PARTIAL:-0}" -eq 1 ]; then
            printf 'table inet partial {\n' >"$STORE"
            exit "${STUB_PARTIAL_RC:-1}"
        fi
        tmp="${STORE}.tmp.$$"
        : >"$tmp"
        while IFS= read -r line; do
            case "$line" in
                "delete table inet "*) : >"$tmp" ;;
                *) printf '%s\n' "$line" >>"$tmp" ;;
            esac
        done
        mv -f "$tmp" "$STORE"
        exit 0
        ;;
    list)
        [ -f "$STORE" ] || exit 1
        cat "$STORE"
        exit 0
        ;;
    delete)
        # Fault: table removal is how integrity loss is simulated.
        rm -f "$STORE"
        exit 0
        ;;
esac
exit 0
STUBEOF
chmod +x "$STUB"

export STUB_STORE="$WORK/store"
export STUB_LOG="$WORK/log"
export STUB_CHECK_RC=0
export STUB_APPLY_RC=0
export STUB_PARTIAL=0
export FW_APPLY_STATE_DIR="$WORK/apply"
export FW_APPLY_NFT="$STUB"
export FW_APPLY_USE_SUDO=0
export FW_LIFECYCLE_STATE_DIR="$WORK/lifecycle"
export ADGUARD_PREVENTIVE_FIREWALL=false
export ADGUARD_FIREWALL_ENDPOINTS="198.51.100.10"
export ADGUARD_SOCKS5_PORT=1080
unset FW_MODE_ACTIVE_MODE

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"
# shellcheck source=../scripts/lib/firewall_endpoints.sh
source "${PROJECT_DIR}/scripts/lib/firewall_endpoints.sh"
# shellcheck source=../scripts/lib/firewall_apply.sh
source "${PROJECT_DIR}/scripts/lib/firewall_apply.sh"
# shellcheck source=../scripts/lib/firewall_mode.sh
source "${PROJECT_DIR}/scripts/lib/firewall_mode.sh"
# shellcheck source=../scripts/lib/firewall_lifecycle.sh
source "${PROJECT_DIR}/scripts/lib/firewall_lifecycle.sh"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

FW_TEST_NETNS="4026532284 12345"
FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
FW_TEST_CGROUP_NS="4026533000 67890"
FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
FW_TEST_MODE_CONTEXT='mode=TUN ifaces=tun0,eth0 endpoints=198.51.100.10:443'
fw_lifecycle_netns() { printf '%s' "$FW_TEST_NETNS"; }
fw_lifecycle_boot_id() { printf '%s' "$FW_TEST_BOOT"; }
fw_lifecycle_cgroup_ns() { printf '%s' "$FW_TEST_CGROUP_NS"; }
fw_lifecycle_selector() { printf '%s' "$FW_TEST_SELECTOR"; }
fw_mode_context_current() { printf '%s' "$FW_TEST_MODE_CONTEXT"; }

_TUN='id=tun class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
_SOCKS='id=socks class=socks-listener proto=tcp family=ipv4 dst=127.0.0.1 ports=1080 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'

_reset() {
    rm -rf "$WORK/apply" "$WORK/lifecycle" "$WORK/store" "$WORK/log"
    : >"$WORK/log"
    export STUB_CHECK_RC=0 STUB_APPLY_RC=0 STUB_PARTIAL=0
    unset STUB_PARTIAL_RC FW_MODE_ACTIVE_MODE
    FW_TEST_NETNS="4026532284 12345"
    FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
    FW_TEST_CGROUP_NS="4026533000 67890"
    FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
    FW_TEST_MODE_CONTEXT='mode=TUN ifaces=tun0,eth0 endpoints=198.51.100.10:443'
    fw_policy_iface_map tun0 lo eth0
}

_install_safe() {
    fw_apply_install "$_TUN" adguardvpn_fw output >/dev/null 2>&1 && \
        fw_apply_verify adguardvpn_fw >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Apply / update failures
# ---------------------------------------------------------------------------

test_apply_failure_keeps_old_table() {
    _reset
    _install_safe
    local before
    before=$(cat "$WORK/store")
    export STUB_APPLY_RC=1
    if fw_apply_install "$_SOCKS" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "apply failure is reported"
    else
        _ok "apply failure is reported"
    fi
    export STUB_APPLY_RC=0
    if [ "$(cat "$WORK/store")" = "$before" ]; then
        _ok "apply failure leaves the previous table byte-identical"
    else
        _bad "apply failure leaves the previous table byte-identical"
    fi
}

test_apply_failure_does_not_promote_candidate() {
    _reset
    _install_safe
    local safe
    safe=$(cat "$WORK/apply/last-safe.batch")
    export STUB_APPLY_RC=1
    fw_apply_install "$_SOCKS" adguardvpn_fw output >/dev/null 2>&1 || true
    export STUB_APPLY_RC=0
    if [ "$(cat "$WORK/apply/last-safe.batch")" = "$safe" ] && \
       ! grep -q "socks-listener" "$WORK/apply/last-safe.batch"; then
        _ok "apply failure never promotes a candidate to safe"
    else
        _bad "apply failure never promotes a candidate to safe"
    fi
}

test_mid_transaction_crash_keeps_safe_snapshot() {
    _reset
    _install_safe
    local safe
    safe=$(cat "$WORK/apply/last-safe.batch")
    export STUB_PARTIAL=1
    fw_apply_install "$_SOCKS" adguardvpn_fw output >/dev/null 2>&1 || true
    export STUB_PARTIAL=0
    if [ "$(cat "$WORK/apply/last-safe.batch")" = "$safe" ]; then
        _ok "mid-transaction crash leaves the safe snapshot intact"
    else
        _bad "mid-transaction crash leaves the safe snapshot intact"
    fi
    # The live table is partial; readiness must fail closed.
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness fails closed on a partial table"
    else
        _ok "readiness fails closed on a partial table"
    fi
}

test_first_install_absent_table_is_not_deleted() {
    _reset
    fw_apply_install "$_TUN" adguardvpn_fw output >/dev/null 2>&1
    if ! grep -q "delete table" "$WORK/log"; then
        _ok "first install never deletes an absent table"
    else
        _bad "first install never deletes an absent table"
    fi
}

test_rejected_batch_leaves_no_table() {
    _reset
    local bad='id=b class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    if fw_apply_install "$bad" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "forbidden batch is refused"
    else
        _ok "forbidden batch is refused"
    fi
    if [ ! -f "$WORK/store" ]; then
        _ok "refused batch creates no table"
    else
        _bad "refused batch creates no table"
    fi
}

test_install_publication_failure_preserves_safe() {
    _reset
    _install_safe
    local safe
    safe=$(cat "$WORK/apply/last-safe.json")
    # Force the candidate JSON commit marker to be unpublishable.
    mkdir "$WORK/apply/candidate.json"
    if fw_apply_install "$_SOCKS" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "install reports an explicit failure when candidate publication fails"
    else
        _ok "install reports an explicit failure when candidate publication fails"
    fi
    if [ "$(cat "$WORK/apply/last-safe.json")" = "$safe" ]; then
        _ok "failed candidate publication leaves the previous safe record intact"
    else
        _bad "failed candidate publication leaves the previous safe record intact"
    fi
}

# ---------------------------------------------------------------------------
# Integrity loss and recovery
# ---------------------------------------------------------------------------

test_integrity_loss_detected() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _bad "integrity detects table loss"
    else
        _ok "integrity detects table loss"
    fi
}

test_integrity_loss_blocks_workload() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload admission exits 70 after integrity loss"
    else
        _bad "workload admission exits 70 after integrity loss (got $rc)"
    fi
}

test_safe_recovery_restores_protection() {
    _reset
    _install_safe
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1 && \
       [ -f "$WORK/store" ]; then
        _ok "recovery reinstalls the safe generation"
    else
        _bad "recovery reinstalls the safe generation"
    fi
    # Reinstalling the table is not enough: the record still describes the
    # lost generation, so it must be republished before admission reopens.
    fw_lifecycle_republish_ready SOCKS >/dev/null 2>&1
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _ok "readiness returns after safe recovery is republished"
    else
        _bad "readiness returns after safe recovery is republished"
    fi
}

test_rollback_refuses_without_safe_generation() {
    _reset
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses when no safe generation exists"
    else
        _ok "rollback refuses when no safe generation exists"
    fi
}

test_rollback_refuses_permissive_snapshot() {
    _reset
    _install_safe
    local bad_hash
    bad_hash=$(fw_policy_hash 'id=b class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none')
    jq --arg batch 'id=b class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none' \
        --arg hash "$bad_hash" \
        '.batch = $batch | .policy_sha256 = $hash' \
        "$WORK/apply/last-safe.json" >"$WORK/apply/last-safe.json.new" && \
        mv -f "$WORK/apply/last-safe.json.new" "$WORK/apply/last-safe.json"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a permissive safe record"
    else
        _ok "rollback refuses a permissive safe record"
    fi
}

test_stale_context_refused_after_netns_change() {
    _reset
    _install_safe
    local before after
    FW_TEST_NETNS="4026599999 99999"
    before=$(wc -l <"$WORK/log")
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a stale-netns safe generation"
    else
        _ok "rollback refuses a stale-netns safe generation"
    fi
    after=$(wc -l <"$WORK/log")
    if [ "$before" -eq "$after" ]; then
        _ok "stale-netns rollback is refused before any nft invocation"
    else
        _bad "stale-netns rollback is refused before any nft invocation"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness refuses a stale-netns record"
    else
        _ok "readiness refuses a stale-netns record"
    fi
}

test_stale_context_refused_after_cgroup_namespace_change() {
    _reset
    _install_safe
    FW_TEST_CGROUP_NS="4026539999 11111"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe generation from another cgroup namespace"
    else
        _ok "rollback refuses a safe generation from another cgroup namespace"
    fi
}

test_stale_context_refused_after_mode_context_change() {
    _reset
    _install_safe
    FW_TEST_MODE_CONTEXT='mode=TUN ifaces=tun0,eth0 endpoints=203.0.113.10:443'
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe generation after the endpoint context changed"
    else
        _ok "rollback refuses a safe generation after the endpoint context changed"
    fi
}

# ---------------------------------------------------------------------------
# Verification and promotion
# ---------------------------------------------------------------------------

test_verify_refuses_without_candidate() {
    _reset
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify refuses when nothing was applied"
    else
        _ok "verify refuses when nothing was applied"
    fi
}

test_verify_refuses_hash_drift() {
    _reset
    fw_apply_install "$_TUN" adguardvpn_fw output >/dev/null 2>&1
    # The stub stores only the rendered table header; replace it with a
    # structurally different body so the recorded structural hash no longer
    # matches.
    printf 'table inet adguardvpn_fw {\n    chain output {\n    }\n}\n' >"$WORK/store"
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify refuses a drifted candidate"
    else
        _ok "verify refuses a drifted candidate"
    fi
    if [ ! -f "$WORK/apply/last-safe.batch" ]; then
        _ok "drifted candidate is never promoted"
    else
        _bad "drifted candidate is never promoted"
    fi
}

test_verify_publication_failure_preserves_candidate() {
    _reset
    _install_safe
    local safe_before
    safe_before=$(cat "$WORK/apply/last-safe.json")
    fw_apply_install "$_SOCKS" adguardvpn_fw output >/dev/null 2>&1
    mv "$WORK/apply/last-safe.json" "$WORK/apply/last-safe.json.saved"
    mkdir "$WORK/apply/last-safe.json"
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify reports an explicit failure when safe publication fails"
    else
        _ok "verify reports an explicit failure when safe publication fails"
    fi
    if [ -f "$WORK/apply/candidate.json" ]; then
        _ok "failed safe publication leaves the candidate un-promoted"
    else
        _bad "failed safe publication leaves the candidate un-promoted"
    fi
    if [ "$(cat "$WORK/apply/last-safe.json.saved")" = "$safe_before" ]; then
        _ok "previous safe metadata is preserved for recovery"
    else
        _bad "previous safe metadata is preserved for recovery"
    fi
}

test_hash_ignores_counters_under_load() {
    _reset
    local a b
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 1 bytes 1 accept\n    }\n}\n' >"$WORK/store"
    a=$(fw_apply_hash adguardvpn_fw)
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 12345 bytes 99999 accept\n    }\n}\n' >"$WORK/store"
    b=$(fw_apply_hash adguardvpn_fw)
    if [ "$a" = "$b" ]; then
        _ok "structural hash is stable under counter growth"
    else
        _bad "structural hash is stable under counter growth"
    fi
}

test_remove_is_not_a_recovery_path() {
    _reset
    _install_safe
    fw_apply_remove adguardvpn_fw >/dev/null 2>&1 || true
    # After teardown there is no safe generation to roll back to.
    if [ ! -f "$WORK/apply/last-safe.batch" ] && \
       ! fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _ok "teardown leaves no protection and no rollback target"
    else
        _bad "teardown leaves no protection and no rollback target"
    fi
}

# ---------------------------------------------------------------------------

TEST_SUMMARY_DONE=false
TEST_SUMMARY_RC=0

test_summary() {
    if [ "$TEST_SUMMARY_DONE" = "true" ]; then
        return "$TEST_SUMMARY_RC"
    fi
    TEST_SUMMARY_DONE=true
    rm -rf "$WORK"
    echo ""
    echo "firewall_fault: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -eq 0 ]; then
        TEST_SUMMARY_RC=0
    else
        TEST_SUMMARY_RC=1
    fi
    return "$TEST_SUMMARY_RC"
}

trap test_summary EXIT

test_apply_failure_keeps_old_table
test_apply_failure_does_not_promote_candidate
test_mid_transaction_crash_keeps_safe_snapshot
test_first_install_absent_table_is_not_deleted
test_rejected_batch_leaves_no_table
test_install_publication_failure_preserves_safe
test_integrity_loss_detected
test_integrity_loss_blocks_workload
test_safe_recovery_restores_protection
test_rollback_refuses_without_safe_generation
test_rollback_refuses_permissive_snapshot
test_stale_context_refused_after_netns_change
test_stale_context_refused_after_cgroup_namespace_change
test_stale_context_refused_after_mode_context_change
test_verify_refuses_without_candidate
test_verify_refuses_hash_drift
test_verify_publication_failure_preserves_candidate
test_hash_ignores_counters_under_load
test_remove_is_not_a_recovery_path

test_summary
exit $?

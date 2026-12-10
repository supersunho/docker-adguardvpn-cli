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
        [ -z "${STUB_STDERR:-}" ] || printf '%s\n' "$STUB_STDERR" >&2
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
        input=$(cat)
        # Fault: the check accepts the socket expression but the transaction is
        # rejected, like a kernel without nft socket cgroup support.
        if [ "${STUB_FAIL_CGROUP:-0}" -eq 1 ] && [[ $input == *"socket cgroupv2"* ]]; then
            printf 'Error: Could not process rule: No such file or directory\n' >&2
            exit 1
        fi
        tmp="${STORE}.tmp.$$"
        : >"$tmp"
        printf '%s\n' "${input%$'\n'}" | while IFS= read -r line; do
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
# shellcheck source=../scripts/lib/firewall_dns.sh
source "${PROJECT_DIR}/scripts/lib/firewall_dns.sh"
# shellcheck source=../scripts/lib/firewall_runtime.sh
source "${PROJECT_DIR}/scripts/lib/firewall_runtime.sh"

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
# Container-like cgroup path: fw_mode_require_kernel refuses the host cgroup
# namespace, and the shutdown quarantine path has to run a real mode install.
fw_lifecycle_cgroup() { printf '/system.slice/docker-faulttest.scope'; }
fw_mode_context_current() { printf '%s' "$FW_TEST_MODE_CONTEXT"; }

_TUN='id=tun class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
_SOCKS='id=socks class=socks-listener proto=tcp family=ipv4 dst=127.0.0.1 ports=1080 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'

_reset() {
    rm -rf "$WORK/apply" "$WORK/lifecycle" "$WORK/store" "$WORK/log" \
        "$WORK/proc" "$WORK/dns" "$WORK/handler.sh"
    : >"$WORK/log"
    export STUB_CHECK_RC=0 STUB_APPLY_RC=0 STUB_PARTIAL=0
    unset STUB_FAIL_CGROUP STUB_STDERR FW_APPLY_SOCKET_CGROUP
    export ADGUARD_PREVENTIVE_FIREWALL=false
    unset STUB_PARTIAL_RC FW_MODE_ACTIVE_MODE
    unset FW_DNS_PROC FW_DNS_STATE_DIR FW_DNS_HANDLER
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
# Shutdown isolation (integrity loss must never skip quarantine)
# ---------------------------------------------------------------------------

test_shutdown_quarantines_after_integrity_loss() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _bad "integrity reports the table loss before shutdown"
    else
        _ok "integrity reports the table loss before shutdown"
    fi
    if fw_runtime_shutdown >/dev/null 2>&1; then
        _ok "shutdown reports a confirmed quarantine after integrity loss"
    else
        _bad "shutdown reports a confirmed quarantine after integrity loss"
    fi
    if grep -q 'allow:boot-' "$WORK/store" 2>/dev/null; then
        _ok "shutdown installs the minimal drop policy after integrity loss"
    else
        _bad "shutdown installs the minimal drop policy after integrity loss"
    fi
    if grep -qx 'FW_READY_MODE=BOOTSTRAP' "$WORK/lifecycle/readiness.env" 2>/dev/null; then
        _ok "the quarantined generation is published as BOOTSTRAP readiness"
    else
        _bad "the quarantined generation is published as BOOTSTRAP readiness"
    fi
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _ok "the quarantine generation is intact and verifiable"
    else
        _bad "the quarantine generation is intact and verifiable"
    fi
}

test_shutdown_reports_unconfirmed_quarantine() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    export STUB_APPLY_RC=1
    local out rc
    out=$(fw_runtime_shutdown 2>&1)
    rc=$?
    export STUB_APPLY_RC=0
    if [ "$rc" -ne 0 ]; then
        _ok "shutdown fails when the minimal drop policy cannot be installed"
    else
        _bad "shutdown fails when the minimal drop policy cannot be installed"
    fi
    if printf '%s' "$out" | grep -q 'stop the workloads that share this network namespace'; then
        _ok "an unconfirmed quarantine names the host-side workload action"
    else
        _bad "an unconfirmed quarantine names the host-side workload action"
    fi
    if [ ! -f "$WORK/store" ]; then
        _ok "a failed quarantine is not reported as packet denial"
    else
        _bad "a failed quarantine is not reported as packet denial"
    fi
}

# Continuous failure injection: integrity loss (the table was deleted) coincides
# with an unusable state store (both state directories replaced by symlinks).
# Every state-writing path now fails before it reaches nft, so the kernel policy
# may only be installed by the state-independent isolation path.  A container
# that returns here without a drop policy would keep shared-namespace workloads
# running unprotected.
test_shutdown_quarantines_when_state_store_is_unusable() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    rm -rf "$WORK/apply" "$WORK/lifecycle"
    ln -s "$WORK/gone-apply" "$WORK/apply"
    ln -s "$WORK/gone-lifecycle" "$WORK/lifecycle"

    if fw_runtime_shutdown >/dev/null 2>&1; then
        _ok "shutdown confirms a quarantine built without the state store"
    else
        _bad "shutdown confirms a quarantine built without the state store"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "the kernel holds the isolation policy when the state store is unusable"
    else
        _bad "the kernel holds the isolation policy when the state store is unusable"
    fi
    if grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the state-independent isolation table denies by default"
    else
        _bad "the state-independent isolation table denies by default"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "admission stays closed after a state-independent quarantine"
    else
        _ok "admission stays closed after a state-independent quarantine"
    fi
}

# Bootstrap must not return before isolation.  Table loss plus an unusable state
# store is the combination the reviewer asked for: the container fails to start
# (PID 1 exits 78), but the workloads already in the shared namespace must not be
# left running behind no policy.
test_bootstrap_quarantines_when_state_store_is_unusable() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    rm -rf "$WORK/apply" "$WORK/lifecycle"
    ln -s "$WORK/gone-apply" "$WORK/apply"
    ln -s "$WORK/gone-lifecycle" "$WORK/lifecycle"

    if fw_runtime_bootstrap >/dev/null 2>&1; then
        _bad "bootstrap fails when the state store cannot be prepared"
    else
        _ok "bootstrap fails when the state store cannot be prepared"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "a failed bootstrap leaves the isolation policy in the kernel"
    else
        _bad "a failed bootstrap leaves the isolation policy in the kernel"
    fi
    if grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the bootstrap isolation table denies by default"
    else
        _bad "the bootstrap isolation table denies by default"
    fi
}

# A kernel that cannot evaluate `socket cgroupv2` (the 7.0.14-linuxkit case)
# refuses the service policy -- the mode gate stays fail-closed -- but the
# minimal isolation policy must still reach the kernel.  Bootstrap therefore
# ends with a confirmed quarantine instead of leaving the shared namespace
# behind no policy at all.
test_bootstrap_quarantines_cgroup_free_without_cgroup_support() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    local out rc
    out=$(fw_runtime_bootstrap 2>&1)
    rc=$?
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
    if [ "$rc" -eq 0 ]; then
        _ok "bootstrap confirms the cgroup-free quarantine"
    else
        _bad "bootstrap confirms the cgroup-free quarantine"
    fi
    if [ "$(grep -c 'comment "allow:isolation-' "$WORK/store" 2>/dev/null)" -eq 4 ] && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the kernel holds the cgroup-free isolation policy, not the service policy"
    else
        _bad "the kernel holds the cgroup-free isolation policy, not the service policy"
    fi
    if grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free bootstrap quarantine denies by default"
    else
        _bad "the cgroup-free bootstrap quarantine denies by default"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "admission stays closed when the kernel lacks cgroup support"
    else
        _ok "admission stays closed when the kernel lacks cgroup support"
    fi
    if printf '%s' "$out" | grep -q 'using the cgroup-free minimal isolation policy'; then
        _ok "the cgroup-free fallback is reported at WARN"
    else
        _bad "the cgroup-free fallback is reported at WARN"
    fi
}

# The real failure mode at shutdown: the check accepts the selector and the
# transaction rejects it.  Quarantine must still be confirmed by the
# cgroup-free variant instead of reporting an unprotected namespace.
test_shutdown_quarantine_falls_back_to_cgroup_free_isolation() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    export STUB_FAIL_CGROUP=1
    local out rc
    out=$(fw_runtime_shutdown 2>&1)
    rc=$?
    export STUB_FAIL_CGROUP=0
    if [ "$rc" -eq 0 ]; then
        _ok "shutdown confirms the cgroup-free quarantine after the selector was rejected"
    else
        _bad "shutdown confirms the cgroup-free quarantine after the selector was rejected"
    fi
    if [ "$(grep -c 'comment "allow:isolation-' "$WORK/store" 2>/dev/null)" -eq 4 ] && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the kernel holds the cgroup-free isolation policy after shutdown"
    else
        _bad "the kernel holds the cgroup-free isolation policy after shutdown"
    fi
    if grep -q 'oifname "lo"' "$WORK/store" 2>/dev/null && \
       grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free shutdown quarantine allows only loopback"
    else
        _bad "the cgroup-free shutdown quarantine allows only loopback"
    fi
    if printf '%s' "$out" | grep -q 'retrying with the cgroup-free variant'; then
        _ok "the rejected selector is reported before the cgroup-free retry"
    else
        _bad "the rejected selector is reported before the cgroup-free retry"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "admission stays closed after the cgroup-free quarantine"
    else
        _ok "admission stays closed after the cgroup-free quarantine"
    fi
}

# The isolation primitive itself must reach the kernel with no usable state:
# this is the last line of defence for every caller (shutdown, commit recovery,
# activation) when the state directories are broken.
test_isolation_reaches_kernel_without_state_store() {
    _reset
    _install_safe
    "$STUB" delete table inet adguardvpn_fw >/dev/null 2>&1
    rm -rf "$WORK/apply" "$WORK/lifecycle"
    ln -s "$WORK/gone-apply" "$WORK/apply"
    ln -s "$WORK/gone-lifecycle" "$WORK/lifecycle"

    if fw_apply_install_isolation adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation succeeds without a state store"
    else
        _bad "isolation succeeds without a state store"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "the isolation policy is live in the kernel, not only in memory"
    else
        _bad "the isolation policy is live in the kernel, not only in memory"
    fi
    if grep -q 'comment "allow:tun' "$WORK/store" 2>/dev/null; then
        _bad "the previous service policy does not survive isolation"
    else
        _ok "the previous service policy does not survive isolation"
    fi
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "the kernel-only isolation path is idempotent"
    else
        _bad "the kernel-only isolation path is idempotent"
    fi
}

# A healthy store keeps the recorded path, but a record that cannot be written
# must not turn confirmed kernel isolation into a failure.
test_isolation_survives_record_failure() {
    _reset
    _install_verified "$_TUN"
    local safe
    safe=$(cat "$WORK/apply/last-safe.json")
    fw_apply_prepare_state >/dev/null 2>&1
    mkdir "$WORK/apply/candidate.json"
    if fw_apply_install_isolation adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation succeeds when its generation cannot be recorded"
    else
        _bad "isolation succeeds when its generation cannot be recorded"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "the isolation policy is live despite the record failure"
    else
        _bad "the isolation policy is live despite the record failure"
    fi
    if [ "$(cat "$WORK/apply/last-safe.json")" = "$safe" ]; then
        _ok "an unrecorded isolation generation is never promoted to last-known-safe"
    else
        _bad "an unrecorded isolation generation is never promoted to last-known-safe"
    fi
}

# ---------------------------------------------------------------------------
# DNS listener ownership
# ---------------------------------------------------------------------------

_fake_net_line() {
    printf '   0: %s:041D 00000000:0000 %s 00000000:00000000 00:00000000 00000000 1000 0 %s 1 0000000000000000 100 0 0 10 0\n' \
        "$1" "$2" "$3"
}

DNS_FIXTURE_PID=""

_dns_fixture_stop() {
    if [ -n "$DNS_FIXTURE_PID" ] && kill -0 "$DNS_FIXTURE_PID" 2>/dev/null; then
        kill -TERM "$DNS_FIXTURE_PID" 2>/dev/null || true
        wait "$DNS_FIXTURE_PID" 2>/dev/null || true
    fi
    DNS_FIXTURE_PID=""
}

# Fake /proc/net socket tables for the four listeners.
_dns_fixture_sockets() {
    printf '%s' "$(_fake_net_line 0100007F 07 "$1")" >"$WORK/proc/net/udp"
    printf '%s' "$(_fake_net_line 0100007F 0A "$2")" >"$WORK/proc/net/tcp"
    printf '%s' "$(_fake_net_line 00000000000000000000000001000000 07 "$3")" >"$WORK/proc/net/udp6"
    printf '%s' "$(_fake_net_line 00000000000000000000000001000000 0A "$4")" >"$WORK/proc/net/tcp6"
}

# Descriptor table of the fixture process: one socket inode per listener.
_dns_fixture_fds() {
    local dir="$WORK/proc/$DNS_FIXTURE_PID/fd" fd=3 inode
    rm -rf "$dir"
    mkdir -p "$dir"
    for inode in "$@"; do
        ln -s "socket:[$inode]" "$dir/$fd"
        fd=$((fd + 1))
    done
}

_dns_fixture_start() {
    export FW_DNS_PROC="$WORK/proc"
    export FW_DNS_STATE_DIR="$WORK/dns"
    export FW_DNS_HANDLER="$WORK/handler.sh"
    export FW_DNS_PORT=1053
    mkdir -p "$WORK/proc/net" "$WORK/dns"
    printf '#!/bin/bash\nexit 0\n' >"$WORK/handler.sh"
    chmod +x "$WORK/handler.sh"

    # One live process whose argv carries every listener spec, so each pidfile
    # passes the process-ownership check.  The fake /proc entry mirrors what the
    # production path reads, which keeps the fixture independent of ps(1).
    bash -c 'while :; do sleep 0.2; done' \
        "UDP4-LISTEN:1053" "UDP6-LISTEN:1053" "TCP4-LISTEN:1053" "TCP6-LISTEN:1053" \
        >/dev/null 2>&1 &
    DNS_FIXTURE_PID=$!
    printf 'fixture-listener\0UDP4-LISTEN:1053\0UDP6-LISTEN:1053\0TCP4-LISTEN:1053\0TCP6-LISTEN:1053\0' \
        >"$WORK/proc/$DNS_FIXTURE_PID/cmdline"

    local name spec
    for name in udp4 udp6 tcp4 tcp6; do
        case "$name" in
            udp4) spec="UDP4-LISTEN:1053" ;;
            udp6) spec="UDP6-LISTEN:1053" ;;
            tcp4) spec="TCP4-LISTEN:1053" ;;
            tcp6) spec="TCP6-LISTEN:1053" ;;
        esac
        printf '%s\n%s\n\n' "$DNS_FIXTURE_PID" "$spec" >"$WORK/dns/$name.pid"
    done
    _dns_fixture_sockets 9001 9002 9003 9004
    _dns_fixture_fds 9001 9002 9003 9004
    sleep 0.2
}

test_dns_ready_requires_socket_ownership() {
    _reset
    _dns_fixture_start
    if fw_dns_ready >/dev/null 2>&1; then
        _ok "DNS readiness accepts listeners that own their sockets"
    else
        _bad "DNS readiness accepts listeners that own their sockets"
    fi

    # A foreign process grabbed udp/1053 while the listener restarted: the port
    # is listening, but the recorded PID no longer owns the socket inode.
    printf '%s' "$(_fake_net_line 0100007F 07 9101)" >"$WORK/proc/net/udp"
    local out rc
    out=$(fw_dns_ready 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ]; then
        _ok "DNS readiness fails when another process owns the listening socket"
    else
        _bad "DNS readiness fails when another process owns the listening socket"
    fi
    if printf '%s' "$out" | grep -q 'does not own the udp/ipv4 socket'; then
        _ok "a stolen listener is reported with its socket inodes"
    else
        _bad "a stolen listener is reported with its socket inodes"
    fi

    # An unreadable descriptor table means "cannot verify", never "verified".
    printf '%s' "$(_fake_net_line 0100007F 07 9001)" >"$WORK/proc/net/udp"
    rm -rf "$WORK/proc/$DNS_FIXTURE_PID/fd"
    out=$(fw_dns_ready 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ]; then
        _ok "DNS readiness fails when socket ownership cannot be verified"
    else
        _bad "DNS readiness fails when socket ownership cannot be verified"
    fi
    _dns_fixture_stop
}

# ---------------------------------------------------------------------------

# test_summary is the EXIT trap.  A trap that only returns does not publish its
# return value as the script's status, so the harness must exit explicitly: a
# summary that printed failures and then let the script exit 0 made
# run_tests.sh report a green gate.  A status the trap entered with is
# preserved, never overwritten with 0.
test_summary() {
    local status=$?
    _dns_fixture_stop
    rm -rf "$WORK"
    echo ""
    echo "firewall_fault: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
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
test_shutdown_quarantines_after_integrity_loss
test_shutdown_reports_unconfirmed_quarantine
test_shutdown_quarantines_when_state_store_is_unusable
test_bootstrap_quarantines_when_state_store_is_unusable
test_bootstrap_quarantines_cgroup_free_without_cgroup_support
test_shutdown_quarantine_falls_back_to_cgroup_free_isolation
test_isolation_reaches_kernel_without_state_store
test_isolation_survives_record_failure
test_dns_ready_requires_socket_ownership

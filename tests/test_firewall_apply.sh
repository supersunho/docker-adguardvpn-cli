#!/bin/bash
#
# Unit tests for firewall_apply.sh — the nft application layer.
#
# Uses a stub nft(8) so no root, kernel or network is required.  Verifies the
# fail-closed contract: preflight refusal and error classification, private
# state preparation, atomic apply, context-bound candidate/safe publication,
# stale-context rollback refusal, explicit write failures and structural
# hashing.
#
# Usage:
#   bash tests/test_firewall_apply.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

command -v jq >/dev/null 2>&1 || {
    echo "jq is required for firewall_apply tests" >&2
    exit 1
}

WORK="$(mktemp -d /tmp/firewall-apply-test-XXXXXX)"

# --- Stub nft(8) -----------------------------------------------------------
# Records every invocation and serves a controllable table store.
STUB="$WORK/nft"
cat >"$STUB" <<'STUBEOF'
#!/bin/bash
set -uo pipefail
STORE="${STUB_STORE:-/tmp/nonexistent}"
LOG="${STUB_LOG:-/tmp/nonexistent}"
printf '%s\n' "$*" >>"$LOG"
if [ -n "${STUB_STDERR:-}" ]; then
    printf '%s\n' "$STUB_STDERR" >&2
fi

# nft is invoked as: [-s] <cmd> ...
cmd="$1"
[ "$cmd" = "-s" ] && cmd="$2"
case "$cmd" in
    -c)
        [ "${STUB_CHECK_RC:-0}" -eq 0 ] || exit "$STUB_CHECK_RC"
        exit 0
        ;;
    -f)
        [ "${STUB_APPLY_RC:-0}" -eq 0 ] || exit "$STUB_APPLY_RC"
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
export STUB_STDERR=""

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"
# shellcheck source=../scripts/lib/firewall_apply.sh
source "${PROJECT_DIR}/scripts/lib/firewall_apply.sh"

export FW_APPLY_STATE_DIR="$WORK/state"
export FW_APPLY_NFT="$STUB"
export FW_APPLY_USE_SUDO=0

# Injected immutable identity: deterministic and host-independent.
FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
FW_TEST_NETNS="4026532284 12345"
FW_TEST_CGROUP_NS="4026533000 67890"
FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
FW_TEST_MODE_CONTEXT=""
_fw_apply_boot_id() { printf '%s' "$FW_TEST_BOOT"; }
_fw_apply_netns_id() { printf '%s' "$FW_TEST_NETNS"; }
_fw_apply_cgroup_ns_id() { printf '%s' "$FW_TEST_CGROUP_NS"; }
_fw_apply_selector() { printf '%s' "$FW_TEST_SELECTOR"; }
fw_mode_context_current() { printf '%s' "$FW_TEST_MODE_CONTEXT"; }

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

_TUN_RULE='id=tun-v4 class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
_CTL_RULE='id=ctl-v4 class=control-bootstrap proto=tcp family=ipv4 dst=198.51.100.10 ports=443 iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none'
_BAD_RULE='id=bad class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'

_state_mode() {
    stat -Lc '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

_reset() {
    export FW_APPLY_STATE_DIR="$WORK/state"
    export FW_APPLY_USE_SUDO=0
    rm -rf "$WORK/state" "$WORK/state-link" "$WORK/store" "$WORK/log" "$WORK/sudo.log"
    : >"$WORK/log"
    export STUB_CHECK_RC=0
    export STUB_APPLY_RC=0
    export STUB_STDERR=""
    FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
    FW_TEST_NETNS="4026532284 12345"
    FW_TEST_CGROUP_NS="4026533000 67890"
    FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
    FW_TEST_MODE_CONTEXT=""
    fw_policy_iface_map tun0 lo eth0
}

_install_verified() {
    fw_apply_install "$1" adguardvpn_fw output >/dev/null 2>&1 && \
        fw_apply_verify adguardvpn_fw >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Kernel gate and error classification
# ---------------------------------------------------------------------------

test_preflight_rejects_unsupported_kernel() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    if fw_apply_preflight >/dev/null 2>&1; then
        _bad "preflight refuses a kernel without nft socket support"
    else
        _ok "preflight refuses a kernel without nft socket support"
    fi
    if [ "$FW_APPLY_LAST_ERROR_CLASS" = "kernel" ]; then
        _ok "unsupported socket expression is classified as a kernel failure"
    else
        _bad "unsupported socket expression is classified as a kernel failure (got ${FW_APPLY_LAST_ERROR_CLASS:-empty})"
    fi
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
}

test_preflight_classifies_privilege_failure() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="nft: cache initialization failed: Operation not permitted"
    if fw_apply_preflight >/dev/null 2>&1; then
        _bad "preflight refuses an unprivileged nft invocation"
    else
        _ok "preflight refuses an unprivileged nft invocation"
    fi
    if [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
        _ok "netlink EPERM is classified as a privilege failure, not a kernel gap"
    else
        _bad "netlink EPERM is classified as a privilege failure (got ${FW_APPLY_LAST_ERROR_CLASS:-empty})"
    fi
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
}

test_preflight_accepts_supported_kernel() {
    _reset
    if fw_apply_preflight >/dev/null 2>&1; then
        _ok "preflight accepts a kernel with nft socket support"
    else
        _bad "preflight accepts a kernel with nft socket support"
    fi
    if [ -z "$FW_APPLY_LAST_ERROR_CLASS" ]; then
        _ok "successful preflight leaves no error class behind"
    else
        _bad "successful preflight leaves no error class behind"
    fi
}

test_sudo_path_is_used_when_forced() {
    _reset
    if [ "$(id -u)" -eq 0 ]; then
        _ok "sudo path test skipped because the test runs as root"
        return 0
    fi
    mkdir -p "$WORK/bin"
    cat >"$WORK/bin/sudo" <<'SUDOEOF'
#!/bin/bash
printf '%s\n' "$*" >>"$SUDO_LOG"
while [ "$#" -gt 0 ]; do
    case "$1" in
        -n|--) shift ;;
        *) break ;;
    esac
done
exec "$@"
SUDOEOF
    chmod +x "$WORK/bin/sudo"
    local old_path="$PATH"
    export SUDO_LOG="$WORK/sudo.log"
    export FW_APPLY_USE_SUDO=1
    PATH="$WORK/bin:$PATH"
    if fw_apply_preflight >/dev/null 2>&1 && [ -s "$WORK/sudo.log" ]; then
        _ok "non-root nft execution goes through sudo -n"
    else
        _bad "non-root nft execution goes through sudo -n"
    fi
    PATH="$old_path"
    export FW_APPLY_USE_SUDO=0
    unset SUDO_LOG
}

# ---------------------------------------------------------------------------
# State preparation
# ---------------------------------------------------------------------------

test_prepare_state_is_private() {
    _reset
    if fw_apply_prepare_state >/dev/null 2>&1 && \
       [ -d "$WORK/state" ] && \
       [ "$(_state_mode "$WORK/state")" = "700" ]; then
        _ok "prepare_state creates a 0700 appuser-private directory"
    else
        _bad "prepare_state creates a 0700 appuser-private directory"
    fi
}

test_prepare_state_refuses_symlink() {
    _reset
    mkdir -p "$WORK/real-state"
    ln -s "$WORK/real-state" "$WORK/state-link"
    export FW_APPLY_STATE_DIR="$WORK/state-link"
    if fw_apply_prepare_state >/dev/null 2>&1; then
        _bad "prepare_state refuses a symlinked state directory"
    else
        _ok "prepare_state refuses a symlinked state directory"
    fi
}

test_prepare_state_refuses_non_directory() {
    _reset
    : >"$WORK/state"
    if fw_apply_prepare_state >/dev/null 2>&1; then
        _bad "prepare_state refuses a non-directory state path"
    else
        _ok "prepare_state refuses a non-directory state path"
    fi
}

# ---------------------------------------------------------------------------
# Install / verify
# ---------------------------------------------------------------------------

test_install_creates_table_and_state() {
    _reset
    if fw_apply_install "$_CTL_RULE
$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1 && \
       [ -f "$WORK/store" ] && [ -f "$WORK/state/candidate.batch" ] && \
       [ -f "$WORK/state/candidate.json" ] && \
       [ ! -f "$WORK/state/last-safe.batch" ]; then
        _ok "install creates the table and records a candidate, not yet safe"
    else
        _bad "install creates the table and records a candidate, not yet safe"
    fi
}

test_install_records_context() {
    _reset
    FW_TEST_MODE_CONTEXT='mode=TUN ifaces=tun0,eth0 endpoints=198.51.100.10:443'
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    if jq -e --arg boot "$FW_TEST_BOOT" --arg netns "$FW_TEST_NETNS" \
        --arg cgroup "$FW_TEST_CGROUP_NS" --arg selector "$FW_TEST_SELECTOR" \
        --arg mode "$FW_TEST_MODE_CONTEXT" '
        .context.boot_id == $boot and
        .context.netns == $netns and
        .context.cgroup_ns == $cgroup and
        .context.selector == $selector and
        .context.mode_context == $mode
    ' "$WORK/state/candidate.json" >/dev/null 2>&1; then
        _ok "candidate records boot/netns/cgroup/selector/mode context"
    else
        _bad "candidate records boot/netns/cgroup/selector/mode context"
    fi
}

test_install_rejects_invalid_batch_without_side_effects() {
    _reset
    if fw_apply_install "$_BAD_RULE" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "install rejects a forbidden rule class"
    else
        _ok "install rejects a forbidden rule class"
    fi
    if [ ! -f "$WORK/store" ]; then
        _ok "rejected batch leaves no table behind"
    else
        _bad "rejected batch leaves no table behind"
    fi
}

test_install_first_call_omits_delete() {
    _reset
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    if grep -q "delete table" "$WORK/log"; then
        _bad "first install does not delete an absent table"
    else
        _ok "first install does not delete an absent table"
    fi
}

test_install_second_call_is_atomic_and_keeps_one_table() {
    _reset
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    local first
    first=$(cat "$WORK/store")
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    # A replacement is a single delete+create transaction: exactly one table
    # line survives, and the recreated table is structurally identical.
    if [ "$(grep -c "^table inet " "$WORK/store")" -eq 1 ] && \
       [ "$(cat "$WORK/store")" = "$first" ]; then
        _ok "replacement keeps exactly one structurally identical table"
    else
        _bad "replacement keeps exactly one structurally identical table"
    fi
}

test_failed_apply_preserves_previous_generation() {
    _reset
    _install_verified "$_TUN_RULE"
    local before safe
    before=$(cat "$WORK/store")
    safe=$(cat "$WORK/state/last-safe.json")
    export STUB_APPLY_RC=1
    export STUB_STDERR="Operation not permitted"
    if fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "apply failure is reported"
    else
        _ok "apply failure is reported"
    fi
    if [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
        _ok "apply privilege failure is classified explicitly"
    else
        _bad "apply privilege failure is classified explicitly (got ${FW_APPLY_LAST_ERROR_CLASS:-empty})"
    fi
    export STUB_APPLY_RC=0
    export STUB_STDERR=""
    if [ "$(cat "$WORK/store")" = "$before" ]; then
        _ok "failed apply preserves the previous table"
    else
        _bad "failed apply preserves the previous table"
    fi
    if [ "$(cat "$WORK/state/last-safe.json")" = "$safe" ]; then
        _ok "failed apply preserves the previous safe generation"
    else
        _bad "failed apply preserves the previous safe generation"
    fi
}

test_verify_detects_structural_drift() {
    _reset
    _install_verified "$_TUN_RULE"
    if [ -f "$WORK/state/last-safe.json" ]; then
        _ok "verify promotes the applied candidate to last-known-safe"
    else
        _bad "verify promotes the applied candidate to last-known-safe"
    fi
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    printf 'tampered\n' >>"$WORK/store"
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify detects structural tampering"
    else
        _ok "verify detects structural tampering"
    fi
}

test_verify_refuses_stale_context() {
    _reset
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    FW_TEST_NETNS="4026599999 99999"
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify refuses a candidate from a previous netns"
    else
        _ok "verify refuses a candidate from a previous netns"
    fi
    if [ ! -f "$WORK/state/last-safe.json" ]; then
        _ok "stale candidate is never promoted"
    else
        _bad "stale candidate is never promoted"
    fi
}

test_verify_refuses_stale_mode_context() {
    _reset
    FW_TEST_MODE_CONTEXT='mode=SOCKS endpoints=old'
    fw_apply_install "$_TUN_RULE" adguardvpn_fw output >/dev/null 2>&1
    FW_TEST_MODE_CONTEXT='mode=SOCKS endpoints=new'
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify refuses a candidate after the endpoint context changed"
    else
        _ok "verify refuses a candidate after the endpoint context changed"
    fi
}

# ---------------------------------------------------------------------------
# Rollback eligibility
# ---------------------------------------------------------------------------

test_rollback_restores_last_safe_generation() {
    _reset
    _install_verified "$_TUN_RULE"
    local safe
    safe=$(cat "$WORK/state/last-safe.batch")
    fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1 && \
       [ "$(cat "$WORK/state/last-safe.batch")" = "$safe" ] && \
       ! grep -q "ctl-v4" "$WORK/store"; then
        _ok "rollback restores the last known safe generation"
    else
        _bad "rollback restores the last known safe generation"
    fi
}

test_rollback_refuses_without_snapshot() {
    _reset
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses when no safe generation exists"
    else
        _ok "rollback refuses when no safe generation exists"
    fi
}

test_rollback_refuses_permissive_snapshot() {
    _reset
    _install_verified "$_TUN_RULE"
    local bad_hash
    bad_hash=$(fw_policy_hash "$_BAD_RULE")
    jq --arg batch "$_BAD_RULE" --arg hash "$bad_hash" \
        '.batch = $batch | .policy_sha256 = $hash' \
        "$WORK/state/last-safe.json" >"$WORK/state/last-safe.json.new" && \
        mv -f "$WORK/state/last-safe.json.new" "$WORK/state/last-safe.json"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a permissive safe record"
    else
        _ok "rollback refuses a permissive safe record"
    fi
}

test_rollback_refuses_stale_netns_without_nft() {
    _reset
    _install_verified "$_TUN_RULE"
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
        _ok "stale-context rollback is refused before any nft invocation"
    else
        _bad "stale-context rollback is refused before any nft invocation"
    fi
}

test_rollback_refuses_stale_cgroup_namespace() {
    _reset
    _install_verified "$_TUN_RULE"
    FW_TEST_CGROUP_NS="4026539999 11111"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe generation from another cgroup namespace"
    else
        _ok "rollback refuses a safe generation from another cgroup namespace"
    fi
}

test_rollback_refuses_stale_boot() {
    _reset
    _install_verified "$_TUN_RULE"
    FW_TEST_BOOT="99999999-8888-7777-6666-555555555555"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe generation from another boot"
    else
        _ok "rollback refuses a safe generation from another boot"
    fi
}

test_rollback_refuses_stale_mode_context() {
    _reset
    FW_TEST_MODE_CONTEXT='mode=TUN endpoints=old'
    _install_verified "$_TUN_RULE"
    FW_TEST_MODE_CONTEXT='mode=TUN endpoints=new'
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe generation with a changed endpoint context"
    else
        _ok "rollback refuses a safe generation with a changed endpoint context"
    fi
}

test_rollback_refuses_tampered_safe_record() {
    _reset
    _install_verified "$_TUN_RULE"
    local before after
    jq '.policy_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"' \
        "$WORK/state/last-safe.json" >"$WORK/state/last-safe.json.new" && \
        mv -f "$WORK/state/last-safe.json.new" "$WORK/state/last-safe.json"
    before=$(wc -l <"$WORK/log")
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback refuses a safe record whose policy hash does not match its batch"
    else
        _ok "rollback refuses a safe record whose policy hash does not match its batch"
    fi
    after=$(wc -l <"$WORK/log")
    if [ "$before" -eq "$after" ]; then
        _ok "hash-ineligible rollback is refused before any nft invocation"
    else
        _bad "hash-ineligible rollback is refused before any nft invocation"
    fi
}

# ---------------------------------------------------------------------------
# Publication and teardown
# ---------------------------------------------------------------------------

test_publish_refuses_symlink_target() {
    _reset
    fw_apply_prepare_state >/dev/null 2>&1
    : >"$WORK/target"
    ln -s "$WORK/target" "$WORK/state/last-safe.json"
    if _fw_apply_publish_file "$WORK/state/last-safe.json" "attack" >/dev/null 2>&1; then
        _bad "state publication refuses a symlink target"
    else
        _ok "state publication refuses a symlink target"
    fi
    if [ ! -s "$WORK/target" ]; then
        _ok "symlink target is left untouched"
    else
        _bad "symlink target is left untouched"
    fi
}

test_install_fails_when_candidate_publication_fails() {
    _reset
    _install_verified "$_TUN_RULE"
    local safe
    safe=$(cat "$WORK/state/last-safe.json")
    mkdir "$WORK/state/candidate.json"
    if fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "install reports an explicit failure when candidate publication fails"
    else
        _ok "install reports an explicit failure when candidate publication fails"
    fi
    if [ "$(cat "$WORK/state/last-safe.json")" = "$safe" ]; then
        _ok "failed candidate publication leaves the previous safe generation intact"
    else
        _bad "failed candidate publication leaves the previous safe generation intact"
    fi
}

test_verify_fails_when_safe_publication_fails() {
    _reset
    _install_verified "$_TUN_RULE"
    local safe_before
    safe_before=$(cat "$WORK/state/last-safe.json")
    fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1
    mv "$WORK/state/last-safe.json" "$WORK/state/last-safe.json.saved"
    mkdir "$WORK/state/last-safe.json"
    if fw_apply_verify adguardvpn_fw >/dev/null 2>&1; then
        _bad "verify reports an explicit failure when safe publication fails"
    else
        _ok "verify reports an explicit failure when safe publication fails"
    fi
    if [ -f "$WORK/state/candidate.json" ]; then
        _ok "failed safe publication leaves the candidate un-promoted"
    else
        _bad "failed safe publication leaves the candidate un-promoted"
    fi
    if [ "$(cat "$WORK/state/last-safe.json.saved")" = "$safe_before" ]; then
        _ok "previous safe metadata is preserved for recovery"
    else
        _bad "previous safe metadata is preserved for recovery"
    fi
}

test_hash_ignores_counters() {
    _reset
    local a b
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 1 bytes 1 accept\n    }\n}\n' >"$WORK/store"
    a=$(fw_apply_hash adguardvpn_fw)
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 99 bytes 4242 accept\n    }\n}\n' >"$WORK/store"
    b=$(fw_apply_hash adguardvpn_fw)
    if [ "$a" = "$b" ]; then
        _ok "structural hash is counter independent"
    else
        _bad "structural hash is counter independent"
    fi
}

test_hash_detects_extra_rule_with_counters() {
    _reset
    local a b
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 1 bytes 1 accept\n    }\n}\n' >"$WORK/store"
    a=$(fw_apply_hash adguardvpn_fw)
    printf 'table inet adguardvpn_fw {\n    chain output {\n        counter packets 1 bytes 1 accept\n        counter packets 1 bytes 1 accept\n    }\n}\n' >"$WORK/store"
    b=$(fw_apply_hash adguardvpn_fw)
    if [ "$a" != "$b" ]; then
        _ok "structural hash includes rules that carry counters"
    else
        _bad "structural hash includes rules that carry counters"
    fi
}

test_remove_deletes_owned_table_and_state() {
    _reset
    _install_verified "$_TUN_RULE"
    fw_apply_remove adguardvpn_fw >/dev/null 2>&1
    if [ ! -f "$WORK/store" ] && \
       [ ! -f "$WORK/state/last-safe.batch" ] && \
       [ ! -f "$WORK/state/last-safe.json" ]; then
        _ok "remove deletes the owned table and its safe state"
    else
        _bad "remove deletes the owned table and its safe state"
    fi
}

test_remove_aborts_before_table_when_state_cannot_be_removed() {
    _reset
    _install_verified "$_TUN_RULE"
    rm -f "$WORK/state/last-safe.json"
    mkdir "$WORK/state/last-safe.json"
    if fw_apply_remove adguardvpn_fw >/dev/null 2>&1; then
        _bad "teardown reports failure when the safe state cannot be removed"
    else
        _ok "teardown reports failure when the safe state cannot be removed"
    fi
    if [ -f "$WORK/store" ]; then
        _ok "teardown aborts before deleting the table when state removal fails"
    else
        _bad "teardown aborts before deleting the table when state removal fails"
    fi
}

test_require_nft_fails_closed() {
    _reset
    FW_APPLY_NFT="$WORK/does-not-exist"
    if fw_apply_require_nft >/dev/null 2>&1; then
        _bad "missing nft binary fails closed"
    else
        _ok "missing nft binary fails closed"
    fi
    FW_APPLY_NFT="$STUB"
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
    echo "firewall_apply: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -eq 0 ]; then
        TEST_SUMMARY_RC=0
    else
        TEST_SUMMARY_RC=1
    fi
    return "$TEST_SUMMARY_RC"
}

trap test_summary EXIT

test_preflight_rejects_unsupported_kernel
test_preflight_classifies_privilege_failure
test_preflight_accepts_supported_kernel
test_sudo_path_is_used_when_forced
test_prepare_state_is_private
test_prepare_state_refuses_symlink
test_prepare_state_refuses_non_directory
test_install_creates_table_and_state
test_install_records_context
test_install_rejects_invalid_batch_without_side_effects
test_install_first_call_omits_delete
test_install_second_call_is_atomic_and_keeps_one_table
test_failed_apply_preserves_previous_generation
test_verify_detects_structural_drift
test_verify_refuses_stale_context
test_verify_refuses_stale_mode_context
test_rollback_restores_last_safe_generation
test_rollback_refuses_without_snapshot
test_rollback_refuses_permissive_snapshot
test_rollback_refuses_stale_netns_without_nft
test_rollback_refuses_stale_cgroup_namespace
test_rollback_refuses_stale_boot
test_rollback_refuses_stale_mode_context
test_rollback_refuses_tampered_safe_record
test_publish_refuses_symlink_target
test_install_fails_when_candidate_publication_fails
test_verify_fails_when_safe_publication_fails
test_hash_ignores_counters
test_hash_detects_extra_rule_with_counters
test_remove_deletes_owned_table_and_state
test_remove_aborts_before_table_when_state_cannot_be_removed
test_require_nft_fails_closed

test_summary
exit $?

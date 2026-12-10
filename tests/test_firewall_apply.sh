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
        input=$(cat)
        # Fault: the kernel accepts the check (`-c`) but rejects the socket
        # cgroup expression in the real transaction, exactly like a kernel
        # without nft socket cgroup support.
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
        # Fault: the live policy is replaced between the apply and the read-back.
        # "accept" keeps our rules but flips the rendered chain to accept and
        # puts a drop in another chain, so a table-wide "policy drop" string
        # still matches; "foreign" keeps our drop but adds an allow rule; the
        # last three keep an id and/or comment intact and change what the rule
        # actually matches, which a presence check cannot see.
        case "${STUB_TAMPER_CHAIN:-}" in
            accept)
                awk '{
                    if (!done && $0 ~ /policy drop;/) {
                        sub(/policy drop;/, "policy accept;")
                        print
                        print "    chain other {"
                        print "        type filter hook input priority 0; policy drop;"
                        print "    }"
                        done = 1
                        next
                    }
                    print
                }' "$STORE" >"${STORE}.tamper.$$" && mv -f "${STORE}.tamper.$$" "$STORE"
                ;;
            foreign)
                awk '{
                    print
                    if (!done && $0 ~ /policy drop;/) {
                        print "        oifname \"eth0\" counter accept comment \"allow:rogue:control-bootstrap\""
                        done = 1
                    }
                }' "$STORE" >"${STORE}.tamper.$$" && mv -f "${STORE}.tamper.$$" "$STORE"
                ;;
            widen)
                awk '{
                    if (!done && $0 ~ /allow:isolation-lo-tcp-v4/) {
                        sub(/oifname "lo" /, "")
                        done = 1
                    }
                    print
                }' "$STORE" >"${STORE}.tamper.$$" && mv -f "${STORE}.tamper.$$" "$STORE"
                ;;
            nocomment)
                awk '{
                    if (!done && $0 ~ /allow:isolation-lo-udp-v4/) {
                        sub(/ comment "allow:isolation-lo-udp-v4:loopback-service"/, "")
                        done = 1
                    }
                    print
                }' "$STORE" >"${STORE}.tamper.$$" && mv -f "${STORE}.tamper.$$" "$STORE"
                ;;
            extra)
                awk '{
                    print
                    if (!done && $0 ~ /policy drop;/) {
                        print "        oifname \"lo\" meta nfproto ipv4 meta l4proto tcp counter accept comment \"allow:isolation-extra:loopback-service\""
                        done = 1
                    }
                }' "$STORE" >"${STORE}.tamper.$$" && mv -f "${STORE}.tamper.$$" "$STORE"
                ;;
        esac
        # Simulate the kernel printing live counters on the stored rules.
        if [ "${STUB_KERNEL_COUNTERS:-0}" -eq 1 ]; then
            awk '{
                if ($0 ~ /counter accept/) {
                    sub(/counter accept/, "counter packets 7 bytes 1234 accept")
                }
                print
            }' "$STORE" >"${STORE}.ctr.$$" && mv -f "${STORE}.ctr.$$" "$STORE"
        fi
        # Simulate a real `nft -s list`: the kernel stores and prints the
        # layer-4 protocol as a number, while the renderer writes its name.
        if [ "${STUB_KERNEL_L4NUM:-0}" -eq 1 ]; then
            awk '{
                gsub(/meta l4proto tcp/, "meta l4proto 6")
                gsub(/meta l4proto udp/, "meta l4proto 17")
                print
            }' "$STORE" >"${STORE}.l4.$$" && mv -f "${STORE}.l4.$$" "$STORE"
        fi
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
    unset STUB_TAMPER_CHAIN
    unset STUB_KERNEL_COUNTERS
    unset STUB_FAIL_CGROUP
    unset STUB_KERNEL_L4NUM
    unset FW_APPLY_SOCKET_CGROUP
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
    local safe live_before
    safe=$(cat "$WORK/state/last-safe.json")
    live_before=$(cat "$WORK/store")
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
    # Commit-boundary coverage: the kernel already accepted the new batch, so
    # the live table must be put back to the verified previous generation
    # instead of being left on the unrecorded one.
    if [ "$(cat "$WORK/store")" = "$live_before" ]; then
        _ok "failed candidate publication restores the verified previous live table"
    else
        _bad "failed candidate publication restores the verified previous live table"
    fi
    if [ "$(fw_apply_hash adguardvpn_fw)" = "$(jq -r '.live_sha256' "$WORK/state/last-safe.json")" ]; then
        _ok "restored live table hashes to the recorded safe generation"
    else
        _bad "restored live table hashes to the recorded safe generation"
    fi
}

test_first_install_failure_switches_to_isolation() {
    _reset
    fw_apply_prepare_state >/dev/null 2>&1
    # No safe generation exists, so the restore step cannot run: the commit
    # boundary must fall back to the verified minimal isolation policy.
    mkdir "$WORK/state/candidate.json"
    if fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1; then
        _bad "first install reports failure when its generation cannot be recorded"
    else
        _ok "first install reports failure when its generation cannot be recorded"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "first install failure switches the live table to the isolation policy"
    else
        _bad "first install failure switches the live table to the isolation policy"
    fi
    if grep -q 'comment "allow:ctl-v4' "$WORK/store" 2>/dev/null; then
        _bad "the unrecorded generation does not stay live"
    else
        _ok "the unrecorded generation does not stay live"
    fi
    if grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the isolation table denies by default"
    else
        _bad "the isolation table denies by default"
    fi
}

test_rollback_verification_failure_switches_to_isolation() {
    _reset
    _install_verified "$_TUN_RULE"
    # A safe record whose hash the kernel cannot reproduce: the rollback batch
    # is accepted and then fails verification.  The rollback cannot restore
    # "the previous generation" (it is that restore), so the commit boundary
    # must switch to the isolation policy.
    jq '.live_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"' \
        "$WORK/state/last-safe.json" >"$WORK/state/last-safe.json.new" && \
        mv -f "$WORK/state/last-safe.json.new" "$WORK/state/last-safe.json"
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1; then
        _bad "rollback reports failure when the live table does not match the safe hash"
    else
        _ok "rollback reports failure when the live table does not match the safe hash"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "unverified rollback switches the live table to the isolation policy"
    else
        _bad "unverified rollback switches the live table to the isolation policy"
    fi
    if grep -q 'comment "allow:tun-v4' "$WORK/store" 2>/dev/null; then
        _bad "the unverified rollback result does not stay live"
    else
        _ok "the unverified rollback result does not stay live"
    fi
}

# The isolation read-back must confirm the chain that was rendered, not any
# `policy drop` string in the table: a policy replaced between the apply and the
# read-back must not look healthy.
test_isolation_readback_rejects_drop_in_another_chain() {
    _reset
    export STUB_TAMPER_CHAIN=accept
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "isolation read-back rejects a drop policy outside the rendered chain"
    else
        _ok "isolation read-back rejects a drop policy outside the rendered chain"
    fi
    unset STUB_TAMPER_CHAIN
}

test_isolation_readback_rejects_foreign_allow_rule() {
    _reset
    export STUB_TAMPER_CHAIN=foreign
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "isolation read-back rejects an allow rule it did not render"
    else
        _ok "isolation read-back rejects an allow rule it did not render"
    fi
    unset STUB_TAMPER_CHAIN
}

# The emergency isolation pins the loopback role itself: a shell without the
# render-time interface map (recovery, healthcheck) must still render the
# intended policy instead of an inert one, and the caller's map is left alone.
test_isolation_does_not_need_the_iface_map() {
    _reset
    unset 'FW_POLICY_IFACE[loopback]'
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation renders without a caller-provided interface map"
    else
        _bad "isolation renders without a caller-provided interface map"
    fi
    if grep -q 'oifname "lo"' "$WORK/store" 2>/dev/null && \
       ! grep -q 'oifname "MISSING"' "$WORK/store" 2>/dev/null; then
        _ok "isolation pins the loopback role to lo"
    else
        _bad "isolation pins the loopback role to lo"
    fi
    if [ -z "${FW_POLICY_IFACE[loopback]+x}" ]; then
        _ok "the caller's interface map is restored after rendering"
    else
        _bad "the caller's interface map is restored after rendering"
    fi
}

# The reviewer's case: the rendered id and comment survive, the rule body is
# widened (the loopback interface matcher is gone), so the rule set is no longer
# the one that was rendered.  A presence check cannot see this.
test_isolation_readback_rejects_widened_rule() {
    _reset
    export STUB_TAMPER_CHAIN=widen
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "isolation read-back rejects an accept whose match was widened"
    else
        _ok "isolation read-back rejects an accept whose match was widened"
    fi
    if grep -q 'allow:isolation-lo-tcp-v4:loopback-service' "$WORK/store" 2>/dev/null; then
        _ok "the widened rule keeps its id and comment, so only set equality rejects it"
    else
        _bad "the widened rule keeps its id and comment, so only set equality rejects it"
    fi
    unset STUB_TAMPER_CHAIN
}

test_isolation_readback_rejects_rule_without_comment() {
    _reset
    export STUB_TAMPER_CHAIN=nocomment
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "isolation read-back rejects an accept whose comment was removed"
    else
        _ok "isolation read-back rejects an accept whose comment was removed"
    fi
    unset STUB_TAMPER_CHAIN
}

test_isolation_readback_rejects_extra_isolation_rule() {
    _reset
    export STUB_TAMPER_CHAIN=extra
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "isolation read-back rejects an extra accept tagged with an isolation id"
    else
        _ok "isolation read-back rejects an extra accept tagged with an isolation id"
    fi
    unset STUB_TAMPER_CHAIN
}

test_isolation_readback_normalizes_live_counters() {
    _reset
    export STUB_KERNEL_COUNTERS=1
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation read-back tolerates live counter values"
    else
        _bad "isolation read-back tolerates live counter values"
    fi
    unset STUB_KERNEL_COUNTERS
}

# --- cgroup-free minimal isolation fallback -------------------------------
# A kernel without nft socket cgroup support (the 7.0.14-linuxkit case) must
# still receive the minimal isolation policy.  The preflight -- the same probe
# the mode gate uses -- reports ENOENT for `socket cgroupv2`, so the policy is
# rendered without the selector and the kernel is left with a real
# `policy drop` chain instead of no policy at all.
test_isolation_without_cgroup_support_uses_cgroup_free_variant() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    local out rc
    out=$(fw_apply_install_isolation_kernel adguardvpn_fw output 2>&1)
    rc=$?
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
    if [ "$rc" -eq 0 ]; then
        _ok "isolation installs on a kernel without socket cgroup support"
    else
        _bad "isolation installs on a kernel without socket cgroup support"
    fi
    if grep -q 'policy drop;' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free isolation chain denies by default"
    else
        _bad "the cgroup-free isolation chain denies by default"
    fi
    if [ "$(grep -c 'comment "allow:isolation-' "$WORK/store" 2>/dev/null)" -eq 4 ]; then
        _ok "the cgroup-free isolation keeps all four family/protocol allows"
    else
        _bad "the cgroup-free isolation keeps all four family/protocol allows"
    fi
    if grep -q 'oifname "lo" meta nfproto ipv4 meta l4proto tcp counter accept comment "allow:isolation-lo-tcp-v4:loopback-service"' "$WORK/store" 2>/dev/null && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free isolation matches loopback without a cgroup selector"
    else
        _bad "the cgroup-free isolation matches loopback without a cgroup selector"
    fi
    if printf '%s' "$out" | grep -q 'using the cgroup-free minimal isolation policy'; then
        _ok "the cgroup-free fallback is reported at WARN"
    else
        _bad "the cgroup-free fallback is reported at WARN"
    fi
}

# The capability probe itself: one nft check decides both variants, and the
# answer is cached so a retry or a later recovery pass does not spend another
# check (or disagree with the gate the mode layer already ran).
test_socket_cgroup_probe_reports_and_caches_capability() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    local probes
    if fw_apply_socket_cgroup_supported; then
        _bad "the capability probe reports an unsupported kernel"
    else
        _ok "the capability probe reports an unsupported kernel"
    fi
    if [ "${FW_APPLY_SOCKET_CGROUP:-}" = "0" ]; then
        _ok "the capability probe caches the unsupported answer"
    else
        _bad "the capability probe caches the unsupported answer"
    fi
    probes=$(grep -c '^-c' "$WORK/log" 2>/dev/null || true)
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
    if fw_apply_socket_cgroup_supported; then
        _bad "the capability probe keeps the cached unsupported answer"
    else
        _ok "the capability probe keeps the cached unsupported answer"
    fi
    if [ "$(grep -c '^-c' "$WORK/log" 2>/dev/null || true)" = "$probes" ]; then
        _ok "the cached capability answer costs no further nft check"
    else
        _bad "the cached capability answer costs no further nft check"
    fi

    _reset
    if fw_apply_socket_cgroup_supported; then
        _ok "the capability probe reports a supported kernel"
    else
        _bad "the capability probe reports a supported kernel"
    fi
    if [ "${FW_APPLY_SOCKET_CGROUP:-}" = "1" ]; then
        _ok "the capability probe caches the supported answer"
    else
        _bad "the capability probe caches the supported answer"
    fi
}

# A supported kernel must keep the cgroup variant unchanged: the selector is
# the identity boundary, so a silent downgrade would be a real regression.
test_isolation_with_cgroup_support_keeps_the_cgroup_variant() {
    _reset
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation installs on a kernel with socket cgroup support"
    else
        _bad "isolation installs on a kernel with socket cgroup support"
    fi
    if [ "$(grep -c 'socket cgroupv2 level 0 "." counter accept' "$WORK/store" 2>/dev/null)" -eq 4 ]; then
        _ok "the cgroup variant keeps the selector on all four allows"
    else
        _bad "the cgroup variant keeps the selector on all four allows"
    fi
}

# The real failure mode can also appear at apply time: the check accepts the
# expression and the transaction is rejected.  The kernel then holds the
# cgroup-free policy, and the install reports success because packets are
# denied and admission stays closed.
test_isolation_retries_cgroup_free_when_the_apply_rejects_the_selector() {
    _reset
    export STUB_FAIL_CGROUP=1
    local out rc
    out=$(fw_apply_install_isolation_kernel adguardvpn_fw output 2>&1)
    rc=$?
    export STUB_FAIL_CGROUP=0
    if [ "$rc" -eq 0 ]; then
        _ok "isolation succeeds when the transaction rejects the cgroup selector"
    else
        _bad "isolation succeeds when the transaction rejects the cgroup selector"
    fi
    if grep -q 'oifname "lo" meta nfproto ipv6 meta l4proto udp counter accept' "$WORK/store" 2>/dev/null && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the retry installs the cgroup-free rules in the kernel"
    else
        _bad "the retry installs the cgroup-free rules in the kernel"
    fi
    if printf '%s' "$out" | grep -q 'retrying with the cgroup-free variant'; then
        _ok "the rejected selector is reported before the retry"
    else
        _bad "the rejected selector is reported before the retry"
    fi
}

# The recorded entry point must also end in success: the rejection happens even
# though the check (`-c`) accepted the expression, so the commit-boundary
# recovery has to hand over to the cgroup-free isolation path.
test_install_isolation_reports_success_after_cgroup_rejection() {
    _reset
    export STUB_FAIL_CGROUP=1
    if fw_apply_install_isolation adguardvpn_fw output >/dev/null 2>&1; then
        _ok "install isolation reports success after the cgroup selector was rejected"
    else
        _bad "install isolation reports success after the cgroup selector was rejected"
    fi
    export STUB_FAIL_CGROUP=0
    if [ "$(grep -c 'comment "allow:isolation-' "$WORK/store" 2>/dev/null)" -eq 4 ] && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free isolation is the live policy after the fallback"
    else
        _bad "the cgroup-free isolation is the live policy after the fallback"
    fi
    if [ ! -f "$WORK/state/last-safe.json" ]; then
        _ok "the cgroup-free isolation is never promoted to last-known-safe"
    else
        _bad "the cgroup-free isolation is never promoted to last-known-safe"
    fi
}

# Read-back equality must be scoped to the selected variant.  The tamper keeps
# the isolation id and comment and only widens the match, so only rule-set
# equality can reject it.
test_cgroup_free_isolation_readback_rejects_widened_rule() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    export STUB_TAMPER_CHAIN=widen
    export STUB_KERNEL_L4NUM=1
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "cgroup-free isolation read-back rejects an accept whose match was widened"
    else
        _ok "cgroup-free isolation read-back rejects an accept whose match was widened"
    fi
    if grep -q 'allow:isolation-lo-tcp-v4:loopback-service' "$WORK/store" 2>/dev/null && \
       ! grep -q 'oifname "lo" meta nfproto ipv4 meta l4proto tcp counter accept' "$WORK/store" 2>/dev/null; then
        _ok "the widened cgroup-free rule keeps its id and comment, so only set equality rejects it"
    else
        _bad "the widened cgroup-free rule keeps its id and comment, so only set equality rejects it"
    fi
    unset STUB_TAMPER_CHAIN
    unset STUB_KERNEL_L4NUM
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
}

# The real listing spells the layer-4 protocol as the number the kernel stored.
# The read-back must normalize that spelling on both sides, otherwise a healthy
# policy looks like a mismatch and the container fails closed for no reason.
test_isolation_readback_tolerates_kernel_l4proto_numbers() {
    _reset
    export STUB_KERNEL_L4NUM=1
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "isolation read-back tolerates the kernel's numeric l4proto spelling"
    else
        _bad "isolation read-back tolerates the kernel's numeric l4proto spelling"
    fi
    if grep -q 'meta l4proto 6 ' "$WORK/store" 2>/dev/null && \
       grep -q 'meta l4proto 17 ' "$WORK/store" 2>/dev/null; then
        _ok "the live rules were compared in their kernel-normalized form"
    else
        _bad "the live rules were compared in their kernel-normalized form"
    fi
    unset STUB_KERNEL_L4NUM
}

test_cgroup_free_isolation_readback_tolerates_kernel_l4proto_numbers() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    export STUB_KERNEL_L4NUM=1
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _ok "cgroup-free isolation read-back tolerates the kernel's numeric l4proto spelling"
    else
        _bad "cgroup-free isolation read-back tolerates the kernel's numeric l4proto spelling"
    fi
    if grep -q 'meta l4proto 17 counter accept' "$WORK/store" 2>/dev/null && \
       ! grep -q 'socket cgroupv2' "$WORK/store" 2>/dev/null; then
        _ok "the cgroup-free variant was confirmed against the numeric live rules"
    else
        _bad "the cgroup-free variant was confirmed against the numeric live rules"
    fi
    unset STUB_KERNEL_L4NUM
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
}

test_cgroup_free_isolation_readback_rejects_extra_rule() {
    _reset
    export STUB_CHECK_RC=1
    export STUB_STDERR="Could not process rule: No such file or directory"
    export STUB_TAMPER_CHAIN=extra
    if fw_apply_install_isolation_kernel adguardvpn_fw output >/dev/null 2>&1; then
        _bad "cgroup-free isolation read-back rejects an extra isolation accept"
    else
        _ok "cgroup-free isolation read-back rejects an extra isolation accept"
    fi
    unset STUB_TAMPER_CHAIN
    export STUB_CHECK_RC=0
    export STUB_STDERR=""
}

test_verify_fails_when_safe_publication_fails() {
    _reset
    _install_verified "$_TUN_RULE"
    local safe_before live_before
    safe_before=$(cat "$WORK/state/last-safe.json")
    fw_apply_install "$_CTL_RULE" adguardvpn_fw output >/dev/null 2>&1
    live_before=$(cat "$WORK/store")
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
    # The promotion step is metadata-only: the live table was hash-verified
    # immediately before it, so it must stay exactly as verified.  Reverting it
    # here would widen the window instead of closing it.
    if [ "$(cat "$WORK/store")" = "$live_before" ]; then
        _ok "failed promotion leaves the verified live table in place"
    else
        _bad "failed promotion leaves the verified live table in place"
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

# test_summary is the EXIT trap.  A trap that only returns does not publish its
# return value as the script's status, so the harness must exit explicitly: a
# summary that printed failures and then let the script exit 0 made
# run_tests.sh report a green gate.  A status the trap entered with is
# preserved, never overwritten with 0.
test_summary() {
    local status=$?
    rm -rf "$WORK"
    echo ""
    echo "firewall_apply: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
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
test_first_install_failure_switches_to_isolation
test_rollback_verification_failure_switches_to_isolation
test_verify_fails_when_safe_publication_fails
test_isolation_readback_rejects_drop_in_another_chain
test_isolation_readback_rejects_foreign_allow_rule
test_isolation_does_not_need_the_iface_map
test_isolation_readback_rejects_widened_rule
test_isolation_readback_rejects_rule_without_comment
test_isolation_readback_rejects_extra_isolation_rule
test_isolation_readback_normalizes_live_counters
test_isolation_without_cgroup_support_uses_cgroup_free_variant
test_socket_cgroup_probe_reports_and_caches_capability
test_isolation_with_cgroup_support_keeps_the_cgroup_variant
test_isolation_retries_cgroup_free_when_the_apply_rejects_the_selector
test_install_isolation_reports_success_after_cgroup_rejection
test_cgroup_free_isolation_readback_rejects_widened_rule
test_isolation_readback_tolerates_kernel_l4proto_numbers
test_cgroup_free_isolation_readback_tolerates_kernel_l4proto_numbers
test_cgroup_free_isolation_readback_rejects_extra_rule
test_hash_ignores_counters
test_hash_detects_extra_rule_with_counters
test_remove_deletes_owned_table_and_state
test_remove_aborts_before_table_when_state_cannot_be_removed
test_require_nft_fails_closed

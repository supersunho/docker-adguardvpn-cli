#!/bin/bash
#
# Unit tests for firewall_lifecycle.sh — readiness and admission predicates.
#
# Netns/boot/cgroup identity and the mode context are injected so the
# record-matching logic is exercised on any host; no root, /proc, nft or VPN
# is required.  The stub nft store is the live "table" and the VPN data plane
# is a deterministic function stub.
#
# Usage:
#   bash tests/test_firewall_lifecycle.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

command -v jq >/dev/null 2>&1 || {
    echo "jq is required for firewall_lifecycle tests" >&2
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
cmd="$1"
[ "$cmd" = "-s" ] && cmd="$2"
case "$cmd" in
    -c) exit "${STUB_CHECK_RC:-0}" ;;
    -f)
        tmp="${STORE}.tmp.$$"
        : >"$tmp"
        while IFS= read -r line; do
            case "$line" in
                "delete table inet "*) : >"$tmp" ;;
                *) printf '%s\n' "$line" >>"$tmp" ;;
            esac
        done
        mv -f "$tmp" "$STORE"
        exit 0 ;;
    list) [ -f "$STORE" ] || exit 1; cat "$STORE"; exit 0 ;;
    delete) rm -f "$STORE"; exit 0 ;;
esac
exit 0
STUBEOF
chmod +x "$STUB"

export STUB_STORE="$WORK/store"
export STUB_CHECK_RC=0
export FW_APPLY_STATE_DIR="$WORK/apply"
export FW_APPLY_NFT="$STUB"
export FW_APPLY_USE_SUDO=0
export FW_LIFECYCLE_STATE_DIR="$WORK/lifecycle"
export ADGUARD_PREVENTIVE_FIREWALL=false
export ADGUARD_SOCKS5_PORT=1080
export ADGUARD_FIREWALL_ENDPOINTS="198.51.100.10"
unset FW_MODE_ACTIVE_MODE

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"
# shellcheck source=../scripts/lib/firewall_apply.sh
source "${PROJECT_DIR}/scripts/lib/firewall_apply.sh"
# shellcheck source=../scripts/lib/firewall_endpoints.sh
source "${PROJECT_DIR}/scripts/lib/firewall_endpoints.sh"
# shellcheck source=../scripts/lib/firewall_mode.sh
source "${PROJECT_DIR}/scripts/lib/firewall_mode.sh"
# shellcheck source=../scripts/lib/firewall_lifecycle.sh
source "${PROJECT_DIR}/scripts/lib/firewall_lifecycle.sh"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# Injected identity: deterministic and host-independent.
FW_TEST_NETNS="4026532284 12345"
FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
FW_TEST_CGROUP_NS="4026533000 67890"
FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
FW_TEST_MODE_CONTEXT='mode=SOCKS ifaces=lo,eth0 endpoints=none'
fw_lifecycle_netns() { printf '%s' "$FW_TEST_NETNS"; }
fw_lifecycle_boot_id() { printf '%s' "$FW_TEST_BOOT"; }
fw_lifecycle_cgroup_ns() { printf '%s' "$FW_TEST_CGROUP_NS"; }
fw_lifecycle_selector() { printf '%s' "$FW_TEST_SELECTOR"; }
fw_mode_context_current() { printf '%s' "$FW_TEST_MODE_CONTEXT"; }

# VPN / data-plane stubs.
FW_TEST_STATUS_RC=0
FW_TEST_LISTEN_RC=0
FW_TEST_PROBE_RC=0
FW_TEST_LINK_RC=0
check_adguard_vpn_status() { return "$FW_TEST_STATUS_RC"; }
ks_socks_port_listening() { return "$FW_TEST_LISTEN_RC"; }
_fw_lifecycle_socks_probe() { return "$FW_TEST_PROBE_RC"; }
ip() {
    case "$*" in
        *"link show"*) return "$FW_TEST_LINK_RC" ;;
    esac
    return 1
}

_reset() {
    rm -rf "$WORK/apply" "$WORK/lifecycle" "$WORK/store"
    export STUB_CHECK_RC=0
    unset FW_MODE_ACTIVE_MODE
    FW_TEST_NETNS="4026532284 12345"
    FW_TEST_BOOT="11111111-2222-3333-4444-555555555555"
    FW_TEST_CGROUP_NS="4026533000 67890"
    FW_TEST_SELECTOR='cgroupv2 level 0 "/"'
    FW_TEST_MODE_CONTEXT='mode=SOCKS ifaces=lo,eth0 endpoints=none'
    FW_TEST_STATUS_RC=0
    FW_TEST_LISTEN_RC=0
    FW_TEST_PROBE_RC=0
    FW_TEST_LINK_RC=0
    fw_policy_iface_map tun0 lo eth0
}

_ready_socks() {
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
}

_ready_tun() {
    fw_lifecycle_become_firewall_ready TUN tun0 eth0 lo >/dev/null 2>&1
}

_ready_bootstrap() {
    fw_lifecycle_become_firewall_ready BOOTSTRAP "" eth0 lo >/dev/null 2>&1
}

_state_mode() {
    stat -Lc '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Record shape and identity
# ---------------------------------------------------------------------------

test_record_has_required_fields() {
    _reset
    _ready_socks
    local rec
    rec=$(cat "$WORK/lifecycle/readiness.env")
    if printf '%s\n' "$rec" | grep -q "^FW_READY_SCHEMA=2$" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_MODE=SOCKS$" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_NETNS=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_BOOT_ID=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_CGROUP_NS=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_SELECTOR=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_MODE_CONTEXT_B64=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_POLICY_SHA256=" && \
       printf '%s\n' "$rec" | grep -q "^FW_READY_GENERATION="; then
        _ok "record carries mode, generation, hash, boot, netns, cgroup ns, selector and context"
    else
        _bad "record carries mode, generation, hash, boot, netns, cgroup ns, selector and context"
    fi
}

test_record_is_private() {
    _reset
    _ready_socks
    if [ "$(_state_mode "$WORK/lifecycle/readiness.env")" = "600" ] && \
       [ "$(_state_mode "$WORK/lifecycle")" = "700" ]; then
        _ok "readiness record is 0600 inside a 0700 directory"
    else
        _bad "readiness record is 0600 inside a 0700 directory"
    fi
}

test_ready_when_identity_matches() {
    _reset
    _ready_socks
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _ok "firewall ready when netns, boot, cgroup ns, selector and context match"
    else
        _bad "firewall ready when netns, boot, cgroup ns, selector and context match"
    fi
}

test_not_ready_after_netns_change() {
    _reset
    _ready_socks
    FW_TEST_NETNS="4026599999 99999"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness rejects a record from a previous netns"
    else
        _ok "readiness rejects a record from a previous netns"
    fi
}

test_not_ready_after_boot_change() {
    _reset
    _ready_socks
    FW_TEST_BOOT="99999999-8888-7777-6666-555555555555"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness rejects a record from a previous boot"
    else
        _ok "readiness rejects a record from a previous boot"
    fi
}

test_not_ready_after_cgroup_namespace_change() {
    _reset
    _ready_socks
    FW_TEST_CGROUP_NS="4026539999 11111"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness rejects a record from another cgroup namespace"
    else
        _ok "readiness rejects a record from another cgroup namespace"
    fi
}

test_not_ready_after_selector_change() {
    _reset
    _ready_socks
    FW_TEST_SELECTOR='cgroupv2 level 1 "/"'
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness rejects a record for another cgroup selector"
    else
        _ok "readiness rejects a record for another cgroup selector"
    fi
}

test_not_ready_without_record() {
    _reset
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness fails closed with no record"
    else
        _ok "readiness fails closed with no record"
    fi
}

test_not_ready_on_table_absence() {
    _reset
    _ready_socks
    rm -f "$WORK/store"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness treats table absence as failure, not an empty match"
    else
        _ok "readiness treats table absence as failure, not an empty match"
    fi
}

test_not_ready_on_hash_mismatch() {
    _reset
    _ready_socks
    printf 'tampered\n' >>"$WORK/store"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness rejects a policy hash mismatch"
    else
        _ok "readiness rejects a policy hash mismatch"
    fi
}

test_record_symlink_is_refused() {
    _reset
    _ready_socks
    mv "$WORK/lifecycle/readiness.env" "$WORK/lifecycle/real-record"
    ln -s "$WORK/lifecycle/real-record" "$WORK/lifecycle/readiness.env"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness refuses a symlinked record"
    else
        _ok "readiness refuses a symlinked record"
    fi
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _bad "integrity refuses a symlinked record"
    else
        _ok "integrity refuses a symlinked record"
    fi
}

test_record_generation_must_match_safe_generation() {
    _reset
    _ready_socks
    jq '.generation = "00000000000000000000000000000000"' \
        "$WORK/apply/last-safe.json" >"$WORK/apply/last-safe.json.new" && \
        mv -f "$WORK/apply/last-safe.json.new" "$WORK/apply/last-safe.json"
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _ok "a generation change is not classified as privileged integrity loss"
    else
        _bad "a generation change is not classified as privileged integrity loss"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "strict readiness rejects a record that is not the verified safe generation"
    else
        _ok "strict readiness rejects a record that is not the verified safe generation"
    fi
}

test_generation_changes_per_transition() {
    _reset
    local a b
    a=$(fw_lifecycle_generation)
    b=$(fw_lifecycle_generation)
    if [ "$a" != "$b" ] && [ "${#a}" -eq 32 ]; then
        _ok "each readiness transition gets a fresh 128-bit generation"
    else
        _bad "each readiness transition gets a fresh 128-bit generation"
    fi
}

test_invalidate_removes_record() {
    _reset
    _ready_socks
    fw_lifecycle_invalidate >/dev/null 2>&1
    if [ ! -f "$WORK/lifecycle/readiness.env" ]; then
        _ok "invalidate removes the record and closes admission"
    else
        _bad "invalidate removes the record and closes admission"
    fi
}

test_invalidate_without_table_closes_admission() {
    _reset
    _ready_socks
    rm -f "$WORK/store"
    if fw_lifecycle_invalidate >/dev/null 2>&1 && \
       [ ! -f "$WORK/lifecycle/readiness.env" ]; then
        _ok "invalidate closes admission even when the table is already absent"
    else
        _bad "invalidate closes admission even when the table is already absent"
    fi
}

# ---------------------------------------------------------------------------
# Integrity versus strict context / VPN loss
# ---------------------------------------------------------------------------

test_mode_context_change_is_not_integrity_loss() {
    _reset
    _ready_socks
    FW_TEST_MODE_CONTEXT='mode=SOCKS ifaces=lo,eth0 endpoints=rotated'
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _ok "integrity stays true when only the endpoint/mode context changes"
    else
        _bad "integrity stays true when only the endpoint/mode context changes"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "strict readiness closes when the mode context changes"
    else
        _ok "strict readiness closes when the mode context changes"
    fi
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    if [ "$?" -eq 70 ]; then
        _ok "workload admission closes on a mode-context change"
    else
        _bad "workload admission closes on a mode-context change"
    fi
}

test_selector_change_is_not_integrity_loss() {
    _reset
    _ready_socks
    FW_TEST_SELECTOR='cgroupv2 level 1 "/"'
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _ok "a selector/context change is not classified as privileged integrity loss"
    else
        _bad "a selector/context change is not classified as privileged integrity loss"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "strict readiness closes when the selector changes"
    else
        _ok "strict readiness closes when the selector changes"
    fi
}

test_immutable_change_is_integrity_loss() {
    _reset
    _ready_socks
    FW_TEST_CGROUP_NS="4026539999 11111"
    if fw_lifecycle_integrity >/dev/null 2>&1; then
        _bad "integrity fails on a cgroup namespace change"
    else
        _ok "integrity fails on a cgroup namespace change"
    fi
}

test_mode_mismatch_closes_strict_readiness() {
    _reset
    _ready_socks
    if fw_lifecycle_firewall_ready TUN >/dev/null 2>&1; then
        _bad "strict readiness rejects a caller mode that differs from the record"
    else
        _ok "strict readiness rejects a caller mode that differs from the record"
    fi
}

test_active_mode_mismatch_closes_strict_readiness() {
    _reset
    _ready_socks
    export FW_MODE_ACTIVE_MODE=TUN
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "strict readiness rejects a changed active mode"
    else
        _ok "strict readiness rejects a changed active mode"
    fi
    unset FW_MODE_ACTIVE_MODE
}

# ---------------------------------------------------------------------------
# Workload gate
# ---------------------------------------------------------------------------

test_workload_gate_exit_70_without_record() {
    _reset
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload gate exits 70 when firewall is not ready"
    else
        _bad "workload gate exits 70 when firewall is not ready (got $rc)"
    fi
}

test_workload_gate_exit_70_on_netns_change() {
    _reset
    _ready_socks
    FW_TEST_NETNS="4026599999 99999"
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload gate exits 70 after a netns change"
    else
        _bad "workload gate exits 70 after a netns change (got $rc)"
    fi
}

test_workload_gate_exit_70_on_integrity_loss() {
    _reset
    _ready_socks
    printf 'tampered\n' >>"$WORK/store"
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload gate exits 70 on integrity loss"
    else
        _bad "workload gate exits 70 on integrity loss (got $rc)"
    fi
}

test_workload_gate_opens_when_vpn_ready() {
    _reset
    _ready_socks
    if fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1; then
        _ok "workload gate opens when firewall and SOCKS VPN are ready"
    else
        _bad "workload gate opens when firewall and SOCKS VPN are ready"
    fi
}

# ---------------------------------------------------------------------------
# VPN readiness
# ---------------------------------------------------------------------------

test_unknown_mode_is_not_vpn_ready() {
    _reset
    _ready_socks
    if fw_lifecycle_vpn_ready WEIRD "" >/dev/null 2>&1; then
        _bad "an unknown mode is never treated as VPN readiness"
    else
        _ok "an unknown mode is never treated as VPN readiness"
    fi
}

test_bootstrap_is_not_vpn_ready() {
    _reset
    _ready_bootstrap
    if fw_lifecycle_vpn_ready BOOTSTRAP "" >/dev/null 2>&1; then
        _bad "bootstrap policy is never treated as VPN readiness"
    else
        _ok "bootstrap policy is never treated as VPN readiness"
    fi
}

test_vpn_ready_requires_firewall() {
    _reset
    if fw_lifecycle_vpn_ready SOCKS "" >/dev/null 2>&1; then
        _bad "VPN ready requires firewall ready"
    else
        _ok "VPN ready requires firewall ready"
    fi
}

test_socks_vpn_ready_requires_cli_connected() {
    _reset
    _ready_socks
    FW_TEST_STATUS_RC=1
    if fw_lifecycle_vpn_ready SOCKS "" >/dev/null 2>&1; then
        _bad "SOCKS VPN ready requires the CLI to report Connected"
    else
        _ok "SOCKS VPN ready requires the CLI to report Connected"
    fi
}

test_socks_vpn_ready_requires_configured_listener() {
    _reset
    _ready_socks
    FW_TEST_LISTEN_RC=1
    if fw_lifecycle_vpn_ready SOCKS "" >/dev/null 2>&1; then
        _bad "SOCKS VPN ready requires the configured listener"
    else
        _ok "SOCKS VPN ready requires the configured listener"
    fi
}

test_socks_vpn_ready_requires_probe() {
    _reset
    _ready_socks
    FW_TEST_PROBE_RC=1
    if fw_lifecycle_vpn_ready SOCKS "" >/dev/null 2>&1; then
        _bad "SOCKS VPN ready requires a successful listener probe"
    else
        _ok "SOCKS VPN ready requires a successful listener probe"
    fi
}

test_socks_vpn_ready_success() {
    _reset
    _ready_socks
    if fw_lifecycle_vpn_ready SOCKS "" >/dev/null 2>&1; then
        _ok "SOCKS VPN ready with Connected status, listener and probe"
    else
        _bad "SOCKS VPN ready with Connected status, listener and probe"
    fi
}

test_tun_vpn_ready_success() {
    _reset
    _ready_tun
    if fw_lifecycle_vpn_ready TUN tun0 >/dev/null 2>&1; then
        _ok "TUN VPN ready with tunnel and Connected status"
    else
        _bad "TUN VPN ready with tunnel and Connected status"
    fi
}

test_tun_vpn_ready_requires_tunnel_interface() {
    _reset
    _ready_tun
    FW_TEST_LINK_RC=1
    if fw_lifecycle_vpn_ready TUN tun0 >/dev/null 2>&1; then
        _bad "TUN VPN ready requires the tunnel interface"
    else
        _ok "TUN VPN ready requires the tunnel interface"
    fi
}

test_tun_vpn_ready_requires_cli_connected() {
    _reset
    _ready_tun
    FW_TEST_STATUS_RC=1
    if fw_lifecycle_vpn_ready TUN tun0 >/dev/null 2>&1; then
        _bad "TUN VPN ready requires the CLI to report Connected"
    else
        _ok "TUN VPN ready requires the CLI to report Connected"
    fi
}

# ---------------------------------------------------------------------------
# Atomic replacement / republish
# ---------------------------------------------------------------------------

test_record_is_replaced_atomically() {
    _reset
    _ready_socks
    local first
    first=$(cat "$WORK/lifecycle/readiness.env")
    _ready_socks
    local second
    second=$(cat "$WORK/lifecycle/readiness.env")
    local gen1 gen2
    gen1=$(printf '%s\n' "$first" | sed -n 's/^FW_READY_GENERATION=//p')
    gen2=$(printf '%s\n' "$second" | sed -n 's/^FW_READY_GENERATION=//p')
    if [ -n "$gen2" ] && [ "$gen1" != "$gen2" ]; then
        _ok "a new readiness record replaces the previous one"
    else
        _bad "a new readiness record replaces the previous one"
    fi
}

test_republish_after_rollback_reopens_admission() {
    _reset
    _ready_socks
    # Simulate a live policy drift without touching the safe record.
    printf 'tampered\n' >>"$WORK/store"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness closes when the live policy generation changes"
    else
        _ok "readiness closes when the live policy generation changes"
    fi
    if fw_apply_rollback adguardvpn_fw output >/dev/null 2>&1 && \
       fw_lifecycle_republish_ready SOCKS >/dev/null 2>&1 && \
       fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _ok "rollback plus republish restores strict readiness"
    else
        _bad "rollback plus republish restores strict readiness"
    fi
}

test_ready_success_keeps_service_generation_live() {
    _reset
    _ready_socks
    if grep -q 'comment "allow:socks-listener' "$WORK/store" 2>/dev/null && \
       ! grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "a successful readiness transition keeps the service generation live"
    else
        _bad "a successful readiness transition keeps the service generation live"
    fi
}

# The readiness record is the commit boundary of become_firewall_ready: the
# generation is already installed and verified when it is published, so a
# publication failure must not return with the new policy live and the old
# record describing the previous generation.  The chosen contract is the
# atomic switch to the verified isolation policy, never "the previous
# generation and record are untouched".
test_ready_publication_failure_switches_to_isolation() {
    _reset
    _ready_socks
    rm -f "$WORK/lifecycle/readiness.env"
    mkdir "$WORK/lifecycle/readiness.env"
    if fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1; then
        _bad "readiness publication failure is reported"
    else
        _ok "readiness publication failure is reported"
    fi
    if grep -q 'comment "allow:isolation-' "$WORK/store" 2>/dev/null; then
        _ok "readiness publication failure switches the live table to the isolation policy"
    else
        _bad "readiness publication failure switches the live table to the isolation policy"
    fi
    if grep -q 'comment "allow:socks-listener' "$WORK/store" 2>/dev/null; then
        _bad "the unrecorded service generation does not stay live"
    else
        _ok "the unrecorded service generation does not stay live"
    fi
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "admission stays closed after a readiness publication failure"
    else
        _ok "admission stays closed after a readiness publication failure"
    fi
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    if [ "$?" -eq 70 ]; then
        _ok "workload admission exits 70 after a readiness publication failure"
    else
        _bad "workload admission exits 70 after a readiness publication failure"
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
    rm -rf "$WORK"
    echo ""
    echo "firewall_lifecycle: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_record_has_required_fields
test_record_is_private
test_ready_when_identity_matches
test_not_ready_after_netns_change
test_not_ready_after_boot_change
test_not_ready_after_cgroup_namespace_change
test_not_ready_after_selector_change
test_not_ready_without_record
test_not_ready_on_table_absence
test_not_ready_on_hash_mismatch
test_record_symlink_is_refused
test_record_generation_must_match_safe_generation
test_generation_changes_per_transition
test_invalidate_removes_record
test_invalidate_without_table_closes_admission
test_mode_context_change_is_not_integrity_loss
test_selector_change_is_not_integrity_loss
test_immutable_change_is_integrity_loss
test_mode_mismatch_closes_strict_readiness
test_active_mode_mismatch_closes_strict_readiness
test_workload_gate_exit_70_without_record
test_workload_gate_exit_70_on_netns_change
test_workload_gate_exit_70_on_integrity_loss
test_workload_gate_opens_when_vpn_ready
test_unknown_mode_is_not_vpn_ready
test_bootstrap_is_not_vpn_ready
test_vpn_ready_requires_firewall
test_socks_vpn_ready_requires_cli_connected
test_socks_vpn_ready_requires_configured_listener
test_socks_vpn_ready_requires_probe
test_socks_vpn_ready_success
test_tun_vpn_ready_success
test_tun_vpn_ready_requires_tunnel_interface
test_tun_vpn_ready_requires_cli_connected
test_record_is_replaced_atomically
test_republish_after_rollback_reopens_admission
test_ready_success_keeps_service_generation_live
test_ready_publication_failure_switches_to_isolation

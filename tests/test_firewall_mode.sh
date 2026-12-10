#!/bin/bash
#
# Unit tests for firewall_mode.sh — mode policy construction, endpoint context,
# DNS redirection and the kernel gate.
#
# Uses a stub nft(8) and synthetic /proc endpoint fixtures, so no root, kernel,
# Docker or VPN is required.
#
# Usage:
#   bash tests/test_firewall_mode.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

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
    -c) [ "${STUB_CHECK_RC:-0}" -eq 0 ] || exit "$STUB_CHECK_RC"; exit 0 ;;
    -f)
        [ "${STUB_APPLY_RC:-0}" -eq 0 ] || exit "$STUB_APPLY_RC"
        : >"$STORE"
        while IFS= read -r line; do
            case "$line" in
                "delete table inet "*) ;;
                *) printf '%s\n' "$line" >>"$STORE" ;;
            esac
        done
        exit 0 ;;
    list) [ -f "$STORE" ] || exit 1; cat "$STORE"; exit 0 ;;
    delete) rm -f "$STORE"; exit 0 ;;
esac
exit 0
STUBEOF
chmod +x "$STUB"

export STUB_STORE="$WORK/store"
export STUB_LOG="$WORK/log"
export STUB_CHECK_RC=0
export STUB_APPLY_RC=0
export FW_APPLY_STATE_DIR="$WORK/apply-state"
export FW_APPLY_NFT="$STUB"
export FW_LIFECYCLE_STATE_DIR="$WORK/lifecycle"
export FW_ENDPOINTS_STATE_DIR="$WORK/endpoints"
export FW_ENDPOINTS_PROC="$WORK/proc"
export FW_ENDPOINTS_TTL=300
mkdir -p "$WORK/proc/net"
: >"$WORK/proc/net/tcp"
: >"$WORK/proc/net/tcp6"
: >"$WORK/proc/net/udp"
: >"$WORK/proc/net/udp6"

ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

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

_reset() {
    rm -rf "$WORK/apply-state" "$WORK/lifecycle" "$WORK/store" "$WORK/log"
    rm -rf "$WORK/endpoints" "$WORK/home/.local/share/adguardvpn-cli"
    : >"$WORK/proc/net/tcp"
    : >"$WORK/proc/net/tcp6"
    : >"$WORK/proc/net/udp"
    : >"$WORK/proc/net/udp6"
    export STUB_CHECK_RC=0 STUB_APPLY_RC=0
    unset FW_ENDPOINT_CONTEXT
    unset ADGUARD_SOCKS5_HOST ADGUARD_SOCKS5_PORT
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.10"
    export ADGUARD_PROTOCOL="auto"
    export ADGUARD_PREVENTIVE_FIREWALL=false
    export FW_MODE_CONTEXT_TUNNEL="tun-test"
    export FW_MODE_CONTEXT_CONTROL="eth0"
    export FW_MODE_CONTEXT_LOOPBACK="lo"
    fw_policy_iface_map tun0 lo eth0
}

# ---------------------------------------------------------------------------
# Enable gate
# ---------------------------------------------------------------------------

test_disabled_by_default() {
    _reset
    if fw_mode_enabled; then
        _bad "feature is disabled by default"
    else
        _ok "feature is disabled by default"
    fi
}

test_enabled_when_opted_in() {
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    if fw_mode_enabled; then
        _ok "feature turns on only when explicitly enabled"
    else
        _bad "feature turns on only when explicitly enabled"
    fi
}

test_mode_normalization() {
    _reset
    if [ "$(fw_mode_normalize socks)" = "SOCKS" ] && \
       [ "$(fw_mode_normalize TUN)" = "TUN" ]; then
        _ok "mode names normalize to upper case"
    else
        _bad "mode names normalize to upper case"
    fi
}

# ---------------------------------------------------------------------------
# Kernel gate (Gate 0)
# ---------------------------------------------------------------------------

test_kernel_gate_refuses_unsupported() {
    _reset
    export STUB_CHECK_RC=1
    if fw_mode_require_kernel >/dev/null 2>&1; then
        _bad "kernel gate refuses a kernel without nft socket support"
    else
        _ok "kernel gate refuses a kernel without nft socket support"
    fi
    export STUB_CHECK_RC=0
}

test_kernel_gate_accepts_supported() {
    _reset
    if fw_mode_require_kernel >/dev/null 2>&1; then
        _ok "kernel gate accepts a supported kernel"
    else
        _bad "kernel gate accepts a supported kernel"
    fi
}

# ---------------------------------------------------------------------------
# Bootstrap policy
# ---------------------------------------------------------------------------

test_bootstrap_needs_no_allowlist() {
    _reset
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if [ -n "$batch" ] && ! printf '%s\n' "$batch" | grep -q "vpn-transport"; then
        _ok "bootstrap policy needs no endpoint allowlist"
    else
        _bad "bootstrap policy needs no endpoint allowlist"
    fi
}

test_bootstrap_is_default_deny() {
    _reset
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep -q "control-bootstrap" && \
       ! printf '%s\n' "$batch" | grep -q "tunnel-data"; then
        _ok "bootstrap policy has no tunnel-data accept before connect"
    else
        _bad "bootstrap policy has no tunnel-data accept before connect"
    fi
}

test_bootstrap_trusted_transport_is_tcp_and_udp() {
    _reset
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep "class=control-bootstrap" | grep -q "proto=tcp" && \
       printf '%s\n' "$batch" | grep "class=control-bootstrap" | grep -q "proto=udp"; then
        _ok "bootstrap trusts gateway TCP and UDP transport"
    else
        _bad "bootstrap trusts gateway TCP and UDP transport"
    fi
}

test_bootstrap_has_no_placeholder_endpoint() {
    _reset
    local mode batch bad=0
    for mode in BOOTSTRAP TUN SOCKS; do
        batch=$(fw_mode_build "$mode" tun0 eth0 lo 2>/dev/null) || bad=1
        printf '%s\n' "$batch" | grep -q "198\.51\.100\." && bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "mode policies contain no placeholder TEST-NET destination"
    else
        _bad "mode policies contain no placeholder TEST-NET destination"
    fi
}

# ---------------------------------------------------------------------------
# Protected policy
# ---------------------------------------------------------------------------

test_tun_policy_allows_tunnel_data() {
    _reset
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep -q "class=tunnel-data" && \
       printf '%s\n' "$batch" | grep -q "family=ipv6"; then
        _ok "TUN policy allows dual-stack tunnel data"
    else
        _bad "TUN policy allows dual-stack tunnel data"
    fi
}

test_tun_policy_carries_complete_tunnel_protocols() {
    _reset
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    local bad=0
    printf '%s\n' "$batch" | grep -q "id=tun-tcp-v4" || bad=1
    printf '%s\n' "$batch" | grep -q "id=tun-udp-v4" || bad=1
    printf '%s\n' "$batch" | grep -q "id=tun-tcp-v6" || bad=1
    printf '%s\n' "$batch" | grep -q "id=tun-udp-v6" || bad=1
    printf '%s\n' "$batch" | grep -q "id=tun-icmp-v4" || bad=1
    printf '%s\n' "$batch" | grep -q "id=tun-icmp6-v6" || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "TUN policy carries TCP/UDP for both families and scoped ICMP"
    else
        _bad "TUN policy carries TCP/UDP for both families and scoped ICMP"
    fi
}

test_tun_policy_requires_tunnel() {
    _reset
    if fw_mode_build TUN "" eth0 lo >/dev/null 2>&1; then
        _bad "TUN policy refuses a missing tunnel interface"
    else
        _ok "TUN policy refuses a missing tunnel interface"
    fi
}

test_protected_policy_requires_endpoint_context() {
    _reset
    unset ADGUARD_FIREWALL_ENDPOINTS
    unset FW_ENDPOINT_CONTEXT
    rm -f "$WORK/endpoints/endpoints.state"
    if fw_mode_build TUN tun0 eth0 lo >/dev/null 2>&1; then
        _bad "protected mode refuses transport without a verified endpoint context"
    else
        _ok "protected mode refuses transport without a verified endpoint context"
    fi
}

test_socks_policy_has_listener() {
    _reset
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep -q "class=socks-listener" && \
       printf '%s\n' "$batch" | grep -q "ports=1080"; then
        _ok "SOCKS policy adds the loopback listener rule"
    else
        _bad "SOCKS policy adds the loopback listener rule"
    fi
}

test_socks_listener_uses_configured_host_and_port() {
    _reset
    export ADGUARD_SOCKS5_HOST="127.0.0.2"
    export ADGUARD_SOCKS5_PORT="1081"
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep "class=socks-listener" | grep -q "dst=127.0.0.2 ports=1081"; then
        _ok "SOCKS listener follows the configured host and port"
    else
        _bad "SOCKS listener follows the configured host and port"
    fi
}

test_non_loopback_socks_host_refused() {
    _reset
    export ADGUARD_SOCKS5_HOST="10.0.0.5"
    export ADGUARD_SOCKS5_PORT="1080"
    if fw_mode_build SOCKS "" eth0 lo >/dev/null 2>&1; then
        _bad "non-loopback SOCKS host is refused"
    else
        _ok "non-loopback SOCKS host is refused"
    fi
}

test_socks_port_dns_listener_conflict_refused() {
    _reset
    export ADGUARD_SOCKS5_HOST="127.0.0.1"
    export ADGUARD_SOCKS5_PORT="1053"
    local out rc=0
    out=$(fw_mode_build SOCKS "" eth0 lo 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] && \
       printf '%s\n' "$out" | grep -q 'ADGUARD_SOCKS5_PORT=1053' && \
       printf '%s\n' "$out" | grep -q '127.0.0.1:1053'; then
        _ok "SOCKS port colliding with the managed DNS listener is refused by name"
    else
        _bad "SOCKS port colliding with the managed DNS listener is refused by name (rc=$rc out=$out)"
    fi
}

test_socks_port_dns_conflict_follows_ipv6_bind() {
    _reset
    export ADGUARD_SOCKS5_HOST="::1"
    export ADGUARD_SOCKS5_PORT="1053"
    local out rc=0
    out=$(fw_mode_build SOCKS "" eth0 lo 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '\[::1\]:1053'; then
        _ok "the conflict check follows the configured IPv6 loopback listener"
    else
        _bad "the conflict check follows the configured IPv6 loopback listener (rc=$rc out=$out)"
    fi
}

test_dns_port_conflict_follows_configured_port() {
    _reset
    local saved_dns_port="$FW_MODE_DNS_PORT" out rc=0
    FW_MODE_DNS_PORT=5353
    export ADGUARD_SOCKS5_HOST="127.0.0.1"
    export ADGUARD_SOCKS5_PORT="5353"
    out=$(fw_mode_build SOCKS "" eth0 lo 2>&1 >/dev/null) || rc=$?
    FW_MODE_DNS_PORT="$saved_dns_port"
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '5353'; then
        _ok "the conflict is judged against the DNS port constant, not a literal"
    else
        _bad "the conflict is judged against the DNS port constant, not a literal (rc=$rc out=$out)"
    fi
}

test_padded_socks_port_is_still_a_conflict() {
    _reset
    export ADGUARD_SOCKS5_HOST="127.0.0.1"
    export ADGUARD_SOCKS5_PORT="01053"
    if ! fw_mode_build SOCKS "" eth0 lo >/dev/null 2>&1; then
        _ok "a zero-padded SOCKS port is compared by value, not by spelling"
    else
        _bad "a zero-padded SOCKS port is compared by value, not by spelling"
    fi
}

test_conflict_covers_the_listener_dns_port_knob() {
    _reset
    # firewall_dns.sh binds FW_DNS_PORT; the policy uses FW_MODE_DNS_PORT.  A
    # SOCKS port matching the listener knob is a conflict even when the two
    # DNS knobs have drifted apart.
    local out rc=0
    out=$(FW_MODE_DNS_PORT=5353 FW_DNS_PORT=1053 ADGUARD_SOCKS5_HOST=127.0.0.1 \
        ADGUARD_SOCKS5_PORT=1053 fw_mode_build SOCKS "" eth0 lo 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '127.0.0.1:1053'; then
        _ok "the conflict covers the listener DNS port, not only the policy knob"
    else
        _bad "the conflict covers the listener DNS port, not only the policy knob (rc=$rc out=$out)"
    fi
}

test_distinct_loopback_bind_is_not_a_dns_conflict() {
    _reset
    export ADGUARD_SOCKS5_HOST="127.0.0.2"
    export ADGUARD_SOCKS5_PORT="1053"
    if fw_mode_build SOCKS "" eth0 lo >/dev/null 2>&1; then
        _ok "a distinct loopback address is not a DNS listener bind conflict"
    else
        _bad "a distinct loopback address is not a DNS listener bind conflict"
    fi
}

test_tun_mode_has_no_socks_listener_to_conflict() {
    _reset
    export ADGUARD_SOCKS5_PORT="1053"
    local batch
    if batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null) && \
       ! printf '%s\n' "$batch" | grep -q 'class=socks-listener'; then
        _ok "TUN mode builds no SOCKS listener, so the port cannot collide"
    else
        _bad "TUN mode builds no SOCKS listener, so the port cannot collide"
    fi
}

test_unknown_mode_refused() {
    _reset
    if fw_mode_build QUIC "" eth0 lo >/dev/null 2>&1; then
        _bad "unknown mode is refused"
    else
        _ok "unknown mode is refused"
    fi
}

test_configured_endpoint_is_trusted() {
    _reset
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.10"
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep -q "dst=203.0.113.10" && \
       printf '%s\n' "$batch" | grep -q "identity=control-cgroup.*guard=endpoint-generation-match"; then
        _ok "an explicitly configured endpoint becomes a trusted transport rule"
    else
        _bad "an explicitly configured endpoint becomes a trusted transport rule"
    fi
}

test_persisted_endpoint_tuple_reaches_policy() {
    _reset
    unset ADGUARD_FIREWALL_ENDPOINTS
    export FW_ENDPOINT_CONTEXT="udp ipv6 2001:db8::1 8443"
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep "class=vpn-transport" | grep -q "proto=udp family=ipv6 dst=2001:db8::1 ports=8443"; then
        _ok "a persisted qualified endpoint tuple reaches the policy verbatim"
    else
        _bad "a persisted qualified endpoint tuple reaches the policy verbatim"
    fi
}

test_policy_never_uses_uid_identity() {
    _reset
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -qE "identity=(root|appuser|uid[0-9]+)"; then
        _ok "mode policy never falls back to UID identity"
    else
        _bad "mode policy never falls back to UID identity"
    fi
}

test_policy_uses_dot_selector_by_default() {
    _reset
    local batch out
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    out=$(fw_policy_render adguardvpn_fw output "$batch" false)
    if printf '%s\n' "$out" | grep -q 'socket cgroupv2 level 0 "\."' && \
       ! printf '%s\n' "$out" | grep -q 'socket cgroupv2 level 0 "/"'; then
        _ok "policy renders the level0 dot cgroup selector by default"
    else
        _bad "policy renders the level0 dot cgroup selector by default"
    fi
}

test_enabled_policy_scopes_host_cgroup() (
    _reset
    export ADGUARD_PREVENTIVE_FIREWALL=true
    local cgroup=/docker/gateway
    fw_lifecycle_cgroup() { printf '%s' "$cgroup"; }
    fw_lifecycle_become_firewall_ready BOOTSTRAP "" eth0 lo >/dev/null 2>&1 &&
        grep -Fq 'socket cgroupv2 level 2 "docker/gateway"' "$WORK/store" &&
        [ "$(fw_lifecycle_selector)" = 'cgroupv2 level 2 "docker/gateway"' ] || return 1
    (
        unset FW_MODE_ACTIVE_MODE
        FW_MODE_CGROUP_LEVEL=0 FW_MODE_CGROUP_PATH=.
        fw_lifecycle_context_matches BOOTSTRAP
    ) >/dev/null 2>&1 || return 1
    cgroup=/
    ! fw_mode_install BOOTSTRAP "" eth0 lo >/dev/null 2>&1 &&
        ! fw_lifecycle_selector >/dev/null 2>&1 || return 1
    cgroup=/docker/gateway:ambiguous
    ! fw_mode_install BOOTSTRAP "" eth0 lo >/dev/null 2>&1
)

# ---------------------------------------------------------------------------
# DNS redirection
# ---------------------------------------------------------------------------

test_protected_policy_redirects_sibling_dns() {
    _reset
    local mode batch bad=0
    for mode in TUN SOCKS; do
        batch=$(fw_mode_build "$mode" tun0 eth0 lo 2>/dev/null) || bad=1
        printf '%s\n' "$batch" | grep -q "class=dns-redirect" || bad=1
        printf '%s\n' "$batch" | grep -q "dst=127.0.0.11" && bad=1
        printf '%s\n' "$batch" | grep -q "guard=embedded-dns" && bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "protected modes redirect sibling DNS to the local proxy"
    else
        _bad "protected modes redirect sibling DNS to the local proxy"
    fi
}

test_protected_policy_exposes_local_dns_proxy_only() {
    _reset
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    local bad=0
    printf '%s\n' "$batch" | grep "class=loopback-service" | grep -q "dst=127.0.0.1 ports=1053" || bad=1
    printf '%s\n' "$batch" | grep "class=loopback-service" | grep -q "dst=::1 ports=1053" || bad=1
    printf '%s\n' "$batch" | grep "class=dns-redirect" | grep -q "ports=53" || bad=1
    printf '%s\n' "$batch" | grep -q "class=dns " && bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "DNS proxy listens on loopback :1053 and no resolver allow is emitted"
    else
        _bad "DNS proxy listens on loopback :1053 and no resolver allow is emitted"
    fi
}

test_protected_listener_replies_are_scoped() {
    _reset
    local batch rendered
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    rendered=$(fw_policy_render adguardvpn_fw output "$batch" false)
    if grep -Fq 'oifname "lo" ip saddr { 127.0.0.1 } tcp sport { 1080 } ct state established ct direction reply' <<<"$rendered" &&
        grep -Fq 'oifname "lo" ip6 saddr { ::1 } tcp sport { 1053 } ct state established ct direction reply' <<<"$rendered" &&
        grep -Fq 'ip daddr { 127.0.0.1 } tcp dport { 1053 } fib daddr type local ct status dnat ct direction original ct original proto-dst 53' <<<"$rendered" &&
        grep -Fq 'ip6 daddr { ::1 } tcp dport { 1053 } fib daddr type local ct status dnat ct direction original ct original proto-dst 53' <<<"$rendered"; then
        _ok "SOCKS and DNS TCP replies are scoped to the admitted loopback listener"
    else
        _bad "SOCKS and DNS TCP replies are scoped to the admitted loopback listener"
    fi
}

test_bootstrap_grants_no_dns() {
    _reset
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -qE "class=(dns|dns-redirect)"; then
        _ok "bootstrap grants no sibling DNS path before the proxy is ready"
    else
        _bad "bootstrap grants no sibling DNS path before the proxy is ready"
    fi
}

# ---------------------------------------------------------------------------
# LAN allow file
# ---------------------------------------------------------------------------

test_lan_file_absent_means_no_lan() {
    _reset
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -q "class=lan"; then
        _ok "absent LAN allow file grants no LAN exception"
    else
        _bad "absent LAN allow file grants no LAN exception"
    fi
}

test_lan_file_adds_explicit_exception() {
    _reset
    mkdir -p "$HOME/.local/share/adguardvpn-cli"
    printf '192.168.1.0/24\n' >"$HOME/.local/share/adguardvpn-cli/firewall-lan.allow"
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep "class=lan" | grep -q "dst=192.168.1.0/24" && \
       printf '%s\n' "$batch" | grep "class=lan" | grep -q "approved=true"; then
        _ok "user-authored LAN file adds an explicit approved exception"
    else
        _bad "user-authored LAN file adds an explicit approved exception"
    fi
}

test_lan_file_invalid_entry_refused() {
    _reset
    mkdir -p "$HOME/.local/share/adguardvpn-cli"
    printf '8.8.8.0/24\n' >"$HOME/.local/share/adguardvpn-cli/firewall-lan.allow"
    if fw_mode_build SOCKS "" eth0 lo >/dev/null 2>&1; then
        _bad "invalid LAN allow entry fails closed"
    else
        _ok "invalid LAN allow entry fails closed"
    fi
}

# ---------------------------------------------------------------------------
# Context for the core snapshot
# ---------------------------------------------------------------------------

test_context_current_is_stable() {
    _reset
    local a b
    a=$(fw_mode_context_current SOCKS)
    b=$(fw_mode_context_current SOCKS)
    if [ "$a" = "$b" ] && \
       printf '%s\n' "$a" | grep -q "FW_MODE_CONTEXT_MODE=SOCKS" && \
       printf '%s\n' "$a" | grep -q "FW_MODE_CONTEXT_SELECTOR=level0/\." && \
       printf '%s\n' "$a" | grep -q "FW_MODE_CONTEXT_IFACE_CONTROL=eth0/"; then
        _ok "context fragment is stable and describes mode/selector/interfaces"
    else
        _bad "context fragment is stable and describes mode/selector/interfaces"
    fi
}

test_context_current_includes_persisted_endpoints() {
    _reset
    unset FW_ENDPOINT_CONTEXT
    unset ADGUARD_FIREWALL_ENDPOINTS
    mkdir -p "$WORK/endpoints"
    printf 'tcp ipv4 203.0.113.77 443 %s %s\n' "$(date +%s)" "$(date +%s)" \
        >"$WORK/endpoints/endpoints.state"
    local out
    out=$(fw_mode_context_current TUN)
    if printf '%s\n' "$out" | grep -q "FW_MODE_CONTEXT_ENDPOINTS=tcp ipv4 203.0.113.77 443"; then
        _ok "context fragment loads the persisted endpoint context in a fresh shell"
    else
        _bad "context fragment loads the persisted endpoint context in a fresh shell"
    fi
}

test_context_current_independent_shell_matches() {
    _reset
    fw_mode_install SOCKS "" eth0 lo >/dev/null 2>&1 || {
        _bad "an independent shell derives the persisted mode context"
        return
    }
    local out
    out=$(FW_ENDPOINTS_STATE_DIR="$WORK/endpoints" \
          FW_ENDPOINTS_PROC="$WORK/proc" \
          ADGUARD_FIREWALL_ENDPOINTS="203.0.113.10" \
          ADGUARD_PROTOCOL="auto" \
          bash -c '
              export HOME="'"$HOME"'"
              source "'"$PROJECT_DIR"'/scripts/lib/logging.sh"
              source "'"$PROJECT_DIR"'/scripts/lib/firewall_policy.sh"
              source "'"$PROJECT_DIR"'/scripts/lib/firewall_endpoints.sh"
              source "'"$PROJECT_DIR"'/scripts/lib/firewall_mode.sh"
              fw_mode_context_current
          ')
    if printf '%s\n' "$out" | grep -q "FW_MODE_CONTEXT_MODE=SOCKS" && \
       printf '%s\n' "$out" | grep -q "FW_MODE_CONTEXT_ENDPOINTS=tcp ipv4 203.0.113.10 443"; then
        _ok "an independent shell derives the persisted mode context"
    else
        _bad "an independent shell derives the persisted mode context"
    fi
}

# ---------------------------------------------------------------------------
# Install / readiness
# ---------------------------------------------------------------------------

test_install_becomes_ready() {
    _reset
    if fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1 && \
       [ -f "$WORK/lifecycle/readiness.env" ]; then
        _ok "install publishes a readiness record"
    else
        _bad "install publishes a readiness record"
    fi
    # The netns/boot record is only verifiable on Linux; elsewhere the live
    # predicate must fail closed rather than trust a marker.
    if [ -r /proc/self/ns/net ]; then
        if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
            _ok "firewall is ready after install"
        else
            _bad "firewall is ready after install"
        fi
    else
        if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
            _bad "readiness fails closed without /proc netns identity"
        else
            _ok "readiness fails closed without /proc netns identity"
        fi
    fi
}

test_install_sets_active_mode_and_iface_map() {
    _reset
    fw_mode_install SOCKS "" eth0 lo >/dev/null 2>&1 || {
        _bad "install records the active mode and interface map"
        return
    }
    if [ "$FW_MODE_ACTIVE_MODE" = "SOCKS" ] && \
       [ "${FW_POLICY_IFACE[loopback]}" = "lo" ] && \
       [ "${FW_POLICY_IFACE[control]}" = "eth0" ]; then
        _ok "install records the active mode and interface map"
    else
        _bad "install records the active mode and interface map"
    fi
}

test_mode_state_is_private() {
    _reset
    fw_mode_install SOCKS "" eth0 lo >/dev/null 2>&1 || {
        _bad "verified mode state is private"
        return
    }
    local file_mode dir_mode
    file_mode=$(stat -Lc '%a' "$WORK/endpoints/mode.state" 2>/dev/null || stat -f '%Lp' "$WORK/endpoints/mode.state" 2>/dev/null)
    dir_mode=$(stat -Lc '%a' "$WORK/endpoints" 2>/dev/null || stat -f '%Lp' "$WORK/endpoints" 2>/dev/null)
    if [ "$file_mode" = "600" ] && [ "$dir_mode" = "700" ]; then
        _ok "verified mode state is private"
    else
        _bad "verified mode state is private (file=$file_mode dir=$dir_mode)"
    fi
}

test_readiness_record_is_private() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    local mode
    mode=$(stat -Lc '%a' "$WORK/lifecycle/readiness.env" 2>/dev/null || stat -f '%Lp' "$WORK/lifecycle/readiness.env" 2>/dev/null)
    if [ "$mode" = "600" ]; then
        _ok "readiness record is mode 0600"
    else
        _bad "readiness record is mode 0600 (got $mode)"
    fi
}

test_ready_fails_when_table_absent() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    rm -f "$WORK/store"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness fails closed when the owned table is gone"
    else
        _ok "readiness fails closed when the owned table is gone"
    fi
}

test_ready_fails_on_hash_drift() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    printf 'tampered\n' >>"$WORK/store"
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "readiness fails closed on policy hash drift"
    else
        _ok "readiness fails closed on policy hash drift"
    fi
}

test_invalidate_closes_admission() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    fw_lifecycle_invalidate >/dev/null 2>&1
    if fw_lifecycle_firewall_ready >/dev/null 2>&1; then
        _bad "invalidate closes admission"
    else
        _ok "invalidate closes admission"
    fi
}

test_workload_admission_denied_without_readiness() {
    _reset
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload admission exits 70 when not ready"
    else
        _bad "workload admission exits 70 when not ready (got $rc)"
    fi
}

test_workload_admission_denied_on_hash_drift() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    printf 'tampered\n' >>"$WORK/store"
    fw_lifecycle_workload_ready SOCKS "" >/dev/null 2>&1
    local rc=$?
    if [ "$rc" -eq 70 ]; then
        _ok "workload admission exits 70 on integrity loss"
    else
        _bad "workload admission exits 70 on integrity loss (got $rc)"
    fi
}

test_rollback_restores_safe_generation() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    local safe
    safe=$(cat "$WORK/apply-state/last-safe.batch")
    fw_apply_install 'id=bad class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none' adguardvpn_fw output >/dev/null 2>&1
    if fw_mode_rollback >/dev/null 2>&1 && \
       [ "$(cat "$WORK/apply-state/last-safe.batch")" = "$safe" ]; then
        _ok "rollback restores the last verified safe generation"
    else
        _bad "rollback restores the last verified safe generation"
    fi
}

test_rollback_rebuilds_iface_map_from_state() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    local safe
    safe=$(cat "$WORK/apply-state/last-safe.batch")
    cp "$WORK/store" "$WORK/store.safe"
    # Simulate a fresh recovery shell: no render-time role map.
    unset 'FW_POLICY_IFACE[tunnel]' 'FW_POLICY_IFACE[loopback]' 'FW_POLICY_IFACE[control]'
    if fw_mode_rollback >/dev/null 2>&1 && \
       cmp -s "$WORK/store.safe" "$WORK/store" && \
       [ "$(cat "$WORK/apply-state/last-safe.batch")" = "$safe" ]; then
        _ok "rollback rebuilds the interface map from private state"
    else
        _bad "rollback rebuilds the interface map from private state"
    fi
}

test_remove_is_teardown_only() {
    _reset
    fw_lifecycle_become_firewall_ready SOCKS "" eth0 lo >/dev/null 2>&1
    fw_mode_remove >/dev/null 2>&1
    if [ ! -f "$WORK/store" ]; then
        _ok "remove deletes the owned table (teardown only)"
    else
        _bad "remove deletes the owned table (teardown only)"
    fi
}

# ---------------------------------------------------------------------------
# Refresh
# ---------------------------------------------------------------------------

test_refresh_observes_and_reinstalls() {
    _reset
    if ! fw_mode_refresh SOCKS >/dev/null 2>&1; then
        _bad "refresh observes endpoints and reinstalls the mode"
        return
    fi
    if grep -q "allow:socks-listener" "$WORK/store" && \
       grep -q "chain dns_redirect" "$WORK/store" && \
       [ -f "$WORK/endpoints/endpoints.state" ]; then
        _ok "refresh observes endpoints and reinstalls the mode"
    else
        _bad "refresh observes endpoints and reinstalls the mode"
    fi
}

test_refresh_tun_without_tunnel_fails() {
    _reset
    if fw_mode_refresh TUN >/dev/null 2>&1; then
        _bad "refresh TUN fails without a tunnel interface"
    else
        _ok "refresh TUN fails without a tunnel interface"
    fi
}

test_refresh_unknown_mode_refused() {
    _reset
    if fw_mode_refresh WIREGUARD >/dev/null 2>&1; then
        _bad "refresh refuses an unknown mode"
    else
        _ok "refresh refuses an unknown mode"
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
    echo "firewall_mode: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_disabled_by_default
test_enabled_when_opted_in
test_mode_normalization
test_kernel_gate_refuses_unsupported
test_kernel_gate_accepts_supported
test_bootstrap_needs_no_allowlist
test_bootstrap_is_default_deny
test_bootstrap_trusted_transport_is_tcp_and_udp
test_bootstrap_has_no_placeholder_endpoint
test_tun_policy_allows_tunnel_data
test_tun_policy_carries_complete_tunnel_protocols
test_tun_policy_requires_tunnel
test_protected_policy_requires_endpoint_context
test_socks_policy_has_listener
test_socks_listener_uses_configured_host_and_port
test_non_loopback_socks_host_refused
test_socks_port_dns_listener_conflict_refused
test_socks_port_dns_conflict_follows_ipv6_bind
test_dns_port_conflict_follows_configured_port
test_padded_socks_port_is_still_a_conflict
test_conflict_covers_the_listener_dns_port_knob
test_distinct_loopback_bind_is_not_a_dns_conflict
test_tun_mode_has_no_socks_listener_to_conflict
test_unknown_mode_refused
test_configured_endpoint_is_trusted
test_persisted_endpoint_tuple_reaches_policy
test_policy_never_uses_uid_identity
test_policy_uses_dot_selector_by_default
if test_enabled_policy_scopes_host_cgroup; then
    _ok "enabled mode scopes host cgroup rules and refuses an ambiguous root selector"
else
    _bad "enabled mode scopes host cgroup rules and refuses an ambiguous root selector"
fi
test_protected_policy_redirects_sibling_dns
test_protected_policy_exposes_local_dns_proxy_only
test_protected_listener_replies_are_scoped
test_bootstrap_grants_no_dns
test_lan_file_absent_means_no_lan
test_lan_file_adds_explicit_exception
test_lan_file_invalid_entry_refused
test_context_current_is_stable
test_context_current_includes_persisted_endpoints
test_context_current_independent_shell_matches
test_install_becomes_ready
test_install_sets_active_mode_and_iface_map
test_mode_state_is_private
test_readiness_record_is_private
test_ready_fails_when_table_absent
test_ready_fails_on_hash_drift
test_invalidate_closes_admission
test_workload_admission_denied_without_readiness
test_workload_admission_denied_on_hash_drift
test_rollback_restores_safe_generation
test_rollback_rebuilds_iface_map_from_state
test_remove_is_teardown_only
test_refresh_observes_and_reinstalls
test_refresh_tun_without_tunnel_fails
test_refresh_unknown_mode_refused

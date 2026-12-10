#!/bin/bash
#
# TASK-005 security regression + RC policy negative controls.
#
# Asserts the preventive firewall policy cannot express a broad allow, that
# DNS cannot be forwarded through the embedded resolver, that the local DNS
# redirect only affects untrusted siblings, and that the DNS / IPv6 /
# conntrack classes stay separated.  Pure policy logic: no root, nft, Docker
# or network.
#
# Usage:
#   bash tests/test_firewall_security.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOME="$(mktemp -d)"
export HOME
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL
export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.10"
export ADGUARD_PROTOCOL="auto"
unset FW_ENDPOINT_CONTEXT 2>/dev/null || true

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"
# shellcheck source=../scripts/lib/firewall_endpoints.sh
source "${PROJECT_DIR}/scripts/lib/firewall_endpoints.sh"
# shellcheck source=../scripts/lib/firewall_mode.sh
source "${PROJECT_DIR}/scripts/lib/firewall_mode.sh"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# _rejected <rule> — true when the batch validator refuses the rule.
_rejected() {
    fw_policy_reset_errors
    fw_policy_validate_batch "$1" >/dev/null 2>&1 && return 1
    return 0
}

# ---------------------------------------------------------------------------
# No broad allow may be expressible
# ---------------------------------------------------------------------------

test_rejects_broad_443() {
    if _rejected 'id=a class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'; then
        _ok "rejects port 443 with a non-exact destination"
    else
        _bad "rejects port 443 with a non-exact destination"
    fi
}

test_rejects_broad_udp_443() {
    if _rejected 'id=a class=vpn-transport proto=udp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'; then
        _ok "rejects UDP/443 with a non-exact destination"
    else
        _bad "rejects UDP/443 with a non-exact destination"
    fi
}

test_rejects_zero_prefix() {
    if _rejected 'id=a class=lan proto=tcp family=ipv4 dst=0.0.0.0/0 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true'; then
        _ok "rejects a /0 prefix"
    else
        _bad "rejects a /0 prefix"
    fi
}

test_rejects_full_space_union() {
    local rule
    rule='id=a class=lan proto=tcp family=ipv4 dst=0.0.0.0/1,128.0.0.0/1 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true'
    if _rejected "$rule"; then
        _ok "rejects a CIDR union covering the whole address space"
    else
        _bad "rejects a CIDR union covering the whole address space"
    fi
}

test_rejects_blanket_established() {
    if _rejected 'id=a class=inbound-response proto=tcp family=ipv4 dst=any ports=any iface=control identity=workload stage=PROTECTED guard=flow-scoped conntrack=established-related-scoped'; then
        _ok "rejects an unscoped established/related accept"
    else
        _bad "rejects an unscoped established/related accept"
    fi
}

test_rejects_blanket_loopback() {
    if _rejected 'id=a class=loopback-service proto=tcp family=ipv4 dst=127.0.0.0/8 ports=any iface=loopback identity=service stage=PROTECTED guard=service-scope conntrack=none'; then
        _ok "rejects a loopback CIDR instead of an exact address"
    else
        _bad "rejects a loopback CIDR instead of an exact address"
    fi
}

test_rejects_external_1080() {
    if _rejected 'id=a class=vpn-transport proto=tcp family=ipv4 dst=203.0.113.10 ports=1080 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'; then
        _ok "rejects port 1080 outside the loopback listener"
    else
        _bad "rejects port 1080 outside the loopback listener"
    fi
}

test_rejects_uid_identity() {
    local bad=0
    local id
    for id in root appuser uid0 uid1001; do
        _rejected "id=a class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=$id stage=PROTECTED guard=tunnel-verified conntrack=none" || bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "rejects every UID/GID identity form"
    else
        _bad "rejects every UID/GID identity form"
    fi
}

test_rejects_general_icmpv6() {
    if _rejected 'id=a class=tunnel-data proto=icmpv6 family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none icmp_types=128'; then
        _ok "rejects a general ICMPv6 type"
    else
        _bad "rejects a general ICMPv6 type"
    fi
}

test_rejects_public_lan_exception() {
    if _rejected 'id=a class=lan proto=tcp family=ipv4 dst=8.8.8.0/24 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true'; then
        _ok "rejects a public CIDR as a LAN exception"
    else
        _bad "rejects a public CIDR as a LAN exception"
    fi
}

test_rejects_unapproved_lan_exception() {
    if _rejected 'id=a class=lan proto=tcp family=ipv4 dst=10.0.0.0/8 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none'; then
        _ok "rejects a LAN exception without approved=true"
    else
        _bad "rejects a LAN exception without approved=true"
    fi
}

test_rejects_duplicate_ids() {
    local rule
    rule='id=a class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
    if _rejected "$rule
$rule"; then
        _ok "rejects duplicate rule ids"
    else
        _bad "rejects duplicate rule ids"
    fi
}

# ---------------------------------------------------------------------------
# DNS cannot leave through the embedded resolver
# ---------------------------------------------------------------------------

test_rejects_embedded_resolver_rule() {
    if _rejected 'id=a class=dns proto=udp family=ipv4 dst=127.0.0.11 ports=53 iface=loopback identity=workload stage=PROTECTED guard=embedded-dns conntrack=none'; then
        _ok "embedded resolver forwarding is not expressible"
    else
        _bad "embedded resolver forwarding is not expressible"
    fi
}

test_rejects_dns_class_non_53() {
    if _rejected 'id=a class=dns proto=tcp family=ipv4 dst=203.0.113.10 ports=443 iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none'; then
        _ok "dns class refuses a non-53 port (no DoH bypass)"
    else
        _bad "dns class refuses a non-53 port (no DoH bypass)"
    fi
}

test_dns_control_bootstrap_is_exact() {
    if _rejected 'id=a class=dns proto=tcp family=ipv4 dst=any ports=53 iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none'; then
        _ok "control-plane DNS requires an exact destination"
    else
        _bad "control-plane DNS requires an exact destination"
    fi
}

test_rejects_redirect_with_exact_destination() {
    if _rejected 'id=a class=dns-redirect proto=udp family=ipv4 dst=203.0.113.10 ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none'; then
        _ok "DNS redirect cannot be narrowed to an exact destination"
    else
        _bad "DNS redirect cannot be narrowed to an exact destination"
    fi
}

test_rejects_redirect_non_53() {
    if _rejected 'id=a class=dns-redirect proto=udp family=ipv4 dst=any ports=1053 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none'; then
        _ok "DNS redirect only rewrites dport 53"
    else
        _bad "DNS redirect only rewrites dport 53"
    fi
}

test_rejects_redirect_of_trusted_cgroup() {
    if _rejected 'id=a class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=control-cgroup stage=PROTECTED guard=dns-redirect-local conntrack=none'; then
        _ok "DNS redirect does not capture the gateway resolver"
    else
        _bad "DNS redirect does not capture the gateway resolver"
    fi
}

test_rejects_redirect_in_bootstrap() {
    if _rejected 'id=a class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=BOOTSTRAP guard=dns-redirect-local conntrack=none'; then
        _ok "DNS redirect is a protected-mode rule"
    else
        _bad "DNS redirect is a protected-mode rule"
    fi
}

test_rendered_redirect_bypasses_trusted_cgroup_first() {
    local out
    fw_policy_iface_map tun0 lo eth0
    out=$(fw_policy_render adguardvpn_fw output 'id=a class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none' false)
    local bypass embedded redirect
    bypass=$(printf '%s\n' "$out" | grep -n 'socket cgroupv2 level 0 "\." return' | cut -d: -f1)
    embedded=$(printf '%s\n' "$out" | grep -n 'ip daddr 127.0.0.11 .*redirect to :1053' | cut -d: -f1)
    redirect=$(printf '%s\n' "$out" | grep -n 'meta nfproto .*redirect to :1053' | cut -d: -f1)
    if [ -n "$embedded" ] && [ -n "$bypass" ] && [ -n "$redirect" ] &&
        [ "$embedded" -lt "$bypass" ] && [ "$bypass" -lt "$redirect" ]; then
        _ok "embedded DNS redirects for everyone, other DNS only for workloads"
    else
        _bad "embedded DNS redirects for everyone, other DNS only for workloads"
    fi
}

test_rejects_non_loopback_socks_listener() {
    if _rejected 'id=a class=socks-listener proto=tcp family=ipv4 dst=10.0.0.5 ports=1080 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'; then
        _ok "socks listener cannot bind a non-loopback address"
    else
        _bad "socks listener cannot bind a non-loopback address"
    fi
}

test_rejects_socks_listener_any_port() {
    if _rejected 'id=a class=socks-listener proto=tcp family=ipv4 dst=127.0.0.1 ports=any iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'; then
        _ok "socks listener requires an exact configured port"
    else
        _bad "socks listener requires an exact configured port"
    fi
}

# ---------------------------------------------------------------------------
# Mode policies must not smuggle a broad allow
# ---------------------------------------------------------------------------

test_mode_policies_have_no_broad_allow() {
    local mode batch bad=0
    for mode in BOOTSTRAP TUN SOCKS; do
        batch=$(fw_mode_build "$mode" tun0 eth0 lo 2>/dev/null) || { bad=1; continue; }
        printf '%s\n' "$batch" | grep -qE 'ports=(any)?[[:space:]].*dst=any' && bad=1
        printf '%s\n' "$batch" | grep -q 'dst=0.0.0.0/0' && bad=1
        printf '%s\n' "$batch" | grep -qE 'identity=(root|appuser|uid[0-9]+)' && bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "no mode policy contains a broad allow or UID identity"
    else
        _bad "no mode policy contains a broad allow or UID identity"
    fi
}

test_mode_policies_have_no_placeholder() {
    local mode batch bad=0
    for mode in BOOTSTRAP TUN SOCKS; do
        batch=$(fw_mode_build "$mode" tun0 eth0 lo 2>/dev/null) || { bad=1; continue; }
        printf '%s\n' "$batch" | grep -q "198\.51\.100\." && bad=1
    done
    if [ "$bad" -eq 0 ]; then
        _ok "no mode policy contains a placeholder endpoint"
    else
        _bad "no mode policy contains a placeholder endpoint"
    fi
}

test_bootstrap_has_no_tunnel_data() {
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -q "class=tunnel-data"; then
        _ok "bootstrap policy grants no tunnel data before connect"
    else
        _bad "bootstrap policy grants no tunnel data before connect"
    fi
}

test_bootstrap_has_no_dns() {
    local batch
    batch=$(fw_mode_build BOOTSTRAP "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -qE "class=(dns|dns-redirect)"; then
        _ok "bootstrap policy grants no DNS path before the proxy is ready"
    else
        _bad "bootstrap policy grants no DNS path before the proxy is ready"
    fi
}

test_socks_policy_has_no_tunnel_data() {
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -q "class=tunnel-data"; then
        _ok "SOCKS policy grants no tun interface data"
    else
        _bad "SOCKS policy grants no tun interface data"
    fi
}

test_socks_policy_has_no_embedded_dns() {
    local batch
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -q "dst=127.0.0.11"; then
        _ok "SOCKS policy does not forward through the embedded resolver"
    else
        _bad "SOCKS policy does not forward through the embedded resolver"
    fi
}

test_lan_exception_only_from_user_file() {
    local batch
    rm -f "$HOME/.local/share/adguardvpn-cli/firewall-lan.allow"
    batch=$(fw_mode_build SOCKS "" eth0 lo 2>/dev/null)
    if ! printf '%s\n' "$batch" | grep -q "class=lan"; then
        _ok "no implicit LAN allow is generated"
    else
        _bad "no implicit LAN allow is generated"
    fi
}

# ---------------------------------------------------------------------------
# IPv6 must be carried, not disabled
# ---------------------------------------------------------------------------

test_tun_policy_carries_ipv6() {
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if printf '%s\n' "$batch" | grep -q "family=ipv6" && \
       ! printf '%s\n' "$batch" | grep -qi "disable"; then
        _ok "TUN policy carries IPv6 rather than disabling it"
    else
        _bad "TUN policy carries IPv6 rather than disabling it"
    fi
}

test_ipv6_icmpv6_nd_is_scoped() {
    local rule
    rule='id=a class=icmpv6-nd proto=icmpv6 family=ipv6 dst=any ports=any iface=control identity=service stage=PROTECTED guard=service-scope conntrack=none icmp_types=133,134,135,136'
    fw_policy_reset_errors
    if fw_policy_validate_batch "$rule" >/dev/null 2>&1; then
        _ok "scoped ICMPv6 ND/PTB types are accepted"
    else
        _bad "scoped ICMPv6 ND/PTB types are accepted"
    fi
}

test_ipv4_and_ipv6_tunnel_data_coexist() {
    local batch
    batch=$(fw_mode_build TUN tun0 eth0 lo 2>/dev/null)
    if [ "$(printf '%s\n' "$batch" | grep -c "class=tunnel-data")" -ge 4 ]; then
        _ok "TUN policy allows TCP/UDP for both address families"
    else
        _bad "TUN policy allows TCP/UDP for both address families"
    fi
}

# ---------------------------------------------------------------------------
# Syntax and semantic gates are independent
# ---------------------------------------------------------------------------

test_syntax_gate_is_structural_only() {
    # A structurally valid but semantically forbidden rule must pass syntax
    # and fail semantics: the two gates cannot be collapsed.
    local rule
    rule='id=a class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    fw_policy_reset_errors
    if fw_policy_check_syntax "$rule" >/dev/null 2>&1 && \
       ! fw_policy_check_semantics "$rule" >/dev/null 2>&1; then
        _ok "syntax accepts what semantics rejects (gates stay separate)"
    else
        _bad "syntax accepts what semantics rejects (gates stay separate)"
    fi
}

test_render_emits_default_drop() {
    local out
    out=$(fw_policy_render adguardvpn_fw output 'id=a class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none' false)
    if printf '%s\n' "$out" | grep -q "policy drop;"; then
        _ok "rendered policy ends in default drop"
    else
        _bad "rendered policy ends in default drop"
    fi
}

test_render_has_no_bare_established_accept() {
    local out
    out=$(fw_policy_render adguardvpn_fw output 'id=a class=inbound-response proto=tcp family=ipv4 dst=203.0.113.30 ports=443 iface=control identity=workload stage=PROTECTED guard=flow-scoped conntrack=established-related-scoped' false)
    if printf '%s\n' "$out" | grep -q "ct state established,related" && \
       printf '%s\n' "$out" | grep -q "ip daddr"; then
        _ok "established/related accept is always destination scoped"
    else
        _bad "established/related accept is always destination scoped"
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
    rm -rf "$HOME"
    echo ""
    echo "firewall_security: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_rejects_broad_443
test_rejects_broad_udp_443
test_rejects_zero_prefix
test_rejects_full_space_union
test_rejects_blanket_established
test_rejects_blanket_loopback
test_rejects_external_1080
test_rejects_uid_identity
test_rejects_general_icmpv6
test_rejects_public_lan_exception
test_rejects_unapproved_lan_exception
test_rejects_duplicate_ids
test_rejects_embedded_resolver_rule
test_rejects_dns_class_non_53
test_dns_control_bootstrap_is_exact
test_rejects_redirect_with_exact_destination
test_rejects_redirect_non_53
test_rejects_redirect_of_trusted_cgroup
test_rejects_redirect_in_bootstrap
test_rendered_redirect_bypasses_trusted_cgroup_first
test_rejects_non_loopback_socks_listener
test_rejects_socks_listener_any_port
test_mode_policies_have_no_broad_allow
test_mode_policies_have_no_placeholder
test_bootstrap_has_no_tunnel_data
test_bootstrap_has_no_dns
test_socks_policy_has_no_tunnel_data
test_socks_policy_has_no_embedded_dns
test_lan_exception_only_from_user_file
test_tun_policy_carries_ipv6
test_ipv6_icmpv6_nd_is_scoped
test_ipv4_and_ipv6_tunnel_data_coexist
test_syntax_gate_is_structural_only
test_render_emits_default_drop
test_render_has_no_bare_established_accept

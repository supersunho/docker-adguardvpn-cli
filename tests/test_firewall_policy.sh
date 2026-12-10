#!/bin/bash
#
# Unit tests for firewall_policy.sh — the pure Firewall Core.
#
# Covers: syntax gate, semantic gate (forbidden classes), canonical hash
# stability, batch rendering (filter + DNS NAT redirect), family
# discriminators and CIDR handling.  No root, nft, Docker or VPN.
#
# Usage:
#   bash tests/test_firewall_policy.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

export HOME="${HOME:-/tmp}"
ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"

PASS=0
FAIL=0

_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# A minimal valid TUN tunnel-data rule.
_tunnel_rule() {
    printf '%s' 'id=tun-v4 class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
}

# A minimal valid control bootstrap rule.
_control_rule() {
    printf '%s' 'id=ctl-v4 class=control-bootstrap proto=tcp family=ipv4 dst=203.0.113.10 ports=443 iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none'
}

# A minimal valid DNS redirect rule.
_redirect_rule() {
    printf '%s' 'id=dns-redirect-udp-v4 class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none'
}

# A minimal valid scoped IPv6 neighbor discovery rule.
_nd_rule() {
    printf '%s' 'id=nd6 class=icmpv6-nd proto=icmpv6 family=ipv6 dst=any ports=any iface=control identity=service stage=PROTECTED guard=service-scope conntrack=none icmp_types=2,133,134,135,136'
}

# _rejected <rule> — true when the rule fails the semantic gate.
_rejected() {
    fw_policy_reset_errors
    fw_policy_check_semantics "$1" >/dev/null 2>&1 && return 1
    return 0
}

# _syntax_rejected <rule> — true when the rule fails the syntax gate.
_syntax_rejected() {
    fw_policy_reset_errors
    fw_policy_check_syntax "$1" >/dev/null 2>&1 && return 1
    return 0
}

# _tunnel_rule_with <key>=<value> ... — override fields of the minimal rule.
_tunnel_rule_with() {
    local base field
    base="$(_tunnel_rule)"
    for field in "$@"; do
        base=$(printf '%s\n' "$base" | sed -E "s/(^| )${field%%=*}=[^ ]*/\1$field/")
    done
    printf '%s' "$base"
}

# _lan_rule <cidr> [family] — a valid approved LAN exception for that CIDR.
_lan_rule() {
    printf '%s' "id=lan-v4 class=lan proto=tcp family=${2:-ipv4} dst=$1 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true"
}

# ---------------------------------------------------------------------------
# Syntax gate
# ---------------------------------------------------------------------------

test_syntax_accepts_valid_rule() {
    fw_policy_reset_errors
    if fw_policy_check_syntax "$(_tunnel_rule)" && [ "$(fw_policy_error_count)" -eq 0 ]; then
        _ok "syntax accepts a valid tunnel-data rule"
    else
        _bad "syntax accepts a valid tunnel-data rule"
    fi
}

test_syntax_rejects_missing_field() {
    fw_policy_reset_errors
    if fw_policy_check_syntax 'id=x class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified' 2>/dev/null; then
        _bad "syntax rejects a rule without conntrack"
    else
        _ok "syntax rejects a rule without conntrack"
    fi
}

test_syntax_rejects_unknown_key() {
    fw_policy_reset_errors
    if fw_policy_check_syntax "$(_tunnel_rule) uid=0" 2>/dev/null; then
        _bad "syntax rejects an unknown key"
    else
        _ok "syntax rejects an unknown key"
    fi
}

test_syntax_rejects_bad_port() {
    fw_policy_reset_errors
    local rule
    rule='id=x class=loopback-service proto=tcp family=ipv4 dst=127.0.0.1 ports=70000 iface=loopback identity=service stage=PROTECTED guard=service-scope conntrack=none'
    if fw_policy_check_syntax "$rule" 2>/dev/null; then
        _bad "syntax rejects an out-of-range port"
    else
        _ok "syntax rejects an out-of-range port"
    fi
}

test_syntax_requires_icmp_types() {
    fw_policy_reset_errors
    local rule
    rule='id=x class=tunnel-data proto=icmpv6 family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none'
    if fw_policy_check_syntax "$rule" 2>/dev/null; then
        _bad "syntax requires icmp_types for icmpv6"
    else
        _ok "syntax requires icmp_types for icmpv6"
    fi
}

test_syntax_rejects_duplicate_key() {
    fw_policy_reset_errors
    if fw_policy_check_syntax "$(_tunnel_rule) id=second" >/dev/null 2>&1; then
        _bad "syntax rejects a repeated key instead of pinning the first value"
    elif fw_policy_errors | grep -q '^SYNTAX_DUPLICATE_KEY|'; then
        _ok "syntax rejects a repeated key instead of pinning the first value"
    else
        _bad "syntax rejects a repeated key with SYNTAX_DUPLICATE_KEY"
    fi
}

test_syntax_rejects_empty_list() {
    local bad=0
    _syntax_rejected "$(_tunnel_rule_with dst=)" || bad=1
    _syntax_rejected "$(_tunnel_rule_with ports=)" || bad=1
    _syntax_rejected "$(_tunnel_rule_with proto=icmp) icmp_types=" || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "syntax rejects an empty list value (dst, ports, icmp_types)"
    else
        _bad "syntax rejects an empty list value (dst, ports, icmp_types)"
    fi
}

test_syntax_rejects_empty_list_item() {
    local bad=0
    _syntax_rejected "$(_tunnel_rule_with dst=203.0.113.10,)" || bad=1
    _syntax_rejected "$(_tunnel_rule_with dst=,203.0.113.10)" || bad=1
    _syntax_rejected "$(_tunnel_rule_with ports=443,,8443)" || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "syntax rejects an empty element inside a list"
    else
        _bad "syntax rejects an empty element inside a list"
    fi
}

test_syntax_rejects_family_mismatch() {
    local bad=0
    _syntax_rejected "$(_tunnel_rule_with dst=2001:db8::1)" || bad=1
    _syntax_rejected "$(_tunnel_rule_with family=ipv6 dst=203.0.113.10)" || bad=1
    _syntax_rejected "$(_lan_rule 10.0.0.0/8 ipv6)" || bad=1
    _syntax_rejected "$(_lan_rule fd00::/8 ipv4)" || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "syntax rejects a destination whose family differs from the rule"
    else
        _bad "syntax rejects a destination whose family differs from the rule"
    fi
}

test_syntax_rejects_non_slug_id() {
    local bad=0 id body long
    body=$(_tunnel_rule | sed 's/^id=[^ ]* //')
    for id in 'x"' 'x;y' 'x}y' 'x/y' 'x$(id)' 'Xy' '0123'; do
        _syntax_rejected "id=$id $body" || bad=1
    done
    # The comment payload is length-bounded as well.
    long="a$(printf 'b%.0s' {1..64})"
    _syntax_rejected "id=$long $body" || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "syntax enforces the full id slug and cannot inject an nft comment"
    else
        _bad "syntax enforces the full id slug and cannot inject an nft comment"
    fi
}

test_syntax_accepts_slug_id() {
    local bad=0 id body
    body=$(_tunnel_rule | sed 's/^id=[^ ]* //')
    for id in a a1 tun-v4 dns.local_1 'z9._-'; do
        _syntax_rejected "id=$id $body" && {
            bad=1
            printf '    rejected id=%s\n' "$id"
        }
    done
    if [ "$bad" -eq 0 ]; then
        _ok "syntax accepts the documented id slug alphabet"
    else
        _bad "syntax accepts the documented id slug alphabet"
    fi
}

test_render_refuses_unvalidated_id() {
    local body rule out rc=0
    body=$(_tunnel_rule | sed 's/^id=[^ ]* //')
    rule="id=a\";accept;# $body"
    out=$(fw_policy_render adguardvpn_fw output "$rule" false) || rc=$?
    if [ "$rc" -ne 0 ] && ! printf '%s\n' "$out" | grep -q 'comment "'; then
        _ok "render refuses an unvalidated id instead of writing it into the comment"
    else
        _bad "render refuses an unvalidated id instead of writing it into the comment"
    fi
}

test_tokenization_is_not_glob_expanded() {
    local dir rule field bad=0
    dir=$(mktemp -d)
    : >"$dir/dst=203.0.113.99"
    rule="$(_tunnel_rule_with 'dst=*')"
    field=$(cd "$dir" && _fw_policy_field "$rule" dst) || bad=1
    (cd "$dir" && _syntax_rejected "$rule") || bad=1
    rm -rf "$dir"
    [ "$field" = '*' ] || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "rule parsing never glob-expands a value against the working directory"
    else
        _bad "rule parsing never glob-expands a value against the working directory (field=$field)"
    fi
}

# ---------------------------------------------------------------------------
# Semantic gate — forbidden classes
# ---------------------------------------------------------------------------

test_semantic_rejects_broad_443() {
    local rule
    rule='id=x class=vpn-transport proto=tcp family=ipv4 dst=any ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    if _rejected "$rule"; then
        _ok "semantic rejects port 443 with a non-exact destination"
    else
        _bad "semantic rejects port 443 with a non-exact destination"
    fi
}

test_semantic_rejects_external_1080() {
    local rule
    rule='id=x class=vpn-transport proto=tcp family=ipv4 dst=203.0.113.10 ports=1080 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    if _rejected "$rule"; then
        _ok "semantic rejects port 1080 outside the loopback listener"
    else
        _bad "semantic rejects port 1080 outside the loopback listener"
    fi
}

test_semantic_rejects_uid_identity() {
    local rule
    rule='id=x class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=root stage=PROTECTED guard=tunnel-verified conntrack=none'
    if _rejected "$rule"; then
        _ok "semantic rejects a UID/GID identity"
    else
        _bad "semantic rejects a UID/GID identity"
    fi
}

test_semantic_rejects_blanket_established() {
    local rule
    rule='id=x class=inbound-response proto=tcp family=ipv4 dst=any ports=any iface=control identity=workload stage=PROTECTED guard=flow-scoped conntrack=established-related-scoped'
    if _rejected "$rule"; then
        _ok "semantic rejects an unscoped established/related rule"
    else
        _bad "semantic rejects an unscoped established/related rule"
    fi
}

test_semantic_rejects_general_icmpv6() {
    local rule
    rule='id=x class=tunnel-data proto=icmpv6 family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none icmp_types=128'
    if _rejected "$rule"; then
        _ok "semantic rejects a general ICMPv6 type"
    else
        _bad "semantic rejects a general ICMPv6 type"
    fi
}

test_semantic_rejects_public_lan() {
    local rule
    rule='id=x class=lan proto=tcp family=ipv4 dst=8.8.8.0/24 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true'
    if _rejected "$rule"; then
        _ok "semantic rejects a public CIDR as a LAN exception"
    else
        _bad "semantic rejects a public CIDR as a LAN exception"
    fi
}

test_semantic_rejects_unapproved_lan() {
    local rule
    rule='id=x class=lan proto=tcp family=ipv4 dst=10.0.0.0/8 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none'
    if _rejected "$rule"; then
        _ok "semantic rejects a LAN exception without approved=true"
    else
        _bad "semantic rejects a LAN exception without approved=true"
    fi
}

test_semantic_rejects_zero_prefix() {
    local rule
    rule='id=x class=lan proto=tcp family=ipv4 dst=0.0.0.0/0 ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true'
    if _rejected "$rule"; then
        _ok "semantic rejects a /0 prefix"
    else
        _bad "semantic rejects a /0 prefix"
    fi
}

test_semantic_accepts_valid_control() {
    if fw_policy_check_semantics "$(_control_rule)"; then
        _ok "semantic accepts a valid control-bootstrap rule"
    else
        _bad "semantic accepts a valid control-bootstrap rule"
    fi
}

test_semantic_accepts_bootstrap_udp() {
    local rule
    rule='id=x class=control-bootstrap proto=udp family=ipv6 dst=any ports=any iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none'
    if fw_policy_check_semantics "$rule"; then
        _ok "bootstrap accepts trusted-cgroup UDP transport"
    else
        _bad "bootstrap accepts trusted-cgroup UDP transport"
    fi
}

test_semantic_rejects_embedded_resolver() {
    local rule
    rule='id=x class=dns proto=udp family=ipv4 dst=127.0.0.11 ports=53 iface=loopback identity=workload stage=PROTECTED guard=embedded-dns conntrack=none'
    if _rejected "$rule"; then
        _ok "embedded resolver forwarding is not expressible"
    else
        _bad "embedded resolver forwarding is not expressible"
    fi
}

test_semantic_accepts_dns_redirect() {
    if fw_policy_check_semantics "$(_redirect_rule)"; then
        _ok "semantic accepts the local DNS redirect rule"
    else
        _bad "semantic accepts the local DNS redirect rule"
    fi
}

test_semantic_accepts_local_dns_proxy_listener() {
    local rule
    rule='id=x class=dns proto=udp family=ipv4 dst=127.0.0.1 ports=1053 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'
    if fw_policy_check_semantics "$rule"; then
        _ok "semantic accepts the loopback DNS proxy listener"
    else
        _bad "semantic accepts the loopback DNS proxy listener"
    fi
}

test_semantic_rejects_embedded_listener() {
    local rule
    rule='id=x class=dns proto=udp family=ipv4 dst=127.0.0.11 ports=53 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'
    if _rejected "$rule"; then
        _ok "listener class cannot point at the embedded resolver"
    else
        _bad "listener class cannot point at the embedded resolver"
    fi
}

test_semantic_rejects_redirect_to_exact_destination() {
    local rule
    rule='id=x class=dns-redirect proto=udp family=ipv4 dst=203.0.113.10 ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none'
    if _rejected "$rule"; then
        _ok "redirect applies to all untrusted destinations only"
    else
        _bad "redirect applies to all untrusted destinations only"
    fi
}

test_semantic_rejects_redirect_non_53() {
    local rule
    rule='id=x class=dns-redirect proto=udp family=ipv4 dst=any ports=1053 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none'
    if _rejected "$rule"; then
        _ok "redirect only rewrites dport 53"
    else
        _bad "redirect only rewrites dport 53"
    fi
}

test_semantic_rejects_trusted_redirect() {
    local rule
    rule='id=x class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=control-cgroup stage=PROTECTED guard=dns-redirect-local conntrack=none'
    if _rejected "$rule"; then
        _ok "redirect targets untrusted siblings, not the gateway cgroup"
    else
        _bad "redirect targets untrusted siblings, not the gateway cgroup"
    fi
}

test_semantic_accepts_scoped_nd() {
    if fw_policy_check_semantics "$(_nd_rule)"; then
        _ok "semantic accepts scoped IPv6 neighbor discovery"
    else
        _bad "semantic accepts scoped IPv6 neighbor discovery"
    fi
}

test_semantic_accepts_trusted_loopback_namespace() {
    local rule
    rule='id=x class=loopback-service proto=udp family=ipv4 dst=any ports=any iface=loopback identity=control-cgroup stage=PROTECTED guard=service-scope conntrack=none'
    if fw_policy_check_semantics "$rule"; then
        _ok "trusted gateway may use the whole loopback namespace"
    else
        _bad "trusted gateway may use the whole loopback namespace"
    fi
}

test_semantic_rejects_workload_loopback_namespace() {
    local rule
    rule='id=x class=loopback-service proto=udp family=ipv4 dst=any ports=any iface=loopback identity=workload stage=PROTECTED guard=service-scope conntrack=none'
    if _rejected "$rule"; then
        _ok "untrusted loopback service needs an exact address"
    else
        _bad "untrusted loopback service needs an exact address"
    fi
}

test_semantic_rejects_unscoped_nd() {
    local rule
    rule='id=x class=icmpv6-nd proto=icmpv6 family=ipv6 dst=any ports=any iface=tunnel identity=service stage=PROTECTED guard=service-scope conntrack=none icmp_types=2,133,134,135,136'
    if _rejected "$rule"; then
        _ok "neighbor discovery is scoped to the control interface"
    else
        _bad "neighbor discovery is scoped to the control interface"
    fi
}

test_semantic_accepts_configured_socks_port() {
    local rule
    rule='id=x class=socks-listener proto=tcp family=ipv4 dst=127.0.0.1 ports=1081 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'
    if fw_policy_check_semantics "$rule"; then
        _ok "socks listener accepts the configured port"
    else
        _bad "socks listener accepts the configured port"
    fi
}

test_semantic_rejects_non_loopback_socks() {
    local rule
    rule='id=x class=socks-listener proto=tcp family=ipv4 dst=10.0.0.5 ports=1080 iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'
    if _rejected "$rule"; then
        _ok "socks listener refuses a non-loopback host"
    else
        _bad "socks listener refuses a non-loopback host"
    fi
}

test_semantic_rejects_socks_any_port() {
    local rule
    rule='id=x class=socks-listener proto=tcp family=ipv4 dst=127.0.0.1 ports=any iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none'
    if _rejected "$rule"; then
        _ok "socks listener requires an exact port"
    else
        _bad "socks listener requires an exact port"
    fi
}

# ---------------------------------------------------------------------------
# Batch validation
# ---------------------------------------------------------------------------

test_batch_rejects_duplicate_ids() {
    local batch
    batch="$(_tunnel_rule)
$(_tunnel_rule)"
    fw_policy_reset_errors
    if fw_policy_validate_batch "$batch" 2>/dev/null; then
        _bad "batch rejects duplicate rule ids"
    else
        _ok "batch rejects duplicate rule ids"
    fi
}

test_batch_accepts_mixed_valid() {
    local batch
    batch="$(_control_rule)
$(_tunnel_rule)
$(_redirect_rule)
$(_nd_rule)"
    fw_policy_reset_errors
    if fw_policy_validate_batch "$batch" && [ "$(fw_policy_error_count)" -eq 0 ]; then
        _ok "batch accepts a valid mixed policy"
    else
        _bad "batch accepts a valid mixed policy: $(fw_policy_errors | tr '\n' ';')"
    fi
}

# ---------------------------------------------------------------------------
# Canonical hash
# ---------------------------------------------------------------------------

test_hash_is_counter_independent() {
    local a b
    a=$(fw_policy_hash "$(_control_rule)")
    b=$(fw_policy_hash "$(_control_rule)")
    if [ "$a" = "$b" ] && [ "${#a}" -eq 64 ]; then
        _ok "policy hash is stable and 64 hex chars"
    else
        _bad "policy hash is stable and 64 hex chars"
    fi
}

test_hash_changes_with_rule_order() {
    local ab ba
    ab="$(fw_policy_hash "$(_control_rule)
$(_tunnel_rule)")"
    ba="$(fw_policy_hash "$(_tunnel_rule)
$(_control_rule)")"
    if [ "$ab" != "$ba" ]; then
        _ok "policy hash is order sensitive"
    else
        _bad "policy hash is order sensitive"
    fi
}

test_hash_ignores_destination_order() {
    local one two
    one='id=x class=vpn-transport proto=udp family=ipv4 dst=203.0.113.10,203.0.113.11 ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    two='id=x class=vpn-transport proto=udp family=ipv4 dst=203.0.113.11,203.0.113.10 ports=443 iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none'
    if [ "$(fw_policy_hash "$one")" = "$(fw_policy_hash "$two")" ]; then
        _ok "policy hash normalizes destination order"
    else
        _bad "policy hash normalizes destination order"
    fi
}

test_hash_covers_dns_redirect() {
    if [ "$(fw_policy_hash "$(_tunnel_rule)")" != "$(fw_policy_hash "$(_tunnel_rule)
$(_redirect_rule)")" ]; then
        _ok "policy hash covers the DNS redirect generation"
    else
        _bad "policy hash covers the DNS redirect generation"
    fi
}

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

test_render_emits_owned_table_and_default_drop() {
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)" false)
    case "$out" in
        *"table inet adguardvpn_fw {"*"policy drop;"*) _ok "render emits an owned inet table with default drop" ;;
        *) _bad "render emits an owned inet table with default drop" ;;
    esac
}

test_render_omits_delete_for_absent_table() {
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)" false)
    case "$out" in
        *"delete table"*) _bad "render omits delete when the table is absent" ;;
        *) _ok "render omits delete when the table is absent" ;;
    esac
}

test_render_includes_delete_for_existing_table() {
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)" true)
    case "$out" in
        "delete table inet adguardvpn_fw"*) _ok "render deletes an existing owned table first" ;;
        *) _bad "render deletes an existing owned table first" ;;
    esac
}

test_render_uses_cgroupv2_dot_selector() {
    local out
    out=$(FW_POLICY_CGROUP_LEVEL=0 FW_POLICY_CGROUP_PATH=. \
        fw_policy_render adguardvpn_fw output "$(_control_rule)")
    case "$out" in
        *"socket cgroupv2 level 0 \".\""*) _ok "render emits kernel-accepted level0 dot selector" ;;
        *) _bad "render emits kernel-accepted level0 dot selector" ;;
    esac
}

test_render_allows_explicit_selector_path() {
    local out
    out=$(FW_POLICY_CGROUP_LEVEL=0 FW_POLICY_CGROUP_PATH=/ \
        fw_policy_render adguardvpn_fw output "$(_control_rule)")
    case "$out" in
        *"socket cgroupv2 level 0 \"/\""*) _ok "render honors an explicit cgroup selector path" ;;
        *) _bad "render honors an explicit cgroup selector path" ;;
    esac
}

test_render_uses_exact_loopback_names() {
    fw_policy_iface_map tun0 lo eth0
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)")
    case "$out" in
        *"oifname \"tun0\""*) _ok "render maps the tunnel role to the live interface" ;;
        *) _bad "render maps the tunnel role to the live interface" ;;
    esac
}

test_render_family_discriminator_for_any_dst() {
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)
id=tun-v6 class=tunnel-data proto=tcp family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none" false)
    if printf '%s\n' "$out" | grep -q 'oifname .* meta nfproto ipv4 meta l4proto tcp'; then
        _ok "dst=any rules carry an IPv4 discriminator"
    else
        _bad "dst=any rules carry an IPv4 discriminator"
    fi
    if printf '%s\n' "$out" | grep -q 'oifname .* meta nfproto ipv6 meta l4proto tcp'; then
        _ok "dst=any rules carry an IPv6 discriminator"
    else
        _bad "dst=any rules carry an IPv6 discriminator"
    fi
}

test_render_omits_nat_chain_without_redirect() {
    local out
    out=$(fw_policy_render adguardvpn_fw output "$(_tunnel_rule)" false)
    case "$out" in
        *"chain dns_redirect"*) _bad "no NAT chain is rendered without a redirect rule" ;;
        *) _ok "no NAT chain is rendered without a redirect rule" ;;
    esac
}

test_render_nat_redirect_chain() {
    local out
    fw_policy_iface_map tun0 lo eth0
    out=$(fw_policy_render adguardvpn_fw output "$(_redirect_rule)" false)
    local bad=0
    printf '%s\n' "$out" | grep -q "chain dns_redirect {" || bad=1
    printf '%s\n' "$out" | grep -q "type nat hook output priority -110; policy accept;" || bad=1
    printf '%s\n' "$out" | grep -q 'socket cgroupv2 level 0 "\." return' || bad=1
    printf '%s\n' "$out" | grep -q 'meta nfproto ipv4 udp dport 53 redirect to :1053' || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "DNS redirect renders a trusted-bypassed NAT output chain at -110"
    else
        _bad "DNS redirect renders a trusted-bypassed NAT output chain at -110"
    fi
}

test_render_nat_redirect_renders_all_families() {
    local batch out
    batch="$(_redirect_rule)
id=dns-redirect-tcp-v4 class=dns-redirect proto=tcp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none
id=dns-redirect-udp-v6 class=dns-redirect proto=udp family=ipv6 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none
id=dns-redirect-tcp-v6 class=dns-redirect proto=tcp family=ipv6 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none"
    out=$(fw_policy_render adguardvpn_fw output "$batch" false)
    if [ "$(printf '%s\n' "$out" | grep -c 'meta nfproto .*redirect to :1053')" -eq 4 ] && \
       printf '%s\n' "$out" | grep -q 'meta nfproto ipv6 tcp dport 53'; then
        _ok "DNS redirect covers TCP/UDP for both families"
    else
        _bad "DNS redirect covers TCP/UDP for both families"
    fi
}

test_render_redirect_port_is_configurable() {
    local out
    out=$(FW_POLICY_DNS_PORT=5353 fw_policy_render adguardvpn_fw output "$(_redirect_rule)" false)
    case "$out" in
        *"redirect to :5353"*) _ok "redirect target port follows FW_POLICY_DNS_PORT" ;;
        *) _bad "redirect target port follows FW_POLICY_DNS_PORT" ;;
    esac
}

# ---------------------------------------------------------------------------
# CIDR handling
# ---------------------------------------------------------------------------

test_cidr_rejects_host_bits() {
    if _fw_policy_parse_cidr 10.0.0.1/8 >/dev/null 2>&1; then
        _bad "CIDR parser rejects host bits set"
    else
        _ok "CIDR parser rejects host bits set"
    fi
}

test_cidr_accepts_lan_space() {
    if _fw_policy_is_lan_cidr 192.168.0.0/16 && \
       _fw_policy_is_lan_cidr 10.0.0.0/8 && \
       _fw_policy_is_lan_cidr fd00::/8; then
        _ok "CIDR parser accepts RFC1918 and ULA space"
    else
        _bad "CIDR parser accepts RFC1918 and ULA space"
    fi
}

test_cidr_rejects_public_space() {
    if _fw_policy_is_lan_cidr 8.8.8.0/24 >/dev/null 2>&1; then
        _bad "CIDR parser rejects public space as LAN"
    else
        _ok "CIDR parser rejects public space as LAN"
    fi
}

test_loopback_detection() {
    if _fw_policy_is_loopback 127.0.0.1 && _fw_policy_is_loopback ::1 && \
       ! _fw_policy_is_loopback 127.0.0.1/8 >/dev/null 2>&1; then
        _ok "loopback detection covers 127/8 and ::1"
    else
        _bad "loopback detection covers 127/8 and ::1"
    fi
}

test_cidr_lan_rejects_crossing_supernet() {
    local bad=0 cidr
    # Each prefix starts inside an RFC1918/ULA block but ends outside it, so a
    # check on the start address alone (the previous behaviour) accepted them
    # and the whole range became an allowed control-interface destination:
    #   192.168.0.0/13 -> 192.168.0.0-192.175.255.255
    #   192.168.0.0/15 -> 192.168.0.0-192.169.255.255
    #   10.0.0.0/7     -> 10.0.0.0-11.255.255.255
    #   fc00::/6       -> fc00::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
    for cidr in 192.168.0.0/13 192.168.0.0/15 10.0.0.0/7 fc00::/6; do
        if _fw_policy_is_lan_cidr "$cidr" >/dev/null 2>&1; then
            bad=1
            printf '    accepted %s\n' "$cidr"
        fi
    done
    if [ "$bad" -eq 0 ]; then
        _ok "LAN CIDR rejects a prefix whose end leaves the RFC1918/ULA block"
    else
        _bad "LAN CIDR rejects a prefix whose end leaves the RFC1918/ULA block"
    fi
}

test_cidr_lan_accepts_block_bounded_prefix() {
    local bad=0 cidr
    # The exact requirement set, with the block definitions in the code:
    # RFC1918 10/8, 172.16/12, 192.168/16 and ULA fc00::/7.
    for cidr in 10.0.0.0/8 10.1.0.0/16 172.16.0.0/12 172.31.0.0/16 \
                192.168.0.0/16 192.168.1.0/24 fd00::/8 fc00::/8; do
        _fw_policy_is_lan_cidr "$cidr" || {
            bad=1
            printf '    rejected %s\n' "$cidr"
        }
    done
    if [ "$bad" -eq 0 ]; then
        _ok "LAN CIDR accepts prefixes bounded by one RFC1918/ULA block"
    else
        _bad "LAN CIDR accepts prefixes bounded by one RFC1918/ULA block"
    fi
}

test_cidr_lan_rejects_malformed_network() {
    local bad=0 cidr
    # 172.16.0.0/11 and fd00::/7 carry host bits (their networks are 172.0.0.0
    # and fc00::), so the parser refuses them before the LAN block check runs.
    for cidr in 172.16.0.0/11 fd00::/7; do
        if _fw_policy_is_lan_cidr "$cidr" >/dev/null 2>&1; then
            bad=1
            printf '    accepted %s\n' "$cidr"
        fi
    done
    if [ "$bad" -eq 0 ]; then
        _ok "LAN CIDR rejects host-bit prefixes (172.16.0.0/11, fd00::/7)"
    else
        _bad "LAN CIDR rejects host-bit prefixes (172.16.0.0/11, fd00::/7)"
    fi
}

test_semantic_rejects_crossing_lan_cidr() {
    if _rejected "$(_lan_rule 192.168.0.0/13)" && _rejected "$(_lan_rule fc00::/6 ipv6)"; then
        _ok "semantic gate refuses a LAN exception that leaves its private block"
    else
        _bad "semantic gate refuses a LAN exception that leaves its private block"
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
    echo ""
    echo "firewall_policy: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_syntax_accepts_valid_rule
test_syntax_rejects_missing_field
test_syntax_rejects_unknown_key
test_syntax_rejects_bad_port
test_syntax_requires_icmp_types
test_syntax_rejects_duplicate_key
test_syntax_rejects_empty_list
test_syntax_rejects_empty_list_item
test_syntax_rejects_family_mismatch
test_syntax_rejects_non_slug_id
test_syntax_accepts_slug_id
test_render_refuses_unvalidated_id
test_tokenization_is_not_glob_expanded
test_semantic_rejects_broad_443
test_semantic_rejects_external_1080
test_semantic_rejects_uid_identity
test_semantic_rejects_blanket_established
test_semantic_rejects_general_icmpv6
test_semantic_rejects_public_lan
test_semantic_rejects_unapproved_lan
test_semantic_rejects_zero_prefix
test_semantic_accepts_valid_control
test_semantic_accepts_bootstrap_udp
test_semantic_rejects_embedded_resolver
test_semantic_accepts_dns_redirect
test_semantic_accepts_local_dns_proxy_listener
test_semantic_rejects_embedded_listener
test_semantic_rejects_redirect_to_exact_destination
test_semantic_rejects_redirect_non_53
test_semantic_rejects_trusted_redirect
test_semantic_accepts_scoped_nd
test_semantic_rejects_unscoped_nd
test_semantic_accepts_trusted_loopback_namespace
test_semantic_rejects_workload_loopback_namespace
test_semantic_accepts_configured_socks_port
test_semantic_rejects_non_loopback_socks
test_semantic_rejects_socks_any_port
test_batch_rejects_duplicate_ids
test_batch_accepts_mixed_valid
test_hash_is_counter_independent
test_hash_changes_with_rule_order
test_hash_ignores_destination_order
test_hash_covers_dns_redirect
test_render_emits_owned_table_and_default_drop
test_render_omits_delete_for_absent_table
test_render_includes_delete_for_existing_table
test_render_uses_cgroupv2_dot_selector
test_render_allows_explicit_selector_path
test_render_uses_exact_loopback_names
test_render_family_discriminator_for_any_dst
test_render_omits_nat_chain_without_redirect
test_render_nat_redirect_chain
test_render_nat_redirect_renders_all_families
test_render_redirect_port_is_configurable
test_cidr_rejects_host_bits
test_cidr_accepts_lan_space
test_cidr_rejects_public_space
test_loopback_detection
test_cidr_lan_rejects_crossing_supernet
test_cidr_lan_accepts_block_bounded_prefix
test_cidr_lan_rejects_malformed_network
test_semantic_rejects_crossing_lan_cidr

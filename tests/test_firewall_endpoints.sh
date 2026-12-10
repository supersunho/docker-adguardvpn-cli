#!/bin/bash
#
# Unit tests for firewall_endpoints.sh — verified CLI endpoint discovery.
#
# Uses a synthetic /proc tree (net tables + PID fd symlinks), so no root,
# kernel, Docker, VPN or real socket is required.
#
# Usage:
#   bash tests/test_firewall_endpoints.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

WORK="$(mktemp -d)"
export HOME="$WORK/home"
mkdir -p "$HOME"
export FW_ENDPOINTS_PROC="$WORK/proc"
export FW_ENDPOINTS_STATE_DIR="$WORK/state"
export FW_ENDPOINTS_TTL=300
export FW_APPLY_NFT="/bin/true"

ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_policy.sh
source "${PROJECT_DIR}/scripts/lib/firewall_policy.sh"
# shellcheck source=../scripts/lib/firewall_endpoints.sh
source "${PROJECT_DIR}/scripts/lib/firewall_endpoints.sh"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# _net_line <sl> <local> <remote> <state> <inode>
_net_line() {
    printf '   %s: %s %s %s 00000000:00000000 02:00000000 00000000 1001 0 %s 1 0 20 4 30 10 -1\n' \
        "$1" "$2" "$3" "$4" "$5"
}

# _fixture_proc — CLI owns sockets 4242/4243/4245/4246; PID 9999 is a sibling
# workload that also has an established socket.  Only CLI-owned inodes count.
_fixture_proc() {
    rm -rf "$WORK/proc"
    mkdir -p "$WORK/proc/net" "$WORK/proc/1234/fd" "$WORK/proc/9999/fd"

    ln -s /opt/adguardvpn_cli/adguardvpn-cli "$WORK/proc/1234/exe"
    ln -s 'socket:[4242]' "$WORK/proc/1234/fd/5"
    ln -s 'socket:[4243]' "$WORK/proc/1234/fd/6"
    ln -s 'socket:[4245]' "$WORK/proc/1234/fd/7"
    ln -s 'socket:[4246]' "$WORK/proc/1234/fd/8"
    ln -s 'socket:[4247]' "$WORK/proc/1234/fd/9"

    ln -s /usr/bin/curl "$WORK/proc/9999/exe"
    ln -s 'socket:[5555]' "$WORK/proc/9999/fd/3"

    {
        # CLI -> 8.8.8.8:443 over TCP (trusted control endpoint).
        _net_line 0 0100007F:1F90 08080808:01BB 01 4242
        # CLI -> loopback SOCKS listener (never an external endpoint).
        _net_line 1 0100007F:9C40 0100007F:0438 01 4243
        # Sibling workload -> 1.1.1.1:443: same netns, not the control plane.
        _net_line 2 0100007F:9C41 01010101:01BB 01 5555
        # LISTEN socket (not an established peer).
        _net_line 3 0100007F:0438 00000000:0000 0A 4247
    } >"$WORK/proc/net/tcp"

    {
        # CLI -> [2001:db8::1]:443 over TCP.
        _net_line 0 00000000000000000000000001000000:9C42 \
            b80d0120000000000000000001000000:01BB 01 4245
    } >"$WORK/proc/net/tcp6"

    {
        # CLI -> 203.0.113.7:8443 over connected UDP (QUIC).
        _net_line 0 0100007F:9C43 077100CB:20FB 01 4246
    } >"$WORK/proc/net/udp"

    : >"$WORK/proc/net/udp6"
}

_fixture_empty_proc() {
    rm -rf "$WORK/proc"
    mkdir -p "$WORK/proc/net"
    : >"$WORK/proc/net/tcp"
    : >"$WORK/proc/net/tcp6"
    : >"$WORK/proc/net/udp"
    : >"$WORK/proc/net/udp6"
}

# _fixture_mapped_proc — the CLI owns IPv4 connections that the kernel reports
# on the v6 tables as IPv4-mapped (::ffff:a.b.c.d) addresses.
_fixture_mapped_proc() {
    rm -rf "$WORK/proc"
    mkdir -p "$WORK/proc/net" "$WORK/proc/1234/fd"

    ln -s /opt/adguardvpn_cli/adguardvpn-cli "$WORK/proc/1234/exe"
    ln -s 'socket:[4242]' "$WORK/proc/1234/fd/5"
    ln -s 'socket:[4243]' "$WORK/proc/1234/fd/6"

    : >"$WORK/proc/net/tcp"
    : >"$WORK/proc/net/udp"
    {
        # CLI -> 8.8.8.8:443, stored on tcp6 as ::ffff:8.8.8.8.
        _net_line 0 00000000000000000000000001000000:9C42 \
            0000000000000000ffff000008080808:01BB 01 4242
        # CLI -> 127.0.0.1:443, a mapped loopback peer (never an endpoint).
        _net_line 1 00000000000000000000000001000000:9C43 \
            0000000000000000ffff00000100007f:01BB 01 4243
    } >"$WORK/proc/net/tcp6"
    # CLI -> 203.0.113.7:8443 over connected UDP, stored as ::ffff:203.0.113.7.
    _net_line 0 00000000000000000000000001000000:9C44 \
        0000000000000000ffff0000077100cb:20FB 01 4242 >"$WORK/proc/net/udp6"
}

_reset_state() {
    rm -rf "$WORK/state"
    unset FW_ENDPOINT_CONTEXT
    unset ADGUARD_FIREWALL_ENDPOINTS
    unset ADGUARD_PROTOCOL
}

# ---------------------------------------------------------------------------
# Address decoding
# ---------------------------------------------------------------------------

test_hex_decodes_ipv4() {
    if [ "$(_fw_endpoints_hex_addr ipv4 0100007F)" = "127.0.0.1" ] && \
       [ "$(_fw_endpoints_hex_addr ipv4 08080808)" = "8.8.8.8" ]; then
        _ok "proc hex addresses decode little-endian IPv4"
    else
        _bad "proc hex addresses decode little-endian IPv4"
    fi
}

test_hex_decodes_ipv6() {
    local out
    out=$(_fw_endpoints_hex_addr ipv6 00000000000000000000000001000000)
    if [ "$out" = "0000:0000:0000:0000:0000:0000:0000:0001" ]; then
        _ok "proc hex addresses decode little-endian IPv6 words"
    else
        _bad "proc hex addresses decode little-endian IPv6 words (got $out)"
    fi
}

test_normalizes_mapped_ipv4() {
    local bad=0
    # ::ffff:a.b.c.d is IPv4-mapped and must become plain IPv4 ...
    _fw_endpoints_normalize_addr ipv6 "::ffff:198.51.100.7"
    [ "$_FW_ENDPOINTS_NORM_FAMILY" = "ipv4" ] || bad=1
    [ "$_FW_ENDPOINTS_NORM_ADDR" = "198.51.100.7" ] || bad=1
    _fw_endpoints_normalize_addr ipv6 "0000:0000:0000:0000:0000:ffff:c633:6407"
    [ "$_FW_ENDPOINTS_NORM_FAMILY" = "ipv4" ] || bad=1
    [ "$_FW_ENDPOINTS_NORM_ADDR" = "198.51.100.7" ] || bad=1
    # ... while a genuine IPv6 address, the IPv4-translated ::ffff:0:0/96
    # block and a plain IPv4 address are left untouched.
    _fw_endpoints_normalize_addr ipv6 "2001:db8::1"
    [ "$_FW_ENDPOINTS_NORM_FAMILY" = "ipv6" ] || bad=1
    [ "$_FW_ENDPOINTS_NORM_ADDR" = "2001:db8::1" ] || bad=1
    _fw_endpoints_normalize_addr ipv6 "::ffff:0:198.51.100.7"
    [ "$_FW_ENDPOINTS_NORM_FAMILY" = "ipv6" ] || bad=1
    [ "$_FW_ENDPOINTS_NORM_ADDR" = "::ffff:0:198.51.100.7" ] || bad=1
    _fw_endpoints_normalize_addr ipv4 "203.0.113.9"
    [ "$_FW_ENDPOINTS_NORM_FAMILY" = "ipv4" ] || bad=1
    [ "$_FW_ENDPOINTS_NORM_ADDR" = "203.0.113.9" ] || bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "one normalizer maps ::ffff:a.b.c.d to IPv4 and leaves everything else"
    else
        _bad "one normalizer maps ::ffff:a.b.c.d to IPv4 and leaves everything else"
    fi
}

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------

test_discovers_cli_tcp_endpoint() {
    _fixture_proc
    local out
    out=$(fw_endpoints_discover)
    if printf '%s\n' "$out" | grep -qx "tcp ipv4 8.8.8.8 443"; then
        _ok "discovers an established TCP endpoint owned by the CLI"
    else
        _bad "discovers an established TCP endpoint owned by the CLI"
    fi
}

test_discovers_cli_ipv6_endpoint() {
    _fixture_proc
    local out
    out=$(fw_endpoints_discover)
    if printf '%s\n' "$out" | grep -qx "tcp ipv6 2001:0db8:0000:0000:0000:0000:0000:0001 443"; then
        _ok "discovers an established IPv6 endpoint owned by the CLI"
    else
        _bad "discovers an established IPv6 endpoint owned by the CLI"
    fi
}

test_discovers_cli_udp_endpoint() {
    _fixture_proc
    local out
    out=$(fw_endpoints_discover)
    if printf '%s\n' "$out" | grep -qx "udp ipv4 203.0.113.7 8443"; then
        _ok "discovers an established UDP (QUIC) endpoint owned by the CLI"
    else
        _bad "discovers an established UDP (QUIC) endpoint owned by the CLI"
    fi
}

test_ignores_loopback_peers() {
    _fixture_proc
    if fw_endpoints_discover | grep -q '127\.0\.0\.1'; then
        _bad "loopback peers are never treated as VPN endpoints"
    else
        _ok "loopback peers are never treated as VPN endpoints"
    fi
}

test_discovers_mapped_ipv4_on_v6_tables() {
    _fixture_mapped_proc
    local out
    out=$(fw_endpoints_discover)
    if printf '%s\n' "$out" | grep -qx "tcp ipv4 8.8.8.8 443" && \
       printf '%s\n' "$out" | grep -qx "udp ipv4 203.0.113.7 8443" && \
       ! printf '%s\n' "$out" | grep -q 'ffff' && \
       ! printf '%s\n' "$out" | grep -q '127\.0\.0\.1'; then
        _ok "a mapped IPv4 peer on the v6 tables becomes an IPv4 tuple"
    else
        _bad "a mapped IPv4 peer on the v6 tables becomes an IPv4 tuple (got: $out)"
    fi
}

test_both_collectors_agree_on_mapped_ipv4() {
    _fixture_mapped_proc
    local proc_out ss_out
    proc_out=$(fw_endpoints_discover | grep '^tcp ipv4 8\.8\.8\.8 443$')
    ss_out=$(
        fw_lifecycle_cgroup() { printf '/docker/gateway'; }
        ss() {
            printf '%s\n' 'tcp ESTAB 0 0 [::ffff:192.0.2.2]:22003 [::ffff:8.8.8.8]:443 cgroup:/docker/gateway'
        }
        _fw_endpoints_discover_gateway
    ) || true
    ss_out=$(printf '%s\n' "$ss_out" | grep '^tcp ipv4 8\.8\.8\.8 443$')
    if [ -n "$proc_out" ] && [ "$proc_out" = "$ss_out" ]; then
        _ok "the /proc and ss collectors emit the same tuple for a mapped peer"
    else
        _bad "the /proc and ss collectors emit the same tuple for a mapped peer (proc=$proc_out ss=$ss_out)"
    fi
}

test_ignores_sibling_netns_peers() {
    _fixture_proc
    if fw_endpoints_discover | grep -q '1\.1\.1\.1'; then
        _bad "sibling sockets in the same netns are not trusted endpoints"
    else
        _ok "sibling sockets in the same netns are not trusted endpoints"
    fi
}

test_ignores_listen_sockets() {
    _fixture_proc
    if fw_endpoints_discover | grep -q ':1080$'; then
        _bad "listening sockets are not established peers"
    else
        _ok "listening sockets are not established peers"
    fi
}

test_discovery_without_cli_is_empty_success() {
    _fixture_empty_proc
    local out
    if out=$(fw_endpoints_discover); then
        if [ -z "$out" ]; then
            _ok "discovery without a CLI process succeeds with an empty set"
        else
            _bad "discovery without a CLI process succeeds with an empty set (got $out)"
        fi
    else
        _bad "discovery without a CLI process succeeds with an empty set"
    fi
}

test_kernel_discovery_scopes_exact_gateway_cgroup() {
    local out
    out=$(
        fw_lifecycle_cgroup() { printf '/docker/gateway'; }
        ss() {
            printf '%s\n' \
                'tcp ESTAB 0 0 192.0.2.2:22001 198.51.100.10:443 cgroup:/docker/gateway' \
                'udp ESTAB 0 0 [2001:db8::2]:22002 [2001:db8::9]:8443 cgroup:/docker/gateway' \
                'tcp ESTAB 0 0 [::ffff:192.0.2.2]:22003 [::ffff:198.51.100.11]:443 cgroup:/docker/gateway' \
                'tcp ESTAB 0 0 192.0.2.2:22004 198.51.100.20:443 cgroup:/docker/gateway-other' \
                'tcp ESTAB 0 0 192.0.2.2:22005 198.51.100.21:443' \
                'tcp SYN-SENT 0 0 192.0.2.2:22006 198.51.100.22:443 cgroup:/docker/gateway' \
                'tcp ESTAB 0 0 127.0.0.1:22007 [::ffff:127.0.0.1]:443 cgroup:/docker/gateway'
        }
        _fw_endpoints_discover_gateway
    )
    if [ "$out" = $'tcp ipv4 198.51.100.10 443\ntcp ipv4 198.51.100.11 443\nudp ipv6 2001:db8::9 8443' ]; then
        _ok "kernel discovery verifies only established peers in the exact gateway cgroup"
    else
        _bad "kernel discovery verifies only established peers in the exact gateway cgroup"
    fi
}

test_discovery_fails_without_proc() {
    export FW_ENDPOINTS_PROC="$WORK/does-not-exist"
    if fw_endpoints_discover >/dev/null 2>&1; then
        _bad "discovery reports a missing /proc root"
    else
        _ok "discovery reports a missing /proc root"
    fi
    export FW_ENDPOINTS_PROC="$WORK/proc"
}

# ---------------------------------------------------------------------------
# Explicit configuration grammar
# ---------------------------------------------------------------------------

test_explicit_bare_address_follows_protocol() {
    _reset_state
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.10"
    local auto tcp quic
    export ADGUARD_PROTOCOL="auto"
    auto=$(fw_endpoints_explicit)
    export ADGUARD_PROTOCOL="TCP"
    tcp=$(fw_endpoints_explicit)
    export ADGUARD_PROTOCOL="QUIC"
    quic=$(fw_endpoints_explicit)
    local bad=0
    printf '%s\n' "$auto" | grep -qx "tcp ipv4 203.0.113.10 443" || bad=1
    printf '%s\n' "$auto" | grep -qx "udp ipv4 203.0.113.10 443" || bad=1
    [ -n "$tcp" ] || bad=1
    printf '%s\n' "$tcp" | grep -q '^udp ' && bad=1
    [ -n "$quic" ] || bad=1
    printf '%s\n' "$quic" | grep -q '^tcp ' && bad=1
    if [ "$bad" -eq 0 ]; then
        _ok "bare addresses stay compatible and follow ADGUARD_PROTOCOL"
    else
        _bad "bare addresses stay compatible and follow ADGUARD_PROTOCOL"
    fi
}

test_explicit_tuple_grammar() {
    _reset_state
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.20/udp:8443,[2001:db8::5]/tcp:443"
    local out
    out=$(fw_endpoints_explicit)
    if printf '%s\n' "$out" | grep -qx "udp ipv4 203.0.113.20 8443" && \
       printf '%s\n' "$out" | grep -qx "tcp ipv6 2001:db8::5 443"; then
        _ok "explicit transport tuples parse proto, port, family and address"
    else
        _bad "explicit transport tuples parse proto, port, family and address"
    fi
}

test_explicit_rejects_loopback() {
    _reset_state
    export ADGUARD_FIREWALL_ENDPOINTS="127.0.0.1"
    if fw_endpoints_explicit >/dev/null 2>&1; then
        _bad "explicit loopback endpoint is refused"
    else
        _ok "explicit loopback endpoint is refused"
    fi
}

test_explicit_rejects_bad_protocol() {
    _reset_state
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.20/icmp:443"
    if fw_endpoints_explicit >/dev/null 2>&1; then
        _bad "explicit unsupported protocol is refused"
    else
        _ok "explicit unsupported protocol is refused"
    fi
}

test_explicit_rejects_bad_address() {
    _reset_state
    export ADGUARD_FIREWALL_ENDPOINTS="not-an-address"
    if fw_endpoints_explicit >/dev/null 2>&1; then
        _bad "explicit malformed address is refused"
    else
        _ok "explicit malformed address is refused"
    fi
}

# ---------------------------------------------------------------------------
# Persistence: union, verify, prune, atomic publication, reload
# ---------------------------------------------------------------------------

test_refresh_persists_private_state() {
    _reset_state
    _fixture_proc
    if ! fw_endpoints_refresh >/dev/null 2>&1; then
        _bad "refresh publishes endpoint state"
        return
    fi
    local mode tmp
    mode=$(stat -Lc '%a' "$WORK/state/endpoints.state" 2>/dev/null || stat -f '%Lp' "$WORK/state/endpoints.state" 2>/dev/null)
    tmp=$(find "$WORK/state" -name '*.tmp.*' 2>/dev/null | wc -l | tr -d ' ')
    if [ "$mode" = "600" ] && [ "$tmp" -eq 0 ] && \
       grep -qx "tcp ipv4 8.8.8.8 443 .*" "$WORK/state/endpoints.state"; then
        _ok "refresh atomically publishes a 0600 endpoint state file"
    else
        _bad "refresh atomically publishes a 0600 endpoint state file (mode=$mode tmp=$tmp)"
    fi
}

test_refresh_sets_canonical_context() {
    _reset_state
    _fixture_proc
    fw_endpoints_refresh >/dev/null 2>&1
    if printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -qx "tcp ipv4 8.8.8.8 443" && \
       printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -q "udp ipv4 203.0.113.7 8443"; then
        _ok "refresh sets the canonical FW_ENDPOINT_CONTEXT"
    else
        _bad "refresh sets the canonical FW_ENDPOINT_CONTEXT"
    fi
}

test_load_works_in_independent_shell() {
    _reset_state
    _fixture_proc
    fw_endpoints_refresh >/dev/null 2>&1
    local out
    out=$(FW_ENDPOINTS_STATE_DIR="$WORK/state" bash -c '
        source "'"$PROJECT_DIR"'/scripts/lib/logging.sh"
        source "'"$PROJECT_DIR"'/scripts/lib/firewall_policy.sh"
        source "'"$PROJECT_DIR"'/scripts/lib/firewall_endpoints.sh"
        fw_endpoints_load
        printf "%s\n" "$FW_ENDPOINT_CONTEXT"
    ')
    if printf '%s\n' "$out" | grep -qx "tcp ipv4 8.8.8.8 443" && \
       printf '%s\n' "$out" | grep -q "tcp ipv6 2001:0db8"; then
        _ok "an independent shell derives the same persisted context"
    else
        _bad "an independent shell derives the same persisted context"
    fi
}

test_refresh_keeps_recent_unobserved_union() {
    _reset_state
    _fixture_empty_proc
    mkdir -p "$WORK/state"
    local now
    now=$(date +%s)
    printf 'tcp ipv4 203.0.113.9 443 %s %s\n' "$now" "$now" >"$WORK/state/endpoints.state"
    fw_endpoints_refresh >/dev/null 2>&1
    if printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -qx "tcp ipv4 203.0.113.9 443"; then
        _ok "recent endpoints stay in the union until their deadline"
    else
        _bad "recent endpoints stay in the union until their deadline"
    fi
}

test_refresh_prunes_stale_entries() {
    _reset_state
    _fixture_empty_proc
    mkdir -p "$WORK/state"
    printf 'tcp ipv4 203.0.113.9 443 1 1\n' >"$WORK/state/endpoints.state"
    FW_ENDPOINTS_TTL=1 fw_endpoints_refresh >/dev/null 2>&1
    if [ -z "${FW_ENDPOINT_CONTEXT:-}" ]; then
        _ok "endpoints past their deadline are pruned"
    else
        _bad "endpoints past their deadline are pruned"
    fi
}

test_effective_unions_persisted_and_explicit() {
    _reset_state
    _fixture_proc
    fw_endpoints_refresh >/dev/null 2>&1
    export ADGUARD_FIREWALL_ENDPOINTS="203.0.113.30"
    export ADGUARD_PROTOCOL="TCP"
    local out
    out=$(fw_endpoints_effective)
    if printf '%s\n' "$out" | grep -qx "tcp ipv4 8.8.8.8 443" && \
       printf '%s\n' "$out" | grep -qx "tcp ipv4 203.0.113.30 443"; then
        _ok "effective context unions persisted verified and explicit endpoints"
    else
        _bad "effective context unions persisted verified and explicit endpoints"
    fi
}

test_load_ignores_corrupt_state_lines() {
    _reset_state
    mkdir -p "$WORK/state"
    {
        printf 'tcp ipv4 8.8.8.8 443 1 1\n'
        printf 'garbage line\n'
        printf 'udp ipv4 127.0.0.1 443 1 1\n'
    } >"$WORK/state/endpoints.state"
    fw_endpoints_load
    if printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -qx "tcp ipv4 8.8.8.8 443" && \
       ! printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -q '127\.0\.0\.1' && \
       ! printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -q 'garbage'; then
        _ok "load drops corrupt and non-unicast state lines"
    else
        _bad "load drops corrupt and non-unicast state lines"
    fi
}

test_refresh_switches_endpoint_generation() {
    _reset_state
    _fixture_proc
    fw_endpoints_refresh >/dev/null 2>&1
    # The CLI reconnects to a different server: same owned inode, new peer.
    _net_line 0 0100007F:1F90 2C6433C6:01BB 01 4242 >"$WORK/proc/net/tcp"
    local saved_ttl="$_FW_ENDPOINTS_TTL"
    _FW_ENDPOINTS_TTL=1
    fw_endpoints_refresh >/dev/null 2>&1
    sleep 2
    fw_endpoints_refresh >/dev/null 2>&1
    _FW_ENDPOINTS_TTL="$saved_ttl"
    if printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -qx "tcp ipv4 198.51.100.44 443" && \
       ! printf '%s\n' "$FW_ENDPOINT_CONTEXT" | grep -q '8\.8\.8\.8'; then
        _ok "a changed CLI peer replaces the stale endpoint generation"
    else
        _bad "a changed CLI peer replaces the stale endpoint generation"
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
    echo "firewall_endpoints: ${PASS} passed, ${FAIL} failed"
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

test_hex_decodes_ipv4
test_hex_decodes_ipv6
test_normalizes_mapped_ipv4
test_discovers_cli_tcp_endpoint
test_discovers_cli_ipv6_endpoint
test_discovers_cli_udp_endpoint
test_ignores_loopback_peers
test_discovers_mapped_ipv4_on_v6_tables
test_both_collectors_agree_on_mapped_ipv4
test_ignores_sibling_netns_peers
test_ignores_listen_sockets
test_discovery_without_cli_is_empty_success
test_kernel_discovery_scopes_exact_gateway_cgroup
test_discovery_fails_without_proc
test_explicit_bare_address_follows_protocol
test_explicit_tuple_grammar
test_explicit_rejects_loopback
test_explicit_rejects_bad_protocol
test_explicit_rejects_bad_address
test_refresh_persists_private_state
test_refresh_sets_canonical_context
test_load_works_in_independent_shell
test_refresh_keeps_recent_unobserved_union
test_refresh_prunes_stale_entries
test_effective_unions_persisted_and_explicit
test_load_ignores_corrupt_state_lines
test_refresh_switches_endpoint_generation

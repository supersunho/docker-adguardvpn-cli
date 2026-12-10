#!/bin/bash
#
# AdGuard VPN -- Preventive firewall mode policies and kernel gate.
#
# Turns a runtime context (mode, interfaces, verified endpoints) into a
# validated policy batch and installs it through firewall_apply.sh.
#
# Default state is disabled: nothing here runs unless
# ADGUARD_PREVENTIVE_FIREWALL=true, so the existing reactive kill-switch
# behavior is preserved bit-for-bit.
#
# With the host cgroup namespace, scope trusted traffic to the gateway's
# cgroup at its actual depth. Sibling workloads have separate cgroups even
# when they share the gateway's network namespace.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/firewall_mode.sh
#   fw_mode_refresh SOCKS            # observe endpoints, install correct mode
#   fw_mode_install TUN tun0 eth0 lo
#   fw_mode_context_current          # stable context fragment for the core

FW_MODE_TUN="${FW_MODE_TUN:-TUN}"
FW_MODE_SOCKS="${FW_MODE_SOCKS:-SOCKS}"
FW_MODE_TABLE="${FW_MODE_TABLE:-adguardvpn_fw}"
FW_MODE_CHAIN="${FW_MODE_CHAIN:-output}"
FW_MODE_CGROUP_LEVEL="${FW_MODE_CGROUP_LEVEL:-0}"
FW_MODE_CGROUP_PATH="${FW_MODE_CGROUP_PATH:-.}"
FW_MODE_DNS_PORT="${FW_MODE_DNS_PORT:-1053}"
FW_MODE_LAN_ALLOW="${FW_MODE_LAN_ALLOW:-}"

# fw_mode_enabled — true only when the feature is explicitly on.
fw_mode_enabled() {
    [ "${ADGUARD_PREVENTIVE_FIREWALL:-false}" = "true" ]
}

# fw_mode_normalize <mode> — canonical upper-case mode name.
fw_mode_normalize() {
    printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]'
}

# fw_mode_is_tun <mode> / fw_mode_is_socks <mode>
fw_mode_is_tun() { [ "$(fw_mode_normalize "$1")" = "$FW_MODE_TUN" ]; }
fw_mode_is_socks() { [ "$(fw_mode_normalize "$1")" = "$FW_MODE_SOCKS" ]; }

# _fw_mode_log — route through log() when available.
_fw_mode_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

_fw_mode_resolve_cgroup() {
    fw_mode_enabled || return 0

    local path levels
    path=$(fw_lifecycle_cgroup) || return 1
    if [[ ! $path =~ ^(/[A-Za-z0-9_.@-]+)+$ || $path =~ /\.{1,2}(/|$) ]]; then
        _fw_mode_log ERROR "preventive firewall requires a non-root gateway cgroup in the host cgroup namespace (cgroup: host)"
        return 1
    fi
    levels=${path//[^\/]/}
    FW_MODE_CGROUP_LEVEL=${#levels}
    FW_MODE_CGROUP_PATH=${path#/}
}

# fw_mode_require_kernel — Gate 0.  A kernel without nft socket support cannot
# enforce cgroup identity, so the feature refuses instead of falling back to
# UID or destination-only rules.
fw_mode_require_kernel() {
    _fw_mode_resolve_cgroup || return 1
    fw_apply_preflight >/dev/null 2>&1 && return 0
    _fw_mode_log ERROR "preventive firewall unavailable: kernel lacks nft socket cgroup support"
    return 1
}

# fw_mode_context <mode> <tunnel_iface> <control_iface> <loopback_iface>
# Prints a shell-sourceable context block.
fw_mode_context() {
    local mode tunnel control loopback
    mode="$(fw_mode_normalize "$1")"
    tunnel="${2:-}"
    control="${3:-eth0}"
    loopback="${4:-lo}"

    printf 'FW_CTX_MODE=%q\n' "$mode"
    printf 'FW_CTX_TUNNEL=%q\n' "$tunnel"
    printf 'FW_CTX_CONTROL=%q\n' "$control"
    printf 'FW_CTX_LOOPBACK=%q\n' "$loopback"
    printf 'FW_CTX_TABLE=%q\n' "$FW_MODE_TABLE"
    printf 'FW_CTX_CHAIN=%q\n' "$FW_MODE_CHAIN"
}

# fw_mode_tunnel_iface — detect a live tun interface, or empty.
fw_mode_tunnel_iface() {
    local iface
    for iface in $(ip -o link show type tun 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1); do
        case "$iface" in
            tun*) printf '%s' "$iface"; return 0 ;;
        esac
    done
    return 1
}

# fw_mode_control_iface — the default-route interface, or eth0.
fw_mode_control_iface() {
    local iface
    iface=$(ip route show default 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
    printf '%s' "${iface:-eth0}"
}

# _fw_mode_ifindex <iface> — kernel interface index, or empty off-Linux.
_fw_mode_ifindex() {
    local iface="$1"
    [ -n "$iface" ] || { printf ''; return 0; }
    if [ -r "/sys/class/net/$iface/ifindex" ]; then
        cat "/sys/class/net/$iface/ifindex" 2>/dev/null || printf ''
        return 0
    fi
    if command -v ip >/dev/null 2>&1; then
        ip -o link show dev "$iface" 2>/dev/null | awk -F': ' 'NR==1 {print $1}' || true
    fi
    printf ''
}

# ---------------------------------------------------------------------------
# Endpoint context
# ---------------------------------------------------------------------------

# fw_mode_endpoints — verified endpoint tuples for a protected mode.
# The persisted context is always reloaded first so an independent shell does
# not depend on another process's arrays.  Explicit ADGUARD_FIREWALL_ENDPOINTS
# entries are unioned on top.
fw_mode_endpoints() {
    declare -F fw_endpoints_effective >/dev/null 2>&1 || {
        _fw_mode_log ERROR "endpoint library not loaded; cannot verify control endpoints"
        return 1
    }
    fw_endpoints_load >/dev/null 2>&1 || true
    fw_endpoints_effective
}

# _fw_mode_state_file — private mode snapshot used by independent shells
# (init/PID1, healthcheck).  Same directory as the endpoint context.
fw_mode_state_file() {
    if [ -n "${FW_MODE_STATE_FILE:-}" ]; then
        printf '%s' "$FW_MODE_STATE_FILE"
        return 0
    fi
    printf '%s/mode.state' \
        "${FW_ENDPOINTS_STATE_DIR:-${FW_APPLY_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/home/appuser}/.local/state}/adguardvpn-cli/firewall}}"
}

# _fw_mode_state_value <key> — read one persisted mode field, or empty.
_fw_mode_state_value() {
    local file
    file=$(fw_mode_state_file)
    [ -r "$file" ] || return 0
    sed -n "s/^$1=//p" "$file" 2>/dev/null | head -1
}

# fw_mode_persist_context <mode> <tunnel> <control> <loopback> — atomically
# publish the mode snapshot after a verified install.  Contains no secrets.
fw_mode_persist_context() {
    local mode="$1" tunnel="${2:-}" control="${3:-}" loopback="${4:-}"
    local file dir tmp

    file=$(fw_mode_state_file)
    dir="${file%/*}"
    mkdir -p "$dir" 2>/dev/null || {
        _fw_mode_log ERROR "cannot create firewall mode state directory $dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${file}.tmp.$$"
    rm -f "$tmp" 2>/dev/null || true
    (umask 077; : >"$tmp") || return 1
    {
        printf 'FW_MODE_STATE_MODE=%s\n' "$mode"
        printf 'FW_MODE_STATE_TUNNEL=%s\n' "$tunnel"
        printf 'FW_MODE_STATE_CONTROL=%s\n' "$control"
        printf 'FW_MODE_STATE_LOOPBACK=%s\n' "$loopback"
        printf 'FW_MODE_STATE_SELECTOR=level%s/%s\n' "$FW_MODE_CGROUP_LEVEL" "$FW_MODE_CGROUP_PATH"
        printf 'FW_MODE_STATE_DNS_PORT=%s\n' "$FW_MODE_DNS_PORT"
    } >"$tmp" || {
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    chmod 600 "$tmp" 2>/dev/null || {
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    mv -f "$tmp" "$file" || {
        rm -f "$tmp" 2>/dev/null || true
        _fw_mode_log ERROR "cannot publish firewall mode state $file"
        return 1
    }
    return 0
}

# fw_mode_context_current [mode] — stable textual context for the core
# snapshot.  Contains mode, selector, interface names with ifindexes and the
# canonical endpoint context.  No credentials or secrets.  Independent shells
# derive the same mode from private state, not from another process's globals.
fw_mode_context_current() (
    _fw_mode_resolve_cgroup || return 1
    local mode tunnel control loopback endpoints persisted
    if [ -n "${1:-}" ]; then
        mode="$(fw_mode_normalize "$1")"
    elif [ -n "${FW_MODE_ACTIVE_MODE:-}" ]; then
        mode="$(fw_mode_normalize "$FW_MODE_ACTIVE_MODE")"
    else
        persisted="$(_fw_mode_state_value FW_MODE_STATE_MODE)"
        mode="$(fw_mode_normalize "$persisted")"
    fi
    [ -n "$mode" ] || mode="UNKNOWN"

    fw_endpoints_load >/dev/null 2>&1 || true
    if declare -F fw_endpoints_effective >/dev/null 2>&1; then
        endpoints=$(fw_endpoints_effective 2>/dev/null) || endpoints="${FW_ENDPOINT_CONTEXT:-}"
    else
        endpoints="${FW_ENDPOINT_CONTEXT:-}"
    fi

    tunnel="${FW_MODE_CONTEXT_TUNNEL:-$(fw_mode_tunnel_iface 2>/dev/null || true)}"
    [ -n "$tunnel" ] || tunnel="$(_fw_mode_state_value FW_MODE_STATE_TUNNEL)"
    control="${FW_MODE_CONTEXT_CONTROL:-$(fw_mode_control_iface)}"
    [ -n "$control" ] || control="$(_fw_mode_state_value FW_MODE_STATE_CONTROL)"
    loopback="${FW_MODE_CONTEXT_LOOPBACK:-lo}"

    printf 'FW_MODE_CONTEXT_MODE=%s\n' "$mode"
    printf 'FW_MODE_CONTEXT_SELECTOR=level%s/%s\n' \
        "$FW_MODE_CGROUP_LEVEL" "$FW_MODE_CGROUP_PATH"
    printf 'FW_MODE_CONTEXT_IFACE_TUNNEL=%s/%s\n' \
        "$tunnel" "$(_fw_mode_ifindex "$tunnel")"
    printf 'FW_MODE_CONTEXT_IFACE_CONTROL=%s/%s\n' \
        "$control" "$(_fw_mode_ifindex "$control")"
    printf 'FW_MODE_CONTEXT_IFACE_LOOPBACK=%s/%s\n' \
        "$loopback" "$(_fw_mode_ifindex "$loopback")"
    printf 'FW_MODE_CONTEXT_ENDPOINTS=%s\n' "$(printf '%s' "$endpoints" | tr '\n' ';')"
)

# ---------------------------------------------------------------------------
# Policy fragments
# ---------------------------------------------------------------------------

# _fw_mode_nd_rule <stage> — scoped kernel IPv6 neighbor discovery and packet
# too big.  Scoped to the control interface and the ND/PTB types; the kernel
# service identity carries no cgroup predicate because kernel-generated ND has
# no userspace socket to match.
_fw_mode_nd_rule() {
    printf 'id=nd6 class=icmpv6-nd proto=icmpv6 family=ipv6 dst=any ports=any iface=control identity=service stage=%s guard=service-scope conntrack=none icmp_types=2,133,134,135,136' "$1"
}

# _fw_mode_trusted_loopback_rules <stage> — the gateway cgroup may use the
# loopback namespace freely: daemon IPC, DNS proxy listener traffic and, most
# importantly, local delivery of reverse-NATed DNS replies addressed to the
# container's own address.  Only local routes use the loopback interface, and
# sibling workloads never match this cgroup predicate.
_fw_mode_trusted_loopback_rules() {
    local stage="$1"
    printf '%s\n' \
        "id=lo-ctl-tcp-v4 class=loopback-service proto=tcp family=ipv4 dst=any ports=any iface=loopback identity=control-cgroup stage=$stage guard=service-scope conntrack=none" \
        "id=lo-ctl-udp-v4 class=loopback-service proto=udp family=ipv4 dst=any ports=any iface=loopback identity=control-cgroup stage=$stage guard=service-scope conntrack=none" \
        "id=lo-ctl-tcp-v6 class=loopback-service proto=tcp family=ipv6 dst=any ports=any iface=loopback identity=control-cgroup stage=$stage guard=service-scope conntrack=none" \
        "id=lo-ctl-udp-v6 class=loopback-service proto=udp family=ipv6 dst=any ports=any iface=loopback identity=control-cgroup stage=$stage guard=service-scope conntrack=none"
}

# _fw_mode_dns_proxy_rules — sibling clients may reach the local DNS proxy on
# loopback :1053 (TCP and UDP, both families).  This is the only DNS endpoint
# an untrusted sibling can reach; the redirect below rewrites dport 53 here.
_fw_mode_dns_proxy_rules() {
    local port="$FW_MODE_DNS_PORT"
    printf '%s\n' \
        "id=dns-local-udp-v4 class=loopback-service proto=udp family=ipv4 dst=127.0.0.1 ports=$port iface=loopback identity=workload stage=PROTECTED guard=service-scope conntrack=none" \
        "id=dns-local-tcp-v4 class=loopback-service proto=tcp family=ipv4 dst=127.0.0.1 ports=$port iface=loopback identity=workload stage=PROTECTED guard=service-scope conntrack=none" \
        "id=dns-local-udp-v6 class=loopback-service proto=udp family=ipv6 dst=::1 ports=$port iface=loopback identity=workload stage=PROTECTED guard=service-scope conntrack=none" \
        "id=dns-local-tcp-v6 class=loopback-service proto=tcp family=ipv6 dst=::1 ports=$port iface=loopback identity=workload stage=PROTECTED guard=service-scope conntrack=none"
}

# _fw_mode_dns_redirect_rules — NAT output redirect for untrusted sibling DNS
# before Docker's embedded resolver can forward it.  Rendered into a dedicated
# nat chain at priority -110 with a trusted-cgroup return.
_fw_mode_dns_redirect_rules() {
    printf '%s\n' \
        "id=dns-redirect-udp-v4 class=dns-redirect proto=udp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none" \
        "id=dns-redirect-tcp-v4 class=dns-redirect proto=tcp family=ipv4 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none" \
        "id=dns-redirect-udp-v6 class=dns-redirect proto=udp family=ipv6 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none" \
        "id=dns-redirect-tcp-v6 class=dns-redirect proto=tcp family=ipv6 dst=any ports=53 iface=loopback identity=workload stage=PROTECTED guard=dns-redirect-local conntrack=none"
}

# _fw_mode_bootstrap_rules — bounded pre-connect baseline: the trusted gateway
# cgroup may reach the network over TCP and UDP while OAuth/config/connect run.
# Sibling workloads get nothing, so the bias stays fail-closed.
_fw_mode_bootstrap_rules() {
    printf '%s\n' \
        "id=boot-tcp-v4 class=control-bootstrap proto=tcp family=ipv4 dst=any ports=any iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none" \
        "id=boot-udp-v4 class=control-bootstrap proto=udp family=ipv4 dst=any ports=any iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none" \
        "id=boot-tcp-v6 class=control-bootstrap proto=tcp family=ipv6 dst=any ports=any iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none" \
        "id=boot-udp-v6 class=control-bootstrap proto=udp family=ipv6 dst=any ports=any iface=control identity=control-cgroup stage=BOOTSTRAP guard=control-identity conntrack=none"
}

# _fw_mode_tunnel_rules — complete tunnel data plane: TCP and UDP for both
# families plus scoped ICMP error/echo types.  Family is explicit so an inet
# rule cannot silently cover the other family.
_fw_mode_tunnel_rules() {
    printf '%s\n' \
        "id=tun-tcp-v4 class=tunnel-data proto=tcp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none" \
        "id=tun-udp-v4 class=tunnel-data proto=udp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none" \
        "id=tun-tcp-v6 class=tunnel-data proto=tcp family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none" \
        "id=tun-udp-v6 class=tunnel-data proto=udp family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none" \
        "id=tun-icmp-v4 class=tunnel-data proto=icmp family=ipv4 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none icmp_types=0,3,8,11" \
        "id=tun-icmp6-v6 class=tunnel-data proto=icmpv6 family=ipv6 dst=any ports=any iface=tunnel identity=workload stage=PROTECTED guard=tunnel-verified conntrack=none icmp_types=1,2"
}

# _fw_mode_socks_listener_rule — configured loopback SOCKS listener.  The
# configured host must be loopback; the semantic gate refuses anything else.
_fw_mode_socks_listener_rule() {
    local host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
    local port="${ADGUARD_SOCKS5_PORT:-1080}"
    local family="ipv4"
    case "$host" in
        *:*) family="ipv6" ;;
    esac
    printf 'id=socks-listener class=socks-listener proto=tcp family=%s dst=%s ports=%s iface=loopback identity=proxy-listener stage=PROTECTED guard=listener-verified conntrack=none' \
        "$family" "$host" "$port"
}

# _fw_mode_dns_bind_token <addr> — canonical name of one of the two loopback
# addresses the managed DNS listener binds (127.0.0.1 and ::1), or empty for
# any other address.  A different loopback address (127.0.0.2) is a distinct
# bind and cannot collide with the resolver, so it is not normalized.
_fw_mode_dns_bind_token() {
    local addr="${1:-}" canonical IFS=$' \t\n'
    local -a words=()
    case "$addr" in
        ::[fF][fF][fF][fF]:127.0.0.1|0:0:0:0:0:[fF][fF][fF][fF]:127.0.0.1)
            addr="${addr##*:}"
            ;;
    esac
    case "$addr" in
        *:*)
            read -r -a words <<<"$(_fw_policy_v6_to_words "$addr")" || return 1
            [ "${#words[@]}" -eq 8 ] || return 1
            [ "${words[0]}${words[1]}${words[2]}${words[3]}${words[4]}${words[5]}${words[6]}${words[7]}" = \
                "00000000000000000000000000000001" ] || return 1
            printf '::1'
            ;;
        *)
            canonical=$(_fw_policy_v4_to_int "$addr") || return 1
            [ "$canonical" = "$(( 127 << 24 | 1 ))" ] || return 1
            printf '127.0.0.1'
            ;;
    esac
}

# fw_mode_check_listener_ports <mode> — refuse a SOCKS5 listener that would
# contend with the managed loopback DNS listener for the same address:port.
# The DNS proxy binds 127.0.0.1:1053 and [::1]:1053 (TCP and UDP) in every
# protected mode; the SOCKS listener binds
# ADGUARD_SOCKS5_HOST:ADGUARD_SOCKS5_PORT in SOCKS mode.  A shared
# address:port makes activation fail later at bind time with an unrelated
# error, so the conflict is refused here, once, before any policy is built.
# TUN mode runs no SOCKS listener, so the configured port is inert there.
fw_mode_check_listener_ports() {
    local mode="$1" host port bind dns_port conflict_port=""
    [ "$(fw_mode_normalize "$mode")" = "$FW_MODE_SOCKS" ] || return 0
    port="${ADGUARD_SOCKS5_PORT:-1080}"
    # The config schema accepts a zero-padded port ("01053"), which still binds
    # port 1053, so the comparison is made on the canonical decimal spelling.
    case "$port" in
        ''|*[!0-9]*) return 0 ;;
    esac
    port="${port#"${port%%[!0]*}"}"
    [ -n "$port" ] || return 0
    # The managed listener binds FW_DNS_PORT (firewall_dns.sh) and the policy is
    # rendered from FW_MODE_DNS_PORT; both are the same 1053 by default.  A
    # SOCKS port matching either one still contends for the address:port, so
    # the judgement is centralised here instead of drifting with one knob.
    for dns_port in "$FW_MODE_DNS_PORT" "${FW_DNS_PORT:-$FW_MODE_DNS_PORT}"; do
        dns_port="${dns_port#"${dns_port%%[!0]*}"}"
        [ "$dns_port" = "$port" ] || continue
        conflict_port="$dns_port"
        break
    done
    [ -n "$conflict_port" ] || return 0
    host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
    bind=$(_fw_mode_dns_bind_token "$host") || return 0
    case "$bind" in
        *:*) bind="[${bind}]" ;;
    esac
    _fw_mode_log ERROR "ADGUARD_SOCKS5_PORT=$port conflicts with the managed DNS listener on ${bind}:${conflict_port} (tcp and udp); choose a different SOCKS5 port"
    return 1
}

# _fw_mode_endpoint_rules <tuples> — one exact transport rule per verified
# tuple.  Endpoint identity is the trusted cgroup; the destination alone is
# never the boundary.
_fw_mode_endpoint_rules() {
    local tuples="$1" proto family addr port idx=0
    [ -n "$tuples" ] || return 0
    while read -r proto family addr port; do
        [ -n "$port" ] || continue
        idx=$((idx + 1))
        printf 'id=ep-%02d class=vpn-transport proto=%s family=%s dst=%s ports=%s iface=control identity=control-cgroup stage=PROTECTED guard=endpoint-generation-match conntrack=none\n' \
            "$idx" "$proto" "$family" "$addr" "$port"
    done <<<"$tuples"
}

# _fw_mode_lan_cidrs — user-authored LAN exceptions only.  The file is never
# created automatically; absent or empty means no LAN exception at all.
# Each non-empty, non-comment line must be a validated RFC1918/ULA CIDR.
_fw_mode_lan_cidrs() {
    local file="${FW_MODE_LAN_ALLOW:-${HOME:-}/.local/share/adguardvpn-cli/firewall-lan.allow}"
    local line v4="" v6=""

    [ -n "$file" ] || return 0
    [ -e "$file" ] || return 0
    [ -f "$file" ] && [ -r "$file" ] || {
        _fw_mode_log ERROR "LAN allow file is not a readable regular file: $file"
        return 1
    }

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue
        case "$line" in
            \#*) continue ;;
        esac
        if ! _fw_policy_parse_cidr "$line" || ! _fw_policy_is_lan_cidr "$line"; then
            _fw_mode_log ERROR "LAN allow entry is not an RFC1918/ULA CIDR: $line"
            return 1
        fi
        case "$_FW_CIDR_FAMILY" in
            ipv4) v4="${v4:+$v4,}$line" ;;
            ipv6) v6="${v6:+$v6,}$line" ;;
        esac
    done <"$file"

    [ -n "$v4" ] && printf 'ipv4 %s\n' "$v4"
    [ -n "$v6" ] && printf 'ipv6 %s\n' "$v6"
    return 0
}

# _fw_mode_lan_rules — explicit, approved LAN exceptions from the user file.
_fw_mode_lan_rules() {
    local cidrs family list
    cidrs=$(_fw_mode_lan_cidrs) || return 1
    [ -n "$cidrs" ] || return 0
    while read -r family list; do
        [ -n "$list" ] || continue
        printf 'id=lan-tcp-%s class=lan proto=tcp family=%s dst=%s ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true\n' \
            "$family" "$family" "$list"
        printf 'id=lan-udp-%s class=lan proto=udp family=%s dst=%s ports=any iface=control identity=workload stage=PROTECTED guard=config-approved conntrack=none approved=true\n' \
            "$family" "$family" "$list"
    done <<<"$cidrs"
}

# ---------------------------------------------------------------------------
# Build / install
# ---------------------------------------------------------------------------

# fw_mode_build <mode> <tunnel_iface> <control_iface> <loopback_iface>
# Print a validated policy batch for the mode.  Returns non-zero with a
# recorded reason when the context cannot produce a safe policy.
fw_mode_build() {
    local mode tunnel control loopback stage batch="" endpoints=""
    mode="$(fw_mode_normalize "${1:-}")"
    tunnel="${2:-}"
    control="${3:-eth0}"
    loopback="${4:-lo}"

    case "$mode" in
        BOOTSTRAP) stage="BOOTSTRAP" ;;
        TUN|SOCKS) stage="PROTECTED" ;;
        *)
            _fw_mode_log ERROR "unsupported firewall mode: $mode"
            return 1
            ;;
    esac

    # One place decides whether the configured listeners can coexist at all,
    # before a policy is generated or any nft state is touched.
    fw_mode_check_listener_ports "$mode" || return 1

    batch="$(_fw_mode_nd_rule "$stage")"
    batch+=$'\n'"$(_fw_mode_trusted_loopback_rules "$stage")"

    if [ "$mode" = "BOOTSTRAP" ]; then
        batch+=$'\n'"$(_fw_mode_bootstrap_rules)"
    else
        local tunnel_rules lan_rules endpoint_rules
        batch+=$'\n'"$(_fw_mode_dns_proxy_rules)"
        batch+=$'\n'"$(_fw_mode_dns_redirect_rules)"

        if fw_mode_is_tun "$mode"; then
            [ -n "$tunnel" ] || {
                _fw_mode_log ERROR "TUN mode requires a verified tunnel interface"
                return 1
            }
            tunnel_rules=$(_fw_mode_tunnel_rules)
            batch+=$'\n'"$tunnel_rules"
        else
            batch+=$'\n'"$(_fw_mode_socks_listener_rule)"
        fi

        endpoints=$(fw_mode_endpoints) || return 1
        [ -n "$endpoints" ] || {
            _fw_mode_log ERROR "no verified VPN endpoint context; refusing to grant transport without a trusted attribution"
            return 1
        }
        endpoint_rules=$(_fw_mode_endpoint_rules "$endpoints")
        [ -n "$endpoint_rules" ] || {
            _fw_mode_log ERROR "verified endpoint context produced no transport rules"
            return 1
        }
        batch+=$'\n'"$endpoint_rules"

        lan_rules=$(_fw_mode_lan_rules) || return 1
        [ -n "$lan_rules" ] && batch+=$'\n'"$lan_rules"
    fi

    fw_policy_reset_errors
    fw_policy_validate_batch "$batch" || {
        _fw_mode_log ERROR "mode policy rejected: $(fw_policy_errors | tr '\n' ';')"
        return 1
    }
    printf '%s\n' "$batch"
}

# fw_mode_install <mode> <tunnel_iface> <control_iface> <loopback_iface>
# Build, apply and verify one generation.  Returns non-zero on any failure;
# the previous generation stays intact.  FW_MODE_ACTIVE_MODE and the actual
# interface mapping are set before the core apply so the core context snapshot
# and the rendered predicates describe the same generation.
fw_mode_install() {
    local mode tunnel control loopback batch
    mode="$(fw_mode_normalize "${1:-}")"
    tunnel="${2:-}"
    control="${3:-eth0}"
    loopback="${4:-lo}"

    fw_mode_require_kernel || return 1

    # Independent shells (init/PID1, healthcheck) derive the same context from
    # private state; a failure here is reported by the build when protected.
    fw_endpoints_load >/dev/null 2>&1 || true

    batch=$(fw_mode_build "$mode" "$tunnel" "$control" "$loopback") || return 1

    FW_MODE_ACTIVE_MODE="$mode"
    FW_POLICY_CGROUP_LEVEL="$FW_MODE_CGROUP_LEVEL"
    FW_POLICY_CGROUP_PATH="$FW_MODE_CGROUP_PATH"
    FW_POLICY_DNS_PORT="$FW_MODE_DNS_PORT"
    fw_policy_iface_map "$tunnel" "$loopback" "$control"

    fw_apply_install "$batch" "$FW_MODE_TABLE" "$FW_MODE_CHAIN" || return 1
    fw_apply_verify "$FW_MODE_TABLE" || {
        _fw_mode_log ERROR "mode policy failed runtime verification"
        return 1
    }

    # Publish the verified mode snapshot only after the core promoted the
    # generation.  A failure here must not be ignored: independent shells would
    # otherwise derive a different context and strict admission would drift.
    fw_mode_persist_context "$mode" "$tunnel" "$control" "$loopback" || {
        _fw_mode_log ERROR "could not publish the verified mode context"
        return 1
    }
    return 0
}

# fw_mode_refresh <mode> — observe verified endpoints, then reinstall the
# correct mode with a fresh endpoint generation.  This is the runtime entry
# point after connect and after a successful reconnect.
fw_mode_refresh() {
    local mode tunnel control loopback="lo"
    mode="$(fw_mode_normalize "${1:-}")"

    case "$mode" in
        BOOTSTRAP|TUN|SOCKS) ;;
        *)
            _fw_mode_log ERROR "unsupported firewall mode: $mode"
            return 1
            ;;
    esac

    if ! fw_endpoints_refresh; then
        if [ "$mode" = "BOOTSTRAP" ]; then
            _fw_mode_log WARN "endpoint observation unavailable during bootstrap (no allowlist needed)"
        else
            _fw_mode_log ERROR "endpoint observation failed; refusing to install ${mode} without a verified context"
            return 1
        fi
    fi

    control="$(fw_mode_control_iface)"
    if fw_mode_is_tun "$mode"; then
        tunnel="$(fw_mode_tunnel_iface || true)"
    else
        tunnel=""
    fi

    fw_mode_install "$mode" "$tunnel" "$control" "$loopback"
}

# fw_mode_rollback — restore the last verified safe generation.  A fresh shell
# (healthcheck recovery) has no render-time interface map; rebuild it from the
# persisted verified mode snapshot so the rollback render is identical to the
# generation the core promoted.
fw_mode_rollback() {
    _fw_mode_resolve_cgroup || return 1
    if [ -z "${FW_POLICY_IFACE[control]:-}" ]; then
        local tunnel control loopback
        fw_endpoints_load >/dev/null 2>&1 || true
        tunnel="$(_fw_mode_state_value FW_MODE_STATE_TUNNEL)"
        control="$(_fw_mode_state_value FW_MODE_STATE_CONTROL)"
        loopback="$(_fw_mode_state_value FW_MODE_STATE_LOOPBACK)"
        [ -n "$control" ] || control="$(fw_mode_control_iface)"
        [ -n "$loopback" ] || loopback="lo"
        fw_policy_iface_map "$tunnel" "$loopback" "$control"
    fi
    FW_POLICY_CGROUP_LEVEL="$FW_MODE_CGROUP_LEVEL"
    FW_POLICY_CGROUP_PATH="$FW_MODE_CGROUP_PATH"
    FW_POLICY_DNS_PORT="$FW_MODE_DNS_PORT"
    fw_apply_rollback "$FW_MODE_TABLE" "$FW_MODE_CHAIN"
}

# fw_mode_remove — teardown only.  Creates a measured leak window; never used
# as a recovery path.
fw_mode_remove() {
    fw_apply_remove "$FW_MODE_TABLE"
}

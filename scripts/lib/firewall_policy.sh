#!/bin/bash
#
# AdGuard VPN -- Preventive firewall policy core (pure, no side effects)
#
# Implements the Firewall Core contract:
#   - closed policy model (allow list + explicit default drop)
#   - syntax gate (structural validation of one allow rule)
#   - semantic gate (forbidden rule classes, counter-independent)
#   - counter-independent canonical form and policy hash
#   - batch rendering for `nft -f -`
#
# This file performs no I/O beyond stdout.  It never calls nft(8).
# Kernel application lives in firewall_apply.sh.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/firewall_policy.sh
#   fw_policy_validate_batch "$batch"   # syntax+semantic, prints errors

# ---------------------------------------------------------------------------
# Model
# ---------------------------------------------------------------------------
#
# A policy is a newline separated list of allow rules.  Each rule is a set of
# `key=value` fields separated by spaces:
#
#   id=<slug>            required, ^[a-z][a-z0-9._-]{0,63}$
#   class=<class>        required, see FW_CLASS_*
#   proto=<proto>        required, tcp|udp|icmp|icmpv6
#   family=<family>      required, ipv4|ipv6
#   dst=any              required, any | comma separated exact addresses
#   ports=any            required for tcp/udp, any | comma separated ports
#   iface=<role>         required, tunnel|loopback|control
#   identity=<id>        required, workload|control-cgroup|proxy-listener|service
#   stage=<stage>        required, BOOTSTRAP|PROTECTED
#   guard=<guard>        required, see FW_GUARD_*
#   conntrack=<mode>     required, none|established-related-scoped
#   icmp_types=<list>    required for icmp/icmpv6, comma separated integers
#   approved=true        required for class=lan
#
# Additional classes:
#   dns-redirect   untrusted sibling DNS (dport 53) is rewritten to the local
#                  loopback proxy; rendered into a NAT output base chain at
#                  priority -110, before Docker's embedded-resolver DNAT.
#   icmpv6-nd      scoped kernel IPv6 neighbor discovery / packet-too-big on
#                  the control interface (types 2,133,134,135,136 only).
#
# The order of rules is semantically significant (first match wins) and is
# preserved by the canonical form and the policy hash.  dns-redirect rules are
# compiled into the NAT chain; every other class compiles into the filter
# chain.

FW_CLASS_TUNNEL_DATA="tunnel-data"
FW_CLASS_VPN_TRANSPORT="vpn-transport"
FW_CLASS_CONTROL_BOOTSTRAP="control-bootstrap"
FW_CLASS_DNS="dns"
FW_CLASS_DNS_REDIRECT="dns-redirect"
FW_CLASS_ICMPV6_ND="icmpv6-nd"
FW_CLASS_SOCKS_LISTENER="socks-listener"
FW_CLASS_LOOPBACK_SERVICE="loopback-service"
FW_CLASS_LAN="lan"
FW_CLASS_INBOUND_RESPONSE="inbound-response"

FW_GUARD_TUNNEL_VERIFIED="tunnel-verified"
FW_GUARD_ENDPOINT_GENERATION="endpoint-generation-match"
FW_GUARD_CONTROL_IDENTITY="control-identity"
FW_GUARD_DNS_REDIRECT="dns-redirect-local"
FW_GUARD_LISTENER_VERIFIED="listener-verified"
FW_GUARD_SERVICE_SCOPE="service-scope"
FW_GUARD_CONFIG_APPROVED="config-approved"
FW_GUARD_FLOW_SCOPED="flow-scoped"

# class=dns-redirect rules are rendered into a dedicated NAT output base chain
# in the same owned inet table.  They rewrite untrusted sibling DNS (dport 53)
# to the loopback DNS proxy before Docker's embedded-resolver DNAT (output NAT
# priority -100) can forward it outside the protection boundary.  The NAT
# chain opens with a trusted-cgroup `return`, so gateway traffic never
# recurses back into its own resolver.
FW_POLICY_DNS_NAT_CHAIN="${FW_POLICY_DNS_NAT_CHAIN:-dns_redirect}"
FW_POLICY_DNS_NAT_PRIORITY="${FW_POLICY_DNS_NAT_PRIORITY:--110}"
FW_POLICY_DNS_PORT="${FW_POLICY_DNS_PORT:-1053}"

_FW_POLICY_ERRORS=()

# fw_policy_reset_errors — clear the accumulated error list.
fw_policy_reset_errors() {
    _FW_POLICY_ERRORS=()
}

# fw_policy_error <code> <rule> <detail> — record one rejection.
fw_policy_error() {
    _FW_POLICY_ERRORS+=("$1|$2|$3")
}

# fw_policy_errors — print recorded errors, one per line.
fw_policy_errors() {
    local err
    for err in ${_FW_POLICY_ERRORS[@]+"${_FW_POLICY_ERRORS[@]}"}; do
        printf '%s\n' "$err"
    done
}

# fw_policy_error_count — number of recorded errors.
fw_policy_error_count() {
    printf '%s' "${#_FW_POLICY_ERRORS[@]}"
}

# ---------------------------------------------------------------------------
# Field helpers
# ---------------------------------------------------------------------------

# _fw_policy_field <rule> <key> [destination] — optionally write to a caller
# variable.  The rule is split by the shell, never glob-expanded: a field value
# is data even when it contains '*' or '?', so the fields a caller reads are the
# fields that were actually written, independent of the working directory.
_fw_policy_field() {
    local rule="$1" key="$2" field_destination="${3:-}" token IFS=$' \t\n'
    local -a tokens=()
    read -r -a tokens <<<"$rule" || true
    if [ -n "$field_destination" ]; then
        printf -v "$field_destination" '%s' ''
    fi
    for token in "${tokens[@]}"; do
        case "$token" in
            "$key"=*)
                if [ -n "$field_destination" ]; then
                    printf -v "$field_destination" '%s' "${token#*=}"
                else
                    printf '%s' "${token#*=}"
                fi
                return 0
                ;;
        esac
    done
    return 1
}

_fw_policy_has_field() {
    local rule="$1" key="$2" token IFS=$' \t\n'
    local -a tokens=()
    read -r -a tokens <<<"$rule" || true
    for token in "${tokens[@]}"; do
        case "$token" in
            "$key"=*) return 0 ;;
        esac
    done
    return 1
}

_fw_policy_is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

_fw_policy_is_port() {
    local v="${1:-}"
    _fw_policy_is_uint "$v" || return 1
    [ "$v" -ge 1 ] && [ "$v" -le 65535 ]
}

# _fw_policy_split <csv> — print each element on its own line.  Splitting is
# done with `read -a`, not unquoted expansion, so an element is never treated
# as a glob pattern.
_fw_policy_split() {
    local csv="$1" out IFS=','
    local -a items=()
    read -r -a items <<<"$csv" || true
    for out in "${items[@]}"; do
        printf '%s\n' "$out"
    done
}

# _fw_policy_check_list <id> <key> <csv> — reject an empty list and empty
# elements.  Word splitting drops a trailing empty field, so the shape is
# checked on the raw text too; otherwise "dst=" or "dst=10.0.0.0/8," would
# validate and only fail later as `ip daddr { }` / `{ a, }` at apply time.
_fw_policy_check_list() {
    local id="$1" key="$2" csv="$3"
    [ -n "$csv" ] || {
        fw_policy_error "SYNTAX_LIST" "$id" "empty $key"
        return 1
    }
    case "$csv" in
        ,*|*,|*,,*)
            fw_policy_error "SYNTAX_LIST" "$id" "empty item in $key"
            return 1
            ;;
    esac
    return 0
}

# _fw_policy_csv_to_set <csv> — print the elements as a comma separated nft
# set literal.  Commas are the unambiguous separator accepted by every nft
# version; whitespace-only separation is rejected by some parsers.  Elements
# are split with `read -a`, so a value is never glob-expanded into a path.
_fw_policy_csv_to_set() {
    local csv="$1" item out="" IFS=','
    local -a items=()
    read -r -a items <<<"$csv" || true
    for item in "${items[@]}"; do
        out="${out:+$out, }$item"
    done
    printf '%s' "$out"
}

# _fw_policy_v4_to_int <dotted-quad> — print the 32 bit value, fail on error.
_fw_policy_v4_to_int() {
    local a b c d
    IFS='.' read -r a b c d <<<"$1" || return 1
    local o
    for o in "$a" "$b" "$c" "$d"; do
        _fw_policy_is_uint "$o" || return 1
        [ "$o" -le 255 ] || return 1
    done
    printf '%s' "$(( (a << 24) | (b << 16) | (c << 8) | d ))"
}

# _fw_policy_v6_to_words <addr> — print 8 hex words, fail on error.
_fw_policy_v6_to_words() {
    local addr="$1" head tail
    local -a hf=() tf=() out=()
    local h t i w tok

    case "$addr" in
        *::*)
            head="${addr%%::*}"
            tail="${addr#*::}"
            ;;
        *)
            head="$addr"
            tail=""
            ;;
    esac

    if [ -n "$head" ]; then
        IFS=':' read -r -a hf <<<"$head" || return 1
    fi
    if [ -n "$tail" ]; then
        IFS=':' read -r -a tf <<<"$tail" || return 1
    fi

    local total=$(( ${#hf[@]} + ${#tf[@]} ))
    if [ "$head" = "$addr" ]; then
        # no "::" present: exactly 8 groups required
        [ "$total" -eq 8 ] || return 1
    else
        [ "$total" -le 7 ] || return 1
    fi

    for tok in ${hf[@]+"${hf[@]}"} ${tf[@]+"${tf[@]}"}; do
        case "$tok" in
            ''|*[!0-9a-fA-F]*) return 1 ;;
        esac
        [ "${#tok}" -le 4 ] || return 1
    done

    for h in ${hf[@]+"${hf[@]}"}; do
        out+=("$((16#$h))")
    done
    if [ "$head" != "$addr" ]; then
        local fill=$(( 8 - total ))
        for (( i = 0; i < fill; i++ )); do
            out+=(0)
        done
    fi
    for t in ${tf[@]+"${tf[@]}"}; do
        out+=("$((16#$t))")
    done

    [ "${#out[@]}" -eq 8 ] || return 1
    for w in "${out[@]}"; do
        printf '%04x ' "$w"
    done
}

# _fw_policy_parse_cidr <cidr> — set _FW_CIDR_FAMILY/_FW_CIDR_PREFIX and
# _FW_CIDR_START/_FW_CIDR_END (space separated words).  Returns non-zero when
# the prefix is invalid, /0, or host bits are set.
_fw_policy_parse_cidr() {
    local cidr="$1" addr prefix
    _FW_CIDR_FAMILY=""
    _FW_CIDR_PREFIX=""
    _FW_CIDR_START=""
    _FW_CIDR_END=""

    case "$cidr" in
        */*) addr="${cidr%%/*}"; prefix="${cidr#*/}" ;;
        *) return 1 ;;
    esac
    _fw_policy_is_uint "$prefix" || return 1

    local -a words=()
    local max i w v

    case "$addr" in
        *:*)
            local -a wbuf
            wbuf=()
            read -r -a wbuf <<<"$(_fw_policy_v6_to_words "$addr")" || return 1
            words=("${wbuf[@]}")
            _FW_CIDR_FAMILY="ipv6"
            max=128
            ;;
        *.*)
            v=$(_fw_policy_v4_to_int "$addr") || return 1
            _FW_CIDR_FAMILY="ipv4"
            max=32
            ;;
        *) return 1 ;;
    esac

    [ "$prefix" -ge 1 ] || return 1
    [ "$prefix" -le "$max" ] || return 1

    if [ "$_FW_CIDR_FAMILY" = "ipv4" ]; then
        local bits=$(( 32 - prefix ))
        local mask=$(( 0xFFFFFFFF << bits & 0xFFFFFFFF ))
        [ $(( v & mask )) -eq "$v" ] || return 1
        local start="$v" finish=$(( v | (~mask & 0xFFFFFFFF) ))
        _FW_CIDR_START=$(_fw_policy_v4_to_int "$(printf '%d.%d.%d.%d' \
            $(( (start >> 24) & 255 )) $(( (start >> 16) & 255 )) \
            $(( (start >> 8) & 255 )) $(( start & 255 )))")
        _FW_CIDR_END=$(_fw_policy_v4_to_int "$(printf '%d.%d.%d.%d' \
            $(( (finish >> 24) & 255 )) $(( (finish >> 16) & 255 )) \
            $(( (finish >> 8) & 255 )) $(( finish & 255 )))")
        _FW_CIDR_PREFIX="$prefix"
        return 0
    fi

    # IPv6: zero the host part, then rebuild start/end words.
    local full=0 part=0
    full=$(( prefix / 16 ))
    part=$(( prefix % 16 ))
    local -a sarr=() earr=()
    local i w pmask
    for i in 0 1 2 3 4 5 6 7; do
        w=$(( 16#${words[$i]:-0} ))
        if [ "$i" -lt "$full" ]; then
            sarr[i]=$w
            earr[i]=$w
        elif [ "$i" -eq "$full" ]; then
            if [ "$part" -eq 0 ]; then
                sarr[i]=0
                earr[i]=65535
            else
                pmask=$(( 0xFFFF << (16 - part) & 0xFFFF ))
                [ $(( w & pmask )) -eq "$w" ] || return 1
                sarr[i]=$w
                earr[i]=$(( w | (~pmask & 0xFFFF) ))
            fi
        else
            sarr[i]=0
            earr[i]=65535
        fi
    done
    _FW_CIDR_START="${sarr[*]}"
    _FW_CIDR_END="${earr[*]}"
    _FW_CIDR_PREFIX="$prefix"
    return 0
}

# _fw_policy_is_rfc1918_range <start> <end> — true when both bounds of a CIDR
# are inside the same RFC 1918 block.  Testing the start address alone accepts
# a supernet that reaches public space: 192.168.0.0/13 starts at 192.168.0.0
# but ends at 192.175.255.255.  Each block is one contiguous range, so
# "start >= block start and end <= block end" is exactly "both in the block".
_fw_policy_is_rfc1918_range() {
    local start="$1" end="$2"
    # 10.0.0.0/8
    if [ "$start" -ge "$(( 10 << 24 ))" ] && \
       [ "$end" -le "$(( (10 << 24) | 0xFFFFFF ))" ]; then
        return 0
    fi
    # 172.16.0.0/12
    if [ "$start" -ge "$(( 172 << 24 | 16 << 16 ))" ] && \
       [ "$end" -le "$(( 172 << 24 | 31 << 16 | 0xFFFF ))" ]; then
        return 0
    fi
    # 192.168.0.0/16
    if [ "$start" -ge "$(( 192 << 24 | 168 << 16 ))" ] && \
       [ "$end" -le "$(( 192 << 24 | 168 << 16 | 0xFFFF ))" ]; then
        return 0
    fi
    return 1
}

# _fw_policy_is_ula_range <start-words> <end-words> — fc00::/7 membership for
# both bounds.  ULA is one contiguous block, so the first 7 bits decide it; a
# prefix that starts inside and ends outside (fc00::/6 ends at ffff:...) is not
# ULA even though its first address is.
_fw_policy_is_ula_range() {
    local start="$1" end="$2" sw ew
    sw=$(( ${start%% *} ))
    ew=$(( ${end%% *} ))
    [ $(( sw & 0xfe00 )) -eq $(( 0xfc00 )) ] && \
        [ $(( ew & 0xfe00 )) -eq $(( 0xfc00 )) ]
}

# _fw_policy_is_lan_cidr <cidr> — RFC1918 / ULA only, start and end together.
_fw_policy_is_lan_cidr() {
    local cidr="$1"
    _fw_policy_parse_cidr "$cidr" || return 1
    case "$_FW_CIDR_FAMILY" in
        ipv4)
            # IPv4 start/end are already stored as 32 bit integers.
            _fw_policy_is_rfc1918_range "$_FW_CIDR_START" "$_FW_CIDR_END"
            return
            ;;
        ipv6)
            _fw_policy_is_ula_range "$_FW_CIDR_START" "$_FW_CIDR_END"
            return
            ;;
    esac
    return 1
}

# _fw_policy_is_loopback <addr> — 127/8 or ::1.
_fw_policy_is_loopback() {
    local addr="$1"
    case "$addr" in
        *.*)
            local v
            v=$(_fw_policy_v4_to_int "$addr") || return 1
            [ $(( (v >> 24) & 255 )) -eq 127 ]
            ;;
        *:*)
            local -a w
            w=()
            read -r -a w <<<"$(_fw_policy_v6_to_words "$addr")" || return 1
            [ "${w[0]}" = "0000" ] && [ "${w[1]}" = "0000" ] &&
                [ "${w[2]}" = "0000" ] && [ "${w[3]}" = "0000" ] &&
                [ "${w[4]}" = "0000" ] && [ "${w[5]}" = "0000" ] &&
                [ "${w[6]}" = "0000" ] && [ "${w[7]}" = "0001" ]
            ;;
        *) return 1 ;;
    esac
}

# _fw_policy_is_unicast <addr> — reject multicast, broadcast, unspecified.
_fw_policy_is_unicast() {
    local addr="$1"
    case "$addr" in
        *.*)
            local v
            v=$(_fw_policy_v4_to_int "$addr") || return 1
            local first=$(( (v >> 24) & 255 ))
            [ "$first" -ge 224 ] && return 1
            [ "$v" -eq 0 ] && return 1
            [ "$v" -eq $(( 0xFFFFFFFF )) ] && return 1
            return 0
            ;;
        *:*)
            local -a w
            w=()
            read -r -a w <<<"$(_fw_policy_v6_to_words "$addr")" || return 1
            [ "${w[0]}" = "0000" ] && [ "${w[1]}" = "0000" ] &&
                [ "${w[2]}" = "0000" ] && [ "${w[3]}" = "0000" ] &&
                [ "${w[4]}" = "0000" ] && [ "${w[5]}" = "0000" ] &&
                [ "${w[6]}" = "0000" ] && [ "${w[7]}" = "0000" ] && return 1
            [ $(( 16#${w[0]} & 0xff00 )) -eq $(( 0xff00 )) ] && return 1
            return 0
            ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# Syntax gate
# ---------------------------------------------------------------------------

# fw_policy_check_syntax <rule> — structural validation only.  Returns non-zero
# with a recorded error on the first structural defect.
fw_policy_check_syntax() {
    local rule="$1"
    local key token
    local IFS=$' \t\n'
    local -a tokens=() keys=()

    # Split the rule exactly once, by the shell only.  Pathname expansion must
    # never apply: `dst=*` would otherwise expand against the caller's working
    # directory, so validation and rendering could disagree about the fields.
    read -r -a tokens <<<"$rule" || true

    for token in "${tokens[@]}"; do
        case "$token" in
            *=*)
                key="${token%%=*}"
                [ -n "$key" ] || {
                    fw_policy_error "SYNTAX_TOKEN" "-" "unexpected token $token"
                    return 1
                }
                keys+=("$key")
                ;;
            *) fw_policy_error "SYNTAX_TOKEN" "-" "unexpected token $token"; return 1 ;;
        esac
    done

    # A repeated key is ambiguous.  First-wins extraction would silently pin a
    # value the author did not necessarily choose, so it is rejected instead of
    # being resolved by field order.
    local -A seen=()
    for key in "${keys[@]}"; do
        if [ -n "${seen[$key]:-}" ]; then
            fw_policy_error "SYNTAX_DUPLICATE_KEY" "-" "duplicate key $key"
            return 1
        fi
        seen[$key]=1
    done

    local required="id class proto family dst ports iface identity stage guard conntrack"
    for key in $required; do
        _fw_policy_has_field "$rule" "$key" || {
            fw_policy_error "SYNTAX_REQUIRED" "-" "missing $key"
            return 1
        }
    done

    local allowed="id class proto family dst ports iface identity stage guard conntrack icmp_types approved"
    for key in "${keys[@]}"; do
        case " $allowed " in
            *" $key "*) ;;
            *) fw_policy_error "SYNTAX_KEY" "-" "unknown key $key"; return 1 ;;
        esac
    done

    local id class proto family dst ports iface identity stage guard conntrack
    _fw_policy_field "$rule" id id
    _fw_policy_field "$rule" class class
    _fw_policy_field "$rule" proto proto
    _fw_policy_field "$rule" family family
    _fw_policy_field "$rule" dst dst
    _fw_policy_field "$rule" ports ports
    _fw_policy_field "$rule" iface iface
    _fw_policy_field "$rule" identity identity
    _fw_policy_field "$rule" stage stage
    _fw_policy_field "$rule" guard guard
    _fw_policy_field "$rule" conntrack conntrack

    # The id is interpolated into the nft rule comment (allow:<id>:<class>).
    # Only a closed slug may be rendered: a quote or semicolon in the id would
    # escape the comment and append attacker-chosen statements to the batch.
    # The pattern also bounds the length to 64 characters.
    [[ $id =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || {
        fw_policy_error "SYNTAX_ID" "$id" "bad id"; return 1
    }
    case "$proto" in
        tcp|udp|icmp|icmpv6) ;;
        *) fw_policy_error "SYNTAX_PROTO" "$id" "bad proto"; return 1 ;;
    esac
    case "$family" in
        ipv4|ipv6) ;;
        *) fw_policy_error "SYNTAX_FAMILY" "$id" "bad family"; return 1 ;;
    esac
    case "$iface" in
        tunnel|loopback|control) ;;
        *) fw_policy_error "SYNTAX_IFACE" "$id" "bad iface"; return 1 ;;
    esac
    case "$conntrack" in
        none|established-related-scoped) ;;
        *) fw_policy_error "SYNTAX_CONNTRACK" "$id" "bad conntrack"; return 1 ;;
    esac
    case "$stage" in
        BOOTSTRAP|PROTECTED) ;;
        *) fw_policy_error "SYNTAX_STAGE" "$id" "bad stage"; return 1 ;;
    esac

    if [ "$dst" != "any" ]; then
        _fw_policy_check_list "$id" dst "$dst" || return 1
        local addr af
        while IFS= read -r addr; do
            # class=lan carries CIDR prefixes; every other class carries
            # plain addresses.  The semantic gate enforces the stricter
            # per-class destination contract.
            if [ "$class" = "$FW_CLASS_LAN" ]; then
                _fw_policy_parse_cidr "$addr" >/dev/null || {
                    fw_policy_error "SYNTAX_DST" "$id" "bad CIDR $addr"; return 1
                }
                [ "$_FW_CIDR_FAMILY" = "$family" ] || {
                    fw_policy_error "SYNTAX_FAMILY" "$id" \
                        "dst $addr is $_FW_CIDR_FAMILY, rule family is $family"
                    return 1
                }
                continue
            fi
            case "$addr" in
                *:*) af="ipv6" ;;
                *) af="ipv4" ;;
            esac
            case "$af" in
                ipv4)
                    _fw_policy_v4_to_int "$addr" >/dev/null || {
                        fw_policy_error "SYNTAX_DST" "$id" "bad IPv4 $addr"; return 1
                    }
                    ;;
                *)
                    _fw_policy_v6_to_words "$addr" >/dev/null || {
                        fw_policy_error "SYNTAX_DST" "$id" "bad IPv6 $addr"; return 1
                    }
                    ;;
            esac
            # A destination of the other family would render as `ip daddr`
            # around an IPv6 literal (or the reverse) and fail only at apply
            # time, after the policy was accepted.
            [ "$af" = "$family" ] || {
                fw_policy_error "SYNTAX_FAMILY" "$id" \
                    "dst $addr is $af, rule family is $family"
                return 1
            }
        done < <(_fw_policy_split "$dst")
    fi

    if [ "$ports" != "any" ]; then
        _fw_policy_check_list "$id" ports "$ports" || return 1
        local p
        while IFS= read -r p; do
            _fw_policy_is_port "$p" || {
                fw_policy_error "SYNTAX_PORTS" "$id" "bad port $p"; return 1
            }
        done < <(_fw_policy_split "$ports")
    fi

    if _fw_policy_has_field "$rule" icmp_types; then
        local types t
        _fw_policy_field "$rule" icmp_types types
        _fw_policy_check_list "$id" icmp_types "$types" || return 1
        if [ "$proto" = "icmp" ] || [ "$proto" = "icmpv6" ]; then
            while IFS= read -r t; do
                _fw_policy_is_uint "$t" || {
                    fw_policy_error "SYNTAX_ICMP_TYPES" "$id" "bad type $t"; return 1
                }
            done < <(_fw_policy_split "$types")
        fi
    elif [ "$proto" = "icmp" ] || [ "$proto" = "icmpv6" ]; then
        fw_policy_error "SYNTAX_ICMP_TYPES" "$id" "icmp_types required"
        return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# Semantic gate
# ---------------------------------------------------------------------------

# fw_policy_check_semantics <rule> — reject forbidden rule classes.
fw_policy_check_semantics() {
    local rule="$1"
    local id class proto family dst ports iface identity stage guard conntrack
    _fw_policy_field "$rule" id id
    _fw_policy_field "$rule" class class
    _fw_policy_field "$rule" proto proto
    _fw_policy_field "$rule" family family
    _fw_policy_field "$rule" dst dst
    _fw_policy_field "$rule" ports ports
    _fw_policy_field "$rule" iface iface
    _fw_policy_field "$rule" identity identity
    _fw_policy_field "$rule" stage stage
    _fw_policy_field "$rule" guard guard
    _fw_policy_field "$rule" conntrack conntrack

    # --- identity is never UID/GID -----------------------------------------
    case "$identity" in
        workload|control-cgroup|proxy-listener|service) ;;
        *) fw_policy_error "SEM_IDENTITY" "$id" "identity $identity is not a boundary"; return 1 ;;
    esac

    # --- class specific contract -------------------------------------------
    case "$class" in
        "$FW_CLASS_TUNNEL_DATA")
            [ "$iface" = "tunnel" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "tunnel-data needs tunnel"; return 1; }
            [ "$identity" = "workload" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "tunnel-data needs workload"; return 1; }
            [ "$stage" = "PROTECTED" ] || { fw_policy_error "SEM_CLASS_STAGE" "$id" "tunnel-data needs PROTECTED"; return 1; }
            [ "$guard" = "$FW_GUARD_TUNNEL_VERIFIED" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "tunnel-data needs tunnel-verified"; return 1; }
            ;;
        "$FW_CLASS_VPN_TRANSPORT")
            [ "$iface" = "control" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "transport needs control"; return 1; }
            [ "$identity" = "control-cgroup" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "transport needs control-cgroup"; return 1; }
            [ "$dst" != "any" ] || { fw_policy_error "SEM_DST_ONLY" "$id" "transport needs exact endpoints"; return 1; }
            [ "$guard" = "$FW_GUARD_ENDPOINT_GENERATION" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "transport needs endpoint-generation-match"; return 1; }
            ;;
        "$FW_CLASS_CONTROL_BOOTSTRAP")
            [ "$iface" = "control" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "bootstrap needs control"; return 1; }
            [ "$identity" = "control-cgroup" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "bootstrap needs control-cgroup"; return 1; }
            [ "$stage" = "BOOTSTRAP" ] || { fw_policy_error "SEM_CLASS_STAGE" "$id" "bootstrap needs BOOTSTRAP"; return 1; }
            [ "$guard" = "$FW_GUARD_CONTROL_IDENTITY" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "bootstrap needs control-identity"; return 1; }
            case "$proto" in
                tcp|udp) ;;
                *) fw_policy_error "SEM_CLASS_PROTO" "$id" "bootstrap is tcp/udp only"; return 1 ;;
            esac
            ;;
        "$FW_CLASS_DNS")
            # Two DNS endpoints may be expressed: the trusted control-cgroup
            # resolver during bootstrap, and the loopback DNS proxy listener.
            # Docker's embedded resolver (127.0.0.11) is deliberately not
            # expressible: sibling DNS is redirected to the local proxy, never
            # forwarded through the embedded resolver.
            case "$guard" in
                "$FW_GUARD_CONTROL_IDENTITY")
                    [ "$ports" = "53" ] || { fw_policy_error "SEM_DNS_PORTS" "$id" "control dns allows only port 53"; return 1; }
                    [ "$iface" = "control" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "control dns needs control"; return 1; }
                    [ "$identity" = "control-cgroup" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "control dns needs control-cgroup"; return 1; }
                    [ "$stage" = "BOOTSTRAP" ] || { fw_policy_error "SEM_CLASS_STAGE" "$id" "control dns needs BOOTSTRAP"; return 1; }
                    [ "$dst" != "any" ] || { fw_policy_error "SEM_DNS_DST" "$id" "control dns needs an exact destination"; return 1; }
                    ;;
                "$FW_GUARD_LISTENER_VERIFIED")
                    [ "$ports" != "any" ] || { fw_policy_error "SEM_DNS_PORTS" "$id" "local dns proxy needs an exact port"; return 1; }
                    [ "$iface" = "loopback" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "local dns proxy is loopback"; return 1; }
                    [ "$identity" = "proxy-listener" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "local dns proxy needs proxy-listener"; return 1; }
                    [ "$stage" = "PROTECTED" ] || { fw_policy_error "SEM_CLASS_STAGE" "$id" "local dns proxy needs PROTECTED"; return 1; }
                    [ "$dst" != "any" ] || { fw_policy_error "SEM_DNS_DST" "$id" "local dns proxy needs an exact loopback address"; return 1; }
                    ;;
                *) fw_policy_error "SEM_DNS_GUARD" "$id" "dns guard must be control-identity or listener-verified"; return 1 ;;
            esac
            ;;
        "$FW_CLASS_DNS_REDIRECT")
            [ "$iface" = "loopback" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "dns redirect needs loopback"; return 1; }
            [ "$identity" = "workload" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "dns redirect is for untrusted siblings"; return 1; }
            [ "$stage" = "PROTECTED" ] || { fw_policy_error "SEM_CLASS_STAGE" "$id" "dns redirect needs PROTECTED"; return 1; }
            [ "$guard" = "$FW_GUARD_DNS_REDIRECT" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "dns redirect needs dns-redirect-local"; return 1; }
            [ "$dst" = "any" ] || { fw_policy_error "SEM_DNS_REDIRECT_DST" "$id" "dns redirect applies to every untrusted destination"; return 1; }
            [ "$ports" = "53" ] || { fw_policy_error "SEM_DNS_REDIRECT_PORTS" "$id" "dns redirect is dport 53 only"; return 1; }
            [ "$conntrack" = "none" ] || { fw_policy_error "SEM_DNS_REDIRECT_CT" "$id" "dns redirect is stateless"; return 1; }
            ;;
        "$FW_CLASS_ICMPV6_ND")
            [ "$proto" = "icmpv6" ] || { fw_policy_error "SEM_CLASS_PROTO" "$id" "neighbor discovery is icmpv6"; return 1; }
            [ "$family" = "ipv6" ] || { fw_policy_error "SEM_CLASS_FAMILY" "$id" "neighbor discovery is ipv6"; return 1; }
            [ "$iface" = "control" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "neighbor discovery is scoped to control"; return 1; }
            [ "$identity" = "service" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "neighbor discovery is a kernel service"; return 1; }
            [ "$guard" = "$FW_GUARD_SERVICE_SCOPE" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "neighbor discovery needs service-scope"; return 1; }
            [ "$dst" = "any" ] || { fw_policy_error "SEM_ND_DST" "$id" "neighbor discovery has no exact destination"; return 1; }
            [ "$ports" = "any" ] || { fw_policy_error "SEM_ND_PORTS" "$id" "neighbor discovery has no ports"; return 1; }
            ;;
        "$FW_CLASS_SOCKS_LISTENER")
            [ "$iface" = "loopback" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "socks listener needs loopback"; return 1; }
            [ "$identity" = "proxy-listener" ] || { fw_policy_error "SEM_CLASS_IDENTITY" "$id" "socks listener needs proxy-listener"; return 1; }
            [ "$ports" != "any" ] || { fw_policy_error "SEM_SOCKS_PORTS" "$id" "socks listener needs an exact port"; return 1; }
            [ "$guard" = "$FW_GUARD_LISTENER_VERIFIED" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "socks listener needs listener-verified"; return 1; }
            ;;
        "$FW_CLASS_LOOPBACK_SERVICE")
            [ "$iface" = "loopback" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "loopback service needs loopback"; return 1; }
            [ "$guard" = "$FW_GUARD_SERVICE_SCOPE" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "loopback service needs service-scope"; return 1; }
            # Only the trusted gateway cgroup may take the whole loopback
            # namespace: it needs that for local delivery of reverse-NATed DNS
            # replies to the container's own address.  A workload rule must
            # name the exact local service address.
            if [ "$identity" != "control-cgroup" ] && [ "$dst" = "any" ]; then
                fw_policy_error "SEM_LOOPBACK_ANY" "$id" "untrusted loopback service needs an exact address"
                return 1
            fi
            ;;
        "$FW_CLASS_LAN")
            [ "$iface" = "control" ] || { fw_policy_error "SEM_CLASS_IFACE" "$id" "lan exception needs control"; return 1; }
            [ "$guard" = "$FW_GUARD_CONFIG_APPROVED" ] || { fw_policy_error "SEM_CLASS_GUARD" "$id" "lan needs config-approved"; return 1; }
            [ "$(_fw_policy_field "$rule" approved)" = "true" ] || {
                fw_policy_error "SEM_LAN_UNAPPROVED" "$id" "lan needs approved=true"; return 1
            }
            ;;
        "$FW_CLASS_INBOUND_RESPONSE")
            [ "$conntrack" = "established-related-scoped" ] || {
                fw_policy_error "SEM_CT_REQUIRED" "$id" "inbound response needs scoped conntrack"; return 1
            }
            [ "$dst" != "any" ] || { fw_policy_error "SEM_CT_DST" "$id" "scoped conntrack needs exact dst"; return 1; }
            [ "$ports" != "any" ] || { fw_policy_error "SEM_CT_PORTS" "$id" "scoped conntrack needs exact ports"; return 1; }
            ;;
        *) fw_policy_error "SEM_CLASS" "$id" "unknown class $class"; return 1 ;;
    esac

    # --- destination rules --------------------------------------------------
    if [ "$dst" != "any" ]; then
        local addr
        while IFS= read -r addr; do
            [ -n "$addr" ] || continue
            case "$class" in
                "$FW_CLASS_CONTROL_BOOTSTRAP"|"$FW_CLASS_VPN_TRANSPORT")
                    _fw_policy_is_loopback "$addr" && {
                        fw_policy_error "SEM_DST_LOOPBACK" "$id" "control endpoint must not be loopback"; return 1
                    }
                    _fw_policy_is_unicast "$addr" || {
                        fw_policy_error "SEM_DST_UNICAST" "$id" "control endpoint must be unicast"; return 1
                    }
                    ;;
                "$FW_CLASS_SOCKS_LISTENER"|"$FW_CLASS_LOOPBACK_SERVICE")
                    _fw_policy_is_loopback "$addr" || {
                        fw_policy_error "SEM_DST_LOOPBACK" "$id" "loopback class needs a loopback address"; return 1
                    }
                    ;;
                "$FW_CLASS_DNS")
                    if [ "$guard" = "$FW_GUARD_LISTENER_VERIFIED" ]; then
                        _fw_policy_is_loopback "$addr" || {
                            fw_policy_error "SEM_DST_LOOPBACK" "$id" "local dns proxy needs a loopback address"; return 1
                        }
                        [ "$addr" != "127.0.0.11" ] || {
                            fw_policy_error "SEM_DNS_ADDR" "$id" "embedded resolver forwarding is not allowed"; return 1
                        }
                    else
                        _fw_policy_is_loopback "$addr" && {
                            fw_policy_error "SEM_DST_LOOPBACK" "$id" "control dns endpoint must not be loopback"; return 1
                        }
                        _fw_policy_is_unicast "$addr" || {
                            fw_policy_error "SEM_DST_UNICAST" "$id" "control dns endpoint must be unicast"; return 1
                        }
                    fi
                    ;;
                "$FW_CLASS_LAN")
                    _fw_policy_is_lan_cidr "$addr" || {
                        fw_policy_error "SEM_LAN_CIDR" "$id" "lan exception must be RFC1918/ULA"; return 1
                    }
                    ;;
            esac
        done < <(_fw_policy_split "$dst")
    fi

    # --- port rules ---------------------------------------------------------
    if [ "$ports" != "any" ]; then
        local p
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            if [ "$p" = "443" ] && [ "$dst" = "any" ]; then
                fw_policy_error "SEM_BROAD_443" "$id" "port 443 needs an exact destination"; return 1
            fi
            if [ "$p" = "1080" ] && [ "$class" != "$FW_CLASS_SOCKS_LISTENER" ]; then
                fw_policy_error "SEM_EXTERNAL_1080" "$id" "port 1080 outside the loopback listener"; return 1
            fi
        done < <(_fw_policy_split "$ports")
    fi

    # --- ICMPv6 scoping -----------------------------------------------------
    if [ "$proto" = "icmpv6" ]; then
        local t
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            case "$t" in
                1|2|133|134|135|136) ;;
                *) fw_policy_error "SEM_ICMPV6" "$id" "icmpv6 type $t is not ND/PTB"; return 1 ;;
            esac
        done < <(_fw_policy_split "$(_fw_policy_field "$rule" icmp_types)")
    fi
    if [ "$proto" = "icmp" ]; then
        local t
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            case "$t" in
                0|3|8|11) ;;
                *) fw_policy_error "SEM_ICMP" "$id" "icmp type $t not allowed"; return 1 ;;
            esac
        done < <(_fw_policy_split "$(_fw_policy_field "$rule" icmp_types)")
    fi

    # --- CIDR full-space union ---------------------------------------------
    # A single /0 is already rejected by the parser; a union of prefixes that
    # covers the whole IPv4 space is rejected here.  IPv6 space is far too
    # large to enumerate and is bounded by the /0 rejection instead.
    if [ "$class" = "$FW_CLASS_LAN" ] && [ "$dst" != "any" ]; then
        local total=0 addr
        while IFS= read -r addr; do
            [ -n "$addr" ] || continue
            _fw_policy_parse_cidr "$addr" || {
                fw_policy_error "SEM_CIDR" "$id" "invalid CIDR $addr"; return 1
            }
            if [ "$_FW_CIDR_FAMILY" = "ipv4" ]; then
                total=$(( total + (1 << (32 - _FW_CIDR_PREFIX)) ))
            fi
        done < <(_fw_policy_split "$dst")
        if [ "$total" -ge $(( 1 << 32 )) ]; then
            fw_policy_error "SEM_FULL_SPACE" "$id" "CIDR union covers the full address space"; return 1
        fi
    fi

    return 0
}

# fw_policy_validate_rule <rule> — syntax gate then semantic gate.
fw_policy_validate_rule() {
    fw_policy_check_syntax "$1" || return 1
    fw_policy_check_semantics "$1" || return 1
    return 0
}

# fw_policy_validate_batch <batch> — validate every rule; reject duplicate ids.
fw_policy_validate_batch() {
    local batch="$1" rule id seen
    local -A ids=()
    while IFS= read -r rule; do
        [ -n "$rule" ] || continue
        fw_policy_validate_rule "$rule" || return 1
        _fw_policy_field "$rule" id id
        if [ -n "${ids[$id]:-}" ]; then
            fw_policy_error "SEM_DUPLICATE_ID" "$id" "duplicate rule id"
            return 1
        fi
        ids[$id]=1
    done <<<"$batch"
    return 0
}

# ---------------------------------------------------------------------------
# Canonical form and policy hash
# ---------------------------------------------------------------------------

# _fw_policy_normalize_list <csv> — print the elements in sorted order so the
# canonical form is insensitive to set-like ordering.
_fw_policy_normalize_list() {
    _fw_policy_split "$1" | sort -u | paste -sd, -
}

# _fw_policy_canonical_rule <rule> — reorder the set-like fields (dst, ports,
# icmp_types) while preserving the field and rule order that carries meaning.
_fw_policy_canonical_rule() {
    local rule="$1" cout="" token key value first=1 IFS=$' \t\n'
    local -a tokens=()
    read -r -a tokens <<<"$rule" || true
    for token in "${tokens[@]}"; do
        key="${token%%=*}"
        value="${token#*=}"
        case "$key" in
            dst|ports|icmp_types) value=$(_fw_policy_normalize_list "$value") ;;
        esac
        if [ "$first" -eq 1 ]; then
            cout="${key}=${value}"
            first=0
        else
            cout="${cout} ${key}=${value}"
        fi
    done
    printf '%s' "$cout"
}

# fw_policy_canonical <batch> — counter-independent canonical text.
fw_policy_canonical() {
    local batch="$1" rule
    while IFS= read -r rule; do
        [ -n "$rule" ] || continue
        _fw_policy_canonical_rule "$rule"
        printf '\n'
    done <<<"$batch"
}

# _fw_policy_sha256 — portable sha256 of stdin (macOS `shasum`,
# Linux `sha256sum`).
_fw_policy_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | cut -d' ' -f1
    else
        return 1
    fi
}

# fw_policy_hash <batch> — sha256 of the canonical form.
fw_policy_hash() {
    local batch="$1"
    fw_policy_canonical "$batch" | _fw_policy_sha256
}

# ---------------------------------------------------------------------------
# Batch rendering (input for `nft -f -`)
# ---------------------------------------------------------------------------

_fw_policy_render_rule() {
    local rule="$1" rid rclass proto family dst ports iface identity guard conntrack
    rid=$(_fw_policy_field "$rule" id)
    rclass=$(_fw_policy_field "$rule" class)
    proto=$(_fw_policy_field "$rule" proto)
    family=$(_fw_policy_field "$rule" family)
    dst=$(_fw_policy_field "$rule" dst)
    ports=$(_fw_policy_field "$rule" ports)
    iface=$(_fw_policy_field "$rule" iface)
    identity=$(_fw_policy_field "$rule" identity)
    guard=$(_fw_policy_field "$rule" guard)
    conntrack=$(_fw_policy_field "$rule" conntrack)

    # The id is written into the nft comment below.  Re-checking it here means
    # an unvalidated batch can never close the comment quote and inject batch
    # statements; the rule renders nothing and the caller fails closed.
    [[ $rid =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || return 1

    # The family discriminator is mandatory: `inet` rules otherwise match both
    # address families, so a "family=ipv4" accept with dst=any would silently
    # also accept IPv6.
    local fampred
    case "$family" in
        ipv4) fampred="meta nfproto ipv4" ;;
        ipv6) fampred="meta nfproto ipv6" ;;
        *) fampred="" ;;
    esac

    local rout="        oifname \"${FW_POLICY_IFACE[$iface]:-MISSING}\" "
    [ -n "$fampred" ] && rout+="$fampred "

    if [ "$dst" != "any" ]; then
        if [ "$family" = "ipv4" ]; then
            rout+="ip daddr { $(_fw_policy_csv_to_set "$dst") } "
        else
            rout+="ip6 daddr { $(_fw_policy_csv_to_set "$dst") } "
        fi
    fi

    case "$proto" in
        tcp|udp)
            if [ "$ports" = "any" ]; then
                rout+="meta l4proto $proto "
            else
                rout+="$proto dport { $(_fw_policy_csv_to_set "$ports") } "
            fi
            ;;
        icmp)
            rout+="meta l4proto icmp icmp type { $(_fw_policy_csv_to_set "$(_fw_policy_field "$rule" icmp_types)") } "
            ;;
        icmpv6)
            rout+="meta l4proto icmpv6 icmpv6 type { $(_fw_policy_csv_to_set "$(_fw_policy_field "$rule" icmp_types)") } "
            ;;
    esac

    if [ "$identity" = "control-cgroup" ]; then
        rout+="socket cgroupv2 level ${FW_POLICY_CGROUP_LEVEL:-0} \"${FW_POLICY_CGROUP_PATH:-.}\" "
    fi

    if [ "$conntrack" = "established-related-scoped" ]; then
        rout+="ct state established,related "
    fi

    rout+="counter accept comment \"allow:$rid:$rclass\""
    printf '%s\n' "$rout"

    # Kernel-generated SYN-ACK packets can lack a full socket for cgroup
    # matching. Permit replies from the admitted listener on loopback only.
    if [[ $dst != any && $ports != any && ( $proto == tcp || $proto == udp ) ]] &&
        [[ $rclass == "$FW_CLASS_SOCKS_LISTENER" ||
           ( $rclass == "$FW_CLASS_LOOPBACK_SERVICE" && $identity == workload ) ]]; then
        local addr_proto=ip
        [ "$family" != ipv6 ] || addr_proto=ip6
        if [[ $rclass == "$FW_CLASS_LOOPBACK_SERVICE" && $ports == "$FW_POLICY_DNS_PORT" ]]; then
            # OUTPUT filtering can still see the initial route's interface
            # after DNAT. Match the exact local target and original DNS port.
            printf '        %s daddr { %s } %s dport { %s } fib daddr type local ct status dnat ct direction original ct original proto-dst 53 counter accept comment "redirected:%s:%s"\n' \
                "$addr_proto" "$(_fw_policy_csv_to_set "$dst")" "$proto" "$ports" "$rid" "$rclass"
        fi
        printf '        oifname "%s" %s saddr { %s } %s sport { %s } ct state established ct direction reply counter accept comment "reply:%s:%s"\n' \
            "${FW_POLICY_IFACE[$iface]:-MISSING}" "$addr_proto" "$(_fw_policy_csv_to_set "$dst")" \
            "$proto" "$(_fw_policy_csv_to_set "$ports")" "$rid" "$rclass"
    fi
}

# _fw_policy_render_dns_redirect <rule> — one NAT output redirect statement.
# The trusted-cgroup bypass lives once at the top of the chain, so every rule
# here applies only to sockets outside the gateway cgroup.
_fw_policy_render_dns_redirect() {
    local rule="$1" proto family
    proto=$(_fw_policy_field "$rule" proto)
    family=$(_fw_policy_field "$rule" family)
    printf '        meta nfproto %s %s dport 53 redirect to :%s\n' \
        "$family" "$proto" "$FW_POLICY_DNS_PORT"
}

# fw_policy_render <table> <chain> <batch> [table_exists] — print a complete
# nft batch.  The delete line is emitted only when the owned table already
# exists: deleting an absent table is a hard nft error and is an admission
# obligation, never a rollback deletion.  The flag is a parameter (default
# false) so a caller's environment cannot silently change the transaction.
#
# Filter rules (every class except dns-redirect) render into <chain>.  A
# dns-redirect rule renders into a second, NAT output base chain in the same
# table, at priority -110 so it runs before Docker's embedded-resolver DNAT
# (-100).  The chain begins with a trusted-cgroup return: the gateway resolver
# bypasses the redirect and cannot recurse into itself.
fw_policy_render() {
    local table="$1" chain="$2" batch="$3" exists="${4:-false}"
    local rule
    local -a nat_rules=()

    if [ "$exists" = "true" ]; then
        printf 'delete table inet %s\n' "$table"
    fi
    printf 'table inet %s {\n' "$table"
    printf '    chain %s {\n' "$chain"
    # The filter runs after output DNAT, including Docker's embedded DNS.
    printf '        type filter hook output priority %s; policy drop;\n' "${FW_POLICY_PRIORITY:-0}"
    if [[ "$batch" == *'class=control-bootstrap'* ]]; then
        printf '        oifname "lo" meta l4proto { tcp, udp } ct status dnat ct direction reply ct original ip daddr 127.0.0.11 ct original proto-dst 53 accept\n'
    else
        printf '        oifname "lo" meta l4proto { tcp, udp } ct status dnat ct direction original ct original ip daddr 127.0.0.11 ct original proto-dst 53 th dport != %s drop\n' "$FW_POLICY_DNS_PORT"
    fi
    while IFS= read -r rule; do
        [ -n "$rule" ] || continue
        if [ "$(_fw_policy_field "$rule" class)" = "$FW_CLASS_DNS_REDIRECT" ]; then
            nat_rules+=("$rule")
            continue
        fi
        _fw_policy_render_rule "$rule" || return 1
    done <<<"$batch"
    printf '    }\n'

    if [ "${#nat_rules[@]}" -gt 0 ]; then
        printf '    chain %s {\n' "$FW_POLICY_DNS_NAT_CHAIN"
        printf '        type nat hook output priority %s; policy accept;\n' "$FW_POLICY_DNS_NAT_PRIORITY"
        printf '        ip daddr 127.0.0.11 meta l4proto { tcp, udp } th dport 53 redirect to :%s\n' "$FW_POLICY_DNS_PORT"
        printf '        socket cgroupv2 level %s "%s" return\n' \
            "${FW_POLICY_CGROUP_LEVEL:-0}" "${FW_POLICY_CGROUP_PATH:-.}"
        local nat_rule
        for nat_rule in "${nat_rules[@]}"; do
            _fw_policy_render_dns_redirect "$nat_rule"
        done
        printf '    }\n'
    fi
    printf '}\n'
}

# fw_policy_iface_map <tunnel> <loopback> <control> — set the render-time
# interface names.  Call before fw_policy_render.
fw_policy_iface_map() {
    FW_POLICY_IFACE[tunnel]="$1"
    FW_POLICY_IFACE[loopback]="$2"
    FW_POLICY_IFACE[control]="$3"
}

declare -A FW_POLICY_IFACE=()
FW_POLICY_CGROUP_LEVEL="${FW_POLICY_CGROUP_LEVEL:-0}"
# level 0 "." is the kernel-supported private selector: the socket's cgroup
# must be the container's own cgroup namespace root.  Sibling workload
# containers are outside it and never match.
FW_POLICY_CGROUP_PATH="${FW_POLICY_CGROUP_PATH:-.}"
FW_POLICY_PRIORITY="${FW_POLICY_PRIORITY:-0}"
FW_POLICY_TABLE_EXISTS="${FW_POLICY_TABLE_EXISTS:-false}"
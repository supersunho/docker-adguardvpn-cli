#!/bin/bash
#
# AdGuard VPN -- preventive firewall DNS query handler.
#
# This is the per-request worker invoked by the socat listeners started by
# firewall_dns.sh.  It reads one DNS message from stdin, resolves it through
# the transport selected by the firewall mode, and writes one DNS reply to
# stdout.  The wire format is binary; the payload always lives in files and is
# never held in a Bash variable (dd/head/od/file operations only).
#
# Transports:
#   TUN   -- the configured resolver is contacted over UDP and, on timeout or
#            a truncated reply, over TCP.  A non-loopback resolver must route
#            through the verified tunnel interface; otherwise the query fails
#            closed instead of leaking through the default route.
#   SOCKS -- a real SOCKS5 TCP connection is opened to the configured local
#            proxy (optional username/password auth) and the configured
#            resolver is reached at remote TCP port 53 through the proxy.
#            There is deliberately no direct network fallback.
#
# Input framing:
#   FW_DNS_STREAM=udp  raw DNS datagram on stdin, raw reply on stdout.
#   FW_DNS_STREAM=tcp  2-byte length prefixed message on both directions.
#
# Internal knobs read from the environment (set by firewall_dns.sh):
#   FW_DNS_MODE / FW_DNS_TRANSPORT, FW_DNS_UPSTREAMS_EFFECTIVE,
#   FW_DNS_UPSTREAM_PORT, FW_DNS_TUNNEL, FW_DNS_ROUTE_GET,
#   FW_DNS_QUERY_TIMEOUT, FW_DNS_DEADLINE.
# Credentials come from the existing ADGUARD_SOCKS5_USERNAME/PASSWORD env
# names; they are never placed in argv or logs.

set -uo pipefail

FW_DNS_QUERY_TIMEOUT="${FW_DNS_QUERY_TIMEOUT:-3}"
FW_DNS_DEADLINE="${FW_DNS_DEADLINE:-6}"
FW_DNS_UPSTREAM_PORT="${FW_DNS_UPSTREAM_PORT:-53}"
FW_DNS_SOCKS_RESOLVER_PORT="${FW_DNS_SOCKS_RESOLVER_PORT:-53}"

_fw_dns_qlog() {
    printf '[firewall_dns_query] %s\n' "$*" >&2
}

# Optional diagnostics; never includes payload bytes or credentials.
_fw_dns_dbg() {
    [ "${FW_DNS_DEBUG:-0}" = "1" ] || return 0
    printf '[firewall_dns_query][debug] %s\n' "$*" >&2
}

_fw_dns_timeout_bin() {
    if command -v timeout >/dev/null 2>&1; then
        command -v timeout
    elif command -v gtimeout >/dev/null 2>&1; then
        command -v gtimeout
    else
        return 1
    fi
}

# Re-exec under a hard wall clock deadline: every protocol step (connect,
# handshake, upstream exchange) is bounded by this single watchdog.
if [ "${FW_DNS_TIMEOUT_WRAPPED:-0}" != "1" ]; then
    _fw_dns_to=$(_fw_dns_timeout_bin) || {
        _fw_dns_qlog ERROR "timeout(1) is required for bounded DNS resolution"
        exit 1
    }
    export FW_DNS_TIMEOUT_WRAPPED=1
    exec "$_fw_dns_to" --kill-after=1 "$FW_DNS_DEADLINE" "${BASH:-/bin/bash}" "$0" "$@"
fi

umask 077
_TMP=$(mktemp -d "${TMPDIR:-/tmp}/adguardvpn-dns-query.XXXXXX") || {
    _fw_dns_qlog ERROR "cannot create private query workspace"
    exit 1
}
trap 'rm -rf "$_TMP"' EXIT

QUERY="$_TMP/query.bin"
REPLY="$_TMP/reply.bin"
LENFILE="$_TMP/len.bin"
HDR="$_TMP/hdr.bin"

# ---------------------------------------------------------------------------
# Binary file helpers (never put payload bytes in a shell variable)
# ---------------------------------------------------------------------------

_fw_dns_u8() {
    od -An -tu1 -j "$2" -N1 "$1" 2>/dev/null | tr -d ' \n'
}

_fw_dns_u16() {
    local raw
    raw=$(od -An -tu1 -j "$2" -N2 "$1" 2>/dev/null)
    _fw_dns_dbg "u16 raw=[$raw]"
    printf '%s' "$raw" | awk '{printf "%d", $1 * 256 + $2}'
}

_fw_dns_size() {
    wc -c <"$1" 2>/dev/null | tr -d ' \n'
}

# _fw_dns_read_fd9 <bytes> <file> — read exactly N bytes from the SOCKS/TCP
# stream without over-reading.  dd with bs=N performs a single read of at most
# N bytes; the loop absorbs short reads.  head -c must not be used here: it may
# consume more than requested on a socket and corrupt the next framing field.
_fw_dns_read_fd9() {
    local want="$1" out="$2" got=0 remain
    : >"$out"
    while [ "$got" -lt "$want" ]; do
        remain=$((want - got))
        dd bs="$remain" count=1 <&9 >>"$out" 2>/dev/null || return 1
        got=$(_fw_dns_size "$out")
        _fw_dns_dbg "fd9 read want=$want got=$got"
        [ "$got" -gt 0 ] || return 1
    done
    [ "$got" -eq "$want" ]
}

# _fw_dns_read_stdin <bytes> <file> — same, for the client stream.
_fw_dns_read_stdin() {
    local want="$1" out="$2" got=0 remain
    : >"$out"
    while [ "$got" -lt "$want" ]; do
        remain=$((want - got))
        dd bs="$remain" count=1 <&0 >>"$out" 2>/dev/null || return 1
        got=$(_fw_dns_size "$out")
        [ "$got" -gt 0 ] || return 1
    done
    [ "$got" -eq "$want" ]
}

# _fw_dns_oct <decimal bytes...> — octal escape text for printf %b.
_fw_dns_oct() {
    local v
    for v in "$@"; do
        printf '\\%03o' "$v"
    done
}

_fw_dns_is_ipv4() {
    local a b c d o
    IFS='.' read -r a b c d <<<"$1" || return 1
    for o in "$a" "$b" "$c" "$d"; do
        case "$o" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "${#o}" -le 3 ] || return 1
        [ "$o" -le 255 ] || return 1
    done
    return 0
}

_fw_dns_is_ipv6() {
    case "$1" in
        *:*:*) return 0 ;;
        *) return 1 ;;
    esac
}

_fw_dns_is_loopback() {
    case "$1" in
        127.*) return 0 ;;
        ::1) return 0 ;;
    esac
    return 1
}

_fw_dns_is_hostname() {
    local h="$1"
    [ -n "$h" ] || return 1
    [ "${#h}" -le 253 ] || return 1
    case "$h" in
        *[!A-Za-z0-9.-]*) return 1 ;;
        -*|.*|*-|*.) return 1 ;;
    esac
    case "$h" in
        *..*) return 1 ;;
    esac
    return 0
}

# _fw_dns_ipv6_bytes <addr> — 16 decimal bytes, space separated.
_fw_dns_ipv6_bytes() {
    local addr="$1" head tail g v fill i
    local -a h=() t=() groups=()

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
        IFS=':' read -r -a h <<<"$head" || return 1
    fi
    if [ -n "$tail" ]; then
        IFS=':' read -r -a t <<<"$tail" || return 1
    fi

    local total=$(( ${#h[@]} + ${#t[@]} ))
    if [ "$head" = "$addr" ]; then
        [ "$total" -eq 8 ] || return 1
        groups=(${h[@]+"${h[@]}"})
    else
        [ "$total" -le 7 ] || return 1
        groups=(${h[@]+"${h[@]}"})
        fill=$((8 - total))
        for ((i = 0; i < fill; i++)); do
            groups+=(0)
        done
        groups+=(${t[@]+"${t[@]}"})
    fi
    [ "${#groups[@]}" -eq 8 ] || return 1

    for g in "${groups[@]}"; do
        case "$g" in
            ''|*[!0-9A-Fa-f]*) return 1 ;;
        esac
        [ "${#g}" -le 4 ] || return 1
        v=$((16#$g))
        printf '%s %s ' "$((v >> 8))" "$((v & 255))"
    done
}

# _fw_dns_valid_target <target> — true for a usable resolver target.
_fw_dns_valid_target() {
    local target="$1"
    if _fw_dns_is_ipv4 "$target"; then
        [ "$target" != "0.0.0.0" ] || return 1
        return 0
    fi
    if _fw_dns_is_ipv6 "$target"; then
        local bytes
        bytes=$(_fw_dns_ipv6_bytes "$target") || return 1
        # Reject the unspecified address.
        case "$bytes" in
            *[!0\ ]*) return 0 ;;
        esac
        return 1
    fi
    _fw_dns_is_hostname "$target"
}

# ---------------------------------------------------------------------------
# Request / reply framing
# ---------------------------------------------------------------------------

_fw_dns_read_request() {
    local stream="$1"

    if [ "$stream" = "tcp" ]; then
        _fw_dns_read_stdin 2 "$LENFILE" || return 1
        local n
        n=$(_fw_dns_u16 "$LENFILE" 0)
        [ -n "$n" ] && [ "$n" -ge 12 ] && [ "$n" -le 65535 ] || return 1
        _fw_dns_read_stdin "$n" "$QUERY" || return 1
        [ "$(_fw_dns_size "$QUERY")" -eq "$n" ]
        return
    fi

    dd bs=65535 count=1 of="$QUERY" 2>/dev/null || return 1
    local size
    size=$(_fw_dns_size "$QUERY")
    [ -n "$size" ] && [ "$size" -ge 12 ]
}

_fw_dns_write_reply() {
    local stream="$1" size prefix
    size=$(_fw_dns_size "$REPLY")
    [ -n "$size" ] && [ "$size" -ge 12 ] || return 1

    if [ "$stream" = "tcp" ]; then
        [ "$size" -le 65535 ] || return 1
        prefix=$(_fw_dns_oct "$(((size >> 8) & 255))" "$((size & 255))")
        printf '%b' "$prefix"
    fi
    cat "$REPLY"
}

_fw_dns_tc_set() {
    local file="$1" hi
    [ "$(_fw_dns_size "$file")" -ge 4 ] || return 1
    hi=$(_fw_dns_u8 "$file" 2)
    [ -n "$hi" ] || return 1
    [ $((hi & 0x02)) -ne 0 ]
}

# ---------------------------------------------------------------------------
# TUN transport (UDP first, TCP on timeout or truncation)
# ---------------------------------------------------------------------------

_fw_dns_route_ok() {
    local addr="$1" tunnel="${FW_DNS_TUNNEL:-}"
    local -a route_cmd=()
    local out

    _fw_dns_is_loopback "$addr" && return 0
    [ -n "$tunnel" ] || {
        _fw_dns_qlog ERROR "no verified tunnel interface for resolver $addr"
        return 1
    }
    if [ -n "${FW_DNS_ROUTE_GET:-}" ]; then
        read -r -a route_cmd <<<"$FW_DNS_ROUTE_GET"
    else
        route_cmd=(ip route get)
    fi
    out=$("${route_cmd[@]}" "$addr" 2>/dev/null) || {
        _fw_dns_qlog ERROR "could not read the route to resolver $addr"
        return 1
    }
    if ! printf '%s\n' "$out" | grep -qE " dev ${tunnel}([[:space:]]|$)"; then
        _fw_dns_qlog ERROR "resolver $addr does not route through $tunnel; refusing direct fallback"
        return 1
    fi
    return 0
}

_fw_dns_udp_exchange() {
    local host="$1" reply="$2" tob="$3" to
    to=$(_fw_dns_timeout_bin) || return 1
    # shellcheck disable=SC2016 # positional parameters expand in the child shell
    "$to" --kill-after=1 "$tob" "${BASH:-/bin/bash}" -c '
        exec 9<>"/dev/udp/$1/$2" || exit 1
        cat "$3" >&9 || exit 1
        dd bs=65535 count=1 <&9 of="$4" 2>/dev/null || exit 1
        [ -s "$4" ]
    ' _ "$host" "$FW_DNS_UPSTREAM_PORT" "$QUERY" "$reply"
}

_fw_dns_tcp_exchange() {
    local host="$1" reply="$2" port="$3"
    local qsize prefix rlen

    qsize=$(_fw_dns_size "$QUERY")
    [ -n "$qsize" ] && [ "$qsize" -ge 12 ] && [ "$qsize" -le 65535 ] || return 1
    prefix=$(_fw_dns_oct "$(((qsize >> 8) & 255))" "$((qsize & 255))")

    exec 9<>"/dev/tcp/$host/$port" || {
        _fw_dns_qlog ERROR "cannot open TCP DNS transport to $host:$port"
        return 1
    }
    if ! { printf '%b' "$prefix"; cat "$QUERY"; } >&9; then
        exec 9<&-
        return 1
    fi
    if ! _fw_dns_read_fd9 2 "$LENFILE"; then
        exec 9<&-
        return 1
    fi
    rlen=$(_fw_dns_u16 "$LENFILE" 0)
    if [ -z "$rlen" ] || [ "$rlen" -lt 12 ] || [ "$rlen" -gt 65535 ]; then
        exec 9<&-
        return 1
    fi
    if ! _fw_dns_read_fd9 "$rlen" "$reply"; then
        exec 9<&-
        return 1
    fi
    exec 9<&-
    [ "$(_fw_dns_size "$reply")" -eq "$rlen" ]
}

_fw_dns_tun_query() {
    local up kind reply="$REPLY"

    for up in $UPSTREAMS; do
        [ -n "$up" ] || continue
        if _fw_dns_is_ipv4 "$up"; then
            kind=ipv4
        elif _fw_dns_is_ipv6 "$up"; then
            kind=ipv6
        else
            _fw_dns_qlog ERROR "resolver $up is a hostname; TUN upstreams must be IP addresses"
            continue
        fi
        [ "$kind" = "ipv4" ] && [ "$up" = "127.0.0.11" ] && {
            _fw_dns_qlog ERROR "refusing the Docker embedded resolver as an upstream"
            continue
        }
        _fw_dns_valid_target "$up" || {
            _fw_dns_qlog ERROR "resolver $up is not a valid unicast address"
            continue
        }
        _fw_dns_route_ok "$up" || continue

        if _fw_dns_udp_exchange "$up" "$reply" "$FW_DNS_QUERY_TIMEOUT"; then
            if ! _fw_dns_tc_set "$reply"; then
                return 0
            fi
            _fw_dns_qlog INFO "upstream $up truncated the reply; retrying over TCP"
        fi
        if _fw_dns_tcp_exchange "$up" "$reply" "$FW_DNS_UPSTREAM_PORT"; then
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# SOCKS5 transport (TCP only; no direct fallback)
# ---------------------------------------------------------------------------

_fw_dns_socks_auth() {
    local user="$1" pass="$2" ulen plen
    ulen=$(printf '%s' "$user" | wc -c | tr -d ' ')
    plen=$(printf '%s' "$pass" | wc -c | tr -d ' ')

    [ "$ulen" -ge 1 ] && [ "$ulen" -le 255 ] && [ "$plen" -ge 1 ] && [ "$plen" -le 255 ] || {
        _fw_dns_qlog ERROR "SOCKS5 credentials must be 1..255 bytes"
        return 1
    }
    { printf '%b' "$(_fw_dns_oct 1 "$ulen")"; printf '%s' "$user"; \
      printf '%b' "$(_fw_dns_oct "$plen")"; printf '%s' "$pass"; } >&9 || return 1
    _fw_dns_read_fd9 2 "$HDR" || return 1
    [ "$(_fw_dns_u8 "$HDR" 0)" = "1" ] && [ "$(_fw_dns_u8 "$HDR" 1)" = "0" ]
}

_fw_dns_socks_request() {
    local target="$1" kind="$2"
    local port_hi=$(((FW_DNS_SOCKS_RESOLVER_PORT >> 8) & 255))
    local port_lo=$((FW_DNS_SOCKS_RESOLVER_PORT & 255))
    local a b c d hlen bytes

    case "$kind" in
        ipv4)
            IFS='.' read -r a b c d <<<"$target" || return 1
            printf '%b' "$(_fw_dns_oct 5 1 0 1 "$a" "$b" "$c" "$d" "$port_hi" "$port_lo")" >&9
            ;;
        ipv6)
            bytes=$(_fw_dns_ipv6_bytes "$target") || return 1
            # shellcheck disable=SC2086
            printf '%b' "$(_fw_dns_oct 5 1 0 4 $bytes "$port_hi" "$port_lo")" >&9
            ;;
        hostname)
            hlen=$(printf '%s' "$target" | wc -c | tr -d ' ')
            [ "$hlen" -ge 1 ] && [ "$hlen" -le 255 ] || return 1
            printf '%b' "$(_fw_dns_oct 5 1 0 3 "$hlen")" >&9
            printf '%s' "$target" >&9
            printf '%b' "$(_fw_dns_oct "$port_hi" "$port_lo")" >&9
            ;;
        *) return 1 ;;
    esac
}

_fw_dns_socks_exchange() {
    local target="$1" kind="$2"
    local proxy_host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
    local proxy_port="${ADGUARD_SOCKS5_PORT:-1080}"
    local user="${ADGUARD_SOCKS5_USERNAME:-}"
    local pass="${ADGUARD_SOCKS5_PASSWORD:-}"
    local method rep atyp skip qsize prefix rlen

    _fw_dns_is_loopback "$proxy_host" || {
        _fw_dns_qlog ERROR "SOCKS5 proxy $proxy_host is not loopback; refusing a non-local proxy"
        return 1
    }
    case "$proxy_port" in
        ''|*[!0-9]*) _fw_dns_qlog ERROR "invalid SOCKS5 proxy port"; return 1 ;;
    esac

    exec 9<>"/dev/tcp/$proxy_host/$proxy_port" || {
        _fw_dns_qlog ERROR "cannot connect to the SOCKS5 proxy at $proxy_host:$proxy_port"
        return 1
    }

    if [ -n "$user" ] || [ -n "$pass" ]; then
        [ -n "$user" ] && [ -n "$pass" ] || {
            _fw_dns_qlog ERROR "SOCKS5 username/password must be configured together"
            exec 9<&-
            return 1
        }
        printf '%b' "$(_fw_dns_oct 5 1 2)" >&9 || { exec 9<&-; return 1; }
        _fw_dns_read_fd9 2 "$HDR" || { exec 9<&-; return 1; }
        method=$(_fw_dns_u8 "$HDR" 1)
        if [ "$method" != "2" ]; then
            _fw_dns_qlog ERROR "SOCKS5 proxy selected an unexpected auth method"
            exec 9<&-
            return 1
        fi
        _fw_dns_socks_auth "$user" "$pass" || { exec 9<&-; return 1; }
    else
        printf '%b' "$(_fw_dns_oct 5 1 0)" >&9 || { exec 9<&-; return 1; }
        _fw_dns_read_fd9 2 "$HDR" || { exec 9<&-; return 1; }
        method=$(_fw_dns_u8 "$HDR" 1)
        if [ "$method" != "0" ]; then
            _fw_dns_qlog ERROR "SOCKS5 proxy requires authentication that is not configured"
            exec 9<&-
            return 1
        fi
    fi

    if ! _fw_dns_socks_request "$target" "$kind"; then
        exec 9<&-
        return 1
    fi
    _fw_dns_read_fd9 4 "$HDR" || { exec 9<&-; return 1; }
    [ "$(_fw_dns_u8 "$HDR" 0)" = "5" ] || { exec 9<&-; return 1; }
    rep=$(_fw_dns_u8 "$HDR" 1)
    if [ "$rep" != "0" ]; then
        _fw_dns_qlog ERROR "SOCKS5 CONNECT to resolver $target:53 was rejected (rep=$rep)"
        exec 9<&-
        return 1
    fi
    atyp=$(_fw_dns_u8 "$HDR" 3)
    case "$atyp" in
        1) skip=6 ;;
        4) skip=18 ;;
        3)
            _fw_dns_read_fd9 1 "$LENFILE" || { exec 9<&-; return 1; }
            skip=$(( $(_fw_dns_u8 "$LENFILE" 0) + 2 ))
            ;;
        *) exec 9<&-; return 1 ;;
    esac
    _fw_dns_read_fd9 "$skip" "$_TMP/skip.bin" || { exec 9<&-; return 1; }

    qsize=$(_fw_dns_size "$QUERY")
    [ -n "$qsize" ] && [ "$qsize" -ge 12 ] && [ "$qsize" -le 65535 ] || { exec 9<&-; return 1; }
    _fw_dns_dbg "socks frame out size=$qsize"
    prefix=$(_fw_dns_oct "$(((qsize >> 8) & 255))" "$((qsize & 255))")
    if ! { printf '%b' "$prefix"; cat "$QUERY"; } >&9; then
        exec 9<&-
        return 1
    fi
    _fw_dns_read_fd9 2 "$LENFILE" || { exec 9<&-; return 1; }
    _fw_dns_dbg "socks frame in length bytes=$(od -An -tx1 -v "$LENFILE" | tr -d ' \n')"
    rlen=$(_fw_dns_u16 "$LENFILE" 0)
    if [ -z "$rlen" ] || [ "$rlen" -lt 12 ] || [ "$rlen" -gt 65535 ]; then
        exec 9<&-
        return 1
    fi
    _fw_dns_dbg "socks reply rlen=[$rlen]"
    if ! _fw_dns_read_fd9 "$rlen" "$REPLY"; then
        exec 9<&-
        return 1
    fi
    _fw_dns_dbg "socks frame in size=$(_fw_dns_size "$REPLY")"
    exec 9<&-
    [ "$(_fw_dns_size "$REPLY")" -eq "$rlen" ]
}

_fw_dns_socks_query() {
    local up kind reply="$REPLY"

    for up in $UPSTREAMS; do
        [ -n "$up" ] || continue
        if _fw_dns_is_ipv4 "$up"; then
            kind=ipv4
        elif _fw_dns_is_ipv6 "$up"; then
            kind=ipv6
        elif _fw_dns_is_hostname "$up"; then
            kind=hostname
        else
            _fw_dns_qlog ERROR "resolver $up is not a valid SOCKS5 target"
            continue
        fi
        [ "$up" = "127.0.0.11" ] && {
            _fw_dns_qlog ERROR "refusing the Docker embedded resolver as an upstream"
            continue
        }
        _fw_dns_is_loopback "$up" && {
            _fw_dns_qlog ERROR "refusing a loopback resolver through the SOCKS5 proxy"
            continue
        }
        _fw_dns_valid_target "$up" || continue
        _fw_dns_socks_exchange "$up" "$kind" && return 0
    done
    return 1
}

_fw_dns_doh_query() {
    local url=${UPSTREAMS%#*} address=${UPSTREAMS##*#} host proxy status
    local -a options
    host=${url#https://}
    host=${host%%/*}
    options=(--disable --silent --show-error --fail --proto '=https'
        --max-time "$FW_DNS_DEADLINE" --max-filesize 65535
        --header 'Content-Type: application/dns-message' --header 'Accept: application/dns-message'
        --data-binary "@$QUERY" --output "$REPLY" --write-out '%{http_code} %{content_type}')
    case "$TRANSPORT" in
        tun)
            _fw_dns_route_ok "$address" || return 1
            options+=(--noproxy '*' --interface "if!$FW_DNS_TUNNEL")
            ;;
        socks)
            proxy=${ADGUARD_SOCKS5_HOST:-127.0.0.1}
            _fw_dns_is_loopback "$proxy" || return 1
            [[ $proxy != *:* ]] || proxy="[$proxy]"
            options+=(--noproxy '' --proxy "socks5://$proxy:${ADGUARD_SOCKS5_PORT:-1080}")
            if [ -n "${ADGUARD_SOCKS5_USERNAME:-}" ]; then
                options+=(--variable '%ADGUARD_SOCKS5_USERNAME' --variable '%ADGUARD_SOCKS5_PASSWORD'
                    --expand-proxy-user '{{ADGUARD_SOCKS5_USERNAME}}:{{ADGUARD_SOCKS5_PASSWORD}}')
            fi
            ;;
        *) return 1 ;;
    esac
    [[ $address != *:* ]] || address="[$address]"
    status=$(curl "${options[@]}" --resolve "$host:443:$address" --url "$url") || return 1
    [[ $status == '200 application/dns-message' || $status == '200 application/dns-message;'* ]]
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

STREAM="${FW_DNS_STREAM:-udp}"
case "$STREAM" in
    udp|tcp) ;;
    *)
        _fw_dns_qlog ERROR "invalid stream type: $STREAM"
        exit 1
        ;;
esac

TRANSPORT="${FW_DNS_TRANSPORT:-}"
if [ -z "$TRANSPORT" ]; then
    case "$(printf '%s' "${FW_DNS_MODE:-}" | tr '[:lower:]' '[:upper:]')" in
        TUN) TRANSPORT=tun ;;
        SOCKS) TRANSPORT=socks ;;
        *) _fw_dns_qlog ERROR "no DNS transport configured"; exit 1 ;;
    esac
fi

UPSTREAMS="${FW_DNS_UPSTREAMS_EFFECTIVE:-}"
[ -n "$UPSTREAMS" ] || {
    _fw_dns_qlog ERROR "no resolver configured for the DNS proxy"
    exit 1
}

_fw_dns_read_request "$STREAM" || {
    _fw_dns_qlog ERROR "could not read the DNS request"
    exit 1
}

if [[ $UPSTREAMS == https://* ]]; then
    _fw_dns_doh_query || { _fw_dns_qlog ERROR "DNS-over-HTTPS exchange failed"; exit 1; }
else
    case "$TRANSPORT" in
        tun) _fw_dns_tun_query || { _fw_dns_qlog ERROR "TUN DNS resolution failed for every resolver"; exit 1; } ;;
        socks) _fw_dns_socks_query || { _fw_dns_qlog ERROR "SOCKS5 DNS resolution failed for every resolver"; exit 1; } ;;
        *) _fw_dns_qlog ERROR "unknown DNS transport: $TRANSPORT"; exit 1 ;;
    esac
fi

_fw_dns_write_reply "$STREAM" || {
    _fw_dns_qlog ERROR "could not write the DNS reply"
    exit 1
}
exit 0

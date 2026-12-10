#!/bin/bash
#
# AdGuard VPN -- preventive firewall DNS proxy lifecycle.
#
# Starts four socat listeners (UDP/TCP on 127.0.0.1:1053 and [::1]:1053) that
# hand every DNS message to scripts/firewall-dns-query.sh.  Bash cannot listen
# on UDP or TCP itself, so socat is the single minimal listener dependency;
# the per-query transport (TUN UDP/TCP or SOCKS5) is implemented in Bash.
#
# State is container-local and private (0700 directory, 0600 files).  Each
# listener owns a pidfile carrying its PID, exact listener spec and a random
# generation; stop only signals a PID whose cmdline still matches that spec and
# whose generation matches when it can be read.  No supervisor marker is ever
# trusted: fw_dns_ready re-checks live processes, listening sockets and socket
# ownership -- the socket inode that owns the port must be reachable from the
# recorded listener's own descriptor table.
#
# Upstream selection:
#   ADGUARD_USE_CUSTOM_DNS=true  -> ADGUARD_CUSTOM_DNS (default 1.1.1.1)
#   ADGUARD_USE_CUSTOM_DNS=false -> FW_DNS_UPSTREAMS, the resolver list
#                                   captured from the pre-policy resolver
#                                   configuration by the caller.  Docker's
#                                   embedded resolver (127.0.0.11) is always
#                                   rejected; there is no fallback.
#
# Public API:
#   fw_dns_start <TUN|SOCKS>
#   fw_dns_stop
#   fw_dns_ready
#
# Internal overrides (also used by tests): FW_DNS_STATE_DIR, FW_DNS_SOCAT,
# FW_DNS_HANDLER, FW_DNS_PROC, FW_DNS_ROUTE_GET, FW_DNS_PORT,
# FW_DNS_UPSTREAMS, FW_DNS_START_DEADLINE, FW_DNS_STOP_DEADLINE,
# FW_DNS_QUERY_TIMEOUT, FW_DNS_DEADLINE.

FW_DNS_PORT="${FW_DNS_PORT:-1053}"
FW_DNS_IPV4="${FW_DNS_IPV4:-127.0.0.1}"
FW_DNS_IPV6="${FW_DNS_IPV6:-::1}"
FW_DNS_START_DEADLINE="${FW_DNS_START_DEADLINE:-5}"
FW_DNS_STOP_DEADLINE="${FW_DNS_STOP_DEADLINE:-2}"
FW_DNS_SOCAT="${FW_DNS_SOCAT:-socat}"
FW_DNS_SOCAT_TIMEOUT="${FW_DNS_SOCAT_TIMEOUT:-8}"
FW_DNS_QUERY_TIMEOUT="${FW_DNS_QUERY_TIMEOUT:-3}"
FW_DNS_DEADLINE="${FW_DNS_DEADLINE:-6}"
FW_DNS_UPSTREAM_PORT="${FW_DNS_UPSTREAM_PORT:-53}"

# Canonical upstream address parsing is shared with the per-query worker
# (scripts/firewall-dns-query.sh), so it lives in its own module instead of
# being forked into both files.  scripts/utils.sh loads that module before this
# one, so the loader path needs nothing here; a consumer that sources this file
# directly (the DNS test harnesses) has not gone through the loader and still
# needs it, so it is loaded here as a fallback.  Without the parser the
# embedded-resolver guard cannot run.
if ! declare -F _fw_dns_normalize_target >/dev/null 2>&1; then
    _fw_dns_addr_dir="${BASH_SOURCE[0]%/*}"
    [ "$_fw_dns_addr_dir" != "${BASH_SOURCE[0]}" ] || _fw_dns_addr_dir="."
    # shellcheck source=dns_address.sh
    source "${_fw_dns_addr_dir}/dns_address.sh" || {
        printf '%s\n' "[firewall_dns] ERROR cannot load the shared DNS address module" >&2
        unset _fw_dns_addr_dir
        return 1
    }
    unset _fw_dns_addr_dir
fi

_fw_dns_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

_fw_dns_state_dir() {
    printf '%s' "${FW_DNS_STATE_DIR:-${FW_APPLY_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/home/appuser}/.local/state}/adguardvpn-cli/firewall}/dns}"
}

_fw_dns_state_file() { printf '%s/%s' "$(_fw_dns_state_dir)" "$1"; }

# _fw_dns_handler_path — script executed by socat for every query.
_fw_dns_handler_path() {
    if [ -n "${FW_DNS_HANDLER:-}" ]; then
        printf '%s' "$FW_DNS_HANDLER"
        return 0
    fi
    local src="${BASH_SOURCE[0]:-}"
    if [ -n "$src" ] && [ -r "$src" ]; then
        printf '%s/firewall-dns-query.sh' "$(cd "$(dirname "$src")/.." && pwd)"
        return 0
    fi
    printf '/opt/adguardvpn_cli/scripts/firewall-dns-query.sh'
}

# _fw_dns_socat_bin — resolved socat executable, or failure.
_fw_dns_socat_bin() {
    local bin="$FW_DNS_SOCAT"
    case "$bin" in
        */*) [ -x "$bin" ] && { printf '%s' "$bin"; return 0; } ;;
        *) command -v "$bin" 2>/dev/null && return 0 ;;
    esac
    return 1
}

_fw_dns_is_ipv4() {
    local a b c d o
    IFS='.' read -r a b c d <<<"$1" || return 1
    for o in "$a" "$b" "$c" "$d"; do
        case "$o" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#o}" -le 3 ] && [ "$o" -le 255 ] || return 1
    done
    return 0
}

_fw_dns_is_ipv6() {
    case "$1" in *:*:*) return 0 ;; *) return 1 ;; esac
}

_fw_dns_is_hostname() {
    local h="$1"
    [ -n "$h" ] || return 1
    [ "${#h}" -le 253 ] || return 1
    case "$h" in *[!A-Za-z0-9.-]*) return 1 ;; esac
    case "$h" in -*|.*|*-|*.) return 1 ;; esac
    case "$h" in *..*) return 1 ;; esac
    return 0
}

_fw_dns_is_loopback() {
    case "$1" in
        127.*) return 0 ;;
        ::1) return 0 ;;
    esac
    return 1
}

# _fw_dns_detect_tunnel — verified live tun interface (or FW_DNS_TUNNEL).
_fw_dns_detect_tunnel() {
    if [ -n "${FW_DNS_TUNNEL:-}" ]; then
        printf '%s' "$FW_DNS_TUNNEL"
        return 0
    fi
    if declare -F fw_mode_tunnel_iface >/dev/null 2>&1; then
        local iface
        if iface=$(fw_mode_tunnel_iface 2>/dev/null) && [ -n "$iface" ]; then
            printf '%s' "$iface"
            return 0
        fi
    fi
    local found
    found=$(ip -o link show type tun 2>/dev/null \
        | awk -F': ' '{print $2}' | cut -d@ -f1 | grep '^tun' | head -1) || true
    [ -n "$found" ] || return 1
    printf '%s' "$found"
}

_fw_dns_route_via_tunnel() {
    local addr="$1" tunnel="$2"
    local -a route_cmd=()
    local out
    _fw_dns_is_loopback "$addr" && return 0
    [ -n "$tunnel" ] || return 1
    if [ -n "${FW_DNS_ROUTE_GET:-}" ]; then
        read -r -a route_cmd <<<"$FW_DNS_ROUTE_GET"
    else
        route_cmd=(ip route get)
    fi
    out=$("${route_cmd[@]}" "$addr" 2>/dev/null) || return 1
    printf '%s\n' "$out" | grep -qE " dev ${tunnel}([[:space:]]|$)"
}

# _fw_dns_configured_upstreams — raw resolver source for the mode.
_fw_dns_raw_upstream_source() {
    if [ "${ADGUARD_USE_CUSTOM_DNS:-true}" = "true" ]; then
        printf '%s' "${ADGUARD_CUSTOM_DNS:-1.1.1.1}"
        return 0
    fi
    printf '%s' "${FW_DNS_UPSTREAMS:-}"
}

# _fw_dns_select_upstreams <mode> — validated, space separated resolver list.
_fw_dns_select_upstreams() {
    local mode="$1" raw token selected="" tunnel="" captured=0 canonical=""
    local -a tokens=()
    local saw_hostname=0 saw_embedded=0 saw_ambiguous=0
    local doh="${ADGUARD_FIREWALL_DOH:-}" address

    if [ -n "$doh" ]; then
        address=${doh##*#}
        if [[ ! $doh =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9._~/-]+#[0-9A-Fa-f:.]+$ ]] ||
            { ! _fw_dns_is_ipv4 "$address" && ! _fw_dns_is_ipv6 "$address"; } ||
            _fw_dns_is_loopback "$address"; then
            _fw_dns_log ERROR "invalid DoH upstream; use https://host/path#bootstrap-IP"
            return 1
        fi
        if [ "$mode" = TUN ]; then
            tunnel=$(_fw_dns_detect_tunnel) || return 1
            _fw_dns_route_via_tunnel "$address" "$tunnel" || {
                _fw_dns_log ERROR "DoH bootstrap address does not route through the VPN tunnel"
                return 1
            }
        fi
        printf '%s' "$doh"
        return 0
    fi

    [ "${ADGUARD_USE_CUSTOM_DNS:-true}" = "true" ] || captured=1
    raw=$(_fw_dns_raw_upstream_source)
    [ -n "$raw" ] || {
        _fw_dns_log ERROR "no DNS resolver configured (custom DNS disabled and FW_DNS_UPSTREAMS empty)"
        return 1
    }
    # Accept raw resolv.conf style lines as well as plain lists.  When the
    # capture contains "nameserver" markers, only the address that follows
    # each marker is a resolver (search/options lines are never targets).
    if printf '%s\n' "$raw" | grep -q 'nameserver'; then
        raw=$(printf '%s\n' "$raw" | tr ',' '\n' | awk '
            {
                for (i = 1; i <= NF; i++) {
                    if (tolower($i) == "nameserver" && i < NF) {
                        print $(i + 1)
                        break
                    }
                }
            }
        ' | tr '\n' ' ')
    else
        raw=$(printf '%s' "$raw" | tr ',\n' '  ')
    fi
    read -r -a tokens <<<"$raw"

    if [ "$mode" = "TUN" ]; then
        tunnel=$(_fw_dns_detect_tunnel 2>/dev/null) || tunnel=""
    fi

    for token in "${tokens[@]}"; do
        [ -n "$token" ] || continue
        [ "$token" = "nameserver" ] && continue
        token="${token#[}"
        token="${token%]}"
        # The comparison below must run on a canonical address: "127.0.0.011"
        # reaches the same socket as "127.0.0.11" through libc, so the raw text
        # is refused when its notation is ambiguous instead of being guessed.
        if ! canonical=$(_fw_dns_normalize_target "$token"); then
            _fw_dns_log WARN "ignoring resolver $token: ambiguous IPv4 notation (leading zero) could name a different address"
            saw_ambiguous=1
            continue
        fi
        token="$canonical"
        if _fw_dns_is_embedded_resolver "$token"; then
            _fw_dns_log WARN "ignoring Docker's embedded resolver 127.0.0.11 as a DNS upstream"
            saw_embedded=1
            continue
        fi
        if [ "$captured" = "1" ] && _fw_dns_is_loopback "$token"; then
            _fw_dns_log WARN "ignoring captured loopback resolver $token (not reachable through the firewall boundary)"
            saw_embedded=1
            continue
        fi
        if _fw_dns_is_ipv4 "$token" || _fw_dns_is_ipv6 "$token"; then
            if _fw_dns_is_loopback "$token" && [ "$mode" = "SOCKS" ]; then
                _fw_dns_log WARN "ignoring loopback resolver $token in SOCKS mode (it would resolve on the proxy host)"
                continue
            fi
            if [ "$mode" = "TUN" ] && ! _fw_dns_is_loopback "$token"; then
                if ! _fw_dns_route_via_tunnel "$token" "$tunnel"; then
                    _fw_dns_log ERROR "resolver $token does not route through ${tunnel:-no tunnel}; refusing a direct DNS path"
                    continue
                fi
            fi
            case " $selected " in
                *" $token "*) continue ;;
            esac
            selected="${selected:+$selected }$token"
            continue
        fi
        if _fw_dns_is_hostname "$token"; then
            if [ "$mode" = "TUN" ]; then
                _fw_dns_log WARN "resolver $token is a hostname; TUN mode requires a numeric resolver (no recursive bootstrap)"
                saw_hostname=1
                continue
            fi
            case " $selected " in
                *" $token "*) continue ;;
            esac
            selected="${selected:+$selected }$token"
            continue
        fi
        _fw_dns_log WARN "ignoring invalid DNS resolver token: $token"
    done

    if [ -z "$selected" ]; then
        if [ "$saw_hostname" -eq 1 ]; then
            _fw_dns_log ERROR "no usable DNS resolver: hostname resolvers require SOCKS mode"
        elif [ "$saw_ambiguous" -eq 1 ]; then
            _fw_dns_log ERROR "no usable DNS resolver: ambiguous addresses were refused (leading zero notation)"
        elif [ "$saw_embedded" -eq 1 ]; then
            _fw_dns_log ERROR "no usable DNS resolver: only Docker's embedded resolver was captured (no fallback allowed)"
        else
            _fw_dns_log ERROR "no usable DNS resolver configured"
        fi
        return 1
    fi
    printf '%s' "$selected"
}

# ---------------------------------------------------------------------------
# Pidfile ownership
# ---------------------------------------------------------------------------

_fw_dns_pidfile_pid() { sed -n '1p' "$1" 2>/dev/null; }
_fw_dns_pidfile_spec() { sed -n '2p' "$1" 2>/dev/null; }
_fw_dns_pidfile_generation() { sed -n '3p' "$1" 2>/dev/null; }

_fw_dns_cmdline() {
    local pid="$1" root
    root="${FW_DNS_PROC:-/proc}"
    if [ -r "$root/$pid/cmdline" ]; then
        tr '\0' ' ' <"$root/$pid/cmdline" 2>/dev/null
        return 0
    fi
    ps -p "$pid" -o args= 2>/dev/null
}

_fw_dns_pid_owned() {
    local pid="$1" spec="$2" generation="$3"
    local cmdline root environ
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -gt 1 ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1

    cmdline=$(_fw_dns_cmdline "$pid")
    case "$cmdline" in
        *"$spec"*) ;;
        *) return 1 ;;
    esac

    root="${FW_DNS_PROC:-/proc}"
    if [ -n "$generation" ] && [ -r "$root/$pid/environ" ]; then
        environ=$(tr '\0' '\n' <"$root/$pid/environ" 2>/dev/null)
        printf '%s\n' "$environ" | grep -qx "FW_DNS_GENERATION=$generation" || return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Socket readiness
# ---------------------------------------------------------------------------

# _fw_dns_socket_present <udp|tcp> <ipv4|ipv6>
_fw_dns_socket_present() {
    local proto="$1" family="$2" root file addr port state
    root="${FW_DNS_PROC:-/proc}"
    port=$(printf '%04X' "$FW_DNS_PORT")

    case "$proto:$family" in
        tcp:ipv4) file=tcp; addr=0100007F; state=0A ;;
        tcp:ipv6) file=tcp6; addr=00000000000000000000000001000000; state=0A ;;
        udp:ipv4) file=udp; addr=0100007F; state=07 ;;
        udp:ipv6) file=udp6; addr=00000000000000000000000001000000; state=07 ;;
        *) return 1 ;;
    esac
    [ -r "$root/net/$file" ] || return 1
    awk -v a="$addr:$port" -v s="$state" '
        toupper($2) == toupper(a) && toupper($4) == toupper(s) { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$root/net/$file"
}

# _fw_dns_socket_inodes <udp|tcp> <ipv4|ipv6> — inodes of the listening sockets
# that currently own the configured loopback address/port.  The socket inode is
# the only stable link between the kernel socket table and a process descriptor
# table: an address/port pair alone cannot tell our listener from a process that
# grabbed the port in the window between the PID check and the socket check.
_fw_dns_socket_inodes() {
    local proto="$1" family="$2" root file addr port state
    root="${FW_DNS_PROC:-/proc}"
    port=$(printf '%04X' "$FW_DNS_PORT")

    case "$proto:$family" in
        tcp:ipv4) file=tcp; addr=0100007F; state=0A ;;
        tcp:ipv6) file=tcp6; addr=00000000000000000000000001000000; state=0A ;;
        udp:ipv4) file=udp; addr=0100007F; state=07 ;;
        udp:ipv6) file=udp6; addr=00000000000000000000000001000000; state=07 ;;
        *) return 1 ;;
    esac
    [ -r "$root/net/$file" ] || return 1
    awk -v a="$addr:$port" -v s="$state" '
        toupper($2) == toupper(a) && toupper($4) == toupper(s) && $10 != "" { print $10 }
    ' "$root/net/$file"
}

# _fw_dns_pid_socket_inodes <pid> — socket inodes reachable from the process
# descriptor table.  Fails when the table cannot be read: "could not look" is
# never treated as "owns it".
_fw_dns_pid_socket_inodes() {
    local pid="$1" root fd link inode seen=""
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    root="${FW_DNS_PROC:-/proc}"
    [ -d "$root/$pid/fd" ] || return 1
    for fd in "$root/$pid/fd"/*; do
        link=$(readlink -- "$fd" 2>/dev/null) || continue
        case "$link" in
            socket:\[*\])
                inode="${link#socket:[}"
                inode="${inode%]}"
                case "$inode" in
                    ''|*[!0-9]*) continue ;;
                esac
                printf '%s\n' "$inode"
                seen=1
                ;;
        esac
    done
    [ -n "$seen" ]
}

# _fw_dns_fd_ownership_verified <udp|tcp> <ipv4|ipv6> <pid> — the listener PID
# must hold a descriptor for the inode that owns the listening socket.  A
# restarted listener, a foreign process on the same address/port or an
# unreadable descriptor table all fail this check.
_fw_dns_fd_ownership_verified() {
    local proto="$1" family="$2" pid="$3" net_inodes pid_inodes inode
    net_inodes=$(_fw_dns_socket_inodes "$proto" "$family") || return 1
    [ -n "$net_inodes" ] || return 1
    pid_inodes=$(_fw_dns_pid_socket_inodes "$pid") || return 1
    [ -n "$pid_inodes" ] || return 1
    pid_inodes=$(printf '%s' "$pid_inodes" | tr '\n' ' ')
    for inode in $net_inodes; do
        case " $pid_inodes " in
            *" $inode "*) return 0 ;;
        esac
    done
    return 1
}

# _fw_dns_listener_verified <udp|tcp> <ipv4|ipv6> <pidfile-name> — readiness of
# one listener: the socket must be listening AND the recorded PID must own it.
# Every rejection is logged with its evidence so a stolen or restarted port is
# diagnosable instead of a silent "not ready".
_fw_dns_listener_verified() {
    local proto="$1" family="$2" name="$3" pid net_inodes held
    pid=$(_fw_dns_pidfile_pid "$(_fw_dns_state_file "$name.pid")")

    if ! _fw_dns_socket_present "$proto" "$family"; then
        _fw_dns_log WARN "DNS listener ${name}: no ${proto}/${family} socket on the owned address and port ${FW_DNS_PORT}"
        return 1
    fi
    if ! _fw_dns_fd_ownership_verified "$proto" "$family" "$pid"; then
        net_inodes=$(_fw_dns_socket_inodes "$proto" "$family" 2>/dev/null) || net_inodes=""
        held=$(_fw_dns_pid_socket_inodes "$pid" 2>/dev/null | tr '\n' ' ') || held=""
        _fw_dns_log ERROR "DNS listener ${name}: pid ${pid:-unknown} does not own the ${proto}/${family} socket on port ${FW_DNS_PORT} (socket inodes: ${net_inodes:-unavailable}; pid socket inodes: ${held:-unavailable}) — the proxy is not ready"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

_fw_dns_prepare_state() {
    local dir
    dir=$(_fw_dns_state_dir)
    mkdir -p "$dir" 2>/dev/null || {
        _fw_dns_log ERROR "cannot create DNS proxy state directory $dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || {
        _fw_dns_log ERROR "cannot secure DNS proxy state directory $dir"
        return 1
    }
    return 0
}

_fw_dns_pidfile_ok() {
    local name="$1" file pid spec generation
    file=$(_fw_dns_state_file "$name.pid")
    [ -r "$file" ] || return 1
    pid=$(_fw_dns_pidfile_pid "$file")
    spec=$(_fw_dns_pidfile_spec "$file")
    generation=$(_fw_dns_pidfile_generation "$file")
    [ -n "$spec" ] || return 1
    _fw_dns_pid_owned "$pid" "$spec" "$generation"
}

# fw_dns_ready — all four owned listeners are alive, bound on loopback AND still
# owned by the process recorded in their pidfile.  PID liveness and port
# listening are checked separately, so a restarted listener (or a foreign
# process that grabbed the port in the gap) is not enough to look ready: the
# socket inode must be reachable from the listener's own descriptor table.  An
# unverifiable descriptor table fails readiness instead of passing it.
fw_dns_ready() {
    local name
    [ -x "$(_fw_dns_handler_path)" ] || return 1
    for name in udp4 udp6 tcp4 tcp6; do
        _fw_dns_pidfile_ok "$name" || return 1
    done
    _fw_dns_listener_verified udp ipv4 udp4 || return 1
    _fw_dns_listener_verified udp ipv6 udp6 || return 1
    _fw_dns_listener_verified tcp ipv4 tcp4 || return 1
    _fw_dns_listener_verified tcp ipv6 tcp6 || return 1
    return 0
}

# fw_dns_stop — terminate only owned listeners; remove only verified pidfiles.
fw_dns_stop() {
    local dir name file pid spec generation deadline started rc=0
    dir=$(_fw_dns_state_dir)
    [ -d "$dir" ] || return 0
    deadline=$FW_DNS_STOP_DEADLINE

    for name in udp4 udp6 tcp4 tcp6; do
        file="$dir/$name.pid"
        [ -r "$file" ] || continue
        pid=$(_fw_dns_pidfile_pid "$file")
        spec=$(_fw_dns_pidfile_spec "$file")
        generation=$(_fw_dns_pidfile_generation "$file")

        if _fw_dns_pid_owned "$pid" "$spec" "$generation"; then
            kill -TERM "$pid" 2>/dev/null || true
            started=$(date +%s)
            while kill -0 "$pid" 2>/dev/null; do
                if [ $(( $(date +%s) - started )) -ge "$deadline" ]; then
                    kill -KILL "$pid" 2>/dev/null || true
                    break
                fi
                sleep 0.1
            done
        fi
        rm -f "$file" 2>/dev/null || rc=1
    done
    return "$rc"
}

# _fw_dns_launch <name> <socat-spec> <stream>
_fw_dns_launch() {
    local name="$1" spec="$2" stream="$3"
    local dir log pidfile tmp pid socat_bin handler generation

    dir=$(_fw_dns_state_dir)
    log="$dir/dns.log"
    pidfile="$dir/$name.pid"
    tmp="$pidfile.tmp.$$"
    socat_bin=$(_fw_dns_socat_bin) || return 1
    handler=$(_fw_dns_handler_path)
    generation=$(_fw_dns_generation)

    [ -x "$handler" ] || {
        _fw_dns_log ERROR "DNS query handler is missing or not executable: $handler"
        return 1
    }

    rm -f "$tmp" 2>/dev/null || true
    FW_DNS_STREAM="$stream" FW_DNS_GENERATION="$generation" \
        nohup "$socat_bin" -T "$FW_DNS_SOCAT_TIMEOUT" "$spec" "EXEC:$handler" \
        >>"$log" 2>&1 </dev/null &
    pid=$!

    (
        umask 077
        {
            printf '%s\n' "$pid"
            printf '%s\n' "$spec"
            printf '%s\n' "$generation"
        } >"$tmp"
    ) || {
        kill -TERM "$pid" 2>/dev/null || true
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    chmod 600 "$tmp" 2>/dev/null || {
        kill -TERM "$pid" 2>/dev/null || true
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    mv -f "$tmp" "$pidfile" || {
        kill -TERM "$pid" 2>/dev/null || true
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    return 0
}

_fw_dns_generation() {
    local a b
    a=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    b=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    printf '%s%s' "${a:-0}" "${b:-0}"
}

# _fw_dns_publish_upstreams <mode> <transport> <tunnel> <upstreams>
_fw_dns_publish_upstreams() {
    local dir tmp
    dir=$(_fw_dns_state_dir)
    tmp="$dir/upstreams.tmp.$$"
    rm -f "$tmp" 2>/dev/null || true
    (
        umask 077
        {
            printf 'FW_DNS_STATE_MODE=%s\n' "$1"
            printf 'FW_DNS_STATE_TRANSPORT=%s\n' "$2"
            printf 'FW_DNS_STATE_TUNNEL=%s\n' "$3"
            printf 'FW_DNS_STATE_UPSTREAMS=%s\n' "$4"
        } >"$tmp"
    ) || return 1
    chmod 600 "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    mv -f "$tmp" "$dir/upstreams" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    return 0
}

# fw_dns_start <TUN|SOCKS> — validate transport, start four listeners, wait
# for verified readiness, and roll everything back on failure.
fw_dns_start() {
    local mode transport upstreams tunnel="" proxy_host proxy_port handler
    local started now

    mode=$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]')
    case "$mode" in
        TUN|SOCKS) ;;
        *)
            _fw_dns_log ERROR "unsupported DNS proxy mode: ${1:-}"
            return 1
            ;;
    esac
    transport=$(printf '%s' "$mode" | tr '[:upper:]' '[:lower:]')
    [ "$mode" = "SOCKS" ] && transport=socks

    _fw_dns_prepare_state || return 1
    fw_dns_stop >/dev/null 2>&1 || true

    upstreams=$(_fw_dns_select_upstreams "$mode") || return 1

    if [ "$mode" = "TUN" ]; then
        local up
        for up in $upstreams; do
            if ! _fw_dns_is_loopback "$up"; then
                tunnel=$(_fw_dns_detect_tunnel 2>/dev/null) || tunnel=""
                [ -n "$tunnel" ] || {
                    _fw_dns_log ERROR "no verified tunnel interface for DNS resolver $up"
                    return 1
                }
                break
            fi
        done
    else
        proxy_host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
        proxy_port="${ADGUARD_SOCKS5_PORT:-1080}"
        _fw_dns_is_loopback "$proxy_host" || {
            _fw_dns_log ERROR "SOCKS5 proxy $proxy_host is not loopback; refusing a non-local proxy"
            return 1
        }
        case "$proxy_port" in
            ''|*[!0-9]*) _fw_dns_log ERROR "invalid SOCKS5 proxy port"; return 1 ;;
        esac
        [ "$proxy_port" -ge 1 ] && [ "$proxy_port" -le 65535 ] || {
            _fw_dns_log ERROR "SOCKS5 proxy port is out of range"
            return 1
        }
        if { [ -n "${ADGUARD_SOCKS5_USERNAME:-}" ] && [ -z "${ADGUARD_SOCKS5_PASSWORD:-}" ]; } || \
           { [ -z "${ADGUARD_SOCKS5_USERNAME:-}" ] && [ -n "${ADGUARD_SOCKS5_PASSWORD:-}" ]; }; then
            _fw_dns_log ERROR "SOCKS5 username/password must be configured together"
            return 1
        fi
        export ADGUARD_SOCKS5_HOST ADGUARD_SOCKS5_PORT
        export ADGUARD_SOCKS5_USERNAME ADGUARD_SOCKS5_PASSWORD
    fi

    handler=$(_fw_dns_handler_path)
    [ -x "$handler" ] || {
        _fw_dns_log ERROR "DNS query handler is missing or not executable: $handler"
        return 1
    }
    _fw_dns_socat_bin >/dev/null || {
        _fw_dns_log ERROR "socat is required to listen on loopback UDP/TCP for DNS; install the socat package"
        return 1
    }

    # Environment inherited by every socat listener and its handler.  No
    # credentials are ever placed in argv; they arrive through the environment.
    export FW_DNS_MODE="$mode"
    export FW_DNS_TRANSPORT="$transport"
    export FW_DNS_TUNNEL="$tunnel"
    export FW_DNS_UPSTREAMS_EFFECTIVE="$upstreams"
    export FW_DNS_UPSTREAM_PORT
    export FW_DNS_PORT
    export FW_DNS_QUERY_TIMEOUT FW_DNS_DEADLINE
    if [ -n "${FW_DNS_ROUTE_GET:-}" ]; then
        export FW_DNS_ROUTE_GET
    fi
    if [ -n "${FW_DNS_DEBUG:-}" ]; then
        export FW_DNS_DEBUG
    fi

    : >"$(_fw_dns_state_file dns.log)" 2>/dev/null || {
        _fw_dns_log ERROR "cannot create the DNS proxy log"
        return 1
    }
    chmod 600 "$(_fw_dns_state_file dns.log)" 2>/dev/null || true
    _fw_dns_publish_upstreams "$mode" "$transport" "$tunnel" "$upstreams" || {
        _fw_dns_log ERROR "cannot publish the DNS upstream state"
        return 1
    }

    _fw_dns_launch udp4 "UDP4-LISTEN:$FW_DNS_PORT,bind=$FW_DNS_IPV4,fork,reuseaddr" udp || {
        fw_dns_stop >/dev/null 2>&1 || true
        return 1
    }
    _fw_dns_launch udp6 "UDP6-LISTEN:$FW_DNS_PORT,bind=[$FW_DNS_IPV6],fork,reuseaddr" udp || {
        fw_dns_stop >/dev/null 2>&1 || true
        return 1
    }
    _fw_dns_launch tcp4 "TCP4-LISTEN:$FW_DNS_PORT,bind=$FW_DNS_IPV4,fork,reuseaddr" tcp || {
        fw_dns_stop >/dev/null 2>&1 || true
        return 1
    }
    _fw_dns_launch tcp6 "TCP6-LISTEN:$FW_DNS_PORT,bind=[$FW_DNS_IPV6],fork,reuseaddr" tcp || {
        fw_dns_stop >/dev/null 2>&1 || true
        return 1
    }

    started=$(date +%s)
    while :; do
        if fw_dns_ready >/dev/null 2>&1; then
            _fw_dns_log INFO "DNS proxy ready on 127.0.0.1:${FW_DNS_PORT} and [::1]:${FW_DNS_PORT} (${mode})"
            return 0
        fi
        now=$(date +%s)
        if [ $((now - started)) -ge "$FW_DNS_START_DEADLINE" ]; then
            break
        fi
        sleep 0.1
    done

    _fw_dns_log ERROR "DNS proxy did not become ready; stopping owned listeners"
    fw_dns_stop >/dev/null 2>&1 || true
    return 1
}

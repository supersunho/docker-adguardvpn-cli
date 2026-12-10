#!/bin/bash
#
# AdGuard VPN -- Preventive firewall: verified CLI endpoint discovery.
#
# Prefer a remote socket owned by the AdGuard CLI executable. When the kernel
# denies access to its process descriptors, use established sockets attributed
# by the kernel to the exact trusted gateway cgroup.
#
# Canonical endpoint context (one tuple per line, sorted, no secrets):
#
#   <proto> <family> <address> <port>
#
# The same context is persisted atomically in private state so independent
# shells (init/PID1, healthcheck) derive an identical context through
# fw_endpoints_load instead of depending on ephemeral shell arrays.
#
# Explicit configuration: ADGUARD_FIREWALL_ENDPOINTS stays comma separated and
# remains backward compatible with bare IP addresses.  Grammar per entry:
#
#   ADDRESS                     bare address: port 443, protocol derived from
#                               ADGUARD_PROTOCOL (auto -> tcp and udp)
#   ADDRESS/PROTO               PROTO is tcp|udp, port 443
#   ADDRESS/PROTO:PORT
#   ADDRESS:PORT                IPv4 only; IPv6 needs brackets or /PROTO
#   [IPv6]  [IPv6]/PROTO  [IPv6]/PROTO:PORT  [IPv6]:PORT
#
# Discovery keeps a bounded union: an endpoint observed earlier stays allowed
# for FW_ENDPOINTS_TTL seconds after it was last seen, so a control-channel
# race cannot strip a live allow between installs.  Entries are pruned only
# after that deadline.  State writes are atomic.
#
# Depends on firewall_policy.sh for address validation helpers.

_FW_ENDPOINTS_TTL="${FW_ENDPOINTS_TTL:-300}"
_FW_ENDPOINTS_CLI_NAME="${FW_ENDPOINTS_CLI_NAME:-adguardvpn-cli}"

# _fw_endpoints_proc_root — resolution happens at call time so a caller (or a
# test fixture) can point discovery at a different proc tree.
_fw_endpoints_proc_root() {
    printf '%s' "${FW_ENDPOINTS_PROC:-/proc}"
}

_fw_endpoints_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

# _fw_endpoints_state_file — private endpoint context file.
fw_endpoints_state_file() {
    if [ -n "${FW_ENDPOINTS_STATE_FILE:-}" ]; then
        printf '%s' "$FW_ENDPOINTS_STATE_FILE"
        return 0
    fi
    printf '%s/endpoints.state' \
        "${FW_ENDPOINTS_STATE_DIR:-${FW_APPLY_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/home/appuser}/.local/state}/adguardvpn-cli/firewall}}"
}

# _fw_endpoints_hex_addr <family> <hex> — decode /proc/net/{tcp,udp}[6] address.
# The kernel prints little-endian 32-bit words: IPv4 is one word, IPv6 is four.
_fw_endpoints_hex_addr() {
    local family="$1" hex="$2" i chunk w1 w2

    case "$family" in
        ipv4)
            [ "${#hex}" -eq 8 ] || return 1
            printf '%d.%d.%d.%d' \
                "$((16#${hex:6:2}))" "$((16#${hex:4:2}))" \
                "$((16#${hex:2:2}))" "$((16#${hex:0:2}))"
            ;;
        ipv6)
            [ "${#hex}" -eq 32 ] || return 1
            local out=""
            for i in 0 1 2 3; do
                chunk="${hex:$((i * 8)):8}"
                # Each 32-bit word is stored little endian, so its two
                # 16-bit halves print as byte-reversed hex pairs.
                w1="$((16#${chunk:6:2}${chunk:4:2}))"
                w2="$((16#${chunk:2:2}${chunk:0:2}))"
                if [ "$i" -eq 0 ]; then
                    out=$(printf '%04x:%04x' "$w1" "$w2")
                else
                    out=$(printf '%s:%04x:%04x' "$out" "$w1" "$w2")
                fi
            done
            printf '%s' "$out"
            ;;
        *) return 1 ;;
    esac
}

# _fw_endpoints_normalize_addr <family> <addr> — canonicalize an IPv4-mapped
# IPv6 address (::ffff:a.b.c.d) to plain IPv4.  The kernel reports an IPv4
# connection of a dual-stack client on tcp6/udp6 as a mapped address, so both
# discovery paths normalize before they validate and build a tuple: the
# resulting `ip daddr` rule then matches the IPv4 packet that is really sent,
# instead of an `ip6 daddr ::ffff:...` rule that never matches it.
# Sets _FW_ENDPOINTS_NORM_FAMILY and _FW_ENDPOINTS_NORM_ADDR; anything that is
# not IPv4-mapped is returned unchanged.
_fw_endpoints_normalize_addr() {
    local family="${1:-}" addr="${2:-}" last prefix hi lo
    local IFS=$' \t\n'
    local -a words=()

    _FW_ENDPOINTS_NORM_FAMILY="$family"
    _FW_ENDPOINTS_NORM_ADDR="$addr"
    [ "$family" = "ipv6" ] || return 0

    # Dotted-quad tail: the ::ffff:a.b.c.d spelling, compressed or not.
    case "$addr" in
        *:*.*)
            last="${addr##*:}"
            prefix="${addr%"$last"}"
            prefix="${prefix%:}"
            case "$prefix" in
                ::[fF][fF][fF][fF]|0:0:0:0:0:[fF][fF][fF][fF]) ;;
                *) return 0 ;;
            esac
            _fw_policy_v4_to_int "$last" >/dev/null || return 0
            _FW_ENDPOINTS_NORM_FAMILY="ipv4"
            _FW_ENDPOINTS_NORM_ADDR="$last"
            return 0
            ;;
    esac

    # Hexadecimal words: /proc/net/tcp6 stores ::ffff:a.b.c.d as
    # 0000:0000:0000:0000:0000:ffff:WWWW:XXXX.
    read -r -a words <<<"$(_fw_policy_v6_to_words "$addr")" || return 0
    [ "${#words[@]}" -eq 8 ] || return 0
    [ "${words[0]}${words[1]}${words[2]}${words[3]}${words[4]}" = "00000000000000000000" ] || return 0
    [ "${words[5]}" = "ffff" ] || return 0
    hi=$(( 16#${words[6]} ))
    lo=$(( 16#${words[7]} ))
    _FW_ENDPOINTS_NORM_FAMILY="ipv4"
    _FW_ENDPOINTS_NORM_ADDR=$(printf '%d.%d.%d.%d' \
        "$(( hi >> 8 ))" "$(( hi & 255 ))" "$(( lo >> 8 ))" "$(( lo & 255 ))")
    return 0
}

# fw_endpoint_validate_tuple <proto> <family> <addr> <port>
fw_endpoint_validate_tuple() {
    local proto="$1" family="$2" addr="$3" port="$4"

    case "$proto" in
        tcp|udp) ;;
        *) return 1 ;;
    esac
    case "$family" in
        ipv4) _fw_policy_v4_to_int "$addr" >/dev/null || return 1 ;;
        ipv6) _fw_policy_v6_to_words "$addr" >/dev/null || return 1 ;;
        *) return 1 ;;
    esac
    _fw_policy_is_port "$port" || return 1
    _fw_policy_is_unicast "$addr" || return 1
    _fw_policy_is_loopback "$addr" && return 1
    return 0
}

# fw_endpoint_parse_line <line> — validate one context line and set
# _FW_EP_PROTO/_FW_EP_FAMILY/_FW_EP_ADDR/_FW_EP_PORT.
fw_endpoint_parse_line() {
    local proto family addr port extra
    read -r proto family addr port extra <<<"$1" || return 1
    [ -z "${extra:-}" ] || return 1
    [ -n "$addr" ] && [ -n "$port" ] || return 1
    fw_endpoint_validate_tuple "$proto" "$family" "$addr" "$port" || return 1
    _FW_EP_PROTO="$proto"
    _FW_EP_FAMILY="$family"
    _FW_EP_ADDR="$addr"
    _FW_EP_PORT="$port"
    return 0
}

# Procfs checks UID and GID. The privileged CLI can run with either the
# gateway group or root's group, depending on how its daemon was launched.
_fw_endpoints_root_read() {
    local dir="$1" uid gid
    shift
    read -r uid gid < <(awk '/^Uid:/{u=$2} /^Gid:/{g=$2} END{print u,g}' "$dir/status") || return 1
    [[ $uid == 0 && $gid =~ ^[0-9]+$ ]] || return 1
    if (( EUID == 0 )); then
        /usr/bin/setpriv --regid "$gid" --clear-groups "$@"
    else
        sudo -n -- /usr/bin/setpriv --regid "$gid" --clear-groups "$@"
    fi
}

# _fw_endpoints_cli_pids — PIDs whose executable is the AdGuard CLI.
_fw_endpoints_cli_pids() {
    local dir pid exe base root comm
    root=$(_fw_endpoints_proc_root)
    for dir in "$root"/[0-9]*; do
        [ -d "$dir" ] || continue
        pid="${dir##*/}"
        if ! exe=$(readlink "$dir/exe" 2>/dev/null); then
            if [ "$root" != /proc ] || ! read -r comm <"$dir/comm" 2>/dev/null; then
                continue
            fi
            case "$comm" in
                "$_FW_ENDPOINTS_CLI_NAME"|adguardvpn-cli|adguardvpn_cli) ;;
                *) continue ;;
            esac
            exe=$(_fw_endpoints_root_read "$dir" /usr/bin/readlink "$dir/exe" 2>/dev/null) || continue
        fi
        base="${exe##*/}"
        base="${base% (deleted)}"
        case "$base" in
            "$_FW_ENDPOINTS_CLI_NAME"|adguardvpn-cli|adguardvpn_cli) printf '%s\n' "$pid" ;;
        esac
    done | sort -u
}

# _fw_endpoints_pid_inodes <pid> — socket inodes owned by that PID's FDs.
_fw_endpoints_pid_inodes() {
    local pid="$1" fd target root
    root=$(_fw_endpoints_proc_root)
    {
        if [ "$root" = /proc ] && ! readlink "$root/$pid/exe" >/dev/null 2>&1; then
            _fw_endpoints_root_read "$root/$pid" /usr/bin/find "$root/$pid/fd" -maxdepth 1 -type l \
                -lname 'socket:\[*\]' -printf '%l\n' 2>/dev/null || true
        else
            for fd in "$root/$pid/fd"/*; do
                [ -L "$fd" ] || continue
                readlink "$fd" 2>/dev/null || continue
            done
        fi
    } | while IFS= read -r target; do
        if [[ $target =~ ^socket:\[([0-9]+)\]$ ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
        fi
    done | sort -u
}

# _fw_endpoints_scan_net <file> <proto> <family> — emit tuples whose inode is
# in the trusted set (associative array _FW_EP_INODES).
_fw_endpoints_scan_net() {
    local file="$1" proto="$2" family="$3" line addr_hex port_hex addr port
    local nfamily naddr
    local -a f=()

    [ -r "$file" ] || return 0
    while IFS= read -r line; do
        f=()
        read -r -a f <<<"$line"
        [ "${#f[@]}" -ge 10 ] || continue
        [ "${f[0]}" = "sl" ] && continue
        # 01 = ESTABLISHED (connected) for TCP and for connected UDP (QUIC).
        [ "${f[3]}" = "01" ] || continue
        [ -n "${_FW_EP_INODES[${f[9]}]:-}" ] || continue

        addr_hex="${f[2]%%:*}"
        port_hex="${f[2]##*:}"
        port=$((16#$port_hex))
        [ "$port" -gt 0 ] || continue
        addr=$(_fw_endpoints_hex_addr "$family" "$addr_hex") || continue
        _fw_endpoints_normalize_addr "$family" "$addr"
        nfamily="$_FW_ENDPOINTS_NORM_FAMILY"
        naddr="$_FW_ENDPOINTS_NORM_ADDR"
        [ "$naddr" = "0.0.0.0" ] && continue
        [ "$naddr" = "::" ] && continue
        _fw_policy_is_loopback "$naddr" && continue
        _fw_policy_is_unicast "$naddr" || continue
        printf '%s %s %s %s\n' "$proto" "$nfamily" "$naddr" "$port"
    done <"$file"
}

_fw_endpoints_discover_gateway() {
    local cgroup sockets proto peer addr port family
    declare -F fw_lifecycle_cgroup >/dev/null || return 0
    cgroup=$(fw_lifecycle_cgroup) || return 0
    [[ $cgroup == /* && $cgroup != / ]] || return 0
    sockets=$(LC_ALL=C ss -H -n -t -u --cgroup 2>/dev/null) || return 0

    while read -r proto peer; do
        [ -n "$peer" ] || continue
        port=${peer##*:}
        addr=${peer%:*}
        addr=${addr#\[}
        addr=${addr%\]}
        case "$addr" in
            *:*) family=ipv6 ;;
            *) family=ipv4 ;;
        esac
        # ss reports an IPv4 peer of a dual-stack socket as [::ffff:a.b.c.d]:
        # normalize it with the same function the /proc path uses, so both
        # collectors emit one canonical tuple per connection.
        _fw_endpoints_normalize_addr "$family" "$addr"
        family="$_FW_ENDPOINTS_NORM_FAMILY"
        addr="$_FW_ENDPOINTS_NORM_ADDR"
        fw_endpoint_validate_tuple "$proto" "$family" "$addr" "$port" || continue
        printf '%s %s %s %s\n' "$proto" "$family" "$addr" "$port"
    done < <(awk -v scope="cgroup:$cgroup" '
        $2 == "ESTAB" && ($1 == "tcp" || $1 == "udp") {
            for (i = 7; i <= NF; i++) if ($i == scope) {print $1, $6; break}
        }' <<<"$sockets") | sort -u
}

# fw_endpoints_discover — prefer process ownership, then gateway ownership.
fw_endpoints_discover() {
    local root pid inodes discovered
    root=$(_fw_endpoints_proc_root)

    [ -d "$root" ] || {
        _fw_endpoints_log ERROR "endpoint discovery unavailable: $root missing"
        return 1
    }
    declare -A _FW_EP_INODES=()

    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        inodes=$(_fw_endpoints_pid_inodes "$pid")
        [ -n "$inodes" ] || continue
        while IFS= read -r inode; do
            [ -n "$inode" ] && _FW_EP_INODES[$inode]=1
        done <<<"$inodes"
    done < <(_fw_endpoints_cli_pids)

    discovered=$({
        _fw_endpoints_scan_net "$root/net/tcp" tcp ipv4
        _fw_endpoints_scan_net "$root/net/tcp6" tcp ipv6
        _fw_endpoints_scan_net "$root/net/udp" udp ipv4
        _fw_endpoints_scan_net "$root/net/udp6" udp ipv6
    } | sort -u) || return 1
    if [ -n "$discovered" ]; then
        printf '%s\n' "$discovered"
    elif [ "$root" = /proc ]; then
        _fw_endpoints_discover_gateway
    fi
    unset _FW_EP_INODES
    return 0
}

# _fw_endpoints_trim <value>
_fw_endpoints_trim() {
    local v="$1"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

# _fw_endpoints_protocols_for_config — bare addresses follow ADGUARD_PROTOCOL.
_fw_endpoints_protocols_for_config() {
    case "$(printf '%s' "${ADGUARD_PROTOCOL:-auto}" | tr '[:upper:]' '[:lower:]')" in
        tcp) printf 'tcp\n' ;;
        quic) printf 'udp\n' ;;
        *) printf 'tcp\nudp\n' ;;
    esac
}

# _fw_endpoints_emit_explicit_entry <entry> — parse one configured entry.
_fw_endpoints_emit_explicit_entry() {
    local entry addr rest proto port family
    entry=$(_fw_endpoints_trim "$1")
    [ -n "$entry" ] || return 0

    addr=""
    rest=""
    if [ "${entry#\[}" != "$entry" ]; then
        case "$entry" in
            \[*\]) addr="${entry:1:${#entry}-2}" ;;
            \[*\]*) addr="${entry%%]*}"; addr="${addr#\[}"; rest="${entry#*]}" ;;
            *) return 1 ;;
        esac
        family="ipv6"
    else
        case "$entry" in
            */*) addr="${entry%%/*}"; rest="/${entry#*/}" ;;
            *:*:*)
                # IPv6 literal without brackets; no port can be appended.
                addr="$entry"
                ;;
            *:*)
                addr="${entry%%:*}"
                rest=":${entry#*:}"
                ;;
            *) addr="$entry" ;;
        esac
        case "$addr" in
            *:*) family="ipv6" ;;
            *) family="ipv4" ;;
        esac
    fi

    if [ "$family" = "ipv4" ]; then
        _fw_policy_v4_to_int "$addr" >/dev/null || return 1
    else
        _fw_policy_v6_to_words "$addr" >/dev/null || return 1
    fi
    _fw_policy_is_unicast "$addr" || return 1
    _fw_policy_is_loopback "$addr" && return 1

    proto=""
    port=""
    case "$rest" in
        "")
            ;;
        /*)
            rest="${rest#/}"
            case "$rest" in
                *:*) proto="${rest%%:*}"; port="${rest#*:}" ;;
                *) proto="$rest" ;;
            esac
            ;;
        :*)
            port="${rest#:}"
            ;;
        *)
            return 1
            ;;
    esac
    port="${port:-443}"

    local p
    if [ -n "$proto" ]; then
        case "$proto" in
            tcp|udp) ;;
            *) return 1 ;;
        esac
        _fw_policy_is_port "$port" || return 1
        printf '%s %s %s %s\n' "$proto" "$family" "$addr" "$port"
        return 0
    fi

    _fw_policy_is_port "$port" || return 1
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        printf '%s %s %s %s\n' "$p" "$family" "$addr" "$port"
    done < <(_fw_endpoints_protocols_for_config)
    return 0
}

# fw_endpoints_explicit — configured endpoints as canonical tuples.
fw_endpoints_explicit() {
    local raw="${ADGUARD_FIREWALL_ENDPOINTS:-}" entry parsed out=""
    [ -n "$raw" ] || return 0
    while IFS= read -r entry; do
        parsed=$(_fw_endpoints_emit_explicit_entry "$entry") || {
            _fw_endpoints_log ERROR "invalid ADGUARD_FIREWALL_ENDPOINTS entry: $entry"
            return 1
        }
        [ -n "$parsed" ] && out+="$parsed"$'\n'
    done < <(printf '%s\n' "$raw" | tr ',' '\n')
    [ -n "$out" ] || return 0
    printf '%s' "$out" | sort -u
    return 0
}

# fw_endpoints_load — derive the persisted canonical context into
# FW_ENDPOINT_CONTEXT.  Read-only and independent of the caller's shell.
fw_endpoints_load() {
    local file line out=""
    file=$(fw_endpoints_state_file)

    if [ -r "$file" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            # State lines append first_seen/last_seen; keep the tuple only.
            line=$(printf '%s\n' "$line" | awk 'NF>=4 {print $1" "$2" "$3" "$4}')
            fw_endpoint_parse_line "$line" || continue
            out+="${_FW_EP_PROTO} ${_FW_EP_FAMILY} ${_FW_EP_ADDR} ${_FW_EP_PORT}"$'\n'
        done <"$file"
        FW_ENDPOINT_CONTEXT=$(printf '%s' "$out" | sort -u)
    fi
    return 0
}

# fw_endpoints_effective — persisted verified tuples plus explicit config.
fw_endpoints_effective() {
    local ctx="${FW_ENDPOINT_CONTEXT:-}" explicit
    if [ -n "$ctx" ]; then
        while IFS= read -r line; do
            fw_endpoint_parse_line "$line" || {
                _fw_endpoints_log ERROR "invalid endpoint context line: $line"
                return 1
            }
        done <<<"$ctx"
    fi
    explicit=$(fw_endpoints_explicit) || return 1
    {
        [ -n "$ctx" ] && printf '%s\n' "$ctx"
        [ -n "$explicit" ] && printf '%s\n' "$explicit"
        true
    } | sort -u
    return 0
}

# fw_endpoints_refresh — union -> verify -> prune, then publish atomically.
# A forked CLI needs a moment before its sockets appear in this netns, so a
# bounded number of observation passes runs before the caller fails closed.
fw_endpoints_refresh() {
    local file dir tmp now discovered line key attempt
    file=$(fw_endpoints_state_file)
    dir="${file%/*}"
    now=$(date +%s 2>/dev/null) || return 1

    for attempt in 1 2 3 4 5; do
        discovered=$(fw_endpoints_discover) || return 1
        if [ -n "$discovered" ] || [ -n "${ADGUARD_FIREWALL_ENDPOINTS:-}" ]; then
            break
        fi
        sleep 1 &
        wait "$!" 2>/dev/null || true
        now=$(date +%s 2>/dev/null) || return 1
    done

    declare -A first=() last=()
    if [ -r "$file" ]; then
        local p f a pt fs ls
        while read -r p f a pt fs ls; do
            [ -n "$ls" ] || continue
            key="$p $f $a $pt"
            first[$key]="${first[$key]:-$fs}"
            last[$key]="$ls"
        done <"$file"
    fi

    local dproto dfamily daddr dport
    while read -r dproto dfamily daddr dport; do
        [ -n "$dport" ] || continue
        fw_endpoint_validate_tuple "$dproto" "$dfamily" "$daddr" "$dport" || continue
        key="$dproto $dfamily $daddr $dport"
        first[$key]="${first[$key]:-$now}"
        last[$key]="$now"
    done <<<"$discovered"

    local body=""
    local -a keys=()
    for key in "${!first[@]}"; do
        keys+=("$key")
    done
    if [ "${#keys[@]}" -gt 0 ]; then
        local lastseen
        while IFS= read -r key; do
            [ -n "$key" ] || continue
            lastseen=${last[$key]}
            [ -n "$lastseen" ] || continue
            if [ $((now - lastseen)) -gt "$_FW_ENDPOINTS_TTL" ]; then
                continue
            fi
            body+="$key ${first[$key]} ${lastseen}"$'\n'
        done < <(printf '%s\n' "${keys[@]}" | sort)
    fi

    mkdir -p "$dir" 2>/dev/null || {
        _fw_endpoints_log ERROR "cannot create endpoint state directory $dir"
        return 1
    }
    chmod 700 "$dir" 2>/dev/null || true
    tmp="${file}.tmp.$$"
    rm -f "$tmp" 2>/dev/null || true
    (umask 077; : >"$tmp") || {
        _fw_endpoints_log ERROR "cannot create endpoint state file $tmp"
        return 1
    }
    printf '%s' "$body" >"$tmp" || {
        rm -f "$tmp" 2>/dev/null || true
        _fw_endpoints_log ERROR "cannot write endpoint state file $tmp"
        return 1
    }
    chmod 600 "$tmp" 2>/dev/null || {
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    mv -f "$tmp" "$file" || {
        rm -f "$tmp" 2>/dev/null || true
        _fw_endpoints_log ERROR "cannot publish endpoint state file $file"
        return 1
    }

    FW_ENDPOINT_CONTEXT=$(printf '%s' "$body" | awk 'NF>=4 {print $1" "$2" "$3" "$4}' | sort -u)
    unset first last
    return 0
}

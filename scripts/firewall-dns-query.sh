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
# The worker is standalone apart from scripts/lib/dns_address.sh: the canonical
# upstream address parser (and the Docker embedded-resolver guard) is shared
# with firewall_dns.sh so the configuration path and the query path can never
# disagree about which address an upstream names.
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

set -euo pipefail

_fw_dns_qlog() {
    printf '[firewall_dns_query] %s\n' "$*" >&2
}

# Optional diagnostics; never includes payload bytes or credentials.
_fw_dns_dbg() {
    [ "${FW_DNS_DEBUG:-0}" = "1" ] || return 0
    printf '[firewall_dns_query][debug] %s\n' "$*" >&2
}

# Canonical upstream address parsing is shared with the firewall DNS lifecycle
# module (scripts/lib/firewall_dns.sh) so the configuration path and the query
# path can never disagree about which address an upstream names.  scripts/utils.sh
# registers that module for the loader path; this worker is standalone (socat
# execs it directly and it never loads scripts/utils.sh), so it loads the module
# itself instead of relying on that load order.
_fw_dns_addr_dir="${0%/*}"
[ "$_fw_dns_addr_dir" != "$0" ] || _fw_dns_addr_dir="."
# shellcheck source=lib/dns_address.sh
source "${_fw_dns_addr_dir}/lib/dns_address.sh" || {
    _fw_dns_qlog ERROR "cannot load the shared DNS address module"
    exit 1
}
unset _fw_dns_addr_dir

# _fw_dns_decimal <value> <fallback> — normalise a non-negative decimal knob.
# Config validation accepts a leading zero ("08"), but bash reads that form as
# an invalid octal literal inside $(( ... )) and aborts the worker.  The knob
# is re-read as base 10 here, at the point of use, instead of trusting the
# schema.  Anything that is not a short run of digits falls back to the default.
_fw_dns_decimal() {
    local v="${1:-}" fallback="${2:-}"
    case "$v" in
        ''|*[!0-9]*) printf '%s' "$fallback"; return 0 ;;
    esac
    while :; do
        case "$v" in
            0?*) v="${v#0}" ;;
            *) break ;;
        esac
    done
    [ "${#v}" -le 6 ] || v="$fallback"
    printf '%s' "$v"
}

FW_DNS_QUERY_TIMEOUT=$(_fw_dns_decimal "${FW_DNS_QUERY_TIMEOUT:-3}" 3)
FW_DNS_DEADLINE=$(_fw_dns_decimal "${FW_DNS_DEADLINE:-6}" 6)
FW_DNS_UPSTREAM_PORT=$(_fw_dns_decimal "${FW_DNS_UPSTREAM_PORT:-53}" 53)
FW_DNS_SOCKS_RESOLVER_PORT=$(_fw_dns_decimal "${FW_DNS_SOCKS_RESOLVER_PORT:-53}" 53)

[ "$FW_DNS_QUERY_TIMEOUT" -ge 1 ] || FW_DNS_QUERY_TIMEOUT=1
[ "$FW_DNS_DEADLINE" -ge 1 ] || FW_DNS_DEADLINE=1

# Whole-request wall clock.  The watchdog below enforces it; this clock lets the
# transports split what is left between the resolvers that are still untried
# instead of letting one stalled resolver consume all of it.
_FW_DNS_STARTED=${SECONDS:-0}
_FW_DNS_LIMIT="$FW_DNS_DEADLINE"

# Every deadline in this worker is enforced by its own timer process: a
# timeout(1) wrapper around the script intercepts the signals sent to it (socat
# and the tests signal the worker) and its group deadline can stall outright
# when this shell toggles job control, which left requests running for minutes
# past their deadline.  Nothing here depends on that tool any more.

umask 077
_TMP=$(mktemp -d "${TMPDIR:-/tmp}/adguardvpn-dns-query.XXXXXX") || {
    _fw_dns_qlog ERROR "cannot create private query workspace"
    exit 1
}

# Every resolver attempt runs in its own process group so that cancellation can
# reach the whole attempt (the step process plus the connect/dd it started) and
# not just its leader.  Job control is enabled only around that spawn (see
# _fw_dns_attempt_run): a global `set -m` would also put every foreground child
# of this worker -- the request read above all -- in its own group, where the
# watchdog's group signal could no longer reach it.
_FW_DNS_ATTEMPT_PID=""
_FW_DNS_WATCHER_PID=""
_FW_DNS_DEADLINE_PID=""

# 1 from just before a spawn until both spawned pids are recorded, so the
# cleanup trap can sweep the process tree across the registration window.
_FW_DNS_ATTEMPT_OPEN=0

# _fw_dns_pgid_of <pid> — process group of one pid, empty when it is gone.
# shellcheck disable=SC2009 # pgrep cannot report the process group
_fw_dns_pgid_of() {
    ps -A -o pid=,pgid= 2>/dev/null | awk -v p="$1" '$1 == p {print $2; exit}'
}

# _fw_dns_kill_tree <pid> — KILL the process, and its process group only when it
# really leads one.  The pid kill always runs: a host where job control never
# took effect gives the child no group of its own, and signalling a group id
# that is not the child's own could hit an unrelated group.
_fw_dns_kill_tree() {
    local pid="$1" pgid
    [ -n "$pid" ] || return 0
    # Read the group first: once the leader is gone its pid no longer resolves,
    # and the group kill would silently skip everything it left behind.
    pgid=$(_fw_dns_pgid_of "$pid")
    kill -KILL "$pid" 2>/dev/null || true
    if [ -n "$pgid" ] && [ "$pgid" = "$pid" ]; then
        kill -KILL -- "-$pid" 2>/dev/null || true
    fi
    return 0
}

# _fw_dns_descendant_pids — every descendant of this worker.  A blocked reader
# lives in the worker's own process group, so the deadline timer needs the pids,
# not just the groups.
# shellcheck disable=SC2009 # pgrep cannot walk the tree
_fw_dns_descendant_pids() {
    ps -A -o pid=,ppid= 2>/dev/null | awk -v me="$$" '
        { n++; pid[n] = $1; parent[$1] = $2 }
        END {
            for (i = 1; i <= n; i++) {
                q = pid[i]
                for (d = 0; d < 32 && q != 0; d++) {
                    if (q == me) { print pid[i]; break }
                    q = parent[q]
                }
            }
        }'
}

# _fw_dns_descendant_groups — every process group used by a descendant of this
# worker, except the worker's own.  A cancellation that lands between a spawn
# and the moment its pid can be recorded leaves a group this process cannot
# name; this is how the cleanup trap still finds and reaps it.  One ps call, and
# only on that boundary -- the normal path never pays for it.
# shellcheck disable=SC2329 # called from the cleanup trap
_fw_dns_descendant_groups() {
    ps -A -o pid=,ppid=,pgid= 2>/dev/null | awk -v me="$$" '
        { n++; pid[n] = $1; parent[$1] = $2; group[$1] = $3 }
        END {
            self = group[me]
            for (i = 1; i <= n; i++) {
                p = pid[i]
                q = p
                for (d = 0; d < 32 && q != 0; d++) {
                    if (q == me) {
                        if (group[p] != "" && group[p] != self) print group[p]
                        break
                    }
                    q = parent[q]
                }
            }
        }' | sort -u
}

# Invoked from the EXIT/INT/TERM/HUP traps below; shellcheck cannot see that.
# Re-entrant and idempotent: a second signal must not interrupt the reaping, and
# the pids are only forgotten once their groups are gone and reaped.
# shellcheck disable=SC2329
_fw_dns_cleanup() {
    trap '' INT TERM HUP
    local g

    if [ -n "$_FW_DNS_DEADLINE_PID" ]; then
        _fw_dns_kill_tree "$_FW_DNS_DEADLINE_PID"
        wait "$_FW_DNS_DEADLINE_PID" 2>/dev/null || true
        _FW_DNS_DEADLINE_PID=""
    fi

    if [ -n "$_FW_DNS_ATTEMPT_PID" ]; then
        _fw_dns_kill_tree "$_FW_DNS_ATTEMPT_PID"
    fi
    if [ -n "$_FW_DNS_WATCHER_PID" ]; then
        _fw_dns_kill_tree "$_FW_DNS_WATCHER_PID"
    fi
    # Whatever the recorded pids and groups missed -- a child forked a moment
    # before its pid was recorded, or one that never got a group of its own --
    # still has to go: reap the tree itself, by pid, and then any group it used.
    for _p in $(_fw_dns_descendant_pids); do
        [ "$_p" = "$$" ] && continue
        kill -KILL "$_p" 2>/dev/null || true
    done
    for g in $(_fw_dns_descendant_groups); do
        kill -KILL -- "-$g" 2>/dev/null || true
    done

    if [ -n "$_FW_DNS_ATTEMPT_PID" ]; then
        wait "$_FW_DNS_ATTEMPT_PID" 2>/dev/null || true
    fi
    if [ -n "$_FW_DNS_WATCHER_PID" ]; then
        wait "$_FW_DNS_WATCHER_PID" 2>/dev/null || true
    fi
    _FW_DNS_ATTEMPT_PID=""
    _FW_DNS_WATCHER_PID=""
    _FW_DNS_ATTEMPT_OPEN=0
    rm -rf "$_TMP"
}

# The worker owns its deadline: this timer depends on nothing but sleep(1) and
# kill(1), so the whole-request deadline holds even when a tool around it does
# not deliver signals.  Step children are already bounded by the parent that
# spawned them, so they do not arm one.
if [ -z "${FW_DNS_STEP:-}" ]; then
    (
        # This runs in a subshell, so $$ is the worker's pid and the timer's own
        # pid is only known to the parent; it publishes it right after the fork.
        _fw_timer_self=""
        _fw_tries=0
        while [ -z "$_fw_timer_self" ] && [ "$_fw_tries" -lt 200 ]; do
            _fw_timer_self=$(cat "$_TMP/deadline.pid" 2>/dev/null) || true
            if [ -z "$_fw_timer_self" ]; then
                sleep 0.005 &
                wait "$!" 2>/dev/null || true
            fi
            _fw_tries=$((_fw_tries + 1))
        done

        # Wake twice a second so this process also exits soon after the worker
        # is gone, even if nothing got round to killing it.
        _fw_dns_waited=0
        while [ "$_fw_dns_waited" -lt $((FW_DNS_DEADLINE * 2)) ] && kill -0 "$$" 2>/dev/null; do
            sleep 0.5 &
            wait "$!" 2>/dev/null || true
            _fw_dns_waited=$((_fw_dns_waited + 1))
        done
        # Past the deadline the request is over: release whatever the worker is
        # blocked on (a reader holding stdin, an attempt in its own group) and
        # then stop the worker itself, so nothing outlives its deadline.
        for _p in $(_fw_dns_descendant_pids); do
            [ "$_p" = "$_fw_timer_self" ] && continue
            [ "$_p" = "$$" ] && continue
            kill -KILL "$_p" 2>/dev/null || true
        done
        kill -TERM "$$" 2>/dev/null || exit 0
        # Leave promptly once the worker is gone instead of sleeping out a grace.
        _fw_dns_ticks=0
        while [ "$_fw_dns_ticks" -lt 10 ] && kill -0 "$$" 2>/dev/null; do
            sleep 0.1 &
            wait "$!" 2>/dev/null || true
            _fw_dns_ticks=$((_fw_dns_ticks + 1))
        done
        kill -KILL "$$" 2>/dev/null || true
    ) &
    _FW_DNS_DEADLINE_PID=$!
    printf '%s' "$_FW_DNS_DEADLINE_PID" >"$_TMP/deadline.pid" 2>/dev/null || true
fi

trap _fw_dns_cleanup EXIT
# A watchdog signal must still clean up the attempt group before exiting.
trap 'exit 1' INT TERM HUP

QUERY="$_TMP/query.bin"
REPLY="$_TMP/reply.bin"
LENFILE="$_TMP/len.bin"
HDR="$_TMP/hdr.bin"

# ---------------------------------------------------------------------------
# Binary file helpers (never put payload bytes in a shell variable)
# ---------------------------------------------------------------------------

_fw_dns_u8() {
    od -An -tu1 -j "$2" -N1 "$1" 2>/dev/null | tr -d ' \n' || true
}

_fw_dns_u16() {
    local raw
    raw=$(od -An -tu1 -j "$2" -N2 "$1" 2>/dev/null || true)
    _fw_dns_dbg "u16 raw=[$raw]"
    printf '%s' "$raw" | awk '{printf "%d", $1 * 256 + $2}' || true
}

_fw_dns_size() {
    wc -c <"$1" 2>/dev/null | tr -d ' \n' || true
}

# _fw_dns_hex <file> <offset> <length> — hex dump of a byte range, so a section
# can be compared without putting payload bytes in a shell variable.
_fw_dns_hex() {
    od -An -v -tx1 -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n' || true
}

# _fw_dns_read_fd9 <bytes> <file> — read exactly N bytes from the SOCKS/TCP
# stream without over-reading.  dd with bs=N performs a single read of at most
# N bytes; the loop absorbs short reads.  head -c must not be used here: it may
# consume more than requested on a socket and corrupt the next framing field.
# A read that adds no bytes (EOF, or a peer that stops sending) ends the
# attempt immediately: the old "got > 0" test looped forever after a partial
# message, and only the watchdog could stop it.
_fw_dns_read_fd9() {
    local want="$1" out="$2" got=0 prev=0 remain
    : >"$out"
    while [ "$got" -lt "$want" ]; do
        remain=$((want - got))
        prev=$got
        dd bs="$remain" count=1 <&9 >>"$out" 2>/dev/null || return 1
        got=$(_fw_dns_size "$out")
        _fw_dns_dbg "fd9 read want=$want got=$got"
        [ "$got" -gt "$prev" ] || return 1
    done
    [ "$got" -eq "$want" ]
}

# _fw_dns_read_stdin <bytes> <file> — same, for the client stream.
_fw_dns_read_stdin() {
    local want="$1" out="$2" got=0 prev=0 remain
    : >"$out"
    while [ "$got" -lt "$want" ]; do
        remain=$((want - got))
        prev=$got
        dd bs="$remain" count=1 <&0 >>"$out" 2>/dev/null || return 1
        got=$(_fw_dns_size "$out")
        [ "$got" -gt "$prev" ] || return 1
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
# Reply validation
# ---------------------------------------------------------------------------

# _fw_dns_name_end <file> <offset> <allow_pointer> — offset just past a wire
# format name.  Compression pointers are accepted only where they are legal
# (resource record names) and are not followed: the caller needs the next
# offset, not the expanded name.
_fw_dns_name_end() {
    local file="$1" off="$2" allow_ptr="${3:-0}" size len total=0
    size=$(_fw_dns_size "$file")
    [ -n "$size" ] || return 1
    while :; do
        [ "$off" -lt "$size" ] || return 1
        len=$(_fw_dns_u8 "$file" "$off")
        [ -n "$len" ] || return 1
        # 192 == 0xC0: a case pattern is a glob, so the mask is compared as a
        # decimal value here, never as a hex literal.
        case $((len & 0xC0)) in
            192)
                [ "$allow_ptr" = "1" ] || return 1
                [ $((off + 2)) -le "$size" ] || return 1
                printf '%s' "$((off + 2))"
                return 0
                ;;
            0) ;;
            *) return 1 ;;
        esac
        if [ "$len" -eq 0 ]; then
            printf '%s' "$((off + 1))"
            return 0
        fi
        [ "$len" -le 63 ] || return 1
        total=$((total + len + 1))
        [ "$total" -le 255 ] || return 1
        off=$((off + 1 + len))
        [ "$off" -le "$size" ] || return 1
    done
}

# _fw_dns_question_end <file> <offset> — offset past one question section entry.
_fw_dns_question_end() {
    local file="$1" off="$2" end size
    end=$(_fw_dns_name_end "$file" "$off" 0) || return 1
    off=$((end + 4))
    size=$(_fw_dns_size "$file")
    [ -n "$size" ] || return 1
    [ "$off" -le "$size" ] || return 1
    printf '%s' "$off"
}

# _fw_dns_rr_end <file> <offset> — offset past one resource record.
_fw_dns_rr_end() {
    local file="$1" off="$2" end rdlen size
    size=$(_fw_dns_size "$file")
    [ -n "$size" ] || return 1
    end=$(_fw_dns_name_end "$file" "$off" 1) || return 1
    off=$((end + 10))
    [ "$off" -le "$size" ] || return 1
    rdlen=$(_fw_dns_u16 "$file" "$((off - 2))")
    [ -n "$rdlen" ] || return 1
    off=$((off + rdlen))
    [ "$off" -le "$size" ] || return 1
    printf '%s' "$off"
}

# _fw_dns_reply_valid <query> <reply> — true only for a well formed answer to
# this exact query: same transaction ID, QR=1, same opcode, the question
# section echoed byte for byte, and every announced record inside the message.
# Without this a wrong-ID, wrong-question or QR=0 datagram was forwarded to the
# client as long as its framing happened to fit.
_fw_dns_reply_valid() {
    local query="$1" reply="$2"
    local qsize rsize qflags rflags qd i off qend rend count rr=0

    qsize=$(_fw_dns_size "$query")
    rsize=$(_fw_dns_size "$reply")
    [ -n "$qsize" ] && [ -n "$rsize" ] || return 1
    [ "$qsize" -ge 12 ] && [ "$rsize" -ge 12 ] || return 1

    [ "$(_fw_dns_u16 "$query" 0)" = "$(_fw_dns_u16 "$reply" 0)" ] || return 1

    rflags=$(_fw_dns_u16 "$reply" 2)
    [ -n "$rflags" ] || return 1
    [ $((rflags & 0x8000)) -ne 0 ] || return 1
    qflags=$(_fw_dns_u16 "$query" 2)
    [ -n "$qflags" ] || return 1
    [ $(((rflags >> 11) & 0x0f)) -eq $(((qflags >> 11) & 0x0f)) ] || return 1

    qd=$(_fw_dns_u16 "$query" 4)
    [ -n "$qd" ] || return 1
    [ "$qd" -ge 1 ] || return 1
    [ "$(_fw_dns_u16 "$reply" 4)" = "$qd" ] || return 1

    off=12
    for ((i = 0; i < qd; i++)); do
        off=$(_fw_dns_question_end "$query" "$off") || return 1
    done
    qend="$off"
    off=12
    for ((i = 0; i < qd; i++)); do
        off=$(_fw_dns_question_end "$reply" "$off") || return 1
    done
    rend="$off"
    [ "$qend" = "$rend" ] || return 1
    [ "$(_fw_dns_hex "$query" 12 "$((qend - 12))")" = "$(_fw_dns_hex "$reply" 12 "$((qend - 12))")" ] || return 1

    # A hostile or broken peer must not make the worker walk a huge section
    # table: the record count is bounded before any of it is parsed.
    for i in 6 8 10; do
        count=$(_fw_dns_u16 "$reply" "$i")
        [ -n "$count" ] || return 1
        rr=$((rr + count))
    done
    [ "$rr" -le 256 ] || return 1
    off="$qend"
    for ((i = 0; i < rr; i++)); do
        off=$(_fw_dns_rr_end "$reply" "$off") || return 1
    done
    # A well formed message ends exactly after its last record: trailing bytes
    # mean the framing and the declared sections disagree, so the reply would
    # not be the answer it claims to be.
    [ "$off" -eq "$rsize" ] || return 1
    return 0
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
# Per-resolver budget
# ---------------------------------------------------------------------------

# _fw_dns_deadline_left — whole seconds left of the current limit, non-zero
# status when the limit is spent.  A transport only fails as a whole when this
# returns non-zero: an individual resolver that stalls must not consume the
# budget of the resolvers that are still untried.
_fw_dns_deadline_left() {
    local left=$((_FW_DNS_LIMIT - (SECONDS - _FW_DNS_STARTED)))
    [ "$left" -ge 1 ] || return 1
    printf '%s' "$left"
}

# _fw_dns_upstream_count — number of configured upstream entries.
_fw_dns_upstream_count() {
    local up count=0
    for up in $UPSTREAMS; do
        [ -n "$up" ] || continue
        count=$((count + 1))
    done
    printf '%s' "$count"
}

# _fw_dns_attempt_budget <resolvers_left> — seconds one resolver attempt may
# spend.  What is left of the whole-request deadline is split evenly across the
# resolvers that have not been tried yet, so a stalled first resolver cannot
# make the worker miss a healthy second one.
_fw_dns_attempt_budget() {
    local left="${1:-1}" remaining
    remaining=$(_fw_dns_deadline_left) || return 1
    [ "$left" -ge 1 ] || left=1
    remaining=$((remaining / left))
    [ "$remaining" -ge 1 ] || remaining=1
    _fw_dns_dbg "attempt budget ${remaining}s for ${left} resolver(s) left"
    printf '%s' "$remaining"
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
    local host="$1" reply="$2" tob="$3" pid watcher rc=0
    : >"$reply" 2>/dev/null || true

    # The datagram exchange stays inside this process group: the reader is a
    # plain child and its bound is a sibling that kills that one pid, so no
    # timeout(1) process is spawned and no extra process group appears between
    # the attempt and the socket reader.
    (
        exec 9<>"/dev/udp/$host/$FW_DNS_UPSTREAM_PORT" || exit 1
        cat "$QUERY" >&9 || exit 1
        exec dd bs=65535 count=1 <&9 of="$reply" 2>/dev/null
    ) &
    pid=$!
    (
        sleep "$tob" &
        wait "$!" 2>/dev/null || true
        kill -KILL "$pid" 2>/dev/null || true
    ) &
    watcher=$!

    wait "$pid" 2>/dev/null || rc=$?
    kill -KILL "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true
    [ "$rc" -eq 0 ] || return 1
    [ -s "$reply" ]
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
    local raw up reply="$REPLY" total=0 index=0 left budget

    total=$(_fw_dns_upstream_count)

    for raw in $UPSTREAMS; do
        [ -n "$raw" ] || continue
        index=$((index + 1))

        if ! up=$(_fw_dns_normalize_target "$raw"); then
            _fw_dns_qlog ERROR "resolver $raw uses an ambiguous IPv4 notation (leading zero); refusing it instead of guessing the address"
            continue
        fi
        if ! _fw_dns_is_ipv4 "$up" && ! _fw_dns_is_ipv6 "$up"; then
            _fw_dns_qlog ERROR "resolver $up is a hostname; TUN upstreams must be IP addresses"
            continue
        fi
        if _fw_dns_is_embedded_resolver "$up"; then
            _fw_dns_qlog ERROR "refusing the Docker embedded resolver as an upstream"
            continue
        fi
        _fw_dns_valid_target "$up" || {
            _fw_dns_qlog ERROR "resolver $up is not a valid unicast address"
            continue
        }
        _fw_dns_route_ok "$up" || continue

        left=$((total - index + 1))
        [ "$left" -ge 1 ] || left=1
        if ! budget=$(_fw_dns_attempt_budget "$left"); then
            _fw_dns_qlog ERROR "the whole-request deadline (${FW_DNS_DEADLINE}s) is exhausted before resolver $up"
            return 1
        fi
        _fw_dns_dbg "resolver $up gets a ${budget}s attempt budget (${left} resolver(s) left)"
        _fw_dns_tun_attempt "$up" "$reply" "$budget" && return 0
    done
    return 1
}

# _fw_dns_attempt_run <budget> <command...> — one resolver attempt, bounded and
# owned by this process.
#
# The attempt used to be wrapped in its own timeout(1), which put it in a
# separate process group: when the whole-request watchdog fired first it could
# only signal this process, and the attempt (plus any connect/dd left inside it)
# kept running until its own deadline.  The group is created here instead, by
# briefly enabling job control around the two spawns, so the group exists only
# for the attempt and every foreground child of this worker stays in the
# worker's own group where the watchdog can still signal it.
_fw_dns_attempt_run() {
    local budget="$1" pid watcher rc=0
    shift

    # Mark the spawn/registration window before it opens, so a signal that lands
    # inside it is handled by the tree sweep rather than by an unset variable.
    _FW_DNS_ATTEMPT_OPEN=1
    set -m
    "$@" &
    # The registration is the very next command after the fork; the window that
    # remains is covered by the tree sweep in _fw_dns_cleanup.
    _FW_DNS_ATTEMPT_PID=$!
    pid=$_FW_DNS_ATTEMPT_PID
    # The watcher only sleeps; it is killed and reaped with the attempt.
    (
        sleep "$budget" &
        wait "$!" 2>/dev/null || true
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
            sleep 0.5 &
            wait "$!" 2>/dev/null || true
            kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
        fi
    ) &
    _FW_DNS_WATCHER_PID=$!
    watcher=$_FW_DNS_WATCHER_PID
    set +m
    _FW_DNS_ATTEMPT_OPEN=0

    wait "$pid" 2>/dev/null || rc=$?
    # Reap before forgetting: clearing these first would leave a window in which
    # a re-entrant cleanup has no group to kill.
    _fw_dns_kill_tree "$watcher"
    wait "$watcher" 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
        # A failed attempt is reaped as a unit: anything it left behind is in
        # its group and dies here.
        _fw_dns_kill_tree "$pid"
    fi
    _FW_DNS_ATTEMPT_PID=""
    _FW_DNS_WATCHER_PID=""
    return "$rc"
}

# _fw_dns_tun_attempt <upstream> <reply> <budget> — run one TUN resolver attempt
# under its own budget.
_fw_dns_tun_attempt() {
    local up="$1" reply="$2" budget="$3"
    : >"$reply" 2>/dev/null || true
    _fw_dns_attempt_run "$budget" \
        env FW_DNS_STEP=tun \
            FW_DNS_STEP_UPSTREAM="$up" \
            FW_DNS_STEP_QUERY="$QUERY" \
            FW_DNS_STEP_REPLY="$reply" \
            FW_DNS_STEP_BUDGET="$budget" \
            "${BASH:-/bin/bash}" "$0"
}

# _fw_dns_step_tun <upstream> <reply> — child side of one TUN attempt: UDP
# first, TCP on truncation, timeout or an answer that does not belong to this
# query.  A transport only counts as successful once the answer has been
# validated, so a short or mismatched datagram can no longer stop the TCP
# fallback that the old code skipped.
_fw_dns_step_tun() {
    local up="$1" reply="$2" udp_to tcp_to

    udp_to=$(_fw_dns_deadline_left) || {
        _fw_dns_qlog ERROR "the attempt budget for $up is exhausted before contacting it"
        return 1
    }
    [ "$udp_to" -le "$FW_DNS_QUERY_TIMEOUT" ] || udp_to="$FW_DNS_QUERY_TIMEOUT"
    # When the attempt budget is no larger than one UDP timeout, spending it all
    # on a silent resolver would leave nothing for the TCP retry that a silent
    # or truncated UDP peer needs, so one second is kept for that retry.
    if [ "$_FW_DNS_LIMIT" -le "$FW_DNS_QUERY_TIMEOUT" ] && [ "$udp_to" -ge 2 ]; then
        udp_to=$((udp_to - 1))
    fi

    if _fw_dns_udp_exchange "$up" "$reply" "$udp_to"; then
        if _fw_dns_tc_set "$reply"; then
            _fw_dns_qlog INFO "upstream $up truncated the reply; retrying over TCP"
        elif _fw_dns_reply_valid "$QUERY" "$reply"; then
            return 0
        else
            _fw_dns_qlog WARN "upstream $up answered with a reply that does not match the query; retrying over TCP"
        fi
    fi

    # The whole-request clock has one-second granularity, so it can read as
    # exhausted while a fraction of the attempt budget is still there.  The
    # attempt group is hard-bounded by the watcher that started it, so the TCP
    # retry is always worth one attempt instead of being skipped on rounding.
    tcp_to=$(_fw_dns_deadline_left) || tcp_to=1
    _fw_dns_dbg "TCP retry for $up with ${tcp_to}s left in its budget"
    _fw_dns_tcp_exchange "$up" "$reply" "$FW_DNS_UPSTREAM_PORT" || return 1
    if ! _fw_dns_reply_valid "$QUERY" "$reply"; then
        _fw_dns_qlog WARN "upstream $up answered over TCP with a reply that does not match the query"
        return 1
    fi
    return 0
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
    local method rep atyp skip qsize prefix rlen hlen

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
            hlen=$(_fw_dns_u8 "$LENFILE" 0)
            [ -n "$hlen" ] || { exec 9<&-; return 1; }
            skip=$((hlen + 2))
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
    local raw up kind reply="$REPLY" total=0 index=0 left budget

    total=$(_fw_dns_upstream_count)

    for raw in $UPSTREAMS; do
        [ -n "$raw" ] || continue
        index=$((index + 1))

        if ! up=$(_fw_dns_normalize_target "$raw"); then
            _fw_dns_qlog ERROR "resolver $raw uses an ambiguous IPv4 notation (leading zero); refusing it instead of guessing the address"
            continue
        fi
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
        if _fw_dns_is_embedded_resolver "$up"; then
            _fw_dns_qlog ERROR "refusing the Docker embedded resolver as an upstream"
            continue
        fi
        if _fw_dns_is_loopback "$up"; then
            _fw_dns_qlog ERROR "refusing a loopback resolver through the SOCKS5 proxy"
            continue
        fi
        _fw_dns_valid_target "$up" || continue

        left=$((total - index + 1))
        [ "$left" -ge 1 ] || left=1
        if ! budget=$(_fw_dns_attempt_budget "$left"); then
            _fw_dns_qlog ERROR "the whole-request deadline (${FW_DNS_DEADLINE}s) is exhausted before resolver $up"
            return 1
        fi
        _fw_dns_dbg "resolver $up gets a ${budget}s attempt budget (${left} resolver(s) left)"
        _fw_dns_socks_attempt "$up" "$kind" "$reply" "$budget" && return 0
    done
    return 1
}

# _fw_dns_socks_attempt <upstream> <kind> <reply> <budget> — one SOCKS5 resolver
# attempt under its own budget, for the same reason as the TUN attempt.
_fw_dns_socks_attempt() {
    local up="$1" kind="$2" reply="$3" budget="$4"
    : >"$reply" 2>/dev/null || true
    _fw_dns_attempt_run "$budget" \
        env FW_DNS_STEP=socks \
            FW_DNS_STEP_UPSTREAM="$up" \
            FW_DNS_STEP_KIND="$kind" \
            FW_DNS_STEP_QUERY="$QUERY" \
            FW_DNS_STEP_REPLY="$reply" \
            FW_DNS_STEP_BUDGET="$budget" \
            "${BASH:-/bin/bash}" "$0"
}

# _fw_dns_step_socks <upstream> <kind> <reply> — child side of one SOCKS5
# attempt.  The proxied answer is held to the same rule as the TUN one: it is
# forwarded only when it answers this exact query.
_fw_dns_step_socks() {
    local up="$1" kind="$2" reply="$3"

    REPLY="$reply"
    _fw_dns_socks_exchange "$up" "$kind" || return 1
    if ! _fw_dns_reply_valid "$QUERY" "$REPLY"; then
        _fw_dns_qlog WARN "SOCKS5 resolver $up answered with a reply that does not match the query"
        return 1
    fi
    return 0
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
    [[ $status == '200 application/dns-message' || $status == '200 application/dns-message;'* ]] || return 1
    # The body still has to answer this query; an HTTP 200 says nothing about
    # the transaction ID, QR bit or question section inside it.
    _fw_dns_reply_valid "$QUERY" "$REPLY"
}

# ---------------------------------------------------------------------------
# Internal one-step mode
# ---------------------------------------------------------------------------
# The parent runs every resolver attempt in a child process of its own so a
# stalled connect or read cannot consume another resolver's budget.  The child
# is this same script with FW_DNS_STEP set: it inherits every helper, needs no
# exported function definitions, and exits with the attempt's status.  It does
# not arm the whole-request timer; the parent bounds it.

if [ -n "${FW_DNS_STEP:-}" ]; then
    QUERY="${FW_DNS_STEP_QUERY:-}"
    REPLY="${FW_DNS_STEP_REPLY:-}"
    if [ -z "$QUERY" ] || [ -z "$REPLY" ] || [ ! -f "$QUERY" ]; then
        _fw_dns_qlog ERROR "invalid internal DNS query step invocation"
        exit 1
    fi
    LENFILE="$_TMP/step.len"
    HDR="$_TMP/step.hdr"
    # The attempt, not the whole request, is this process's limit.
    _FW_DNS_STARTED=${SECONDS:-0}
    _FW_DNS_LIMIT=$(_fw_dns_decimal "${FW_DNS_STEP_BUDGET:-$FW_DNS_DEADLINE}" "$FW_DNS_DEADLINE")

    case "$FW_DNS_STEP" in
        tun)
            _fw_dns_step_tun "${FW_DNS_STEP_UPSTREAM:-}" "$REPLY" || exit 1
            ;;
        socks)
            _fw_dns_step_socks "${FW_DNS_STEP_UPSTREAM:-}" "${FW_DNS_STEP_KIND:-}" "$REPLY" || exit 1
            ;;
        *)
            _fw_dns_qlog ERROR "unknown internal DNS query step: $FW_DNS_STEP"
            exit 1
            ;;
    esac
    exit 0
fi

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

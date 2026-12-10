#!/bin/bash
#
# Unit tests for firewall_dns.sh + firewall-dns-query.sh.
#
# Real local socket fixtures: a Python helper (test-only, never shipped in the
# image) provides UDP/TCP DNS responders and a SOCKS5 server.  The production
# code is pure Bash + socat/dd/od/file operations.  No root, Docker, VPN or
# external network is used; every deadline is short and finite.
#
# Usage:
#   bash tests/test_firewall_dns.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

WORK="$(mktemp -d)"
HOME_DIR="$WORK/home"
mkdir -p "$HOME_DIR"

export HOME="$HOME_DIR"
export FW_DNS_STATE_DIR="$WORK/dns"
export FW_DNS_PROC="$WORK/proc"
export FW_DNS_PORT=1053
export FW_DNS_START_DEADLINE=3
export FW_DNS_STOP_DEADLINE=1
export FW_DNS_QUERY_TIMEOUT=1
export FW_DNS_DEADLINE=4
export FW_DNS_SOCAT_TIMEOUT=3

ADGUARD_LOG_LEVEL="${ADGUARD_LOG_LEVEL:-ERROR}"
export ADGUARD_LOG_LEVEL

mkdir -p "$WORK/proc/net"
: >"$WORK/proc/net/tcp"
: >"$WORK/proc/net/tcp6"
: >"$WORK/proc/net/udp"
: >"$WORK/proc/net/udp6"

# shellcheck source=../scripts/lib/logging.sh
source "${PROJECT_DIR}/scripts/lib/logging.sh"
# shellcheck source=../scripts/lib/firewall_dns.sh
source "${PROJECT_DIR}/scripts/lib/firewall_dns.sh"

PASS=0
FAIL=0
SKIP=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
_skip() { echo "  SKIP: $1"; SKIP=$((SKIP + 1)); }

HANDLER="$PROJECT_DIR/scripts/firewall-dns-query.sh"
# Some local bash builds in restricted sandboxes lack /dev/tcp while the
# system bash has it.  Production executes the handler via its shebang; tests
# pin the interpreter explicitly.
BASH_BIN="${FW_DNS_TEST_BASH:-/bin/bash}"

FIX_PID=""
FIX_PORT=""
FIX_LOG=""
FIX_REPLY=""

_cleanup_fixture() {
    if [ -n "$FIX_PID" ] && kill -0 "$FIX_PID" 2>/dev/null; then
        kill -TERM "$FIX_PID" 2>/dev/null || true
        wait "$FIX_PID" 2>/dev/null || true
    fi
    FIX_PID=""
    FIX_PORT=""
    FIX_LOG=""
    FIX_REPLY=""
}

_fixture_py() {
    cat >"$WORK/fixture.py" <<'PY'
import os
import socket
import sys
import time

mode = sys.argv[1]
port_file = sys.argv[2]
log_file = sys.argv[3]
reply_file = sys.argv[4]
auth_user = sys.argv[5] if len(sys.argv) > 5 else ""
auth_pass = sys.argv[6] if len(sys.argv) > 6 else ""

logf = open(log_file, "a", buffering=1)


def log(msg):
    logf.write(msg + "\n")
    logf.flush()


def ready(port):
    tmp = port_file + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(port))
    os.replace(tmp, port_file)


# A DNS message header is exactly 12 bytes: ID(2), FLAGS(2) and the four
# 16-bit section counts QDCOUNT/ANCOUNT/NSCOUNT/ARCOUNT.  Nothing may be
# inserted between the flags and the question section: those bytes are parsed
# as counts, so any filler there turns the question section into garbage and a
# correct handler must reject the reply.
DNS_ID = b"\x12\x34"
DNS_FLAGS = b"\x81\x80"  # QR=1, RD=1, RA=1, rcode=NOERROR
TC_FLAGS = b"\x82\x00"  # QR=1, TC=1
DNS_COUNTS_ONE_QUESTION = b"\x00\x01\x00\x00\x00\x00\x00\x00"


def dns_header(flags):
    return DNS_ID + flags + DNS_COUNTS_ONE_QUESTION


def dns_reply(query):
    # Valid answer to the fixture query: same transaction ID, QR=1, QDCOUNT=1,
    # no answer/authority/additional records, and the question section echoed
    # byte for byte (that is exactly what the handler validates).
    return dns_header(DNS_FLAGS) + query[12:]


def read_exact(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def read_frame(conn):
    n = int.from_bytes(read_exact(conn, 2), "big")
    return read_exact(conn, n)


def write_frame(conn, payload):
    conn.sendall(len(payload).to_bytes(2, "big") + payload)


def udp_server(family=socket.AF_INET, host="127.0.0.1"):
    s = socket.socket(family, socket.SOCK_DGRAM)
    s.bind((host, 0))
    ready(s.getsockname()[1])
    data, addr = s.recvfrom(65535)
    reply = dns_reply(data)
    with open(reply_file, "wb") as f:
        f.write(reply)
    s.sendto(reply, addr)
    s.close()


def udp_tc_server():
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(("127.0.0.1", 0))
    port = u.getsockname()[1]
    t = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    t.bind(("127.0.0.1", port))
    t.listen(2)
    ready(port)

    data, addr = u.recvfrom(65535)
    # Truncated reply: a real truncated answer still echoes the question.  The
    # handler must retry over TCP on TC regardless of the rest of the message.
    u.sendto(dns_header(TC_FLAGS) + data[12:], addr)
    u.close()

    conn, _ = t.accept()
    query = read_frame(conn)
    reply = dns_reply(query)
    with open(reply_file, "wb") as f:
        f.write(reply)
    write_frame(conn, reply)
    conn.close()
    t.close()


def tcp_server(family=socket.AF_INET, host="127.0.0.1", corrupt_id=False):
    s = socket.socket(family, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((host, 0))
    s.listen(2)
    ready(s.getsockname()[1])
    conn, _ = s.accept()
    query = read_frame(conn)
    reply = dns_reply(query)
    if corrupt_id:
        # Same length, same question, wrong transaction ID: framing alone must
        # not be enough to forward it to the client.
        reply = bytes([reply[0] ^ 0xFF]) + reply[1:]
    with open(reply_file, "wb") as f:
        f.write(reply)
    write_frame(conn, reply)
    conn.close()
    s.close()


def parse_target(conn, atyp):
    if atyp == 1:
        raw = read_exact(conn, 4)
        return socket.inet_ntoa(raw)
    if atyp == 4:
        raw = read_exact(conn, 16)
        return socket.inet_ntop(socket.AF_INET6, raw)
    if atyp == 3:
        n = read_exact(conn, 1)[0]
        return read_exact(conn, n).decode("ascii")
    raise ValueError("bad atyp")


def socks_server(reject=False, hang=False):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(2)
    ready(s.getsockname()[1])
    conn, _ = s.accept()

    if hang:
        time.sleep(10)
        return

    ver, nmethods = read_exact(conn, 2)
    methods = read_exact(conn, nmethods)
    want_auth = bool(auth_user)
    if want_auth:
        if 2 not in methods:
            conn.sendall(b"\x05\xff")
            conn.close()
            return
        conn.sendall(b"\x05\x02")
        aver, ulen = read_exact(conn, 2)
        user = read_exact(conn, ulen)
        plen = read_exact(conn, 1)[0]
        password = read_exact(conn, plen)
        log("auth user=%s pass=%s" % (user.decode(), password.decode()))
        if user.decode() != auth_user or password.decode() != auth_pass:
            conn.sendall(b"\x01\x01")
            conn.close()
            return
        conn.sendall(b"\x01\x00")
    else:
        conn.sendall(b"\x05\x00")

    ver, cmd, rsv, atyp = read_exact(conn, 4)
    target = parse_target(conn, atyp)
    port = int.from_bytes(read_exact(conn, 2), "big")
    log("connect atyp=%d target=%s port=%d" % (atyp, target, port))

    if reject:
        conn.sendall(b"\x05\x05\x00\x01\x7f\x00\x00\x01\x00\x00")
        conn.close()
        return

    conn.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
    query = read_frame(conn)
    log("dns_bytes=%d" % len(query))
    reply = dns_reply(query)
    with open(reply_file, "wb") as f:
        f.write(reply)
    write_frame(conn, reply)
    conn.close()
    s.close()


if mode == "udp":
    udp_server()
elif mode == "udp6":
    udp_server(socket.AF_INET6, "::1")
elif mode == "udp-tc":
    udp_tc_server()
elif mode == "tcp":
    tcp_server()
elif mode == "tcp-badid":
    tcp_server(corrupt_id=True)
elif mode == "tcp6":
    tcp_server(socket.AF_INET6, "::1")
elif mode in ("socks", "socks-auth"):
    socks_server()
elif mode == "socks-reject":
    socks_server(reject=True)
elif mode == "socks-hang":
    socks_server(hang=True)
else:
    raise SystemExit("unknown fixture mode: " + mode)
PY
}

_start_fixture() {
    local mode="$1" user="${2:-}" pass="${3:-}"
    _cleanup_fixture
    FIX_PORT="$WORK/fix-$mode.port"
    FIX_LOG="$WORK/fix-$mode.log"
    FIX_REPLY="$WORK/fix-$mode.reply"
    rm -f "$FIX_PORT" "$FIX_LOG" "$FIX_REPLY"
    python3 "$WORK/fixture.py" "$mode" "$FIX_PORT" "$FIX_LOG" "$FIX_REPLY" "$user" "$pass" \
        >"$WORK/fix.out" 2>"$WORK/fix.err" &
    FIX_PID=$!
    local i
    for i in $(seq 1 100); do
        [ -s "$FIX_PORT" ] && return 0
        sleep 0.05
    done
    _bad "fixture failed to start: $(cat "$WORK/fix.err" 2>/dev/null)"
    return 1
}

_write_u16() {
    local n="$1" esc
    esc="\\$(printf '%03o' "$(( (n >> 8) & 255 ))")\\$(printf '%03o' "$(( n & 255 ))")"
    printf '%b' "$esc"
}

_make_query() {
    printf '\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01' >"$WORK/query.bin"
}

_make_tcp_query() {
    local n
    _make_query
    n=$(wc -c <"$WORK/query.bin" | tr -d ' ')
    { _write_u16 "$n"; cat "$WORK/query.bin"; } >"$WORK/query.tcp"
}

# _run_handler <stream> <transport> <upstreams> [env assignments...]
_run_handler() {
    local stream="$1" transport="$2" upstreams="$3"
    shift 3
    local input="$WORK/query.bin"
    [ "$stream" = "tcp" ] && input="$WORK/query.tcp"
    env FW_DNS_STREAM="$stream" \
        FW_DNS_TRANSPORT="$transport" \
        FW_DNS_UPSTREAMS_EFFECTIVE="$upstreams" \
        "$@" \
        "$BASH_BIN" "$HANDLER" <"$input" >"$WORK/reply.bin" 2>"$WORK/handler.err"
}

# ---------------------------------------------------------------------------
# Platform probe: cross-process /dev/udp delivery
# ---------------------------------------------------------------------------

# The TUN transport sends a query by writing to a bash /dev/udp socket from a
# child process (the handler opens descriptor 9, then `cat` writes the query).
# On macOS that write succeeds but the datagram is never delivered, so the TUN
# UDP cases cannot be verified there.  Probe the platform once with a python
# listener and a plain bash writer — no part of the code under test is involved
# — so the affected cases report an explicit SKIP with the observed reason
# instead of an environment failure or a silent pass.
_CROSS_PROCESS_UDP=""
_CROSS_PROCESS_UDP_DETAIL=""

_require_cross_process_udp() {
    if [ -z "$_CROSS_PROCESS_UDP" ]; then
        if _cross_process_udp_works; then
            _CROSS_PROCESS_UDP="works"
        else
            _CROSS_PROCESS_UDP="drops"
            : "${_CROSS_PROCESS_UDP_DETAIL:=the datagram never arrived}"
        fi
    fi
    [ "$_CROSS_PROCESS_UDP" = "works" ] && return 0
    # A SKIP here is a macOS exception only.  On Linux a broken /dev/udp
    # delivery would silently drop every UDP case, so it is a gate failure.
    if [ "$(uname -s)" = "Darwin" ]; then
        _skip "$1: this host does not deliver a /dev/udp datagram written by a child process (${_CROSS_PROCESS_UDP_DETAIL})"
    else
        _bad "$1: /dev/udp delivery from a child process is broken on $(uname -s)"
    fi
    return 1
}

_cross_process_udp_works() {
    local dir pid i
    dir="$WORK/udp-probe"
    rm -rf "$dir"
    mkdir -p "$dir" || {
        _CROSS_PROCESS_UDP_DETAIL="the probe workspace could not be created"
        return 1
    }
    cat >"$dir/listen.py" <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("127.0.0.1", 0))
sock.settimeout(2)
with open(sys.argv[1], "w") as port_file:
    port_file.write(str(sock.getsockname()[1]))
try:
    sock.recvfrom(65535)
except OSError:
    sys.exit(1)
sock.close()
PY
    printf 'probe' >"$dir/payload"
    python3 "$dir/listen.py" "$dir/port" >"$dir/out" 2>"$dir/err" &
    pid=$!
    for i in $(seq 1 100); do
        [ -s "$dir/port" ] && break
        sleep 0.05
    done
    if [ ! -s "$dir/port" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        _CROSS_PROCESS_UDP_DETAIL="the probe listener did not start"
        return 1
    fi
    # Descriptor opened in this shell, datagram written by a child: the same
    # shape the handler uses.
    # shellcheck disable=SC2016 # positional parameters expand in the child shell
    "$BASH_BIN" -c 'exec 9<>"/dev/udp/$1/$2" || exit 1; cat "$3" >&9 || exit 1' \
        _ 127.0.0.1 "$(cat "$dir/port")" "$dir/payload" >/dev/null 2>&1 || true
    wait "$pid" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Lifecycle fixtures
# ---------------------------------------------------------------------------

_net_line() {
    printf '   %s: %s %s %s 00000000:00000000 00:00000000 00000000  1000 0 %s 1 0 20 4 30 10 -1\n' \
        "$1" "$2" "$3" "$4" "$5"
}

_write_listener_tables() {
    printf '%s\n' "$(_net_line 0 0100007F:041D 00000000:0000 0A 111)" >"$WORK/proc/net/tcp"
    printf '%s\n' "$(_net_line 0 00000000000000000000000001000000:041D 00000000000000000000000000000000:0000 0A 112)" >"$WORK/proc/net/tcp6"
    printf '%s\n' "$(_net_line 0 0100007F:041D 00000000:0000 07 113)" >"$WORK/proc/net/udp"
    printf '%s\n' "$(_net_line 0 00000000000000000000000001000000:041D 00000000000000000000000000000000:0000 07 114)" >"$WORK/proc/net/udp6"
}

_route_tun() {
    cat >"$WORK/route-tun" <<'EOF2'
#!/bin/bash
printf '%s via 10.0.0.1 dev tun0 src 10.0.0.2\n' "$1"
EOF2
    chmod +x "$WORK/route-tun"
}

_route_eth() {
    cat >"$WORK/route-eth" <<'EOF2'
#!/bin/bash
printf '%s via 10.0.0.1 dev eth0 src 10.0.0.2\n' "$1"
EOF2
    chmod +x "$WORK/route-eth"
}

# _fake_socat — the lifecycle fixture's listener.
#
# It binds nothing, so it has to publish the same /proc identity a real socat
# listener gets from the kernel: its argv (which carries the exact listener
# spec) and a descriptor table that owns the listening socket inode.  Without
# both, fw_dns_ready cannot tell our listener from a process that grabbed the
# port, and it fails closed by design.  The inode numbers match
# _write_listener_tables.
_fake_socat() {
    cat >"$WORK/fake-socat" <<'EOF2'
#!/bin/bash
owner="${FW_DNS_PROC:-/proc}/$$"
mkdir -p "$owner/fd" 2>/dev/null || true
{
    printf 'fake-socat\0'
    for arg in "$@"; do
        printf '%s\0' "$arg"
    done
} >"$owner/cmdline" 2>/dev/null || true

inode=""
case "$*" in
    *UDP4-LISTEN*) inode=113 ;;
    *UDP6-LISTEN*) inode=114 ;;
    *TCP4-LISTEN*) inode=111 ;;
    *TCP6-LISTEN*) inode=112 ;;
esac
if [ -n "$inode" ]; then
    ln -sf "socket:[$inode]" "$owner/fd/3" 2>/dev/null || true
fi

trap 'rm -rf "$owner" 2>/dev/null; exit 0' TERM INT
while :; do sleep 0.2; done
EOF2
    chmod +x "$WORK/fake-socat"
}

_reset_lifecycle_env() {
    fw_dns_stop >/dev/null 2>&1 || true
    rm -rf "$WORK/dns" "$HOME_DIR/.local" "${FW_DNS_PROC:?}"/[0-9]*
    _write_listener_tables
    _route_tun
    _route_eth
    _fake_socat
    export FW_DNS_SOCAT="$WORK/fake-socat"
    export FW_DNS_ROUTE_GET="$WORK/route-tun"
    export FW_DNS_TUNNEL=tun0
    export ADGUARD_USE_CUSTOM_DNS=true
    export ADGUARD_CUSTOM_DNS=127.0.0.1
    export ADGUARD_SOCKS5_HOST=127.0.0.1
    export ADGUARD_SOCKS5_PORT=1080
    unset ADGUARD_SOCKS5_USERNAME ADGUARD_SOCKS5_PASSWORD
    unset FW_DNS_UPSTREAMS
    unset FW_DNS_HANDLER
}

_start_dns_mode() {
    local mode="$1"
    fw_dns_start "$mode" >"$WORK/start.out" 2>"$WORK/start.err"
}

# ---------------------------------------------------------------------------
# Lifecycle tests
# ---------------------------------------------------------------------------

test_ready_false_without_state() {
    _reset_lifecycle_env
    if fw_dns_ready >/dev/null 2>&1; then
        _bad "ready is false without owned listeners"
    else
        _ok "ready is false without owned listeners"
    fi
}

test_start_requires_socat() {
    _reset_lifecycle_env
    export FW_DNS_SOCAT="$WORK/does-not-exist"
    if _start_dns_mode TUN; then
        _bad "start fails when socat is unavailable"
    else
        _ok "start fails when socat is unavailable"
    fi
}

test_start_requires_handler() {
    _reset_lifecycle_env
    export FW_DNS_HANDLER="$WORK/does-not-exist.sh"
    if _start_dns_mode TUN; then
        _bad "start fails when the query handler is missing"
    else
        _ok "start fails when the query handler is missing"
    fi
}

test_start_stop_ready_cycle() {
    _reset_lifecycle_env
    if ! _start_dns_mode TUN; then
        _bad "TUN start/stop/ready cycle ($(cat "$WORK/start.err" 2>/dev/null))"
        return
    fi
    local files=0
    files=$(find "$WORK/dns" -name '*.pid' 2>/dev/null | wc -l | tr -d ' ')
    local mode dir_mode
    mode=$(stat -Lc '%a' "$WORK/dns/udp4.pid" 2>/dev/null || stat -f '%Lp' "$WORK/dns/udp4.pid" 2>/dev/null)
    dir_mode=$(stat -Lc '%a' "$WORK/dns" 2>/dev/null || stat -f '%Lp' "$WORK/dns" 2>/dev/null)
    if [ "$files" -eq 4 ] && [ "$mode" = "600" ] && [ "$dir_mode" = "700" ] && \
       fw_dns_ready >/dev/null 2>&1 && \
       grep -qx "FW_DNS_STATE_UPSTREAMS=127.0.0.1" "$WORK/dns/upstreams"; then
        _ok "TUN start publishes four private listeners and verified readiness"
    else
        _bad "TUN start publishes four private listeners and verified readiness (files=$files mode=$mode dir=$dir_mode)"
    fi

    local pids
    pids=$(sed -n '1p' "$WORK/dns"/*.pid 2>/dev/null | sort -u)
    fw_dns_stop >/dev/null 2>&1
    local dead=1 pid
    for pid in $pids; do
        kill -0 "$pid" 2>/dev/null && dead=0
    done
    if [ "$dead" -eq 1 ] && ! fw_dns_ready >/dev/null 2>&1 && \
       [ "$(find "$WORK/dns" -name '*.pid' | wc -l | tr -d ' ')" -eq 0 ]; then
        _ok "stop terminates every owned listener and removes pidfiles"
    else
        _bad "stop terminates every owned listener and removes pidfiles"
    fi
}

test_start_replaces_previous_generation() {
    _reset_lifecycle_env
    _start_dns_mode TUN || { _bad "restart replaces the previous listener generation"; return; }
    local first
    first=$(sed -n '1p' "$WORK/dns/udp4.pid")
    _start_dns_mode TUN || { _bad "restart replaces the previous listener generation"; return; }
    local second
    second=$(sed -n '1p' "$WORK/dns/udp4.pid")
    if [ "$first" != "$second" ] && ! kill -0 "$first" 2>/dev/null && fw_dns_ready >/dev/null 2>&1; then
        _ok "restart replaces the previous listener generation"
    else
        _bad "restart replaces the previous listener generation"
    fi
}

test_ready_false_when_listener_dies() {
    _reset_lifecycle_env
    _start_dns_mode TUN || { _bad "ready fails closed when a listener dies"; return; }
    local pid
    pid=$(sed -n '1p' "$WORK/dns/udp6.pid")
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.2
    if fw_dns_ready >/dev/null 2>&1; then
        _bad "ready fails closed when a listener dies"
    else
        _ok "ready fails closed when a listener dies"
    fi
}

test_ready_false_when_socket_absent() {
    _reset_lifecycle_env
    _start_dns_mode TUN || { _bad "ready fails closed when a listener socket is absent"; return; }
    : >"$WORK/proc/net/tcp6"
    if fw_dns_ready >/dev/null 2>&1; then
        _bad "ready fails closed when a listener socket is absent"
    else
        _ok "ready fails closed when a listener socket is absent"
    fi
}

# A listener restart leaves a window in which another process can take the
# address:port.  The port is still listening, so only the socket inode can tell
# that it is no longer ours.
test_ready_false_when_socket_is_owned_by_another_process() {
    _reset_lifecycle_env
    _start_dns_mode TUN || { _bad "ready fails closed when another process owns the socket"; return; }
    printf '%s\n' "$(_net_line 0 0100007F:041D 00000000:0000 07 9099)" >"$WORK/proc/net/udp"
    local err=""
    if err=$(fw_dns_ready 2>&1); then
        _bad "ready fails closed when another process owns the socket"
    else
        _ok "ready fails closed when another process owns the socket"
    fi
    if printf '%s' "$err" | grep -q 'does not own the udp/ipv4 socket'; then
        _ok "a stolen listener is reported with its socket inodes"
    else
        _bad "a stolen listener is reported with its socket inodes"
    fi
}

test_ready_false_when_ownership_cannot_be_verified() {
    _reset_lifecycle_env
    _start_dns_mode TUN || { _bad "ready fails closed when ownership cannot be verified"; return; }
    local pid
    pid=$(sed -n '1p' "$WORK/dns/tcp4.pid")
    rm -rf "${FW_DNS_PROC:?}/$pid/fd"
    if fw_dns_ready >/dev/null 2>&1; then
        _bad "ready fails closed when ownership cannot be verified"
    else
        _ok "ready fails closed when ownership cannot be verified"
    fi
}

test_stop_refuses_unowned_pidfile() {
    _reset_lifecycle_env
    mkdir -p "$WORK/dns"
    sleep 30 &
    local stranger=$!
    printf '%s\n%s\n%s\n' "$stranger" "UDP4-LISTEN:1053" "deadbeef" >"$WORK/dns/udp4.pid"
    fw_dns_stop >/dev/null 2>&1
    if kill -0 "$stranger" 2>/dev/null && [ ! -f "$WORK/dns/udp4.pid" ]; then
        _ok "stop never signals a PID it does not own"
    else
        _bad "stop never signals a PID it does not own"
    fi
    kill -TERM "$stranger" 2>/dev/null || true
    wait "$stranger" 2>/dev/null || true
}

test_captured_upstream_rejects_embedded_resolver() {
    _reset_lifecycle_env
    export ADGUARD_USE_CUSTOM_DNS=false
    export FW_DNS_UPSTREAMS=$'nameserver 127.0.0.11\nnameserver 1.1.1.1'
    if _start_dns_mode TUN && grep -qx "FW_DNS_STATE_UPSTREAMS=1.1.1.1" "$WORK/dns/upstreams"; then
        _ok "captured upstreams drop the embedded resolver and keep the real one"
    else
        _bad "captured upstreams drop the embedded resolver and keep the real one ($(cat "$WORK/start.err" 2>/dev/null))"
    fi
}

test_captured_loopback_upstream_fails_closed() {
    _reset_lifecycle_env
    export ADGUARD_USE_CUSTOM_DNS=false
    export FW_DNS_UPSTREAMS=$'nameserver 127.0.0.53\nsearch lan'
    if _start_dns_mode TUN; then
        _bad "captured loopback resolvers are not used inside the container"
    else
        _ok "captured loopback resolvers are not used inside the container"
    fi
}

test_embedded_only_upstream_fails_closed() {
    _reset_lifecycle_env
    export ADGUARD_USE_CUSTOM_DNS=false
    export FW_DNS_UPSTREAMS="nameserver 127.0.0.11"
    if _start_dns_mode TUN; then
        _bad "a captured embedded-only resolver fails closed"
    else
        _ok "a captured embedded-only resolver fails closed"
    fi
}

test_external_resolver_requires_tunnel() {
    _reset_lifecycle_env
    export ADGUARD_CUSTOM_DNS=1.1.1.1
    unset FW_DNS_TUNNEL
    export FW_DNS_ROUTE_GET="$WORK/route-eth"
    if _start_dns_mode TUN; then
        _bad "an external resolver without a verified tunnel fails closed"
    else
        _ok "an external resolver without a verified tunnel fails closed"
    fi
}

test_tun_hostname_resolver_fails_closed() {
    _reset_lifecycle_env
    export ADGUARD_CUSTOM_DNS="dns.example.test"
    if _start_dns_mode TUN; then
        _bad "a hostname resolver in TUN mode fails closed"
    else
        _ok "a hostname resolver in TUN mode fails closed"
    fi
}

test_explicit_doh_upstream() (
    _reset_lifecycle_env
    export ADGUARD_FIREWALL_DOH='https://resolver.example.test/dns-query#192.0.2.20'
    export FW_DNS_TUNNEL=tun0
    export FW_DNS_ROUTE_GET="$WORK/route-tun"
    [ "$(_fw_dns_select_upstreams TUN)" = "$ADGUARD_FIREWALL_DOH" ] || return 1
    export FW_DNS_ROUTE_GET="$WORK/route-eth"
    ! _fw_dns_select_upstreams TUN >/dev/null 2>&1 || return 1
    [ "$(_fw_dns_select_upstreams SOCKS)" = "$ADGUARD_FIREWALL_DOH" ] || return 1
    export ADGUARD_FIREWALL_DOH='https://resolver.example.test/dns-query#127.0.0.11'
    ! _fw_dns_select_upstreams SOCKS >/dev/null 2>&1
)

test_socks_non_loopback_proxy_fails() {
    _reset_lifecycle_env
    export ADGUARD_SOCKS5_HOST=10.0.0.1
    if _start_dns_mode SOCKS; then
        _bad "a non-loopback SOCKS proxy fails closed"
    else
        _ok "a non-loopback SOCKS proxy fails closed"
    fi
}

test_socks_incomplete_credentials_fails() {
    _reset_lifecycle_env
    export ADGUARD_SOCKS5_USERNAME=user
    unset ADGUARD_SOCKS5_PASSWORD
    if _start_dns_mode SOCKS; then
        _bad "incomplete SOCKS credentials fail closed"
    else
        _ok "incomplete SOCKS credentials fail closed"
    fi
}

test_socks_start_succeeds() {
    _reset_lifecycle_env
    export ADGUARD_CUSTOM_DNS=203.0.113.20
    if _start_dns_mode SOCKS && fw_dns_ready >/dev/null 2>&1 && \
       grep -qx "FW_DNS_STATE_TRANSPORT=socks" "$WORK/dns/upstreams"; then
        _ok "SOCKS start publishes verified listeners"
    else
        _bad "SOCKS start publishes verified listeners ($(cat "$WORK/start.err" 2>/dev/null))"
    fi
}

# ---------------------------------------------------------------------------
# Query transport tests
# ---------------------------------------------------------------------------

test_tun_udp_query() {
    _require_cross_process_udp "TUN resolves a UDP query with an exact binary reply" || return 0
    _make_query
    _start_fixture udp || return
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0 &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "TUN resolves a UDP query with an exact binary reply"
    else
        _bad "TUN resolves a UDP query with an exact binary reply ($(tail -2 "$WORK/handler.err" 2>/dev/null))"
    fi
    _cleanup_fixture
}

test_tun_ipv6_udp_query() {
    _require_cross_process_udp "TUN resolves over an IPv6 UDP resolver" || return 0
    _make_query
    _start_fixture udp6 || return
    if _run_handler udp tun "::1" \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0 &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "TUN resolves over an IPv6 UDP resolver"
    else
        _bad "TUN resolves over an IPv6 UDP resolver ($(tail -2 "$WORK/handler.err" 2>/dev/null))"
    fi
    _cleanup_fixture
}

test_tun_truncated_reply_retries_tcp() {
    _require_cross_process_udp "a truncated UDP reply is retried over TCP" || return 0
    _make_query
    _start_fixture udp-tc || return
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0 &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "a truncated UDP reply is retried over TCP"
    else
        _bad "a truncated UDP reply is retried over TCP ($(tail -2 "$WORK/handler.err" 2>/dev/null))"
    fi
    _cleanup_fixture
}

test_tun_udp_timeout_falls_back_tcp() {
    _make_query
    _start_fixture tcp || return
    local started elapsed
    started=$(date +%s)
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0 &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        elapsed=$(( $(date +%s) - started ))
        if [ "$elapsed" -le 6 ]; then
            _ok "a silent UDP upstream falls back to TCP within the deadline"
        else
            _bad "a silent UDP upstream falls back to TCP within the deadline (${elapsed}s)"
        fi
    else
        _bad "a silent UDP upstream falls back to TCP within the deadline"
    fi
    _cleanup_fixture
}

test_tcp_client_framing() {
    _make_tcp_query
    _start_fixture tcp || return
    if ! _run_handler tcp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0; then
        _bad "TCP client framing is preserved end to end"
        _cleanup_fixture
        return
    fi
    local n
    n=$(wc -c <"$FIX_REPLY" | tr -d ' ')
    { _write_u16 "$n"; cat "$FIX_REPLY"; } >"$WORK/expected.tcp"
    if cmp -s "$WORK/reply.bin" "$WORK/expected.tcp"; then
        _ok "TCP client framing is preserved end to end"
    else
        _bad "TCP client framing is preserved end to end"
    fi
    _cleanup_fixture
}

# A well framed answer that belongs to another query must never reach the
# client; this is what makes the fixture's header layout load bearing.
test_mismatched_reply_is_not_forwarded() {
    _make_tcp_query
    _start_fixture tcp-badid || return
    if _run_handler tcp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0; then
        _bad "a reply with another transaction ID is not forwarded"
    else
        _ok "a reply with another transaction ID is not forwarded"
    fi
    if [ -s "$WORK/reply.bin" ]; then
        _bad "a mismatched reply leaves no bytes for the client"
    else
        _ok "a mismatched reply leaves no bytes for the client"
    fi
    _cleanup_fixture
}

test_tun_ipv6_tcp_fallback() {
    _make_tcp_query
    _start_fixture tcp6 || return
    if _run_handler tcp tun "::1" \
        FW_DNS_UPSTREAM_PORT="$(cat "$FIX_PORT")" FW_DNS_TUNNEL=tun0; then
        local n
        n=$(wc -c <"$FIX_REPLY" | tr -d ' ')
        { _write_u16 "$n"; cat "$FIX_REPLY"; } >"$WORK/expected6.tcp"
        if cmp -s "$WORK/reply.bin" "$WORK/expected6.tcp"; then
            _ok "TUN resolves over an IPv6 TCP resolver"
        else
            _bad "TUN resolves over an IPv6 TCP resolver"
        fi
    else
        _bad "TUN resolves over an IPv6 TCP resolver ($(tail -2 "$WORK/handler.err" 2>/dev/null))"
    fi
    _cleanup_fixture
}

test_socks5_no_auth() {
    _make_query
    _start_fixture socks || return
    if _run_handler udp socks "dns.example.test" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")" \
        FW_DNS_DEADLINE=4 &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY" &&
       grep -q "connect atyp=3 target=dns.example.test port=53" "$FIX_LOG"; then
        _ok "SOCKS5 resolves a hostname resolver via domain type at port 53"
    else
        _bad "SOCKS5 resolves a hostname resolver via domain type at port 53 ($(tail -2 "$WORK/handler.err" 2>/dev/null))"
    fi
    _cleanup_fixture
}

test_socks5_username_password() {
    _make_query
    _start_fixture socks-auth testuser testpass || return
    if _run_handler udp socks "203.0.113.20" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")" \
        ADGUARD_SOCKS5_USERNAME=testuser ADGUARD_SOCKS5_PASSWORD=testpass &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY" &&
       grep -q "auth user=testuser pass=testpass" "$FIX_LOG" &&
       ! grep -q "testpass" "$WORK/handler.err"; then
        _ok "SOCKS5 username/password auth never leaks the secret to logs"
    else
        _bad "SOCKS5 username/password auth never leaks the secret to logs"
    fi
    _cleanup_fixture
}

test_socks5_bad_credentials_fail() {
    _make_query
    _start_fixture socks-auth testuser testpass || return
    if _run_handler udp socks "203.0.113.20" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")" \
        ADGUARD_SOCKS5_USERNAME=testuser ADGUARD_SOCKS5_PASSWORD=wrongpass; then
        _bad "wrong SOCKS5 credentials fail closed"
    else
        _ok "wrong SOCKS5 credentials fail closed"
    fi
    _cleanup_fixture
}

test_socks5_reject_has_no_direct_fallback() {
    _make_query
    _start_fixture socks-reject || return
    if _run_handler udp socks "dns.example.test" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")"; then
        _bad "a rejected SOCKS5 CONNECT has no direct DNS fallback"
    else
        if ! grep -q "dns_bytes=" "$FIX_LOG"; then
            _ok "a rejected SOCKS5 CONNECT has no direct DNS fallback"
        else
            _bad "a rejected SOCKS5 CONNECT has no direct DNS fallback (DNS was forwarded)"
        fi
    fi
    _cleanup_fixture
}

test_socks5_ipv6_target() {
    _make_query
    _start_fixture socks || return
    if _run_handler udp socks "2001:db8::1" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")" &&
       cmp -s "$WORK/reply.bin" "$FIX_REPLY" &&
       grep -q "connect atyp=4 target=2001:db8::1 port=53" "$FIX_LOG"; then
        _ok "SOCKS5 encodes an IPv6 resolver as address type 4"
    else
        _bad "SOCKS5 encodes an IPv6 resolver as address type 4"
    fi
    _cleanup_fixture
}

test_socks5_deadline_is_bounded() {
    _make_query
    _start_fixture socks-hang || return
    local started elapsed
    started=$(date +%s)
    if _run_handler udp socks "dns.example.test" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$(cat "$FIX_PORT")" \
        FW_DNS_DEADLINE=2; then
        _bad "a hung SOCKS5 proxy is cut off by the deadline"
    else
        elapsed=$(( $(date +%s) - started ))
        if [ "$elapsed" -le 6 ]; then
            _ok "a hung SOCKS5 proxy is cut off by the deadline"
        else
            _bad "a hung SOCKS5 proxy is cut off by the deadline (${elapsed}s)"
        fi
    fi
    _cleanup_fixture
}

test_tun_route_failure_fails_closed() {
    _make_query
    if _run_handler udp tun 1.1.1.1 \
        FW_DNS_TUNNEL=tun0 FW_DNS_ROUTE_GET="$WORK/route-eth"; then
        _bad "a resolver outside the tunnel fails closed without direct fallback"
    else
        _ok "a resolver outside the tunnel fails closed without direct fallback"
    fi
}

test_tun_hostname_upstream_rejected() {
    _make_query
    if _run_handler udp tun "dns.example.test" FW_DNS_TUNNEL=tun0; then
        _bad "a hostname resolver in TUN mode is rejected"
    else
        _ok "a hostname resolver in TUN mode is rejected"
    fi
}

test_tun_embedded_resolver_rejected() {
    _make_query
    if _run_handler udp tun 127.0.0.11 FW_DNS_TUNNEL=tun0; then
        _bad "the embedded resolver is rejected as a TUN upstream"
    else
        _ok "the embedded resolver is rejected as a TUN upstream"
    fi
}

test_no_upstream_rejected() {
    _make_query
    if _run_handler udp tun "" FW_DNS_TUNNEL=tun0; then
        _bad "an empty resolver list fails closed"
    else
        _ok "an empty resolver list fails closed"
    fi
}

test_socks_loopback_target_rejected() {
    _make_query
    if _run_handler udp socks "127.0.0.1" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT=1080 \
        FW_DNS_DEADLINE=1; then
        _bad "a loopback resolver through SOCKS is rejected"
    else
        _ok "a loopback resolver through SOCKS is rejected"
    fi
}

# ---------------------------------------------------------------------------

_HARNESS_COMPLETE=0

# test_summary is the EXIT trap.  A trap that only runs its last command does
# not publish that command's status, so the script must exit explicitly: a
# harness that printed failures and then exited 0 made run_tests.sh report a
# green gate.  A run that stops before the last case is a harness failure too.
test_summary() {
    local status=0
    _cleanup_fixture
    fw_dns_stop >/dev/null 2>&1 || true
    rm -rf "$WORK"
    echo ""
    echo "firewall_dns: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
    if [ "$_HARNESS_COMPLETE" -ne 1 ]; then
        echo "firewall_dns: harness stopped before the final case" >&2
        status=1
    fi
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

_fixture_py

test_ready_false_without_state
test_start_requires_socat
test_start_requires_handler
test_start_stop_ready_cycle
test_start_replaces_previous_generation
test_ready_false_when_listener_dies
test_ready_false_when_socket_absent
test_ready_false_when_socket_is_owned_by_another_process
test_ready_false_when_ownership_cannot_be_verified
test_stop_refuses_unowned_pidfile
test_captured_upstream_rejects_embedded_resolver
test_captured_loopback_upstream_fails_closed
test_embedded_only_upstream_fails_closed
test_external_resolver_requires_tunnel
test_tun_hostname_resolver_fails_closed
if test_explicit_doh_upstream; then
    _ok "explicit DoH requires a safe bootstrap address and mode-specific transport"
else
    _bad "explicit DoH requires a safe bootstrap address and mode-specific transport"
fi
test_socks_non_loopback_proxy_fails
test_socks_incomplete_credentials_fails
test_socks_start_succeeds
test_tun_udp_query
test_tun_ipv6_udp_query
test_tun_truncated_reply_retries_tcp
test_tun_udp_timeout_falls_back_tcp
test_tcp_client_framing
test_mismatched_reply_is_not_forwarded
test_tun_ipv6_tcp_fallback
test_socks5_no_auth
test_socks5_username_password
test_socks5_bad_credentials_fail
test_socks5_reject_has_no_direct_fallback
test_socks5_ipv6_target
test_socks5_deadline_is_bounded
test_tun_route_failure_fails_closed
test_tun_hostname_upstream_rejected
test_tun_embedded_resolver_rejected
test_no_upstream_rejected
test_socks_loopback_target_rejected

_HARNESS_COMPLETE=1

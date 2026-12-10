#!/bin/bash
#
# Regression tests for scripts/firewall-dns-query.sh: reply validation, the
# per-resolver budget and the embedded-resolver guard.
#
# The query handler is a standalone script, so every case drives it end to end
# through env + stdin and inspects the reply bytes, the exit status and stderr.
# A Python helper (test-only, never shipped in the image) provides the DNS and
# SOCKS5 peers.  No root, Docker, VPN or external network is used; every
# deadline is short and finite.
#
# Cases:
#   - a well formed reply (matching ID, QR=1, echoed question, valid sections)
#     is accepted, with and without an answer record;
#   - a reply with the wrong ID, QR=0 or a different question section is
#     refused instead of being forwarded to the client;
#   - a truncated UDP reply and a short non-empty UDP reply both fall back to
#     TCP;
#   - a peer that stops sending mid-frame fails immediately instead of looping
#     until the watchdog;
#   - a stalled resolver does not consume the budget of the next one, and the
#     whole request still finishes inside FW_DNS_DEADLINE;
#   - 127.0.0.11 and ambiguous IPv4 notation (127.0.0.011) can never become an
#     upstream.
#
# Usage:
#   bash tests/test_firewall_dns_query.sh

# The configuration-path cases export ADGUARD_* inside a subshell on purpose:
# that isolation is what keeps one case from leaking into the next, so the
# "modified in a subshell" notes are expected here.
# shellcheck disable=SC2030,SC2031

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HANDLER="$PROJECT_DIR/scripts/firewall-dns-query.sh"
BASH_BIN="${BASH:-/bin/bash}"

# The handler is spawned repeatedly; a glob of ADGUARD_* settings exported by
# the caller's shell must not decide these results.
for _v in $(env | sed -n 's/^\(ADGUARD_[A-Z0-9_]*\)=.*/\1/p'); do
    unset "$_v"
done
unset _v

WORK="$(mktemp -d)"
export HOME="$WORK/home"
mkdir -p "$HOME"

PASS=0
FAIL=0
SKIP=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
_skip() { echo "  SKIP: $1"; SKIP=$((SKIP + 1)); }

# SKIP is a macOS exception only.  On Linux a missing tool or a broken platform
# probe is a gate failure: a suite that silently reports "0 passed" must never
# look green (the same failure mode as a test harness that exits 0 on error).
_is_darwin() {
    [ "$(uname -s)" = "Darwin" ]
}

# _unsupported <case> <reason> — SKIP on macOS, FAIL everywhere else.
_unsupported() {
    if _is_darwin; then
        _skip "$1: $2 (macOS exception)"
        return 1
    fi
    _bad "$1: $2 on $(uname -s)"
    return 1
}

FIX_PID=""
_cleanup_fixture() {
    if [ -n "$FIX_PID" ]; then
        kill "$FIX_PID" 2>/dev/null || true
        wait "$FIX_PID" 2>/dev/null || true
        FIX_PID=""
    fi
}

_HARNESS_COMPLETE=0

test_summary() {
    local status=0
    _cleanup_fixture
    rm -rf "$WORK"
    echo ""
    echo "dns_query: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
    if [ "$_HARNESS_COMPLETE" -ne 1 ]; then
        echo "dns_query: harness stopped before the final case" >&2
        status=1
    fi
    if [ "$FAIL" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

trap test_summary EXIT

# ---------------------------------------------------------------------------
# Peer fixture (test-only)
# ---------------------------------------------------------------------------

cat >"$WORK/fixture.py" <<'PY'
import os
import socket
import sys
import threading
import time

mode, port_file, reply_file, log_file = sys.argv[1:5]

DNS_ID = b"\x12\x34"
OK_FLAGS = b"\x81\x80"    # QR=1, RD=1, RA=1
TC_FLAGS = b"\x82\x00"    # QR=1, TC=1
QR0_FLAGS = b"\x01\x00"   # QR=0: this is a query, not an answer
COUNTS_ONE_Q = b"\x00\x01\x00\x00\x00\x00\x00\x00"


def log(line):
    with open(log_file, "a") as f:
        f.write(line + "\n")


def ready(port):
    tmp = port_file + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(port))
    os.replace(tmp, port_file)


def read_exact(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def read_frame(conn):
    return read_exact(conn, int.from_bytes(read_exact(conn, 2), "big"))


def write_frame(conn, payload):
    conn.sendall(len(payload).to_bytes(2, "big") + payload)


def question(query):
    # The test query carries exactly one question and nothing after it.
    return query[12:]


def valid_reply(query):
    return DNS_ID + OK_FLAGS + COUNTS_ONE_Q + question(query)


def bad_id_reply(query):
    return b"\x12\x35" + OK_FLAGS + COUNTS_ONE_Q + question(query)


def qr0_reply(query):
    return DNS_ID + QR0_FLAGS + COUNTS_ONE_Q + question(query)


def wrong_question_reply(query):
    q = bytearray(question(query))
    q[0] = q[0] - 1          # "example" -> "xample": same length, other name
    return DNS_ID + OK_FLAGS + COUNTS_ONE_Q + bytes(q)


def answer_reply(query):
    # One compressed A record pointing at the question name.
    rr = b"\xc0\x0c" + b"\x00\x01" + b"\x00\x01" + b"\x00\x00\x00\x3c" + b"\x00\x04" + b"\x01\x02\x03\x04"
    return DNS_ID + OK_FLAGS + b"\x00\x01\x00\x01\x00\x00\x00\x00" + question(query) + rr


def record(reply):
    with open(reply_file, "wb") as f:
        f.write(reply)


BUILDERS = {
    "valid": valid_reply,
    "bad-id": bad_id_reply,
    "qr0": qr0_reply,
    "wrong-question": wrong_question_reply,
    "answer": answer_reply,
}


def listen_tcp(port=0):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(8)
    return s


def tcp_server(builder, hang=False, partial=False):
    s = listen_tcp()
    ready(s.getsockname()[1])
    conn, _ = s.accept()
    log("accept")
    query = read_frame(conn)
    log("query")
    if hang:
        time.sleep(10)
        return
    if partial:
        # Promise a 60 byte message, send 4 bytes, then close: the reader must
        # fail on the missing bytes instead of spinning.
        conn.sendall((60).to_bytes(2, "big") + b"\x12\x34\x81\x80")
        conn.close()
        s.close()
        return
    reply = builder(query)
    record(reply)
    write_frame(conn, reply)
    conn.close()
    s.close()


def udp_server(kind):
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(("127.0.0.1", 0))
    port = u.getsockname()[1]
    t = None
    if kind in ("tc", "short"):
        t = listen_tcp(port)
    ready(port)
    data, addr = u.recvfrom(65535)
    log("udp")
    if kind == "valid":
        reply = valid_reply(data)
        record(reply)
        u.sendto(reply, addr)
        u.close()
        return
    if kind == "tc":
        u.sendto(DNS_ID + TC_FLAGS, addr)
    else:
        u.sendto(b"\x12\x34\x81\x80", addr)   # short but non-empty
    u.close()
    conn, _ = t.accept()
    reply = valid_reply(read_frame(conn))
    record(reply)
    write_frame(conn, reply)
    conn.close()
    t.close()


def parse_target(conn, atyp):
    if atyp == 1:
        return socket.inet_ntoa(read_exact(conn, 4))
    if atyp == 4:
        return socket.inet_ntop(socket.AF_INET6, read_exact(conn, 16))
    if atyp == 3:
        return read_exact(conn, read_exact(conn, 1)[0]).decode("ascii")
    raise ValueError("bad atyp")


def socks_conn(conn, builder, hang_target):
    ver, n = read_exact(conn, 2)
    read_exact(conn, n)
    conn.sendall(b"\x05\x00")
    ver, cmd, rsv, atyp = read_exact(conn, 4)
    target = parse_target(conn, atyp)
    port = int.from_bytes(read_exact(conn, 2), "big")
    log("connect target=%s port=%d" % (target, port))
    conn.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
    if target == hang_target:
        time.sleep(10)
        return
    reply = builder(read_frame(conn))
    record(reply)
    write_frame(conn, reply)
    conn.close()


def socks_server(builder, hang_target=""):
    s = listen_tcp()
    ready(s.getsockname()[1])
    while True:
        try:
            conn, _ = s.accept()
        except OSError:
            return
        threading.Thread(target=socks_conn, args=(conn, builder, hang_target), daemon=True).start()


def udp_blackhole():
    # Bound and silent: the reader blocks until it is signalled, and nothing on
    # this port ever answers over TCP either.
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(("127.0.0.1", 0))
    ready(u.getsockname()[1])
    while True:
        try:
            u.recvfrom(65535)
        except OSError:
            return


def dual_server():
    # Same port on ::1 and 127.0.0.1 so one TUN upstream list can name two
    # resolvers: ::1 answers with a wrong ID, 127.0.0.1 answers correctly.
    v6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    v6.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    v6.bind(("::1", 0))
    v6.listen(4)
    port = v6.getsockname()[1]
    try:
        v4 = listen_tcp(port)
    except OSError as exc:
        with open(port_file, "w") as f:
            f.write("error: %s" % exc)
        return
    ready(port)

    def serve(sock, builder):
        conn, _ = sock.accept()
        log("accept")
        reply = builder(read_frame(conn))
        if builder is valid_reply:
            record(reply)
        write_frame(conn, reply)
        conn.close()

    threading.Thread(target=serve, args=(v6, bad_id_reply), daemon=True).start()
    serve(v4, valid_reply)


def udp_silent_dual():
    # UDP sockets that accept and never answer, plus the dual TCP pair: the
    # handler must not spend its whole per-resolver budget waiting on UDP.
    v6u = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    v6u.bind(("::1", 0))
    port = v6u.getsockname()[1]
    v4u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    v4u.bind(("127.0.0.1", port))

    def silent(sock):
        try:
            sock.settimeout(10)
            sock.recvfrom(65535)
        except OSError:
            pass

    threading.Thread(target=silent, args=(v6u,), daemon=True).start()
    threading.Thread(target=silent, args=(v4u,), daemon=True).start()

    v6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    v6.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    v6.bind(("::1", port))
    v6.listen(2)
    v4 = listen_tcp(port)
    ready(port)

    def serve(sock, builder):
        conn, _ = sock.accept()
        log("accept")
        reply = builder(read_frame(conn))
        if builder is valid_reply:
            record(reply)
        write_frame(conn, reply)
        conn.close()

    threading.Thread(target=serve, args=(v6, bad_id_reply), daemon=True).start()
    serve(v4, valid_reply)


name, arg = mode.split(":", 1) if ":" in mode else (mode, "")
if name == "tcp":
    tcp_server(BUILDERS[arg])
elif name == "tcp-hang":
    tcp_server(valid_reply, hang=True)
elif name == "tcp-partial":
    tcp_server(valid_reply, partial=True)
elif name == "udp":
    udp_server(arg)
elif name == "socks":
    socks_server(BUILDERS[arg])
elif name == "socks-two":
    socks_server(valid_reply, hang_target="203.0.113.20")
elif name == "dual":
    dual_server()
elif name == "udp-silent-dual":
    udp_silent_dual()
elif name == "udp-blackhole":
    udp_blackhole()
else:
    raise SystemExit("unknown fixture mode: " + mode)
PY

FIX_PORT=""
FIX_REPLY=""
FIX_LOG=""

_start_fixture() {
    local mode="$1" i value
    _cleanup_fixture
    FIX_PORT="$WORK/fix.port"
    FIX_REPLY="$WORK/fix.reply"
    FIX_LOG="$WORK/fix.log"
    FIX_PORT_VALUE=""
    rm -f "$FIX_PORT" "$FIX_REPLY" "$FIX_LOG"
    python3 "$WORK/fixture.py" "$mode" "$FIX_PORT" "$FIX_REPLY" "$FIX_LOG" \
        >"$WORK/fix.out" 2>"$WORK/fix.err" &
    FIX_PID=$!
    for i in $(seq 1 200); do
        [ -s "$FIX_PORT" ] && break
        sleep 0.05 &
        wait "$!" || true
    done
    if [ ! -s "$FIX_PORT" ]; then
        _bad "the DNS fixture failed to start: $(cat "$WORK/fix.err" 2>/dev/null)"
        return 1
    fi
    # A fixture that cannot publish a usable port is a broken case, never a
    # silent pass: the failure is counted here, in the parent shell.
    value=$(cat "$FIX_PORT" 2>/dev/null)
    case "$value" in
        ''|*[!0-9]*)
            _bad "the DNS fixture published no usable port: ${value:-missing}"
            return 1
            ;;
    esac
    FIX_PORT_VALUE="$value"
    return 0
}

_write_u16() {
    local n="$1"
    printf '%b' "\\$(printf '%03o' "$(((n >> 8) & 255))")\\$(printf '%03o' "$((n & 255))")"
}

# A single question for example.com, the shape a stub resolver sends.
_make_query() {
    printf '\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01' \
        >"$WORK/query.bin"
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
    : >"$WORK/reply.bin"
    : >"$WORK/handler.err"
    env FW_DNS_STREAM="$stream" \
        FW_DNS_TRANSPORT="$transport" \
        FW_DNS_UPSTREAMS_EFFECTIVE="$upstreams" \
        "$@" \
        "$BASH_BIN" "$HANDLER" <"$input" >"$WORK/reply.bin" 2>"$WORK/handler.err"
}

_handler_err_tail() {
    tail -2 "$WORK/handler.err" 2>/dev/null | tr '\n' ' '
}

# ---------------------------------------------------------------------------
# Platform probes
# ---------------------------------------------------------------------------

# The tools this suite really needs: the fixture runs on python3, and the
# handler reads processes with ps and payloads with dd/od/awk.
_require_tools() {
    local missing="" t
    for t in python3 ps dd od awk mkfifo; do
        command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
    done
    [ -z "$missing" ] && return 0
    _unsupported "$1" "required tool(s) missing:${missing}"
}

# The handler writes UDP datagrams from a child process.  Some hosts accept the
# write and never deliver the datagram, which would make every UDP case look
# like a code failure; probe it once and skip with the observed reason.
_UDP_STATE=""

_require_udp() {
    if [ -z "$_UDP_STATE" ]; then
        if _udp_probe; then
            _UDP_STATE="works"
        else
            _UDP_STATE="drops"
        fi
    fi
    [ "$_UDP_STATE" = "works" ] && return 0
    _unsupported "$1" "this host does not deliver a /dev/udp datagram written by a child process"
}

_udp_probe() {
    local dir="$WORK/udp-probe" pid i
    rm -rf "$dir"
    mkdir -p "$dir" || return 1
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
        sleep 0.05 &
        wait "$!" || true
    done
    if [ ! -s "$dir/port" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 1
    fi
    # shellcheck disable=SC2016 # positional parameters expand in the child shell
    "$BASH_BIN" -c 'exec 9<>"/dev/udp/$1/$2" || exit 1; cat "$3" >&9 || exit 1' \
        _ 127.0.0.1 "$(cat "$dir/port")" "$dir/payload" >/dev/null 2>&1 || true
    wait "$pid" 2>/dev/null
}

# _survivors — any process still carrying this request's workspace path or the
# handler path.  A finished request must leave none behind.
# shellcheck disable=SC2009 # pgrep cannot report the process group we need
_survivors() {
    ps ax -o pid=,ppid=,pgid=,etime=,args= 2>/dev/null \
        | grep -E "adguardvpn-dns-query\.|firewall-dns-query\.sh" \
        | grep -v grep || true
}

# _wait_no_survivors [ticks] — wait until nothing this request started is left.
# A normal exit clears immediately (measured: 0 ms to a few hundred ms under
# load); a process that is really leaked -- an orphan blocked on a socket --
# never clears, so the bound only decides how long a real leak may stay
# invisible.  5 s stays well below the 10 s deadline these cases grant, so a
# worker that ignored its own deadline is still caught here.
_wait_no_survivors() {
    local limit="${1:-50}" i=0
    while [ "$i" -lt "$limit" ]; do
        [ -z "$(_survivors)" ] && return 0
        sleep 0.1 &
        wait "$!" || true
        i=$((i + 1))
    done
    return 1
}

# _pgid_of <grep pattern> — process group of the first match, empty when none.
# shellcheck disable=SC2009 # pgrep cannot report the process group we need
_pgid_of() {
    ps ax -o pgid=,args= 2>/dev/null | grep -E "$1" | grep -v grep | awk 'NR==1 {print $1}'
}

# _handler_pgids — every process group that runs the worker itself (the request
# worker and, while an attempt is live, the attempt leader).  A descendant that
# is in none of these groups was put there by something the attempt cannot reap.
# shellcheck disable=SC2009 # pgrep cannot report the process group we need
_handler_pgids() {
    ps ax -o pgid=,args= 2>/dev/null \
        | grep -E "^ *[0-9]+ +[^ ]*bash .*scripts/firewall-dns-query\.sh$" \
        | awk '{print $1}' | sort -u | tr '\n' ' '
}

# ---------------------------------------------------------------------------
# Process-group ownership (cancellation must reach every descendant)
# ---------------------------------------------------------------------------

# The worker must be able to read a request without losing group membership: a
# reader blocked on a client that never sends must die from the watchdog's group
# signal, not linger as an orphan.
test_blocked_request_read_is_signalled() {
    _reset_case
    local fifo="$WORK/in.fifo" writer rc=0 start elapsed left
    rm -f "$fifo"
    mkfifo "$fifo" || {
        _bad "the watchdog's group signal reaches a blocked request read (no fifo)"
        return
    }
    # The writer holds the pipe open and sends nothing: only a signal can end
    # the blocked read.
    (
        exec 3>"$fifo"
        sleep 30 &
        wait "$!" 2>/dev/null || true
    ) &
    writer=$!
    start=$(date +%s)
    env FW_DNS_STREAM=udp FW_DNS_TRANSPORT=tun FW_DNS_UPSTREAMS_EFFECTIVE=127.0.0.1 \
        FW_DNS_DEADLINE=2 bash "$HANDLER" <"$fifo" >"$WORK/reply.bin" 2>"$WORK/handler.err" || rc=$?
    elapsed=$(( $(date +%s) - start ))
    # Sample the survivors while the writer still holds the pipe open: an
    # orphaned reader would otherwise end at EOF and hide the leak.
    left=""
    _wait_no_survivors || left=$(_survivors)
    kill -KILL "$writer" 2>/dev/null || true
    wait "$writer" 2>/dev/null || true
    rm -f "$fifo"

    if [ "$rc" -eq 0 ]; then
        _bad "the watchdog's group signal reaches a blocked request read (exit 0)"
    elif [ "$elapsed" -gt 5 ]; then
        _bad "the watchdog's group signal reaches a blocked request read (${elapsed}s)"
    elif [ -n "$left" ]; then
        _bad "the watchdog's group signal reaches a blocked request read (survivors: ${left})"
    else
        _ok "the watchdog's group signal reaches a blocked request read"
    fi
}

# Everything an attempt starts must live in the attempt's process group, so a
# single group kill reaches it.  A nested timeout(1) used to give the datagram
# reader a group of its own that no attempt-level signal could reach.
test_attempt_descendants_share_the_attempt_group() {
    _reset_case
    _make_query
    _start_fixture "udp-blackhole" || return
    local port="$FIX_PORT_VALUE" hp worker_pgids dd_pgid left
    env FW_DNS_STREAM=udp FW_DNS_TRANSPORT=tun FW_DNS_UPSTREAMS_EFFECTIVE=127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 \
        FW_DNS_DEADLINE=2 FW_DNS_QUERY_TIMEOUT=2 \
        bash "$HANDLER" <"$WORK/query.bin" >"$WORK/reply.bin" 2>"$WORK/handler.err" &
    hp=$!
    sleep 0.6 &
    wait "$!" || true
    worker_pgids=$(_handler_pgids)
    dd_pgid=$(_pgid_of "dd bs=65535")
    wait "$hp" 2>/dev/null || true
    left=""
    _wait_no_survivors || left=$(_survivors)

    if [ -z "$dd_pgid" ]; then
        _bad "the datagram reader runs inside the attempt's process group (no reader observed)"
    elif ! printf '%s' " ${worker_pgids} " | grep -q " ${dd_pgid} "; then
        _bad "the datagram reader runs inside the attempt's process group (worker groups='${worker_pgids}' reader=${dd_pgid})"
    elif [ -n "$left" ]; then
        _bad "the datagram reader runs inside the attempt's process group (survivors: ${left})"
    else
        _ok "the datagram reader runs inside the attempt's process group"
    fi
}

# A cancellation that lands right after the fork, before the attempt's pid can be
# recorded, must still reap the group it created.
test_cancellation_at_the_spawn_boundary() {
    _reset_case
    _make_query
    _start_fixture "tcp-hang" || return
    local port="$FIX_PORT_VALUE" hp i rc=0 left
    env FW_DNS_STREAM=udp FW_DNS_TRANSPORT=tun FW_DNS_UPSTREAMS_EFFECTIVE=127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=10 \
        bash "$HANDLER" <"$WORK/query.bin" >"$WORK/reply.bin" 2>"$WORK/handler.err" &
    hp=$!
    # Wait until the worker has actually forked its attempt, so the signal lands
    # at the spawn/registration boundary instead of before the spawn.
    for i in $(seq 1 200); do
        [ -n "$(_pgid_of "dd bs=65535" 2>/dev/null)" ] && break
        sleep 0.01 &
        wait "$!" || true
    done
    kill -TERM "$hp" 2>/dev/null || true
    kill -TERM "$hp" 2>/dev/null || true
    wait "$hp" 2>/dev/null || rc=$?
    left=""
    _wait_no_survivors || left=$(_survivors)

    if [ "$rc" -eq 0 ]; then
        _bad "a cancellation at the spawn boundary leaves no group (exit 0)"
    elif [ -n "$left" ]; then
        _bad "a cancellation at the spawn boundary leaves no group (survivors: ${left})"
    else
        _ok "a cancellation at the spawn boundary leaves no group"
    fi
    _cleanup_fixture
}

# A second signal that arrives while the cleanup is already running must not
# interrupt it: the reaping is re-entrant and idempotent.
test_reentrant_cancellation_during_cleanup() {
    _reset_case
    _make_query
    _start_fixture "tcp-hang" || return
    local port="$FIX_PORT_VALUE" hp i rc=0 left
    env FW_DNS_STREAM=udp FW_DNS_TRANSPORT=tun FW_DNS_UPSTREAMS_EFFECTIVE=127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=10 \
        bash "$HANDLER" <"$WORK/query.bin" >"$WORK/reply.bin" 2>"$WORK/handler.err" &
    hp=$!
    # Let the attempt live so there is a group to reap.
    for i in $(seq 1 100); do
        [ -n "$(_pgid_of "dd bs=65535" 2>/dev/null)" ] && break
        sleep 0.02 &
        wait "$!" || true
    done
    kill -TERM "$hp" 2>/dev/null || true
    # Land a second signal while the cleanup is in flight.
    sleep 0.02 &
    wait "$!" || true
    kill -TERM "$hp" 2>/dev/null || true
    kill -TERM "$hp" 2>/dev/null || true
    wait "$hp" 2>/dev/null || rc=$?
    left=""
    _wait_no_survivors || left=$(_survivors)

    if [ "$rc" -eq 0 ]; then
        _bad "a re-entrant cancellation during cleanup leaves no survivor (exit 0)"
    elif [ -n "$left" ]; then
        _bad "a re-entrant cancellation during cleanup leaves no survivor (survivors: ${left})"
    else
        _ok "a re-entrant cancellation during cleanup leaves no survivor"
    fi
    _cleanup_fixture
}

# ---------------------------------------------------------------------------
# Canonical address parsing
# ---------------------------------------------------------------------------

# The shared parser must fold every mapped spelling onto the IPv4 address it
# names, and must refuse malformed text instead of turning it into another
# address.  This is the guard the configuration and query paths share.
test_mapped_ipv6_normalization() {
    local -a cases=(
        "::ffff:127.0.0.11|127.0.0.11"
        "0:0:0:0:0:ffff:7f00:b|127.0.0.11"
        "::FFFF:7F00:B|127.0.0.11"
        "0000:0000:0000:0000:0000:ffff:7f00:000b|127.0.0.11"
        "::ffff:0:7f00:b|::ffff:0:7f00:b"
        "2001:db8::1|2001:db8::1"
        "::1|::1"
        "1.1.1.1|1.1.1.1"
    )
    local -a refused=("::ffff:127.0.0.300" "::ffff:1.2.3" "127.0.0.011" "10.1")
    local entry input want got bad=0

    for entry in "${cases[@]}"; do
        input="${entry%%|*}"
        want="${entry#*|}"
        if ! got=$( (
            # shellcheck source=../scripts/lib/dns_address.sh
            source "$PROJECT_DIR/scripts/lib/dns_address.sh"
            _fw_dns_normalize_target "$input"
        ) 2>/dev/null ); then
            _bad "mapped and canonical address parsing (${input} was refused)"
            bad=1
            continue
        fi
        if [ "$got" != "$want" ]; then
            _bad "mapped and canonical address parsing (${input} -> '${got}', want '${want}')"
            bad=1
        fi
    done

    for entry in "${refused[@]}"; do
        if (
            # shellcheck source=../scripts/lib/dns_address.sh
            source "$PROJECT_DIR/scripts/lib/dns_address.sh"
            _fw_dns_normalize_target "$entry"
        ) >/dev/null 2>&1; then
            _bad "mapped and canonical address parsing (${entry} was accepted)"
            bad=1
        fi
    done

    [ "$bad" -eq 0 ] && _ok "mapped and canonical address parsing"
}

# ---------------------------------------------------------------------------
# A well formed reply is accepted
# ---------------------------------------------------------------------------

test_valid_tcp_reply_is_accepted() {
    _reset_case
    _make_query
    _start_fixture "tcp:valid" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=6 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "a valid TCP reply is forwarded byte for byte"
    else
        _bad "a valid TCP reply is forwarded byte for byte ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_valid_reply_with_answer_record_is_accepted() {
    _reset_case
    _make_query
    _start_fixture "tcp:answer" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=6 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "a reply carrying an answer record is accepted"
    else
        _bad "a reply carrying an answer record is accepted ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_valid_udp_reply_is_accepted() {
    _reset_case
    _require_udp "a valid UDP reply is forwarded byte for byte" || return 0
    _make_query
    _start_fixture "udp:valid" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=6 FW_DNS_QUERY_TIMEOUT=2 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        _ok "a valid UDP reply is forwarded byte for byte"
    else
        _bad "a valid UDP reply is forwarded byte for byte ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

# ---------------------------------------------------------------------------
# A reply that does not answer this query is refused
# ---------------------------------------------------------------------------

# _expect_rejected <case> <fixture mode> <expected stderr fragment>
_expect_rejected() {
    local label="$1" mode="$2" want="$3" port
    _reset_case
    _make_query
    _start_fixture "$mode" || return
    port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=4 FW_DNS_QUERY_TIMEOUT=1; then
        _bad "$label (the mismatched reply was accepted)"
    elif [ -s "$WORK/reply.bin" ]; then
        _bad "$label (a reply was still written to the client)"
    elif ! grep -q "$want" "$WORK/handler.err"; then
        _bad "$label (no diagnostic naming the mismatch: $(_handler_err_tail))"
    else
        _ok "$label"
    fi
    _cleanup_fixture
}

test_reply_with_wrong_id_is_rejected() {
    _expect_rejected "a reply with the wrong transaction ID is refused" "tcp:bad-id" \
        "does not match the query"
}

test_reply_with_qr_zero_is_rejected() {
    _expect_rejected "a QR=0 message is refused instead of being forwarded" "tcp:qr0" \
        "does not match the query"
}

test_reply_for_another_question_is_rejected() {
    _expect_rejected "a reply for another question is refused" "tcp:wrong-question" \
        "does not match the query"
}

# ---------------------------------------------------------------------------
# Fallback: a bad transmission must not end the request
# ---------------------------------------------------------------------------

test_truncated_udp_reply_falls_back_to_tcp() {
    _reset_case
    _require_udp "a truncated UDP reply is retried over TCP" || return 0
    _make_query
    _start_fixture "udp:tc" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=6 FW_DNS_QUERY_TIMEOUT=2 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY" &&
        grep -q "truncated the reply" "$WORK/handler.err"; then
        _ok "a truncated UDP reply is retried over TCP"
    else
        _bad "a truncated UDP reply is retried over TCP ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_short_udp_reply_falls_back_to_tcp() {
    _reset_case
    _require_udp "a short non-empty UDP reply is retried over TCP" || return 0
    _make_query
    _start_fixture "udp:short" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=6 FW_DNS_QUERY_TIMEOUT=2 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY" &&
        grep -q "does not match the query; retrying over TCP" "$WORK/handler.err"; then
        _ok "a short non-empty UDP reply is retried over TCP"
    else
        _bad "a short non-empty UDP reply is retried over TCP ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_mismatched_resolver_falls_through_to_the_next_one() {
    _reset_case
    _make_query
    _start_fixture "dual" || return
    local port="$FIX_PORT_VALUE"
    local start elapsed
    start=$(date +%s)
    if _run_handler udp tun "::1 127.0.0.1" \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=8 FW_DNS_QUERY_TIMEOUT=1 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 8 ]; then
            _ok "a mismatched resolver is skipped for the next one"
        else
            _bad "a mismatched resolver is skipped for the next one (${elapsed}s)"
        fi
    else
        _bad "a mismatched resolver is skipped for the next one ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

# ---------------------------------------------------------------------------
# No progress on the wire must fail now, not at the watchdog
# ---------------------------------------------------------------------------

test_partial_tcp_reply_fails_fast() {
    _reset_case
    _make_query
    _start_fixture "tcp-partial" || return
    local port="$FIX_PORT_VALUE"
    local start elapsed
    start=$(date +%s)
    if _run_handler udp tun 127.0.0.1 \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=8 FW_DNS_QUERY_TIMEOUT=1; then
        _bad "a reply that stops mid-message fails without spinning (exit 0)"
    else
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 4 ]; then
            _ok "a reply that stops mid-message fails without spinning"
        else
            _bad "a reply that stops mid-message fails without spinning (${elapsed}s)"
        fi
    fi
    _cleanup_fixture
}

test_truncated_client_frame_fails_fast() {
    _reset_case
    # A TCP client that promises 48 bytes and sends 2: the worker must reject
    # the request now instead of looping until the whole-request watchdog.
    printf '\x00\x30\x12\x34' >"$WORK/query.tcp"
    local start elapsed
    start=$(date +%s)
    if _run_handler tcp tun 127.0.0.1 FW_DNS_DEADLINE=8; then
        _bad "a truncated client frame fails without spinning (exit 0)"
    else
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 3 ] && grep -q "could not read the DNS request" "$WORK/handler.err"; then
            _ok "a truncated client frame fails without spinning"
        else
            _bad "a truncated client frame fails without spinning (${elapsed}s, $(_handler_err_tail))"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Per-resolver budget
# ---------------------------------------------------------------------------

test_stalled_resolver_does_not_starve_the_next() {
    _reset_case
    _make_query
    _start_fixture "socks-two" || return
    local port="$FIX_PORT_VALUE"
    local start elapsed
    start=$(date +%s)
    if _run_handler udp socks "203.0.113.20 203.0.113.21" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$port" \
        FW_DNS_DEADLINE=8 FW_DNS_QUERY_TIMEOUT=1 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 8 ]; then
            _ok "a silent proxy resolver does not consume the next one's budget"
        else
            _bad "a silent proxy resolver does not consume the next one's budget (${elapsed}s)"
        fi
    else
        _bad "a silent proxy resolver does not consume the next one's budget ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_silent_udp_leaves_room_for_the_tcp_retry() {
    _reset_case
    _make_query
    _start_fixture "udp-silent-dual" || return
    local port="$FIX_PORT_VALUE" start elapsed
    start=$(date +%s)
    if _run_handler udp tun "::1 127.0.0.1" \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 \
        FW_DNS_DEADLINE=4 FW_DNS_QUERY_TIMEOUT=2 &&
        cmp -s "$WORK/reply.bin" "$FIX_REPLY"; then
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 4 ]; then
            _ok "a blackholed UDP resolver still gets its TCP retry"
        else
            _bad "a blackholed UDP resolver still gets its TCP retry (${elapsed}s)"
        fi
    else
        _bad "a blackholed UDP resolver still gets its TCP retry ($(_handler_err_tail))"
    fi
    _cleanup_fixture
}

test_stalled_proxy_is_bounded_by_the_deadline() {
    _reset_case
    _make_query
    _start_fixture "socks-two" || return
    local port="$FIX_PORT_VALUE"
    local start elapsed
    start=$(date +%s)
    if _run_handler udp socks "203.0.113.20" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$port" \
        FW_DNS_DEADLINE=3 FW_DNS_QUERY_TIMEOUT=1; then
        _bad "a silent proxy is cut off by the whole-request deadline (exit 0)"
    else
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -le 6 ]; then
            _ok "a silent proxy is cut off by the whole-request deadline"
        else
            _bad "a silent proxy is cut off by the whole-request deadline (${elapsed}s)"
        fi
    fi
    _cleanup_fixture
}

# ---------------------------------------------------------------------------
# The Docker embedded resolver and ambiguous IPv4 notation
# ---------------------------------------------------------------------------

# _expect_upstream_refused <case> <upstream> <expected stderr fragment>
_expect_upstream_refused() {
    local label="$1" upstream="$2" want="$3" port elapsed start
    _reset_case
    _make_query
    _start_fixture "tcp:valid" || return
    port="$FIX_PORT_VALUE"
    start=$(date +%s)
    if _run_handler udp tun "$upstream" \
        FW_DNS_UPSTREAM_PORT="$port" FW_DNS_TUNNEL=tun0 FW_DNS_DEADLINE=4 FW_DNS_QUERY_TIMEOUT=1; then
        _bad "$label (the resolver was accepted)"
        _cleanup_fixture
        return
    fi
    elapsed=$(( $(date +%s) - start ))
    if ! grep -q "$want" "$WORK/handler.err"; then
        _bad "$label (no refusal diagnostic: $(_handler_err_tail))"
    elif [ "$elapsed" -gt 2 ]; then
        _bad "$label (refused only after ${elapsed}s: the address was used first)"
    elif [ -s "$FIX_LOG" ]; then
        _bad "$label (the query still reached a peer: $(tr '\n' ' ' <"$FIX_LOG"))"
    else
        _ok "$label"
    fi
    _cleanup_fixture
}

test_embedded_resolver_is_refused() {
    _expect_upstream_refused "the Docker embedded resolver is refused as an upstream" \
        "127.0.0.11" "refusing the Docker embedded resolver"
}

test_ambiguous_ipv4_notation_is_refused() {
    _expect_upstream_refused "an ambiguous IPv4 resolver (127.0.0.011) is refused" \
        "127.0.0.011" "ambiguous IPv4 notation"
}

test_ambiguous_ipv4_is_refused_in_socks_mode_too() {
    _reset_case
    _make_query
    _start_fixture "socks:valid" || return
    local port="$FIX_PORT_VALUE"
    if _run_handler udp socks "127.0.0.011" \
        ADGUARD_SOCKS5_HOST=127.0.0.1 ADGUARD_SOCKS5_PORT="$port" \
        FW_DNS_DEADLINE=3; then
        _bad "an ambiguous IPv4 SOCKS5 resolver is refused (the resolver was accepted)"
    elif ! grep -q "ambiguous IPv4 notation" "$WORK/handler.err"; then
        _bad "an ambiguous IPv4 SOCKS5 resolver is refused (no refusal diagnostic: $(_handler_err_tail))"
    elif [ -s "$FIX_LOG" ]; then
        _bad "an ambiguous IPv4 SOCKS5 resolver is refused (the query reached the proxy)"
    else
        _ok "an ambiguous IPv4 SOCKS5 resolver is refused"
    fi
    _cleanup_fixture
}

# ---------------------------------------------------------------------------
# Configuration path (scripts/lib/firewall_dns.sh)
# ---------------------------------------------------------------------------

# Both paths must use the same canonical parser: the configuration path may not
# select 127.0.0.011 as an upstream either, the exact embedded address keeps its
# existing WARN, and a normal address is still selected.
test_config_path_uses_the_same_canonical_parser() {
    local out rc=0

    out=$( (
        export FW_DNS_TUNNEL=tun0
        export ADGUARD_USE_CUSTOM_DNS=true
        export ADGUARD_CUSTOM_DNS=127.0.0.011
        # shellcheck source=../scripts/lib/firewall_dns.sh
        source "$PROJECT_DIR/scripts/lib/firewall_dns.sh"
        _fw_dns_select_upstreams TUN
    ) 2>&1 ) || rc=$?
    if [ "$rc" -eq 0 ]; then
        _bad "the configuration path refuses an ambiguous resolver address (selected '${out}')"
    elif ! printf '%s\n' "$out" | grep -q "ambiguous IPv4 notation"; then
        _bad "the configuration path refuses an ambiguous resolver address (no refusal: ${out})"
    else
        _ok "the configuration path refuses an ambiguous resolver address"
    fi

    rc=0
    out=$( (
        export FW_DNS_TUNNEL=tun0
        export ADGUARD_USE_CUSTOM_DNS=false
        export FW_DNS_UPSTREAMS="nameserver 127.0.0.11"
        # shellcheck source=../scripts/lib/firewall_dns.sh
        source "$PROJECT_DIR/scripts/lib/firewall_dns.sh"
        _fw_dns_select_upstreams TUN
    ) 2>&1 ) || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "ignoring Docker's embedded resolver 127.0.0.11"; then
        _ok "the exact embedded resolver keeps its existing WARN"
    else
        _bad "the exact embedded resolver keeps its existing WARN (rc=${rc}: ${out})"
    fi

    rc=0
    out=$( (
        export ADGUARD_USE_CUSTOM_DNS=true
        export ADGUARD_CUSTOM_DNS=1.1.1.1
        # shellcheck source=../scripts/lib/firewall_dns.sh
        source "$PROJECT_DIR/scripts/lib/firewall_dns.sh"
        _fw_dns_select_upstreams SOCKS
    ) 2>&1 ) || rc=$?
    if [ "$rc" -eq 0 ] && [ "$out" = "1.1.1.1" ]; then
        _ok "a canonical resolver address is still selected"
    else
        _bad "a canonical resolver address is still selected (rc=${rc}: ${out})"
    fi
}

# ---------------------------------------------------------------------------

_reset_case() {
    _cleanup_fixture
    rm -f "$WORK/reply.bin" "$WORK/handler.err" "$WORK/query.bin" "$WORK/query.tcp"
}

if _require_tools "the query handler and its peers can run on this host"; then
    test_valid_tcp_reply_is_accepted
test_valid_reply_with_answer_record_is_accepted
test_valid_udp_reply_is_accepted
test_reply_with_wrong_id_is_rejected
test_reply_with_qr_zero_is_rejected
test_reply_for_another_question_is_rejected
test_truncated_udp_reply_falls_back_to_tcp
test_short_udp_reply_falls_back_to_tcp
test_mismatched_resolver_falls_through_to_the_next_one
test_partial_tcp_reply_fails_fast
test_truncated_client_frame_fails_fast
test_stalled_resolver_does_not_starve_the_next
test_silent_udp_leaves_room_for_the_tcp_retry
test_stalled_proxy_is_bounded_by_the_deadline
test_embedded_resolver_is_refused
test_ambiguous_ipv4_notation_is_refused
test_ambiguous_ipv4_is_refused_in_socks_mode_too
test_config_path_uses_the_same_canonical_parser
test_blocked_request_read_is_signalled
test_attempt_descendants_share_the_attempt_group
test_cancellation_at_the_spawn_boundary
test_reentrant_cancellation_during_cleanup
test_mapped_ipv6_normalization
fi

_HARNESS_COMPLETE=1

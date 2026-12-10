#!/bin/bash
set -euo pipefail

# Test: Docker data directory permissions
#
# These are structural/static tests that validate the source code
# implements the correct permission checks. Full Docker integration
# tests (id -u == 1001, unwritable bind mount behavior) require
# a Docker daemon and are marked accordingly.
#
# Usage:  bash tests/test_docker_permissions.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0

# =============================================================================
# Test 1: docker-entrypoint.sh contains the fail-fast writable check
# =============================================================================

test_entrypoint_has_writable_check() {
    local entrypoint="${PROJECT_DIR}/scripts/docker-entrypoint.sh"

    # Must have exit 78 for unwritable data directory
    if grep -q 'exit 78' "$entrypoint"; then
        echo "  PASS: docker-entrypoint.sh contains exit 78 for unwritable data dir"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: docker-entrypoint.sh missing exit 78 for unwritable data dir"
        FAIL=$((FAIL + 1))
    fi

    # Must contain the chown hint
    if grep -q 'chown' "$entrypoint"; then
        echo "  PASS: docker-entrypoint.sh contains chown hint"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: docker-entrypoint.sh missing chown hint"
        FAIL=$((FAIL + 1))
    fi

    # Must use log_force for the error (visible even when SHOW_LOG=false)
    if grep -q 'log_force ERROR.*Data directory' "$entrypoint"; then
        echo "  PASS: docker-entrypoint.sh uses log_force for data dir error"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: docker-entrypoint.sh missing log_force for data dir error"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 2: docker-compose.yml has no runtime PUID/PGID
# =============================================================================

test_compose_no_runtime_puid_pgid() {
    local compose="${PROJECT_DIR}/docker-compose.yml"

    # Check that PUID/PGID are NOT in the environment block
    # Check that PUID is not referenced in the environment block (without expansion)
    if grep -q 'PUID=' "$compose" 2>/dev/null; then
        echo "  FAIL: docker-compose.yml still contains PUID/PGID in environment"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: docker-compose.yml has no runtime PUID/PGID"
        PASS=$((PASS + 1))
    fi
}

# =============================================================================
# Test 3: .env.example has no PUID/PGID
# =============================================================================

 test_dotenv_has_no_puid_pgid() {
    local dotenv="${PROJECT_DIR}/.env.example"

    if grep -q '^PUID=' "$dotenv" 2>/dev/null || grep -q '^PGID=' "$dotenv" 2>/dev/null; then
        echo "  FAIL: .env.example still contains PUID/PGID"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: .env.example has no PUID/PGID entries"
        PASS=$((PASS + 1))
    fi
}

# =============================================================================
# Test 4: Dockerfile retains PUID/PGID as build args
# =============================================================================

test_dockerfile_has_build_args() {
    local dockerfile="${PROJECT_DIR}/Dockerfile"

    if grep -q 'ARG PUID=' "$dockerfile" && grep -q 'ARG PGID=' "$dockerfile"; then
        echo "  PASS: Dockerfile has PUID/PGID as build args"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: Dockerfile missing PUID/PGID build args"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 5: Compose publishes no port by default
# =============================================================================
#
# The gateway's SOCKS listener binds to the container's loopback, and the image
# never binds 6089.  Docker forwards a published port to the container's bridge
# address, so a mapping of either port is dead: a workload in the shared
# namespace reaches socks5h://127.0.0.1:1080 directly, and a host connection
# reaches neither.  A future mapping is allowed only when it stays on loopback.

# _compose_port_entries <file> — print the raw entry of every published port.
# Static text scan: the suite runs with Bash, grep and awk only, no YAML parser.
_compose_port_entries() {
    awk '
        /^[[:space:]]*ports:[[:space:]]*$/ { in_ports = 1; next }
        in_ports {
            if ($0 ~ /^[[:space:]]*-[[:space:]]/) { print; next }
            if ($0 ~ /^[[:space:]]*(#.*)?$/) { next }
            in_ports = 0
        }
    ' "$1"
}

# _publish_binds_loopback <entry> — succeed only when the mapping is bound to
# 127.0.0.1 (or ::1).  A bare "HOST:CONTAINER" pair has no host IP and Docker
# binds it to 0.0.0.0, so it fails; so does any other address or form.
_publish_binds_loopback() {
    local entry="$1" host=""

    entry="${entry#"${entry%%[![:space:]]*}"}"   # left trim
    entry="${entry#-}"                           # drop the list dash
    entry="${entry#"${entry%%[![:space:]]*}"}"   # left trim after the dash
    entry="${entry%%#*}"                         # drop a trailing comment
    entry="${entry%"${entry##*[![:space:]]}"}"   # right trim
    entry="${entry#\"}"; entry="${entry%\"}"
    entry="${entry#\'}"; entry="${entry%\'}"
    entry="${entry%%/*}"                         # drop a /tcp or /udp suffix

    case "$entry" in
        *:*:*) host="${entry%:*:*}" ;;
        *) return 1 ;;                           # a lone port -> bound to 0.0.0.0
    esac
    if [[ "$entry" =~ ^[0-9]+:[0-9]+$ ]]; then
        return 1                                 # no host IP -> 0.0.0.0
    fi
    case "$host" in
        127.0.0.1|::1|'[::1]') return 0 ;;
        *) return 1 ;;
    esac
}

test_compose_publishes_no_ports() {
    local compose="${PROJECT_DIR}/docker-compose.yml"
    local entries entry bad=""

    if grep -q '^version:' "$compose"; then
        echo "  FAIL: docker-compose.yml still declares obsolete top-level version"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: docker-compose.yml declares no obsolete top-level version"
        PASS=$((PASS + 1))
    fi

    entries="$(_compose_port_entries "$compose")"
    if [ -n "$entries" ]; then
        while IFS= read -r entry; do
            if ! _publish_binds_loopback "$entry"; then
                bad="${bad}${entry#"${entry%%[![:space:]]*}"}"$'\n'
            fi
        done <<<"$entries"
    fi

    if [ -n "$bad" ]; then
        echo "  FAIL: docker-compose.yml publishes a port outside loopback:"
        printf '%s' "$bad" | sed 's/^/        /'
        FAIL=$((FAIL + 1))
    elif [ -n "$entries" ]; then
        echo "  FAIL: docker-compose.yml publishes a port; the shared namespace already reaches the loopback listener"
        FAIL=$((FAIL + 1))
    elif grep -qE '^[[:space:]]*ports:' "$compose"; then
        echo "  FAIL: docker-compose.yml has a ports key this scan cannot read (one block entry per line)"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: docker-compose.yml publishes no port"
        PASS=$((PASS + 1))
    fi
}

# _publish_verdict <file> — classify the first publish entry of a compose file.
_publish_verdict() {
    local entries
    entries="$(_compose_port_entries "$1")"
    if [ -z "$entries" ]; then
        printf 'none'
        return 0
    fi
    if [ "$(printf '%s\n' "$entries" | wc -l | tr -d ' ')" != "1" ]; then
        printf 'multiple'
        return 0
    fi
    if _publish_binds_loopback "$entries"; then
        printf 'loopback'
    else
        printf 'external'
    fi
}

# The scan above is only worth its PASS when a bad mapping would fail it, so
# each classification is proved against a synthetic compose file.
test_compose_port_scan_classifies_publishes() {
    local dir name expect file got
    dir="$(mktemp -d "${TMPDIR:-/tmp}/adguardvpn-compose-ports.XXXXXX")"

    printf 'services:\n    svc:\n        image: test\n' >"${dir}/none.yml"
    printf 'services:\n    svc:\n        ports:\n            - "127.0.0.1:1080:1080"   # loopback\n' >"${dir}/loopback.yml"
    printf 'services:\n    svc:\n        ports:\n            - "1080:1080"\n' >"${dir}/bare.yml"
    printf 'services:\n    svc:\n        ports:\n            - "0.0.0.0:1080:1080"\n' >"${dir}/wildcard.yml"

    for name in none loopback bare wildcard; do
        case "$name" in
            none)     expect="none" ;;
            loopback) expect="loopback" ;;
            bare|wildcard) expect="external" ;;
        esac
        file="${dir}/${name}.yml"
        got="$(_publish_verdict "$file")"
        if [ "$got" = "$expect" ]; then
            echo "  PASS: the compose port scan classifies ${name} as ${expect}"
            PASS=$((PASS + 1))
        else
            echo "  FAIL: the compose port scan classifies ${name} as ${got}, expected ${expect}"
            FAIL=$((FAIL + 1))
        fi
    done

    rm -rf "$dir"
}

# =============================================================================
# Test 6: Dockerfile installs sudoers via /etc/sudoers.d/ (hygiene + visudo gate)
# =============================================================================

test_dockerfile_uses_sudoers_d_file() {
    local dockerfile="${PROJECT_DIR}/Dockerfile"

    # The legacy pattern `echo ... >> /etc/sudoers` is forbidden because the
    # main /etc/sudoers is a single point of failure.  A dedicated file under
    # /etc/sudoers.d/ with mode 0440 and a visudo -cf build gate is the
    # supported path.
    if grep -qE '^[^#]*>>[[:space:]]*/etc/sudoers([[:space:]]|$)' "$dockerfile"; then
        echo "  FAIL: Dockerfile still appends to /etc/sudoers directly"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: Dockerfile does not append to /etc/sudoers"
        PASS=$((PASS + 1))
    fi

    if grep -q '/etc/sudoers.d/adguardvpn-cli' "$dockerfile"; then
        echo "  PASS: Dockerfile installs /etc/sudoers.d/adguardvpn-cli"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: Dockerfile missing /etc/sudoers.d/adguardvpn-cli install"
        FAIL=$((FAIL + 1))
    fi

    if grep -q 'chmod 0440 /etc/sudoers.d/adguardvpn-cli' "$dockerfile"; then
        echo "  PASS: Dockerfile pins sudoers file to mode 0440"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: Dockerfile missing chmod 0440 on sudoers file"
        FAIL=$((FAIL + 1))
    fi

    if grep -q 'visudo -cf /etc/sudoers.d/adguardvpn-cli' "$dockerfile"; then
        echo "  PASS: Dockerfile validates sudoers with visudo -cf"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: Dockerfile missing visudo -cf build gate"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 7: docker-compose.yml retains NET_ADMIN for persistent identity
# =============================================================================

test_compose_keeps_net_admin_capability() {
    local compose="${PROJECT_DIR}/docker-compose.yml"

    if grep -qE 'NET_ADMIN' "$compose"; then
        echo "  PASS: docker-compose.yml retains NET_ADMIN for ip link set"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: docker-compose.yml lost NET_ADMIN capability"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Test 8: README states the published-port facts
# =============================================================================
#
# 6089 is not a listener in the image and loopback mappings never answered the
# host, so the security section must not present either port as published or
# host-reachable.  The shared-namespace usage stays documented.

# _readme_published_ports_bullet <file> — print the "Published ports" bullet.
_readme_published_ports_bullet() {
    awk '/^- \*\*Published ports\.\*\*/ { print; exit }' "$1"
}

test_readme_published_ports_are_not_claimed() {
    local readme="${PROJECT_DIR}/README.md"
    local bullet
    bullet="$(_readme_published_ports_bullet "$readme")"

    if [ -z "$bullet" ]; then
        echo "  FAIL: README has no 'Published ports' security bullet"
        FAIL=$((FAIL + 1))
        return 0
    fi

    if printf '%s\n' "$bullet" | grep -q 'Compose publishes no ports'; then
        echo "  PASS: README says Compose publishes no ports"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: README does not say Compose publishes no ports"
        FAIL=$((FAIL + 1))
    fi

    if printf '%s\n' "$bullet" | grep -qE '(binds?|publishes?|maps?|exposes?) (SOCKS5|the internal API/DNS port)|reachable from the host|accessible from the host'; then
        echo "  FAIL: README claims a gateway port is published to or reachable from the host"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: README claims no host-published gateway port"
        PASS=$((PASS + 1))
    fi

    if printf '%s\n' "$bullet" | grep -q '6089' && \
       printf '%s\n' "$bullet" | grep -qE '(no|not|never)[^.]*6089|6089[^.]*(no|not|never)'; then
        echo "  PASS: README states that 6089 has no listener"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: README still presents 6089 as a gateway port"
        FAIL=$((FAIL + 1))
    fi
}

test_readme_documents_opt_in_host_access() {
    local readme="${PROJECT_DIR}/README.md"
    local bullet
    bullet="$(_readme_published_ports_bullet "$readme")"

    if printf '%s\n' "$bullet" | grep -q 'ADGUARD_SOCKS5_HOST' && \
       printf '%s\n' "$bullet" | grep -q 'ADGUARD_SOCKS5_USERNAME' && \
       printf '%s\n' "$bullet" | grep -q 'ADGUARD_SOCKS5_PASSWORD'; then
        echo "  PASS: README gates host access on a non-loopback host plus credentials"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: README does not document the opt-in host-access path"
        FAIL=$((FAIL + 1))
    fi
}

test_readme_documents_shared_namespace_socks() {
    local readme="${PROJECT_DIR}/README.md"

    if grep -q 'socks5h://127.0.0.1:1080.*shared namespace' "$readme"; then
        echo "  PASS: README keeps the shared-namespace socks5h://127.0.0.1:1080 guidance"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: README lost the shared-namespace socks5h://127.0.0.1:1080 guidance"
        FAIL=$((FAIL + 1))
    fi
}

# =============================================================================
# Main
# =============================================================================

echo "=========================================="
echo " Docker Permissions Tests"
echo "=========================================="
echo ""

test_entrypoint_has_writable_check
echo ""
test_compose_no_runtime_puid_pgid
echo ""
test_dotenv_has_no_puid_pgid
echo ""
test_dockerfile_has_build_args
echo ""
test_compose_publishes_no_ports
echo ""
test_compose_port_scan_classifies_publishes
echo ""
test_dockerfile_uses_sudoers_d_file
echo ""
test_compose_keeps_net_admin_capability
echo ""
test_readme_published_ports_are_not_claimed
echo ""
test_readme_documents_opt_in_host_access
echo ""
test_readme_documents_shared_namespace_socks
echo ""

echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

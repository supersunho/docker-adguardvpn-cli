#!/bin/bash
#
# AdGuard VPN -- Container healthcheck
#
# TUN mode uses the CLI's connected status. SOCKS mode requires
# a listening proxy and a successful public-IP request through that proxy;
# a local listener alone is not proof that traffic is tunneled.

set -euo pipefail

_HEALTHCHECK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "${_HEALTHCHECK_DIR}/utils.sh"
unset _HEALTHCHECK_DIR

healthcheck_main() {
    config_bootstrap

    if fw_mode_enabled; then
        fw_runtime_admit
        return $?
    fi
    [ "${1:-}" != --admission ] || return 70

    check_vpn_health
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    healthcheck_main "$@"
fi

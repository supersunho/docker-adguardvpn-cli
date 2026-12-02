#!/bin/bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
    printf 'Usage: %s <gateway-container> <workload-container>\n' "$0" >&2
    exit 64
fi

gateway=$(docker inspect --type container --format '{{.Id}}' -- "$1")
workload=$(docker inspect --type container --format '{{.Id}}' -- "$2")
network=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$workload")
restart=$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$workload")
running=$(docker inspect --format '{{.State.Running}}' "$workload")
privileged=$(docker inspect --format '{{.HostConfig.Privileged}}' "$workload")
cap_add=$(docker inspect --format '{{range .HostConfig.CapAdd}}{{println .}}{{end}}' "$workload")
if [ "$privileged" != false ] || grep -qEx '(CAP_)?(NET_ADMIN|SYS_ADMIN|ALL)' <<<"$cap_add"; then
    printf 'Workload must lack privileges that can change the gateway firewall or namespaces\n' >&2
    exit 70
fi
case "$network" in
    container:*) ;;
    *) printf 'Workload must share the gateway network namespace\n' >&2; exit 70 ;;
esac
owner=$(docker inspect --type container --format '{{.Id}}' -- "${network#container:}")
if [ "$owner" != "$gateway" ] || [ "$running" != false ] ||
    { [ -n "$restart" ] && [ "$restart" != no ]; }; then
    printf 'Workload must be stopped, target this gateway, and have no independent restart policy\n' >&2
    exit 70
fi
if ! docker exec "$gateway" /opt/adguardvpn_cli/scripts/healthcheck.sh --admission; then
    exit 70
fi
docker start "$workload"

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
cap_drop=$(docker inspect --format '{{range .HostConfig.CapDrop}}{{println .}}{{end}}' "$workload")
cgroup_parent=$(docker inspect --format '{{.HostConfig.CgroupParent}}' "$workload")

deny() {
    printf 'admission denied: %s\n' "$1" >&2
    exit 70
}

# Docker reports capabilities as CAP_<NAME> (or ALL); compare bare names so
# both spellings and mixed case are handled.
_capability_names() {
    tr '[:lower:]' '[:upper:]' | sed -e 's/^CAP_//' -e '/^$/d'
}

cap_add_names=$(printf '%s' "$cap_add" | _capability_names)
cap_drop_names=$(printf '%s' "$cap_drop" | _capability_names)

if [ "$privileged" != false ] ||
    printf '%s\n' "$cap_add_names" | grep -qxE 'NET_ADMIN|SYS_ADMIN|ALL'; then
    deny 'Workload must lack privileges that can change the gateway firewall or namespaces (privileged, NET_ADMIN, SYS_ADMIN, or ALL)'
fi

# NET_RAW is in Docker's default capability set, so a workload that drops
# nothing still owns AF_PACKET sockets.  The policy installs on the inet OUTPUT
# hook only; raw frames sent through AF_PACKET never traverse it and would leave
# outside the tunnel.  Passing admission therefore requires NET_RAW to be
# actually removed, not merely omitted from --cap-add.
if ! printf '%s\n' "$cap_drop_names" | grep -qxE 'ALL|NET_RAW'; then
    deny "Workload keeps NET_RAW, which is in Docker's default capability set; raw AF_PACKET sends bypass the inet OUTPUT firewall and leak outside the tunnel; recreate it with --cap-drop NET_RAW or --cap-drop ALL"
fi
if printf '%s\n' "$cap_add_names" | grep -qxE 'ALL|NET_RAW'; then
    deny 'Workload adds NET_RAW back with --cap-add, which cancels the drop; recreate it without --cap-add NET_RAW and keep --cap-drop NET_RAW or --cap-drop ALL'
fi

case "$network" in
    container:*) ;;
    *) deny 'Workload must share the gateway network namespace (--network container:<gateway>)' ;;
esac
owner=$(docker inspect --type container --format '{{.Id}}' -- "${network#container:}")
if [ "$owner" != "$gateway" ] || [ "$running" != false ] ||
    { [ -n "$restart" ] && [ "$restart" != no ]; }; then
    deny 'Workload must be stopped, target this gateway, and have no independent restart policy (--restart=no)'
fi

# The policy trusts the gateway's own cgroup (socket cgroupv2 level 0 in the
# gateway cgroup namespace).  A workload created with --cgroup-parent at or
# below the gateway cgroup would inherit that trust and be classified as
# gateway traffic, so admission resolves the gateway cgroup and rejects it.
# The default placement (empty CgroupParent) puts the workload next to the
# gateway, never inside it, and needs no lookup.  When a non-default parent is
# set and the gateway path cannot be resolved, admission fails closed: the
# documented procedure uses the default placement, so refusing an unverifiable
# placement does not block supported use.
_normalize_cgroup_path() {
    printf '%s' "$1" | tr -s '/' | sed -e 's|^/||' -e 's|/$||'
}

_has_dot_component() {
    case "/$1/" in
        */../* | */./*) return 0 ;;
    esac
    return 1
}

# _gateway_cgroup_path prints the gateway's cgroup v2 path as the daemon sees
# it.  It is read inside the gateway on purpose: State.Pid from docker inspect
# is a PID on the daemon host, which is not necessarily this host (DOCKER_HOST
# or a remote docker context), so /proc/<pid>/cgroup here could belong to an
# unrelated local process and would decide the placement against the wrong
# cgroup.  The in-gateway view is host-relative only with cgroupns host, which
# the firewall requires; a private namespace reports "/" and is treated as
# unresolved.  Any failed lookup leaves the caller to fail closed.
_gateway_cgroup_path() {
    local cgroup
    cgroup=$(docker exec "$gateway" cat /proc/self/cgroup 2>/dev/null |
        awk '/^0::/ { print substr($0, 4); exit }') || cgroup=""
    [ -n "$cgroup" ] && [ "$cgroup" != "/" ] || return 1
    printf '%s' "$cgroup"
}

if [ -n "$cgroup_parent" ]; then
    parent_path=$(_normalize_cgroup_path "$cgroup_parent")
    if _has_dot_component "$parent_path"; then
        deny "Workload CgroupParent '${cgroup_parent}' contains a '.' or '..' component; use an absolute cgroup path or omit --cgroup-parent"
    fi
    if [ -n "$parent_path" ]; then
        gateway_cgroup=$(_gateway_cgroup_path) || gateway_cgroup=""
        if [ -z "$gateway_cgroup" ]; then
            deny "Workload sets CgroupParent '${cgroup_parent}' but the gateway cgroup cannot be read inside the gateway (gateway not running or paused, exec unavailable, cgroup v1, or a private cgroup namespace); omit --cgroup-parent, or run the gateway with --cgroupns host on a cgroup v2 system"
        fi
        gateway_path=$(_normalize_cgroup_path "$gateway_cgroup")
        if [ "$parent_path" = "$gateway_path" ] || [[ "$parent_path" == "$gateway_path/"* ]]; then
            deny "Workload CgroupParent '${cgroup_parent}' is the gateway cgroup or below it ('${gateway_cgroup}'); the firewall would treat its traffic as trusted gateway traffic; recreate the workload with the default cgroup placement (no --cgroup-parent)"
        fi
    fi
fi

if ! docker exec "$gateway" /opt/adguardvpn_cli/scripts/healthcheck.sh --admission; then
    exit 70
fi
docker start "$workload"

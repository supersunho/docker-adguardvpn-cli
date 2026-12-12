#!/bin/bash
set -euo pipefail

project_dir=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch" ADGUARD_CONNECTION_TYPE=TUN
source "$project_dir/scripts/utils.sh"
config_bootstrap

_ip_detect_dns() { _IP_DETECTED_IP=192.0.2.1; _IP_LAST_DNS_ID=opendns; }
_ip_run_dns_method() { echo 192.0.2.1; }
http_ip_result=198.51.100.2
baseline_dead=false
_ip_run_http_method() {
    if [[ $1 == ipify && $baseline_dead == true ]]; then
        return 1
    fi
    if [[ $1 == aws && ${different_routes:-false} == true ]]; then
        echo 192.0.2.4
    else
        echo "$http_ip_result"
    fi
}
KS_REAL_IP=$(get_public_ip)
ks_detect_current_ip
if ! ks_is_leak; then
    echo "Unchanged HTTP egress was accepted"
    exit 1
fi
_ip_save_methods "" ipify
IFS='|' read -r dns http <<< "$(_ip_load_methods)"
[[ -z $dns && $http == ipify ]] || { echo "HTTP cache shifted"; exit 1; }
different_routes=true
get_public_ip >/dev/null
[[ $_IP_LAST_HTTP_ID == ipify && $_IP_DETECTED_IP == "$KS_REAL_IP" ]]
KS_BASELINE_HTTP_ID=$_IP_LAST_HTTP_ID
KS_LOCKED_HTTP_ID=""
ks_detect_current_ip
ks_is_leak || { echo "Different HTTP services compared"; exit 1; }
different_routes=false
# A dead baseline must not be fatal: the call fails, the preference is
# dropped, and the same call re-discovers another service.
baseline_dead=true
http_ip_result=""
if ks_detect_ip_consistent >/dev/null; then
    echo "A dead baseline was accepted"
    exit 1
fi
[[ -z $KS_BASELINE_HTTP_ID ]] || { echo "Dead baseline was not dropped"; exit 1; }
different_routes=true
if ! ks_detect_ip_consistent >/dev/null; then
    echo "No fallback after the baseline failed"
    exit 1
fi
[[ $KS_PROBE_IP == 192.0.2.4 ]] || { echo "Fallback used the wrong service"; exit 1; }

# A fallback service that sees the pre-VPN real IP is still a leak.
different_routes=false
http_ip_result=$KS_REAL_IP
KS_BASELINE_HTTP_ID=ipify
KS_LOCKED_HTTP_ID=""
ks_detect_current_ip
ks_is_leak || { echo "Fallback masked a leak"; exit 1; }

different_routes=false
http_ip_result=""
if get_public_ip >/dev/null 2>&1; then
    echo "DNS alone supplied a baseline"
    exit 1
fi
# The negative cases above reset the global; restore the value the entrypoint
# would still hold so the killswitch argument assertion is meaningful.
_IP_LAST_HTTP_ID=ipify

entrypoint="$project_dir/scripts/docker-entrypoint.sh"
sed -n '/^_cleanup_and_exit() {/,/^}/p; /^wait_for_kill_switch() {/,/^}/p; /^log INFO "VPN connected successfully"/,$p' "$entrypoint" |
    sed "s|/opt/adguardvpn_cli/scripts|$scratch|g" > "$scratch/start.sh"
cat > "$scratch/killswitch.sh" <<'BASH'
#!/bin/bash
set -euo pipefail
[[ $2 == ipify ]] || { echo "Baseline HTTP method not forwarded: [$2]" >&2; exit 1; }
echo "$1" > "$HOME/started"
exit 1
BASH
chmod +x "$scratch/killswitch.sh"
for ADGUARD_SHOW_LOG in true false; do
    rm -f "$scratch/started" "$scratch/blocked"
    (
        LOG_FILE="$scratch/missing.log"
        REAL_IP=198.51.100.2
        ADGUARD_USE_KILL_SWITCH=true
        ADGUARD_MAX_WAIT_TIME=1
        parent=$BASHPID
        set -T
        trap 'if [[ $BASHPID == "$parent" && $BASH_COMMAND == wait\ * && -z ${KILL_PID:-} ]]; then touch "$scratch/blocked"; fi' DEBUG
        source "$scratch/start.sh" 2>"$scratch/entrypoint.log"
    ) && exit 1 || result=$?
    [[ $result == 1 && ! -e "$scratch/blocked" && $(cat "$scratch/started") == 198.51.100.2 ]]
done

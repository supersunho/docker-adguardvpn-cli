#!/bin/bash
set -euo pipefail

project_dir=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch" PATH="$scratch:$PATH"
export ADGUARD_MAX_WAIT_TIME=1 ADGUARD_VPN_STARTUP_GRACE_SECONDS=1
export ADGUARD_CONNECTION_TYPE=TUN ADGUARD_SHOW_LOG=false
source "$project_dir/scripts/utils.sh"
# The supervisor also enforces firewall integrity and may attempt Smart
# Reconnect; neither is under test here.
fw_runtime_check_integrity() { return 0; }
rc_reconnect_should_retry() { return 1; }
rc_reconnect_run() { return 1; }
sed -n '/^supervise_vpn() {/,/^}/p' "$project_dir/scripts/docker-entrypoint.sh" > "$scratch/supervisor.sh"
source "$scratch/supervisor.sh"

cat > "$scratch/adguardvpn-cli" <<'BASH'
#!/bin/bash
set -euo pipefail
echo status >> "$HOME/calls"
if [[ $slow == status ]]; then exec sleep 4; fi
if [[ $slow == partial ]]; then sleep 0.9; exit 1; fi
echo Connected
BASH
cat > "$scratch/curl" <<'BASH'
#!/bin/bash
set -euo pipefail
echo curl >> "$HOME/calls"
sleep 3
echo 198.51.100.2
BASH
chmod +x "$scratch/adguardvpn-cli" "$scratch/curl"
KS_REAL_IP=192.0.2.1
KS_BASELINE_HTTP_ID=aws
export slow=http

# The probe itself must also fit in the one-second budget.  The old
# sleep-only accounting finished the partial case in ~2.9s (2s poll plus the
# probe), so the 0.9s lower bound with a 2s ceiling still catches it while
# leaving headroom for a loaded runner.
expect_deadline() {
    local start=$EPOCHREALTIME end
    : > "$scratch/calls"
    if "$1"; then echo "FAIL: $1 accepted a late result"; exit 1; fi
    end=$EPOCHREALTIME
    if ! awk -v start="$start" -v end="$end" 'BEGIN {exit !(end-start >= 0.9 && end-start < 2)}'; then
        echo "FAIL: $1 missed its one-second deadline"
        exit 1
    fi
    [[ $(cat "$scratch/calls") == "$2" ]]
}

expect_deadline ks_wait_for_vpn_tunnel $'status\ncurl'
slow=status
expect_deadline supervise_vpn status
slow=partial
expect_deadline ks_wait_for_vpn_tunnel status
expect_deadline supervise_vpn status
ADGUARD_CONNECTION_TYPE=SOCKS
KS_BASELINE_HTTP_ID=""
echo 'ks_socks_port_listening() { return 0; }' >> "$scratch/supervisor.sh"
source "$scratch/supervisor.sh"
expect_deadline supervise_vpn curl
echo "PASS: startup deadlines bound TUN and SOCKS probes"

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

# --- status probe budget -----------------------------------------------------
# check_adguard_vpn_status must spend the exact fractional remaining budget.
# Rounding 1.9s down to 1s killed a CLI that answered at 1.5s, and a 2s
# kill-after let a TERM-ignoring CLI run past the grace.
status_bin="$scratch/status-bin"
mkdir -p "$status_bin"
cat > "$status_bin/timeout" <<'BASH'
#!/bin/bash
printf '%s\n' "$@" > "$HOME/status_timeout_args"
case "${1-}" in
    --kill-after=*) shift 2 ;;
    -k) shift 3 ;;
esac
exec "$@"
BASH
cat > "$status_bin/adguardvpn-cli" <<'BASH'
#!/bin/bash
echo Connected
BASH
chmod +x "$status_bin/timeout" "$status_bin/adguardvpn-cli"
saved_path=$PATH
PATH="$status_bin:$PATH"
_probe_deadline_us=$(( $(startup_now_us) + 1900000 ))
if ! check_adguard_vpn_status >/dev/null 2>&1; then
    echo "FAIL: a 1.9s status budget rejected a healthy CLI"
    exit 1
fi
budget=$(sed -n '2p' "$scratch/status_timeout_args")
kill_after=$(sed -n '1p' "$scratch/status_timeout_args")
if [ "$kill_after" != "--kill-after=0.1" ] ||
    ! awk -v b="$budget" 'BEGIN {exit !(b >= 1.5 && b < 2.0)}'; then
    echo "FAIL: fractional status budget was not preserved (${budget:-missing}, ${kill_after:-missing})"
    exit 1
fi

# A CLI that ignores TERM must die within the grace plus the 0.1s kill-after,
# not the reconnect helper's 2s kill-after.
cat > "$status_bin/adguardvpn-cli" <<'BASH'
#!/bin/bash
trap '' TERM
sleep 5 >/dev/null 2>&1
BASH
chmod +x "$status_bin/adguardvpn-cli"
# Keep the hung CLI first on PATH but drop the timeout stub so the real
# timeout(1) enforces the kill-after.
rm "$status_bin/timeout"
PATH="$status_bin:$saved_path"
_probe_deadline_us=$(( $(startup_now_us) + 1000000 ))
budget_start=$EPOCHREALTIME
if check_adguard_vpn_status >/dev/null 2>&1; then
    echo "FAIL: a hung status CLI was reported healthy"
    exit 1
fi
budget_end=$EPOCHREALTIME
if ! awk -v s="$budget_start" -v e="$budget_end" 'BEGIN {exit !(e - s < 2.0)}'; then
    echo "FAIL: a TERM-ignoring CLI overshot the status deadline"
    exit 1
fi
_probe_deadline_us=0

echo "PASS: startup deadlines bound TUN and SOCKS probes"

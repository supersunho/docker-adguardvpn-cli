#!/bin/bash
set -euo pipefail

project_dir=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch" ADGUARD_CONNECTION_TYPE=TUN
export ADGUARD_SHOW_LOG=true ADGUARD_SHOW_LOG_LEVEL=INFO

cat > "$scratch/runner.sh" <<'BASH'
#!/bin/bash
set -euo pipefail
source "$PROJECT_DIR/scripts/utils.sh"
sleep() { :; }
check_adguard_vpn_status() {
    if [[ ${TOTAL_CHECKS:-0} -gt 40 ]]; then
        echo "Completed 40 checks"
        exit 0
    fi
}
_ip_run_http_method() { echo 198.51.100.2; }
BASH
sed '/^source \/opt\/adguardvpn_cli\/scripts\/utils.sh$/d' "$project_dir/scripts/killswitch.sh" >> "$scratch/runner.sh"

for enabled in true false; do
    PROJECT_DIR="$project_dir" ADGUARD_SHOW_SUMMARY="$enabled" \
        bash "$scratch/runner.sh" 192.0.2.1 aws > "$scratch/output" 2>&1
    grep -q '^Completed 40 checks$' "$scratch/output"
    actual=$(sed -n 's/.*System summary (check #\([0-9]*\)):.*/\1/p' "$scratch/output")
    expected=""
    if [[ $enabled == true ]]; then expected=$'20\n40'; fi
    if [[ $actual != "$expected" ]]; then
        printf 'FAIL: summaries enabled=%s expected=%q actual=%q\n' "$enabled" "$expected" "$actual"
        exit 1
    fi
done
echo "PASS: summaries appear once at checks 20 and 40, and never when disabled"

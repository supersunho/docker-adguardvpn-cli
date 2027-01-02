#!/bin/bash
# Fake scripts are written literally; helpers are called through check().
# shellcheck disable=SC2016,SC2329
set -euo pipefail

# Test: CLI version selection (scripts/lib/cli_version.sh)
#
# Runs the production functions against a fake CLI, a fake curl and a fake
# installer.  No network, root or Docker.
#
# Usage:  bash tests/test_cli_version.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cli-version-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

check() {
    local name="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${name}"
        sed 's/^/      /' "$CASE/out" 2>/dev/null || true
        FAIL=$((FAIL + 1))
    fi
}

logged() { grep -qF -- "$1" "$CASE/out"; }
not_logged() { ! logged "$1"; }
rc_is() { [ "$RC" -eq "$1" ]; }
no_network() { [ ! -s "$CASE/curl.log" ]; }
fetched() { grep -qF -- "$1" "$CASE/curl.log"; }
called() { grep -qF -- "$1" "$CASE/cli.log"; }
not_called() { ! called "$1"; }
installed_is() { [ "$("$CASE/install/adguardvpn-cli" --version)" = "AdGuard VPN CLI v$1" ]; }
intact() { cmp -s "$CASE/install/adguardvpn-cli" "$CASE/original"; }
no_leftovers() { [ -z "$(find "$CASE/install" -name '.cli-*')" ]; }

# --- Fakes -------------------------------------------------------------------

mkdir -p "$WORK/bin"

# The fake CLI takes its version from the VERSION= line.
cat >"$WORK/cli" <<'EOF'
#!/bin/bash
VERSION=@VERSION@
[ "${1:-}" = --version ] || echo "$*" >>"$CASE/cli.log"
case "$*" in
    --version)
        if [ -n "${CASE:-}" ]; then echo probe >>"$CASE/probes"; fi
        if [ -n "${FAKE_VERSION_DELAY:-}" ]; then sleep "$FAKE_VERSION_DELAY"; fi
        echo "AdGuard VPN CLI v$VERSION"
        ;;
    --help-all)
        for name in mode update-channel ${FAKE_OPTIONS-show-hints telemetry tun-routing-mode}; do
            printf '    set-%-27sText\n' "$name"
        done
        ;;
    "update -y")
        self=$(readlink "$0" || echo "$0")
        [ -n "${USER:-}" ] || { echo "sh: USER: parameter not set"; exit 18; }
        if [ -n "${FAKE_UPDATE_TO:-}" ]; then
            sed "s/^VERSION=.*/VERSION=$FAKE_UPDATE_TO/" "$self" >"$self.new"
            chmod +x "$self.new"
            mv "$self.new" "$self"
        fi
        if [ -n "${FAKE_UPDATE_TO:-}" ]; then
            echo updated >"${self%/*}/adguardvpn-cli.sig"
            echo updated >"${self%/*}/bash-completion.sh"
        fi
        [ -z "${FAKE_UPDATE_BREAKS:-}" ] || printf '#!/bin/sh\nexit 1\n' >"$0"
        # SIGKILL of the startup script after the new files are in place.
        [ -z "${FAKE_UPDATE_KILLED:-}" ] || kill -KILL "$(cat "$CASE/pid")"
        [ -z "${FAKE_UPDATE_OFFLINE:-}" ] || echo "Unable to check for updates"
        exit "${FAKE_UPDATE_RC:-0}"
        ;;
esac
EOF

cat >"$WORK/installer" <<'EOF'
#!/bin/sh
set -eu
[ -n "${USER:-}" ] || { echo "USER: parameter not set"; exit 2; }
while getopts 'vo:V:a:' opt; do
    case "$opt" in
        o) out="$OPTARG" ;;
        V) version="$OPTARG" ;;
        a) answer="$OPTARG" ;;
        *) ;;
    esac
done
echo "installer $version answer=$answer" >>"$CASE/cli.log"
mkdir -p "$out"
case "${FAKE_INSTALLER:-ok}" in
    fail) echo "Cannot unpack"; exit 1 ;;
    netfail) echo "Failed to download adguardvpn-cli.tar.gz: 6"; exit 1 ;;
    wrong) version=0.0.1 ;;
esac
sed "s/@VERSION@/$version/" "$FAKE_CLI" >"$out/adguardvpn-cli"
echo new >"$out/bash-completion.sh"
echo new >"$out/adguardvpn-cli.sig"
chmod +x "$out/adguardvpn-cli"
EOF

# mv that can SIGKILL the startup script while staged files are being installed.
cat >"$WORK/bin/mv" <<'EOF'
#!/bin/bash
source_file="${*: -2:1}"
case "${FAKE_STOP:-}:$source_file" in
    before-binary:*/out/adguardvpn-cli) kill -KILL "$(cat "$CASE/pid")"; exit 1 ;;
    after-first:*/out/*) /bin/mv "$@"; kill -KILL "$(cat "$CASE/pid")"; exit 0 ;;
esac
exec /bin/mv "$@"
EOF

cat >"$WORK/bin/curl" <<'EOF'
#!/bin/bash
out="" url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        http*) url="$1" ;;
    esac
    shift
done
echo "$url" >>"$CASE/curl.log"
case "$url" in
    https://api.github.com/*)
        if [ -n "${FAKE_NET_DOWN:-}" ]; then printf 000; exit 6; fi
        if [ -n "${FAKE_HTTP:-}" ]; then printf '%s' "$FAKE_HTTP"; exit 0; fi
        tag="${url##*/}"
        case " $FAKE_TAGS " in
            *" $tag "*) ;;
            *) printf 404; exit 0 ;;
        esac
        digest=$(sha256sum "$FAKE_INSTALLER_FILE")
        digest=${digest%% *}
        [ -z "${FAKE_BAD_DIGEST:-}" ] || digest=$(printf '%064d' 0)
        printf '{"assets":[{"name":"install.sh","digest":"sha256:%s"}]}' "$digest" >"$out"
        printf 200
        ;;
    *)
        [ -z "${FAKE_DOWNLOAD_FAILS:-}" ] || exit 22
        cp "$FAKE_INSTALLER_FILE" "$out"
        ;;
esac
EOF
chmod +x "$WORK/bin/mv" "$WORK/bin/curl" "$WORK/cli" "$WORK/installer"

# The driver loads production code the way init.sh calls it.
cat >"$WORK/driver.sh" <<'EOF'
set -euo pipefail
for module in logging config reconnect cli_version; do
    source "$PROJECT_DIR/scripts/lib/$module.sh"
done
CLI_INSTALL_DIR="$CASE/install"
CLI_BASE_VERSION_FILE="$CASE/base-version"
CLI_FAILURE_DELAY="${FAKE_DELAY:-0}"
CLI_VERSION_TIMEOUT="${FAKE_VERSION_BOUND:-40}"
# Production stop handling: the timeout wrapper and trap of init.sh.
if [ -n "${FAKE_INIT:-}" ]; then
    source <(sed -n '/^_cli_group_file() {/,/^_install_cli_timeout_wrapper$/p; /^_init_shutdown() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
    DATA_DIR="$CASE"
fi
config_bootstrap
echo $$ >"$CASE/pid"
trap 'echo terminated; exit 143' TERM
if [ -n "${FAKE_INIT:-}" ]; then trap _init_shutdown TERM; fi
cli_version_select || exit $?
EOF

# new_case <installed version>
new_case() {
    CASE="$(mktemp -d "$WORK/case.XXXXXX")"
    mkdir -p "$CASE/install" "$CASE/path"
    sed "s/@VERSION@/$1/" "$WORK/cli" >"$CASE/install/adguardvpn-cli"
    chmod +x "$CASE/install/adguardvpn-cli"
    cp "$CASE/install/adguardvpn-cli" "$CASE/original"
    ln -s "$CASE/install/adguardvpn-cli" "$CASE/path/adguardvpn-cli"
    echo v1.9.4 >"$CASE/base-version"
    : >"$CASE/curl.log"
    : >"$CASE/cli.log"
}

# run_select [VAR=value...] -- USER is unset, as in the container.
run_select() {
    RC=0
    env -u USER -u ADGUARD_CLI_VERSION -u ADGUARD_AUTO_UPDATE -u ADGUARD_UPDATE_CHANNEL \
        -u ADGUARD_SHOW_LOG -u ADGUARD_SHOW_LOG_LEVEL \
        CASE="$CASE" PROJECT_DIR="$PROJECT_DIR" PATH="$CASE/path:$WORK/bin:$PATH" \
        FAKE_CLI="$WORK/cli" FAKE_INSTALLER_FILE="$WORK/installer" \
        FAKE_TAGS="v1.8.3 v1.9.4 v1.7.12-release v1.9.5" "$@" \
        bash "$WORK/driver.sh" >"$CASE/out" 2>&1 || RC=$?
}

# --- Precedence --------------------------------------------------------------

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=v1.8.3 ADGUARD_AUTO_UPDATE=true
check "pin wins over auto-update" installed_is 1.8.3
check "pin with auto-update succeeds" rc_is 0
check "pin with auto-update never updates" not_called "update -y"
check "ignored auto-update is logged" logged "ADGUARD_AUTO_UPDATE is ignored because ADGUARD_CLI_VERSION is set"
check "base version line, pinned" logged "AdGuard VPN CLI v1.8.3 (image base: v1.9.4, pinned by ADGUARD_CLI_VERSION)"
check "verified version does not warn" not_logged "is not verified"

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3
check "pin alone installs it" installed_is 1.8.3
check "installer must not relink" called "installer 1.8.3 answer=n"
check "companion files are installed" test -f "$CASE/install/bash-completion.sh"
check "staging is removed" no_leftovers
check "no ignore notice without auto-update" not_logged "is ignored"

new_case 1.8.3
run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_TO=1.9.4
check "auto-update alone updates with USER unset" installed_is 1.9.4
check "auto-update succeeds" rc_is 0
check "auto-update line" logged "AdGuard VPN CLI v1.9.4 (image base: v1.9.4, ADGUARD_AUTO_UPDATE=true)"
check "channel is applied before update" bash -c \
    '[ "$(grep -nx "config set-update-channel release" "$1" | cut -d: -f1)" -lt "$(grep -nx "update -y" "$1" | cut -d: -f1)" ]' _ "$CASE/cli.log"
check "backup is removed" no_leftovers

new_case 1.9.4
run_select
check "neither keeps the image version" intact
check "neither succeeds" rc_is 0
check "neither uses no network" no_network
check "neither never updates" not_called "update -y"
check "base version line, default" logged "AdGuard VPN CLI v1.9.4 (image base: v1.9.4, built into the image)"

# --- Pinning -----------------------------------------------------------------

new_case 1.8.3
run_select ADGUARD_CLI_VERSION=v1.8.3
check "matching pin uses no network" no_network
check "matching pin succeeds and changes nothing" intact

# The binary is the commit point: stopping before it repeats the install.
for stop in after-first before-binary; do
    new_case 1.9.4
    { run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_STOP="$stop"; } 2>/dev/null
    check "$stop: the install was killed" rc_is 137
    check "$stop: the old binary is still in place" intact
    run_select ADGUARD_CLI_VERSION=1.8.3
    check "$stop: the next start installs again" test "$(grep -c '^installer ' "$CASE/cli.log")" -eq 2
    check "$stop: ends at the pin" installed_is 1.8.3
    check "$stop: with its own companion files" test \
        "$(cat "$CASE/install/adguardvpn-cli.sig" "$CASE/install/bash-completion.sh" | tr '\n' ' ')" = "new new "
    check "$stop: no leftovers" no_leftovers
done

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=v1.7.12-release
check "legacy tag form is accepted" installed_is 1.7.12
check "releases before 1.8.0 try the -release tag first" bash -c \
    'head -n 1 "$1" | grep -q "/v1.7.12-release$"' _ "$CASE/curl.log"
check "unverified version warns" logged "AdGuard VPN CLI v1.7.12 is not verified with this image (verified: 1.8.3, 1.9.4); continuing"

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.9
check "missing version exits 69" rc_is 69
check "missing version is named" logged "v1.8.9 does not exist"
check "missing version is not a network problem" not_logged "Network problem"
check "both tag forms are tried" fetched "/tags/v1.8.9-release"
check "missing version keeps the binary" intact
check "failure leaves no staging" no_leftovers

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_NET_DOWN=1
check "unreachable API exits 75" rc_is 75
check "unreachable API is a network problem" logged "Network problem: could not reach the GitHub API"
check "unreachable API keeps the binary" intact

for http in 403 429 500; do
    new_case 1.9.4
    run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_HTTP="$http"
    check "HTTP $http exits 75" rc_is 75
done

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_DOWNLOAD_FAILS=1
check "download failure exits 75" rc_is 75
check "download failure keeps the binary" intact

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_BAD_DIGEST=1
check "digest mismatch exits 76" rc_is 76
check "mismatched installer is not executed" not_called "installer"
check "digest mismatch keeps the binary" intact

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_INSTALLER=fail
check "installer failure exits 70" rc_is 70
check "installer output is shown" logged "Cannot unpack"
check "installer failure keeps the binary" intact
check "installer failure leaves no staging" no_leftovers

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_INSTALLER=netfail
check "installer download failure exits 75" rc_is 75

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_INSTALLER=wrong
check "wrong installed version exits 70" rc_is 70
check "wrong version is named" logged "produced version '0.0.1' instead of v1.8.3"
check "wrong version keeps the binary" intact

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=1.5.10 ADGUARD_AUTO_UPDATE=true
check "below minimum exits 78" rc_is 78
check "below minimum is explained" logged "below the minimum supported version v1.6.24"
check "below minimum uses no network" no_network
check "below minimum keeps the binary" intact

new_case 1.6.24
run_select ADGUARD_CLI_VERSION=1.6.24
check "minimum version is accepted" rc_is 0

# The failure pause must not delay a container stop.
new_case 1.9.4
start=$SECONDS
(
    for _ in $(seq 1 100); do
        grep -q 'Startup stopped' "$CASE/out" 2>/dev/null && break
        sleep 0.1
    done
    kill -TERM "$(cat "$CASE/pid")" 2>/dev/null || true
) &
run_select ADGUARD_CLI_VERSION=1.8.9 FAKE_DELAY=20
wait
check "SIGTERM interrupts the failure pause" rc_is 143
check "SIGTERM returns promptly" test $((SECONDS - start)) -lt 15

# --- Slow --version -----------------------------------------------------------

# Without network access the real CLI takes 25-30s to answer.
check "the production bound is above the measured 30s" grep -qx 'CLI_VERSION_TIMEOUT=40' \
    "$PROJECT_DIR/scripts/lib/cli_version.sh"

if command -v timeout >/dev/null 2>&1; then
    new_case 1.8.3
    run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_VERSION_DELAY=2 FAKE_VERSION_BOUND=10
    check "slow answer within the bound matches the pin" rc_is 0
    check "slow answer uses no network" no_network
    check "a matching pin is probed once" test "$(wc -l <"$CASE/probes")" -eq 1

    new_case 1.8.3
    run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_VERSION_DELAY=5 FAKE_VERSION_BOUND=1
    check "no answer for a pin exits 75" rc_is 75
    check "no answer is explained" logged "did not report its version within 1s, so pinned v1.8.3 could not be checked"
    check "no answer does not reinstall" no_network
    check "no answer runs no installer" not_called "installer"
    check "no answer keeps the binary" intact

    new_case 1.9.4
    run_select FAKE_VERSION_DELAY=5 FAKE_VERSION_BOUND=1
    check "no answer without a selector continues" rc_is 0
    check "no answer is not called a changed CLI" not_logged "changed inside this container"

    new_case 1.8.3
    (
        for _ in $(seq 1 100); do
            [ -s "$CASE/probes" ] && break
            sleep 0.1
        done
        kill -TERM "$(cat "$CASE/pid")" 2>/dev/null || true
    ) &
    start=$SECONDS
    run_select ADGUARD_CLI_VERSION=1.8.3 FAKE_INIT=1 FAKE_VERSION_DELAY=20 FAKE_VERSION_BOUND=30
    wait
    check "SIGTERM interrupts the version probe" rc_is 143
    check "SIGTERM during the probe returns promptly" test $((SECONDS - start)) -lt 10
else
    echo "  SKIP: slow --version cases need the timeout command"
fi

# --- Banner, then crash ------------------------------------------------------

# crashing_cli <version> -- prints the version, then dies like a segfault.
crashing_cli() {
    printf '#!/bin/sh\necho "AdGuard VPN CLI v%s"\nexit 139\n' "$1" >"$CASE/install/adguardvpn-cli"
    cp "$CASE/install/adguardvpn-cli" "$CASE/original"
}

new_case 1.8.3
crashing_cli 1.8.3
run_select ADGUARD_CLI_VERSION=1.8.3
check "a crashing pinned CLI is installed again" called "installer 1.8.3"
check "reinstall after a crash succeeds" rc_is 0
check "the crashing binary is replaced" installed_is 1.8.3
check "the new binary exits 0" "$CASE/install/adguardvpn-cli" --version
check "reinstall after a crash leaves no files" no_leftovers

new_case 1.9.4
crashing_cli 1.9.4
run_select
check "a crashing CLI without a selector continues" rc_is 0
check "its banner is not accepted" logged "Could not read the AdGuard VPN CLI version"
check "its banner is not reported as running" not_logged "(image base:"

new_case 1.9.4
: >"$CASE/install/.cli-stage.leftover"
run_select
check "a leftover probe file is removed at the next start" no_leftovers

# --- Auto-update failures ----------------------------------------------------

new_case 1.9.4
run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_RC=17
check "exit 17 is success" rc_is 0
check "exit 17 is reported as current" logged "already the latest version"
check "exit 17 does not warn" not_logged "[WARN]"

new_case 1.9.4
run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_RC=17 FAKE_UPDATE_OFFLINE=1
check "an offline update continues" rc_is 0
check "an offline update warns" logged "[WARN] [cli_version] AdGuard VPN CLI update failed"
check "an offline update is not reported as current" not_logged "already the latest"

for update_rc in 1 18 124; do
    new_case 1.8.3
    run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_RC="$update_rc"
    check "update exit $update_rc continues" rc_is 0
    check "update exit $update_rc warns" logged "update failed (exit ${update_rc}); continuing with the previous version v1.8.3"
    check "update exit $update_rc keeps the binary" intact
done

new_case 1.8.3
run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_RC=1 FAKE_UPDATE_BREAKS=1
check "an update that breaks the CLI is rolled back" intact
check "rollback continues startup" rc_is 0

# A new binary that already reports a version does not make an update complete.
companions() {
    [ "$(cat "$CASE/install/adguardvpn-cli.sig" "$CASE/install/bash-completion.sh" | tr '\n' ' ')" = "$1 $1 " ]
}
update_case() {
    new_case 1.8.3
    echo old >"$CASE/install/adguardvpn-cli.sig"
    echo old >"$CASE/install/bash-completion.sh"
}

for update_rc in 1 124; do
    update_case
    run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_TO=1.9.4 FAKE_UPDATE_RC="$update_rc"
    check "half-done update (exit $update_rc) is rolled back" intact
    check "half-done update (exit $update_rc) restores companions" companions old
    check "half-done update (exit $update_rc) names the version" logged "continuing with the previous version v1.8.3"
    check "half-done update (exit $update_rc) leaves no backup" no_leftovers
done

update_case
run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_TO=1.9.4
check "a completed update is kept" installed_is 1.9.4
check "a completed update keeps its companions" companions updated

for selector in none pin-old pin-new; do
    update_case
    # The braces silence bash's notice about the killed child.
    { run_select ADGUARD_AUTO_UPDATE=true FAKE_UPDATE_TO=1.9.4 FAKE_UPDATE_KILLED=1; } 2>/dev/null
    check "$selector: the update was killed" rc_is 137
    check "$selector: the new binary was left behind" installed_is 1.9.4
    case "$selector" in
        none) run_select; want=1.8.3 ;;
        pin-old) run_select ADGUARD_CLI_VERSION=1.8.3; want=1.8.3 ;;
        pin-new) run_select ADGUARD_CLI_VERSION=1.9.4; want=1.9.4 ;;
    esac
    check "$selector: next start succeeds" rc_is 0
    check "$selector: next start restores the previous version" logged "restored the previous version v1.8.3"
    check "$selector: ends at v$want" installed_is "$want"
    check "$selector: no leftovers" no_leftovers
done

# --- Changed inside the container --------------------------------------------

new_case 1.9.5
run_select
check "a changed CLI is reported as changed" logged "AdGuard VPN CLI v1.9.5 (image base: v1.9.4, changed inside this container)"
check "a changed CLI warns how to restore" logged "recreate it to restore the image version v1.9.4"
check "a changed CLI is not called built in" not_logged "built into the image"
check "a changed CLI is left alone" intact

# --- Configuration -----------------------------------------------------------

new_case 1.9.4
run_select ADGUARD_AUTO_UPDATE=true ADGUARD_UPDATE_CHANNEL=dev
check "channel dev maps to nightly" called "config set-update-channel nightly"
check "channel dev warns" logged "legacy value 'dev'"

new_case 1.9.4
run_select ADGUARD_AUTO_UPDATE=true ADGUARD_UPDATE_CHANNEL=BETA
check "channel beta is kept" called "config set-update-channel beta"

new_case 1.9.4
run_select ADGUARD_UPDATE_CHANNEL=canary
check "unknown channel is rejected" rc_is 1

for bad in latest 1.8 v1.8.3-beta 'v1.8.3;id'; do
    new_case 1.9.4
    run_select ADGUARD_CLI_VERSION="$bad"
    check "'$bad' is rejected" rc_is 1
    check "'$bad' has no side effects" test ! -s "$CASE/cli.log" -a ! -s "$CASE/curl.log"
done
new_case 1.9.4
run_select ADGUARD_CLI_VERSION=latest
check "latest points to auto-update" logged "set ADGUARD_AUTO_UPDATE=true instead"

new_case 1.9.4
run_select ADGUARD_CLI_VERSION=$'bad\n[ERROR] forged\e[31m'
check "a multi-line value is rejected" rc_is 1
check "a multi-line value stays on one line" test "$(wc -l <"$CASE/out")" -eq 1
check "control characters are escaped" logged "got \$'bad\\n[ERROR] forged\\E[31m'"

# --- Feature gating (production functions from init.sh) ----------------------

cat >"$WORK/gating.sh" <<'EOF'
set -euo pipefail
for module in logging reconnect cli_version; do
    source "$PROJECT_DIR/scripts/lib/$module.sh"
done
source <(sed -n '/^_config_supported() {/,/^}/p; /^_config_set() {/,/^}/p; /^_config_set_required() {/,/^}/p' "$PROJECT_DIR/scripts/init.sh")
_config_set show-hints on
_config_set post-quantum off
_config_set telemetry off
_config_set_required "$REQUIRED" AUTO
EOF
run_gating() {
    RC=0
    env CASE="$CASE" PROJECT_DIR="$PROJECT_DIR" PATH="$CASE/path:$PATH" "$@" \
        bash "$WORK/gating.sh" >"$CASE/out" 2>&1 || RC=$?
}

new_case 1.9.4
run_gating REQUIRED=tun-routing-mode
check "supported options are set" called "config set-telemetry off"
check "unsupported option is not sent" not_called "set-post-quantum"
check "unsupported option is logged" logged "Config 'post-quantum' is not supported"
check "help is fetched once" test "$(grep -c -- --help-all "$CASE/cli.log")" -eq 1

new_case 1.9.4
run_gating REQUIRED=tun-routing-mode FAKE_OPTIONS=show-hints
check "unsupported required routing mode fails closed" rc_is 78

# --- Real help layout --------------------------------------------------------

# Trimmed `adguardvpn-cli --help-all` of v1.9.4: same indentation and wrapping.
cat >"$WORK/help-all" <<'EOF'
CLI for controlling AdGuard VPN
Usage: adguardvpn-cli [OPTIONS] SUBCOMMAND

connect
  Connect to AdGuard VPN
  Options:
    -l,--location TEXT          Location to connect to

config
  Configure VPN service
  Subcommands:
    set-mode                    Set VPN operating mode (TUN/SOCKS).
    set-dns                     Set DNS upstream server
    set-socks-port              Set the SOCKS port
    set-socks-host              Set the SOCKS listen host.
    set-socks-username          Set the SOCKS username
    set-socks-password          Set the SOCKS password
    clear-socks-auth            Clear the SOCKS username and password
    set-change-system-dns       Set whether to change system DNS servers
    set-tun-routing-mode        Set VPN tunnel routing mode (AUTO/SCRIPT/NONE)
    create-route-script         Create a route script with proper permissions
    set-crash-reporting         Set whether to send crash reports to developers
    set-telemetry               Set whether to send anonymized usage data to developers
    set-update-channel          Set update channel (release/beta/nightly)
    set-protocol                Set the protocol used by AdGuard VPN (auto/http2/quic)
    set-post-quantum            Set whether to use advanced cryptographic algorithms
    set-show-hints              Show hints after command execution
    set-debug-logging           Set debug logging
    set-show-notifications      Get notified about the status of the VPN connection
    set-exclusions-tcp-early-ack
                                Set whether to route TCP connections
    set-bound-if-override       Override network interface (pass "" to disable)
    show                        Show current configuration

check-update
  Check for updates
EOF
cat >"$WORK/config.sh" <<'EOF'
set -euo pipefail
for module in logging config reconnect cli_version; do
    source "$PROJECT_DIR/scripts/lib/$module.sh"
done
config_bootstrap
ADGUARD_DEBUG_LOGGING=off
source <(sed -n '/^_config_supported() {/,/^# SOCKS5 setup/p' "$PROJECT_DIR/scripts/init.sh")
EOF
new_case 1.9.4
printf '#!/bin/bash\nif [ "$1" = --help-all ]; then cat "%s"; else echo "$*" >>"%s"; fi\n' \
    "$WORK/help-all" "$CASE/cli.log" >"$CASE/install/adguardvpn-cli"
RC=0
env CASE="$CASE" PROJECT_DIR="$PROJECT_DIR" PATH="$CASE/path:$PATH" \
    ADGUARD_USE_CUSTOM_DNS=true ADGUARD_SET_SYSTEM_DNS=false ADGUARD_SEND_REPORTS=false \
    bash "$WORK/config.sh" >"$CASE/out" 2>&1 || RC=$?
check "real help layout: configuration succeeds" rc_is 0
check "real help layout: nothing is reported unsupported" not_logged "is not supported"
# Every option init.sh names, so that a new one needs the help text above.
options=$(sed -nE 's/^[[:space:]]*(if )?(! )?_config_(set|set_required|supported) "?([a-z][a-z-]*)"?.*/\4/p' \
    "$PROJECT_DIR/scripts/init.sh" | sort -u)
for option in mode update-channel show-hints debug-logging show-notifications protocol \
    post-quantum telemetry tun-routing-mode bound-if-override dns change-system-dns crash-reporting; do
    check "init.sh sets $option" grep -qx "$option" <<<"$options"
done
for option in $options; do
    check "real help layout: set-$option is sent" called "config set-$option"
done

# --- Wiring ------------------------------------------------------------------

line_of() { grep -n -m 1 -- "$1" "$PROJECT_DIR/scripts/init.sh" | cut -d: -f1; }
CASE="$WORK"
check "version selection precedes the first CLI use" test \
    "$(line_of '^cli_version_select || exit')" -lt "$(line_of '^if _authentication_is_available')"
check "README states what the installer checksum covers" grep -qF \
    "The checksum covers only AdGuard's \`install.sh\`" "$PROJECT_DIR/README.md"
check "utils.sh loads the library" grep -q 'cli_version.sh' "$PROJECT_DIR/scripts/utils.sh"
check "image records the base version" grep -q '> /etc/adguardvpn-cli-base-version' "$PROJECT_DIR/Dockerfile"
check "image has the base version label" grep -qF \
    'LABEL org.supersunho.adguardvpn-cli.base-version="${AGCLI_VERSION}"' "$PROJECT_DIR/Dockerfile"

echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="
exit $((FAIL > 0 ? 1 : 0))

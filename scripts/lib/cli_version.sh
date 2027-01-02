#!/bin/bash
#
# AdGuard VPN -- CLI version selection at container start
#
# Precedence: ADGUARD_CLI_VERSION (exact pin), then ADGUARD_AUTO_UPDATE, then
# the version built into the image.
#
# A pinned version is installed into a staging directory, checked, and then
# renamed over the current binary, so a failure leaves the old binary intact.
#
# Callers use `cli_version_select || exit $?`, which turns errexit off here:
# every step that can fail is checked explicitly.
#
# Exit codes of a failed selection:
#   69  the pinned version does not exist upstream
#   70  the installer failed or did not produce the pinned version
#   75  network or GitHub API problem
#   76  installer digest missing or mismatched
#   78  the pinned version is below the minimum supported version

# Support levels.
CLI_MIN_VERSION="1.6.24"
CLI_VERIFIED_VERSIONS="1.8.3 1.9.4"

CLI_INSTALL_DIR="/opt/adguardvpn_cli"
CLI_BASE_VERSION_FILE="/etc/adguardvpn-cli-base-version"
CLI_RELEASE_API="https://api.github.com/repos/AdguardTeam/AdGuardVPNCLI/releases/tags"
CLI_RELEASE_DOWNLOAD="https://github.com/AdguardTeam/AdGuardVPNCLI/releases/download"
CLI_INSTALL_TIMEOUT=300
# Without network access `--version` takes 25s, and 30s on v1.8.3: the CLI
# first tries to reach AdGuard's servers.  The bound has to stay above that.
CLI_VERSION_TIMEOUT=40
# Pause before a failed pin exits, so that a restart policy does not exhaust
# GitHub's unauthenticated API limit (60 requests per hour).
CLI_FAILURE_DELAY=120

_CLI_HELP=""
_CLI_HELP_FETCHED=false

# v1.7.12-release -> 1.7.12
cli_normalize_version() {
    local version="${1#v}"
    printf '%s' "${version%-release}"
}

# cli_version_lt A B -- true when X.Y.Z of A is lower than that of B.
cli_version_lt() {
    local -a a b
    local i
    IFS=. read -r -a a <<<"${1%%-*}"
    IFS=. read -r -a b <<<"${2%%-*}"
    for i in 0 1 2; do
        if (( 10#${a[i]:-0} < 10#${b[i]:-0} )); then return 0; fi
        if (( 10#${a[i]:-0} > 10#${b[i]:-0} )); then return 1; fi
    done
    return 1
}

# In init.sh `timeout` is a wrapper that stays responsive to SIGTERM.
_cli_bounded() {
    local seconds="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout -k 5 "$seconds" "$@"
    else
        "$@"
    fi
}

# cli_read_version [binary] -- set CLI_VERSION_READ to the version the CLI
# reports.  Returns 124 when it did not answer in time and 1 when it failed or
# gave no version.  CLI_VERSION_READ is set only when the probe exited 0.
# Call it directly, not in $(...), so that SIGTERM is handled while it waits.
cli_read_version() {
    local output rc=0
    CLI_VERSION_READ=""
    # Named like a staging directory, so the next start removes a leftover.
    output=$(mktemp "$CLI_INSTALL_DIR/.cli-stage.XXXXXX") || return 1
    _cli_bounded "$CLI_VERSION_TIMEOUT" "${1:-adguardvpn-cli}" --version >"$output" 2>/dev/null || rc=$?
    CLI_VERSION_READ=$(sed -nE 's/.*AdGuard VPN CLI v?([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?).*/\1/p' "$output" | head -n 1)
    rm -f -- "$output"
    # A CLI that prints its version and then fails is unreadable, not installed.
    [ "$rc" -eq 0 ] || CLI_VERSION_READ=""
    case "$rc" in
        124|137) return 124 ;;
    esac
    [ -n "$CLI_VERSION_READ" ]
}

# cli_supports <config subcommand> -- ask the installed CLI, once.  When its
# help cannot be read, answer yes and let the command itself report a failure.
cli_supports() {
    if [ "$_CLI_HELP_FETCHED" = false ]; then
        _CLI_HELP=$(rc_cli_run 5 --help-all 2>/dev/null) || _CLI_HELP=""
        [[ $_CLI_HELP == *set-mode* ]] || _CLI_HELP=""
        _CLI_HELP_FETCHED=true
    fi
    [ -n "$_CLI_HELP" ] || return 0
    grep -qE "^[[:space:]]+${1}([[:space:]]|\$)" <<<"$_CLI_HELP"
}

# _cli_fail <exit code> <reason> <remedy>
_cli_fail() {
    log_force ERROR "$2"
    log_force ERROR "$3"
    log_force ERROR "Startup stopped (exit $1); no other CLI version is used. Exiting in ${CLI_FAILURE_DELAY}s to limit repeated GitHub requests."
    sleep "$CLI_FAILURE_DELAY" &
    wait "$!" 2>/dev/null || true
    return "$1"
}

_CLI_REMEDY_NETWORK="Check the container's access to github.com and api.github.com, or clear ADGUARD_CLI_VERSION and run: docker compose up -d"
_CLI_REMEDY_OTHER="Change or clear ADGUARD_CLI_VERSION in .env, then run: docker compose up -d"

# Sets _CLI_TAG and writes the release metadata to <stage>/release.json.
_cli_resolve_release() {
    local version="$1" stage="$2" tag code rc
    local -a tags=("v$version" "v$version-release")
    # Releases before 1.8.0 are tagged with the -release suffix.
    if cli_version_lt "$version" 1.8.0; then
        tags=("v$version-release" "v$version")
    fi

    for tag in "${tags[@]}"; do
        rc=0
        _cli_bounded 40 curl -sS --connect-timeout 10 --max-time 30 \
            -o "$stage/release.json" -w '%{http_code}' \
            "$CLI_RELEASE_API/$tag" >"$stage/http" || rc=$?
        if [ "$rc" -ne 0 ]; then
            _cli_fail 75 "Network problem: could not reach the GitHub API to install AdGuard VPN CLI v$version (curl exit $rc)" "$_CLI_REMEDY_NETWORK"
            return
        fi
        code=$(cat "$stage/http")
        case "$code" in
            200) _CLI_TAG="$tag"; return 0 ;;
            404) ;;
            403|429)
                _cli_fail 75 "Network problem: the GitHub API refused the request (HTTP $code, probably the rate limit)" "Wait for the limit to reset (up to one hour); the next start retries."
                return
                ;;
            *)
                _cli_fail 75 "Network problem: the GitHub API returned HTTP $code" "$_CLI_REMEDY_NETWORK"
                return
                ;;
        esac
    done
    _cli_fail 69 "AdGuard VPN CLI v$version does not exist: no such upstream release" "$_CLI_REMEDY_OTHER"
}

# _cli_expect_version <version> [binary] -- after an install.
_cli_expect_version() {
    local rc=0
    cli_read_version "${2:-}" || rc=$?
    if [ "$rc" -eq 124 ]; then
        _cli_fail 75 "AdGuard VPN CLI did not report its version within ${CLI_VERSION_TIMEOUT}s, so v$1 could not be confirmed" "$_CLI_REMEDY_NETWORK"
    elif [ "$rc" -ne 0 ] || [ "$CLI_VERSION_READ" != "$1" ]; then
        _cli_fail 70 "The installer produced version '${CLI_VERSION_READ:-unreadable}' instead of v$1" "$_CLI_REMEDY_OTHER"
    fi
}

_cli_install_into() {
    local version="$1" stage="$2" digest actual file rc=0

    _cli_resolve_release "$version" "$stage" || return

    digest=$(jq -er '.assets[] | select(.name == "install.sh") | .digest // empty | sub("^sha256:"; "")' \
        "$stage/release.json" 2>/dev/null) || digest=""
    if ! [[ $digest =~ ^[0-9a-fA-F]{64}$ ]]; then
        _cli_fail 76 "Release $_CLI_TAG publishes no valid SHA256 digest for install.sh" "$_CLI_REMEDY_OTHER"
        return
    fi

    if ! _cli_bounded 70 curl -fsSL --connect-timeout 10 --max-time 60 \
        -o "$stage/install.sh" "$CLI_RELEASE_DOWNLOAD/$_CLI_TAG/install.sh"; then
        _cli_fail 75 "Network problem: could not download install.sh of release $_CLI_TAG" "$_CLI_REMEDY_NETWORK"
        return
    fi
    actual=$(sha256sum "$stage/install.sh") || actual=""
    if [ "${actual%% *}" != "${digest,,}" ]; then
        _cli_fail 76 "install.sh checksum mismatch for release $_CLI_TAG; it was not executed" "$_CLI_REMEDY_OTHER"
        return
    fi

    log INFO "Installing AdGuard VPN CLI v$version..."
    # -a n: the installer must not repoint the /usr/local/bin link at staging.
    # The installer needs USER, which is unset in the container.
    # shellcheck disable=SC2016  # expanded by the inner shell
    _cli_bounded "$CLI_INSTALL_TIMEOUT" env "USER=$(id -un)" \
        sh -c 'cd "$1" && exec sh ./install.sh -v -a n -o "$1/out" -V "$2"' sh "$stage" "$version" \
        >"$stage/install.log" 2>&1 </dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$stage/install.log" >&2
        if grep -q 'Failed to download' "$stage/install.log"; then
            _cli_fail 75 "Network problem: the installer could not download AdGuard VPN CLI v$version" "$_CLI_REMEDY_NETWORK"
        else
            _cli_fail 70 "The AdGuard VPN CLI installer failed (exit $rc); see its output above" "$_CLI_REMEDY_OTHER"
        fi
        return
    fi

    _cli_expect_version "$version" "$stage/out/adguardvpn-cli" || return

    # Same file system: every rename is atomic.  The binary goes last, as the
    # commit point: until then the old version is reported, so an interrupted
    # install is repeated at the next start.  The other files do not change
    # which version runs, so failing to move one only warns.
    for file in "$stage/out"/*; do
        [ -f "$file" ] || continue
        [ "${file##*/}" != adguardvpn-cli ] || continue
        mv -f -- "$file" "$CLI_INSTALL_DIR/" || log WARN "Could not install ${file##*/}"
    done
    if ! mv -f -- "$stage/out/adguardvpn-cli" "$CLI_INSTALL_DIR/adguardvpn-cli"; then
        _cli_fail 70 "Could not replace the CLI in $CLI_INSTALL_DIR" "Recreate the container: docker compose up -d --force-recreate"
        return
    fi

    _cli_expect_version "$version"
}

_cli_install() {
    local stage rc=0
    if ! stage=$(mktemp -d "$CLI_INSTALL_DIR/.cli-stage.XXXXXX"); then
        _cli_fail 70 "Cannot create a staging directory in $CLI_INSTALL_DIR" "Recreate the container: docker compose up -d --force-recreate"
        return
    fi
    _cli_install_into "$1" "$stage" || rc=$?
    rm -rf -- "$stage"
    return "$rc"
}

# The files `update` replaces: the binary first, then its signature and shell
# completion.
_CLI_FILES="adguardvpn-cli adguardvpn-cli.sig bash-completion.sh"

# $CLI_INSTALL_DIR/.cli-backup exists exactly while an update is uncommitted.
# It appears and disappears by a rename, so it is never partial.
_cli_backup() {
    local backup="$CLI_INSTALL_DIR/.cli-backup" file
    rm -rf -- "$backup" "$backup.tmp" && mkdir -- "$backup.tmp" || return 1
    for file in $_CLI_FILES; do
        [ -f "$CLI_INSTALL_DIR/$file" ] || continue
        cp -p -- "$CLI_INSTALL_DIR/$file" "$backup.tmp/$file" || return 1
    done
    [ -f "$backup.tmp/adguardvpn-cli" ] && mv -- "$backup.tmp" "$backup"
}

_cli_commit() {
    local backup="$CLI_INSTALL_DIR/.cli-backup"
    if ! { rm -rf -- "$backup.tmp" && mv -- "$backup" "$backup.tmp"; }; then
        log WARN "Could not remove the update backup; the next start restores the previous version"
        return 0
    fi
    rm -rf -- "$backup.tmp"
}

# Safe to repeat: the backup is kept until every file is back.
_cli_restore() {
    local backup="$CLI_INSTALL_DIR/.cli-backup" temp="$CLI_INSTALL_DIR/.cli-restore" file
    for file in $_CLI_FILES; do
        [ -f "$backup/$file" ] || continue
        if ! { cp -p -- "$backup/$file" "$temp" && mv -f -- "$temp" "$CLI_INSTALL_DIR/$file"; }; then
            log_force ERROR "Could not restore the previous CLI; run: docker compose up -d --force-recreate"
            return 70
        fi
    done
    _cli_commit
}

# Sets _CLI_LABEL for a log line.
_cli_version_label() {
    if cli_read_version; then
        _CLI_LABEL="v$CLI_VERSION_READ"
    else
        _CLI_LABEL="(version unreadable)"
    fi
}

# An interrupted update never counts, whatever it left behind.
_cli_recover() {
    [ -d "$CLI_INSTALL_DIR/.cli-backup" ] || return 0
    _cli_restore || return
    _cli_version_label
    log WARN "An earlier AdGuard VPN CLI update did not finish; restored the previous version $_CLI_LABEL"
}

# `update` needs no login.  Anything but a completed update keeps the previous
# version.
_cli_auto_update() {
    local output="$CLI_INSTALL_DIR/.cli-update.log" rc=0 problem

    rc_cli_run 10 config set-update-channel "$ADGUARD_UPDATE_CHANNEL" >/dev/null 2>&1 ||
        log WARN "Setting the update channel did not complete; updating anyway"

    if ! _cli_backup; then
        log WARN "Could not back up the CLI; skipping the update"
        return 0
    fi

    log INFO "Updating AdGuard VPN CLI (${ADGUARD_UPDATE_CHANNEL} channel)..."
    # The update script needs USER, which is unset in the container.
    USER="$(id -un)" rc_cli_run 120 update -y >"$output" 2>&1 || rc=$?
    cat "$output" >&2 || true
    # Without network access `update` also exits 17.
    if [ "$rc" -eq 17 ] && grep -q 'Unable to check for updates' "$output"; then
        rc=75
    fi
    rm -f -- "$output"

    case "$rc" in
        0)
            if cli_read_version; then
                _cli_commit
                return 0
            fi
            problem="left a CLI that did not report its version"
            ;;
        17)
            log INFO "AdGuard VPN CLI is already the latest version"
            _cli_commit
            return 0
            ;;
        *) problem="failed (exit ${rc})" ;;
    esac
    _cli_restore || return
    _cli_version_label
    log WARN "AdGuard VPN CLI update ${problem}; continuing with the previous version $_CLI_LABEL"
}

# Select, install if needed, and report the CLI version.
cli_version_select() {
    local pin="${ADGUARD_CLI_VERSION:-}" installed="" origin base="" rc=0

    # Leftovers of an interrupted install or update.
    rm -rf -- "$CLI_INSTALL_DIR"/.cli-stage.* "$CLI_INSTALL_DIR/.cli-backup.tmp" \
        "$CLI_INSTALL_DIR/.cli-restore" "$CLI_INSTALL_DIR/.cli-update.log"
    _cli_recover || return

    if [ -n "$pin" ]; then
        pin=$(cli_normalize_version "$pin")
        origin="pinned by ADGUARD_CLI_VERSION"
        if [ "${ADGUARD_AUTO_UPDATE:-false}" = true ]; then
            log WARN "ADGUARD_AUTO_UPDATE is ignored because ADGUARD_CLI_VERSION is set"
        fi
        if cli_version_lt "$pin" "$CLI_MIN_VERSION"; then
            log_force ERROR "ADGUARD_CLI_VERSION v$pin is below the minimum supported version v$CLI_MIN_VERSION (older CLIs lack settings this container uses)"
            log_force ERROR "$_CLI_REMEDY_OTHER"
            return 78
        fi
        cli_read_version || rc=$?
        # No answer is not a different version: do not reinstall, and do not
        # run a version that could not be checked.
        if [ "$rc" -eq 124 ]; then
            log_force ERROR "AdGuard VPN CLI did not report its version within ${CLI_VERSION_TIMEOUT}s, so pinned v$pin could not be checked; nothing was changed"
            log_force ERROR "Check the container's network access to AdGuard, or clear ADGUARD_CLI_VERSION and run: docker compose up -d"
            return 75
        fi
        [ "$CLI_VERSION_READ" = "$pin" ] || _cli_install "$pin" || return
        # Confirmed just now; a second probe could take another 30s.
        installed="$pin"
    elif [ "${ADGUARD_AUTO_UPDATE:-false}" = true ]; then
        origin="ADGUARD_AUTO_UPDATE=true"
        _cli_auto_update || return
    else
        origin="built into the image"
    fi

    if [ -z "$installed" ]; then
        if ! cli_read_version; then
            log WARN "Could not read the AdGuard VPN CLI version"
            return 0
        fi
        installed="$CLI_VERSION_READ"
    fi
    if [ -r "$CLI_BASE_VERSION_FILE" ]; then
        read -r base <"$CLI_BASE_VERSION_FILE" || true
    fi
    if [ -n "$base" ]; then
        base="v$(cli_normalize_version "$base")"
    fi
    # Without a selector, a different version was put there in this container.
    if [ -z "$pin" ] && [ "${ADGUARD_AUTO_UPDATE:-false}" != true ] &&
       [ -n "$base" ] && [ "v$installed" != "$base" ]; then
        origin="changed inside this container"
    fi
    log INFO "AdGuard VPN CLI v$installed (image base: ${base:-unknown}, $origin)"
    if [ "$origin" = "changed inside this container" ]; then
        log WARN "The CLI was changed inside this container; recreate it to restore the image version $base: docker compose up -d --force-recreate"
    fi
    case " $CLI_VERIFIED_VERSIONS " in
        *" $installed "*) ;;
        *) log WARN "AdGuard VPN CLI v$installed is not verified with this image (verified: ${CLI_VERIFIED_VERSIONS// /, }); continuing" ;;
    esac
}

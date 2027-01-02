#!/usr/bin/env bash
#
# Verify that an image's AdGuard VPN CLI base version is the newest official
# stable AdGuard VPN CLI release.
#
# Rule:
#   - The base must be a stable MAJOR.MINOR.PATCH release. Upstream mirror tags
#     such as v1.9.4-release are the same version as v1.9.4.
#   - The same as upstream's latest stable release passes.
#   - A newer base fails as unverified, even with a reason: it cannot be shown
#     to be a published stable release.
#   - An older base fails unless OUTDATED_CLI_REASON is non-empty AND the tag
#     (vX.Y.Z or vX.Y.Z-release) is confirmed through the API as a published,
#     non-prerelease upstream release. The reason is printed and emitted so
#     release notes can show it.
#   - Unknown, malformed, or pre-release bases fail, even with a reason.
#   - An unreachable API, a malformed upstream answer, or a non-stable upstream
#     release tag fails closed.
#
# Environment:
#   CLI_VERSION                 Required. Base version baked into the image
#                               (e.g. v1.9.4, 1.9.4, or v1.9.4-release).
#   OUTDATED_CLI_REASON         Optional. Non-empty reason allowing an older
#                               stable, published base. Printed as one
#                               sanitized line.
#   UPSTREAM_RELEASE_URL        Optional. Override for tests; defaults to
#                               GitHub's AdGuardVPNCLI releases/latest endpoint.
#   UPSTREAM_TAG_URL_TEMPLATE   Optional. Override for tests; defaults to
#                               GitHub's releases/tags/{tag} endpoint, where
#                               {tag} is replaced by vX.Y.Z or vX.Y.Z-release.
#   GITHUB_TOKEN                Optional. Sent as a bearer token to GitHub.
#   GITHUB_OUTPUT               Optional. Receives latest_cli_version and
#                               outdated_cli_reason (empty unless the reason was
#                               applied to allow an older stable base).
#
# Exit status: 0 = allowed, 1 = blocked.

set -euo pipefail

UPSTREAM_RELEASE_URL="${UPSTREAM_RELEASE_URL:-https://api.github.com/repos/AdguardTeam/AdGuardVPNCLI/releases/latest}"
if [ -z "${UPSTREAM_TAG_URL_TEMPLATE:-}" ]; then
    UPSTREAM_TAG_URL_TEMPLATE='https://api.github.com/repos/AdguardTeam/AdGuardVPNCLI/releases/tags/{tag}'
fi
CLI_VERSION="${CLI_VERSION:-}"
OUTDATED_CLI_REASON="${OUTDATED_CLI_REASON:-}"
MAX_REASON_LENGTH=1000

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

# Collapse newlines, tabs, control characters and repeated spaces into one
# printable line, trim it, and cap its length. Used for logs and outputs so a
# hostile reason cannot forge log lines or break GITHUB_OUTPUT.
normalize_reason() {
    local value="$1"
    value=$(printf '%s' "$value" \
        | LC_ALL=C tr '\015\012\011' '   ' \
        | LC_ALL=C tr -d '\000-\037\177' \
        | LC_ALL=C tr -s ' ')
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [ "${#value}" -gt "$MAX_REASON_LENGTH" ]; then
        value="${value:0:$MAX_REASON_LENGTH}..."
    fi
    printf '%s' "$value"
}

# Parse a CLI version into a normalized numeric MAJOR.MINOR.PATCH string.
# Prints the normalized version and returns:
#   0  stable release (including the -release mirror tag)
#   1  pre-release (nightly, beta, rc, ...)
#   2  empty, unknown, or malformed
parse_stable_version() {
    local raw="$1"
    if [[ "$raw" =~ ^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-release)?$ ]]; then
        printf '%s.%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        return 0
    fi
    if [[ "$raw" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z][0-9A-Za-z.-]*$ ]]; then
        return 1
    fi
    return 2
}

# Numeric component-wise comparison: 1.10.0 is newer than 1.9.4.
version_at_least() {
    local a1 a2 a3 b1 b2 b3
    IFS=. read -r a1 a2 a3 <<<"$1"
    IFS=. read -r b1 b2 b3 <<<"$2"
    if [ "$a1" -ne "$b1" ]; then
        [ "$a1" -gt "$b1" ]
        return
    fi
    if [ "$a2" -ne "$b2" ]; then
        [ "$a2" -gt "$b2" ]
        return
    fi
    [ "$a3" -ge "$b3" ]
}

http_get() {
    local url="$1"
    local -a curl_args=(
        --fail --silent --show-error
        --connect-timeout 10 --max-time 20
        --retry 2 --retry-delay 2
        -H 'Accept: application/vnd.github+json'
    )
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl "${curl_args[@]}" "$url"
}

# Print tag_name when payload is a published, non-prerelease GitHub release.
parse_published_release() {
    local payload="$1" tag
    tag=$(jq -er '
        if type == "object"
           and (.tag_name | type) == "string"
           and (.prerelease == false)
           and (.draft == false)
        then .tag_name
        else empty
        end
    ' <<<"$payload" 2>/dev/null) || return 1
    [ -n "$tag" ] || return 1
    printf '%s\n' "$tag"
}

# Confirm through the API that the candidate lower version is a published,
# non-prerelease upstream release under vX.Y.Z or vX.Y.Z-release.
confirm_published_release() {
    local version="$1" suffix tag url reply published normalized normalized_rc
    CONFIRMED_TAG=""
    for suffix in "" "-release"; do
        tag="v${version}${suffix}"
        url="${UPSTREAM_TAG_URL_TEMPLATE//\{tag\}/$tag}"
        reply=""
        if ! reply=$(http_get "$url" 2>/dev/null); then
            continue
        fi
        if ! published=$(parse_published_release "$reply"); then
            continue
        fi
        normalized_rc=0
        normalized=$(parse_stable_version "$published") || normalized_rc=$?
        if [ "$normalized_rc" -eq 0 ] && [ "$normalized" = "$version" ]; then
            CONFIRMED_TAG="$published"
            return 0
        fi
    done
    return 1
}

base_rc=0
BASE_VERSION=$(parse_stable_version "$CLI_VERSION") || base_rc=$?
if [ "$base_rc" -eq 1 ]; then
    fail "AdGuard VPN CLI base version '${CLI_VERSION}' is a pre-release; only official stable releases are allowed (outdated_cli_reason does not permit pre-release bases). Build and test a new beta with the current AdGuard VPN CLI."
elif [ "$base_rc" -ne 0 ]; then
    fail "AdGuard VPN CLI base version '${CLI_VERSION}' is unknown or malformed; cannot verify it against upstream latest stable (outdated_cli_reason does not permit unknown versions). Build and test a new beta with the current AdGuard VPN CLI."
fi

payload=""
if ! payload=$(http_get "$UPSTREAM_RELEASE_URL"); then
    fail "could not fetch the upstream AdGuard VPN CLI latest release from ${UPSTREAM_RELEASE_URL}."
fi

upstream_tag=""
if ! upstream_tag=$(parse_published_release "$payload"); then
    fail "malformed upstream AdGuard VPN CLI release response from ${UPSTREAM_RELEASE_URL}: expected a published, non-prerelease release with a tag_name."
fi

upstream_rc=0
LATEST_VERSION=$(parse_stable_version "$upstream_tag") || upstream_rc=$?
if [ "$upstream_rc" -eq 1 ]; then
    fail "upstream latest release tag '${upstream_tag}' is a pre-release, not a stable release; refusing to compare against it."
elif [ "$upstream_rc" -ne 0 ]; then
    fail "upstream latest release tag '${upstream_tag}' is not a valid stable version."
fi

APPLIED_REASON=""
if [ "$BASE_VERSION" = "$LATEST_VERSION" ]; then
    echo "✅ AdGuard VPN CLI base ${CLI_VERSION} matches upstream latest stable ${upstream_tag}."
elif version_at_least "$BASE_VERSION" "$LATEST_VERSION"; then
    fail "AdGuard VPN CLI base ${CLI_VERSION} is newer than upstream latest stable ${upstream_tag} and cannot be verified as a published stable release (outdated_cli_reason does not permit unverified versions). Build and test a new beta with the current AdGuard VPN CLI."
else
    reason="$(normalize_reason "$OUTDATED_CLI_REASON")"
    if [ -z "$reason" ]; then
        fail "AdGuard VPN CLI base ${CLI_VERSION} is older than upstream latest stable ${upstream_tag}. Build and test a new beta with the current AdGuard VPN CLI, or provide a non-empty outdated_cli_reason workflow input to ship this older stable base with a documented reason."
    fi
    if ! confirm_published_release "$BASE_VERSION"; then
        fail "AdGuard VPN CLI base ${CLI_VERSION} is not a confirmed published, non-prerelease upstream release (checked v${BASE_VERSION} and v${BASE_VERSION}-release). A reason cannot permit an unverified base. Build and test a new beta with the current AdGuard VPN CLI."
    fi
    APPLIED_REASON="$reason"
    echo "⚠️ AdGuard VPN CLI base ${CLI_VERSION} is older than upstream latest stable ${upstream_tag} (confirmed published upstream release ${CONFIRMED_TAG})."
    echo "⚠️ Allowed by outdated_cli_reason: ${APPLIED_REASON}"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        printf 'latest_cli_version=%s\n' "$LATEST_VERSION"
        printf 'outdated_cli_reason=%s\n' "$APPLIED_REASON"
    } >> "$GITHUB_OUTPUT"
fi

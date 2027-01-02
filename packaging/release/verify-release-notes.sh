#!/usr/bin/env bash
#
# Verify generated release notes contain the anchored AdGuard VPN CLI base
# version metadata line and, when an outdated-CLI exception was applied, the
# exact exception line with the approved version and escaped reason.
# Workflows use release-notes.sh from main; this check fails closed if that
# generator is older than the release gate or omits either item.
#
# Environment:
#   NOTES_FILE           Required. Generated release notes Markdown file.
#   SOURCE_VERSION       Required. Approved base CLI version (e.g. v1.9.4).
#   OUTDATED_CLI_REASON  Optional. Applied exception reason from
#                        check-cli-version.sh; verified when non-empty.
#
# Exit status: 0 = notes verified, 1 = blocked.

set -euo pipefail

NOTES_FILE="${NOTES_FILE:-}"
SOURCE_VERSION="${SOURCE_VERSION:-}"
OUTDATED_CLI_REASON="${OUTDATED_CLI_REASON:-}"
MAX_REASON_LENGTH=1000
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

normalize_version() {
    local value="$1"
    value="${value#v}"
    value="${value%-release}"
    printf '%s' "$value"
}

# Same normalization and inline Markdown escaping as release-notes.sh so the
# verification matches what the shared generator is required to write.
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

escape_markdown_inline() {
    local value="$1"
    value="${value//\\/\\\\}"
    value=$(printf '%s' "$value" | sed -e 's/[][`*_{}()#+!|~<>]/\\&/g')
    printf '%s' "$value"
}

[ -n "$NOTES_FILE" ] || fail "NOTES_FILE is required"
[ -n "$SOURCE_VERSION" ] || fail "SOURCE_VERSION is required"
if ! [[ "$SOURCE_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-release)?$ ]]; then
    fail "SOURCE_VERSION must be a stable CLI version such as v1.9.4 (got '${SOURCE_VERSION}')"
fi
if [ ! -s "$NOTES_FILE" ]; then
    fail "Generated release notes file is missing or empty: ${NOTES_FILE}"
fi

NOTES_VERSION=$(bash "${SCRIPT_DIR}/release-notes-version.sh" "$NOTES_FILE" 2>/dev/null || true)
if [ -z "$NOTES_VERSION" ]; then
    fail "Generated release notes do not contain a valid anchored 'AdGuard VPN CLI Source Version' metadata line (required base: ${SOURCE_VERSION}). Main's release-notes tooling may be older than the release gate; update main and rerun."
fi
if [ "$(normalize_version "$NOTES_VERSION")" != "$(normalize_version "$SOURCE_VERSION")" ]; then
    fail "Generated release notes state base version ${NOTES_VERSION}, which does not match the approved base ${SOURCE_VERSION}. Main's release-notes tooling may be older than the release gate; update main and rerun."
fi
echo "✅ Release notes state the approved AdGuard VPN CLI base version: ${SOURCE_VERSION}"

if [ -n "$OUTDATED_CLI_REASON" ]; then
    REASON_TEXT=$(normalize_reason "$OUTDATED_CLI_REASON")
    if [ -z "$REASON_TEXT" ]; then
        fail "An outdated-CLI exception was applied, but its reason is empty after normalization; cannot verify release notes."
    fi
    REASON_MARKDOWN=$(escape_markdown_inline "$REASON_TEXT")
    EXPECTED_EXCEPTION_LINE=$(printf '> **⚠️ AdGuard VPN CLI base exception:** this release ships the older stable base `%s`. Reason: %s' \
        "$SOURCE_VERSION" "$REASON_MARKDOWN")
    if ! grep -Fxq -- "$EXPECTED_EXCEPTION_LINE" "$NOTES_FILE"; then
        fail "Generated release notes do not contain the exact outdated-CLI exception line for approved base ${SOURCE_VERSION} with the escaped approved reason. Main's release-notes tooling may be older than the release gate; update main and rerun."
    fi
    echo "✅ Release notes include the exact approved outdated-CLI exception line"
fi

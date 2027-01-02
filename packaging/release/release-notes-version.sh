#!/usr/bin/env bash
#
# Print the AdGuard VPN CLI base version from the anchored metadata line in
# release notes, or exit 1 when no valid metadata line is present.
#
# Accepted metadata line formats:
#   **AdGuard VPN CLI Source Version**: v1.8.3
#   - **AdGuard VPN CLI Source Version**: `v1.8.3`
#
# Usage: release-notes-version.sh [NOTES_FILE]   (stdin when no file is given)

set -euo pipefail

METADATA_LINE_RE='^[[:space:]]*([*-][[:space:]]+)?\*\*AdGuard VPN CLI Source Version\*\*:[[:space:]]+`?v[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*`?[[:space:]]*$'

input="${1:-}"
if [ -n "$input" ]; then
    [ -r "$input" ] || exit 1
    line=$(grep -E -m1 -- "$METADATA_LINE_RE" "$input" || true)
else
    line=$(grep -E -m1 -- "$METADATA_LINE_RE" || true)
fi

[ -n "$line" ] || exit 1
printf '%s\n' "$line" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*' | head -n1

#!/usr/bin/env bash
#
# Generate a release changelog shared by pre-release builds and stable promotion.
#
# Range policy:
#   - Pre-release: diff against the nearest lower prerelease tag on the same
#     MAJOR.MINOR.PATCH line (reachable from the target commit first, then any
#     tag on that line for rewritten histories), falling back to the latest
#     lower stable tag, then all commits if this is the first release.
#   - Stable: always diff against the latest lower stable tag, so the stable notes
#     cover the entire prerelease cycle (2.1.0 -> 2.0.0, never 2.1.0-beta.N).
#   - Non-semver tags such as `latest` are never selected as a range boundary.
#   - Commits are listed with `git log --right-only --cherry-pick --no-merges
#     <prev>...<target>`, which matches `<prev>..<target>` when prev is an ancestor
#     and excludes patch-equivalent boundary commits after history rewrites.
#   - `BREAKING CHANGE:` / `BREAKING-CHANGE:` footers are collected automatically
#     into an Upgrade notes section.
#
# Curated release notes (optional, version-controlled, never hardcoded in YAML):
#   - Exact tag file:  packaging/release-notes/<RELEASE_TAG>.md (e.g. v2.1.1-beta.1.md)
#   - Line file (stable releases only): packaging/release-notes/<MAJOR.MINOR.PATCH>.md
#     (e.g. 2.1.1.md for stable v2.1.1, covering the whole beta cycle's highlights
#     and upgrade notes).
#   Contents are inserted verbatim before the auto-generated Changelog.
#
# Environment:
#   RELEASE_TAG       Required. Tag being published (e.g. v2.1.1 or v2.1.1-beta.1).
#   SOURCE_VERSION    Required. Base upstream AdGuard VPN CLI version (e.g. v1.9.4).
#   PRERELEASE        Optional. true|false (default: inferred from RELEASE_TAG).
#   TARGET_COMMIT     Optional. Commit being released (default: HEAD).
#   PROMOTED_FROM     Optional. Pre-release tag promoted to stable.
#   OUTDATED_CLI_REASON Optional. Approved reason for shipping an older stable
#                     CLI base; shown near the top of the notes when non-empty.
#   UPGRADE_NOTES     Optional. Extra Markdown added to the Upgrade notes section.
#   NOTES_DIR         Optional. Override curated notes directory (default: packaging/release-notes).
#   REPO_DIR          Optional. Git repository directory to inspect (default: .).
#   OUTPUT_FILE       Required. Path to write the Markdown release body to.
#   GITHUB_OUTPUT     Optional. GitHub Actions output file to also write key=value to.

set -euo pipefail

RELEASE_TAG="${RELEASE_TAG:-}"
SOURCE_VERSION="${SOURCE_VERSION:-}"
PRERELEASE="${PRERELEASE:-}"
TARGET_COMMIT="${TARGET_COMMIT:-HEAD}"
PROMOTED_FROM="${PROMOTED_FROM:-}"
OUTDATED_CLI_REASON="${OUTDATED_CLI_REASON:-}"
UPGRADE_NOTES="${UPGRADE_NOTES:-}"
REPO_DIR="${REPO_DIR:-.}"
OUTPUT_FILE="${OUTPUT_FILE:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

git_repo() {
    git -C "$REPO_DIR" "$@"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# Flatten a reason into one printable line and cap its length.
normalize_reason() {
    local value="$1"
    value=$(printf '%s' "$value" \
        | LC_ALL=C tr '\015\012\011' '   ' \
        | LC_ALL=C tr -d '\000-\037\177' \
        | LC_ALL=C tr -s ' ')
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [ "${#value}" -gt 1000 ]; then
        value="${value:0:1000}..."
    fi
    printf '%s' "$value"
}

# Escape inline Markdown punctuation so an operator-supplied reason renders as
# plain text and cannot inject headings, links, HTML, code, or tables.
escape_markdown_inline() {
    local value="$1"
    value="${value//\\/\\\\}"
    value=$(printf '%s' "$value" | sed -e 's/[][`*_{}()#+!|~<>]/\\&/g')
    printf '%s' "$value"
}

if [ -z "$RELEASE_TAG" ] || [ -z "$OUTPUT_FILE" ]; then
    die "RELEASE_TAG and OUTPUT_FILE are required"
fi

if [ -z "$SOURCE_VERSION" ]; then
    die "SOURCE_VERSION is required so release notes state the AdGuard VPN CLI base version"
fi
if ! [[ "$SOURCE_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    die "SOURCE_VERSION must be a CLI version such as v1.9.4 (got '${SOURCE_VERSION}')"
fi

OUTDATED_REASON_TEXT="$(normalize_reason "$OUTDATED_CLI_REASON")"
OUTDATED_REASON_MARKDOWN=""
if [ -n "$OUTDATED_REASON_TEXT" ]; then
    OUTDATED_REASON_MARKDOWN="$(escape_markdown_inline "$OUTDATED_REASON_TEXT")"
fi

if ! [[ "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    die "RELEASE_TAG must be a vMAJOR.MINOR.PATCH tag with optional suffix: ${RELEASE_TAG}"
fi

TARGET_COMMIT="$(git_repo rev-parse --verify "${TARGET_COMMIT}^{commit}" 2>/dev/null)" || \
    die "Cannot resolve target commit: ${TARGET_COMMIT}"

BUILD_VERSION_CLEAN="${RELEASE_TAG#v}"
BUILD_VERSION_BASE="${BUILD_VERSION_CLEAN%%-*}"
if [ -z "$PRERELEASE" ]; then
    if [ "$BUILD_VERSION_CLEAN" != "$BUILD_VERSION_BASE" ]; then
        PRERELEASE=true
    else
        PRERELEASE=false
    fi
fi
case "$PRERELEASE" in
    true|false) ;;
    *) die "PRERELEASE must be true or false (got '${PRERELEASE}')" ;;
esac

is_stable_tag() {
    [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

is_prerelease_tag() {
    [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z][0-9A-Za-z.-]*$ ]]
}

is_lower_version() {
    local candidate="$1" reference="$2" lowest
    [ "$candidate" != "$reference" ] || return 1
    lowest="$(printf '%s\n%s\n' "$candidate" "$reference" | sort -V | head -n1)"
    [ "$lowest" = "$candidate" ]
}

mapfile -t ALL_TAGS < <(git_repo tag --sort=-version:refname)

resolve_prev_tag() {
    local tag tag_clean tag_base

    # Prerelease tier: same base version, strictly lower version, reachable from target.
    if [ "$PRERELEASE" = "true" ]; then
        for tag in "${ALL_TAGS[@]}"; do
            is_prerelease_tag "$tag" || continue
            tag_clean="${tag#v}"
            tag_base="${tag_clean%%-*}"
            [ "$tag_base" = "$BUILD_VERSION_BASE" ] || continue
            is_lower_version "$tag" "$RELEASE_TAG" || continue
            if git_repo merge-base --is-ancestor "$tag" "$TARGET_COMMIT" 2>/dev/null; then
                printf '%s\n' "$tag"
                return 0
            fi
        done
        # Fallback for branch-rewritten prerelease lines (tag not an ancestor).
        for tag in "${ALL_TAGS[@]}"; do
            is_prerelease_tag "$tag" || continue
            tag_clean="${tag#v}"
            tag_base="${tag_clean%%-*}"
            [ "$tag_base" = "$BUILD_VERSION_BASE" ] || continue
            is_lower_version "$tag" "$RELEASE_TAG" || continue
            printf '%s\n' "$tag"
            return 0
        done
    fi

    # Stable baseline tier: latest stable tag strictly below this version line.
    for tag in "${ALL_TAGS[@]}"; do
        is_stable_tag "$tag" || continue
        is_lower_version "$tag" "$RELEASE_TAG" || continue
        printf '%s\n' "$tag"
        return 0
    done

    # Initial release: no previous release tag.
    return 0
}

PREV_TAG="$(resolve_prev_tag)"

FEATURES=""
BUG_FIXES=""
REFACTOR=""
TESTS=""
DOCS=""
CHORES=""
OTHERS=""
TOTAL_COMMITS=0

while IFS= read -r line; do
    [ -n "$line" ] || continue
    TOTAL_COMMITS=$((TOTAL_COMMITS + 1))
    COMMIT_HASH="${line%%|*}"
    COMMIT_SUBJECT="${line#*|}"
    entry="- ${COMMIT_SUBJECT} (${COMMIT_HASH})"
    if [[ "$COMMIT_SUBJECT" =~ ^(feat|feature|enhance|add)(\(.+\))?!:[[:space:]]* ]] || \
       [[ "$COMMIT_SUBJECT" =~ ^(feat|feature|enhance|add)(\(.+\))?:[[:space:]]* ]]; then
        FEATURES="${FEATURES}${entry}"$'\n'
    elif [[ "$COMMIT_SUBJECT" =~ ^(fix|bug|patch)(\(.+\))?:[[:space:]]* ]]; then
        BUG_FIXES="${BUG_FIXES}${entry}"$'\n'
    elif [[ "$COMMIT_SUBJECT" =~ ^(refactor)(\(.+\))?:[[:space:]]* ]]; then
        REFACTOR="${REFACTOR}${entry}"$'\n'
    elif [[ "$COMMIT_SUBJECT" =~ ^test(\(.+\))?:[[:space:]]* ]]; then
        TESTS="${TESTS}${entry}"$'\n'
    elif [[ "$COMMIT_SUBJECT" =~ ^(docs|doc)(\(.+\))?:[[:space:]]* ]]; then
        DOCS="${DOCS}${entry}"$'\n'
    elif [[ "$COMMIT_SUBJECT" =~ ^(chore|build|ci|perf|style)(\(.+\))?:[[:space:]]* ]]; then
        CHORES="${CHORES}${entry}"$'\n'
    else
        OTHERS="${OTHERS}${entry}"$'\n'
    fi
done < <(
    if [ -n "$PREV_TAG" ]; then
        git_repo log --right-only --cherry-pick --no-merges \
            --pretty=format:'%h|%s' "${PREV_TAG}...${TARGET_COMMIT}" | LC_ALL=C sort -t'|' -k2,2
    else
        git_repo log --no-merges --pretty=format:'%h|%s' "${TARGET_COMMIT}" | LC_ALL=C sort -t'|' -k2,2
    fi
)

# Collect breaking changes / migration guidance from commit bodies.
BREAKING_ITEMS=""
while IFS= read -r raw_line; do
    if [[ "$raw_line" == BREAKING\ CHANGE:* || "$raw_line" == BREAKING-CHANGE:* ]]; then
        text="${raw_line#*: }"
        BREAKING_ITEMS="${BREAKING_ITEMS}- ${text}"$'\n'
    fi
done < <(
    if [ -n "$PREV_TAG" ]; then
        git_repo log --right-only --cherry-pick --no-merges --format='%B' "${PREV_TAG}...${TARGET_COMMIT}"
    else
        git_repo log --no-merges --format='%B' "${TARGET_COMMIT}"
    fi
)

UPGRADE_SECTION="${BREAKING_ITEMS}"
if [ -n "$UPGRADE_NOTES" ]; then
    if [ -n "$UPGRADE_SECTION" ]; then
        UPGRADE_SECTION="${UPGRADE_SECTION}"$'\n'
    fi
    UPGRADE_SECTION="${UPGRADE_SECTION}${UPGRADE_NOTES}"$'\n'
fi

# Locate optional curated notes for this version. By default read them from the
# target commit's Git tree so the dispatch/checkout ref does not change the result.
# When NOTES_DIR is set, read from that directory instead (used by unit tests).
CURATED_SOURCE=""
NOTES_SEARCH_DIR="${NOTES_DIR:-}"
find_curated_in_tree() {
    local rel_path="packaging/release-notes/$1.md"
    if git_repo cat-file -e "${TARGET_COMMIT}:${rel_path}" 2>/dev/null; then
        printf '%s\n' "$rel_path"
        return 0
    fi
    return 1
}

if [ -n "$NOTES_SEARCH_DIR" ]; then
    if [ -f "${NOTES_SEARCH_DIR}/${RELEASE_TAG}.md" ]; then
        CURATED_SOURCE="file:${NOTES_SEARCH_DIR}/${RELEASE_TAG}.md"
    elif [ "$PRERELEASE" = "false" ] && [ -f "${NOTES_SEARCH_DIR}/${BUILD_VERSION_BASE}.md" ]; then
        CURATED_SOURCE="file:${NOTES_SEARCH_DIR}/${BUILD_VERSION_BASE}.md"
    fi
else
    fallback_ref="${CURATED_FALLBACK_REF:-refs/remotes/origin/main}"
    find_curated_in_ref() {
        local ref="$1" rel_path="packaging/release-notes/$2.md"
        if git_repo cat-file -e "${ref}:${rel_path}" 2>/dev/null; then
            printf '%s:%s\n' "$ref" "$rel_path"
            return 0
        fi
        return 1
    }
    curated_names=("$RELEASE_TAG")
    if [ "$PRERELEASE" = "false" ]; then
        curated_names+=("$BUILD_VERSION_BASE")
    fi
    for name in "${curated_names[@]}"; do
        if curated_rel="$(find_curated_in_ref "$TARGET_COMMIT" "$name")" || \
           curated_rel="$(find_curated_in_ref "$fallback_ref" "$name")"; then
            CURATED_SOURCE="git:${curated_rel}"
            break
        fi
    done
fi

mkdir -p "$(dirname "$OUTPUT_FILE")"

{
    printf '# AdGuard VPN CLI %s\n\n' "$RELEASE_TAG"
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    printf 'Built on AdGuard VPN CLI `%s` as its base version. To select another AdGuard VPN CLI version, set `ADGUARD_CLI_VERSION`.\n\n' "$SOURCE_VERSION"
    if [ -n "$OUTDATED_REASON_MARKDOWN" ]; then
        # shellcheck disable=SC2016 # Backticks are Markdown code spans.
        printf '> **⚠️ AdGuard VPN CLI base exception:** this release ships the older stable base `%s`. Reason: %s\n\n' \
            "$SOURCE_VERSION" "$OUTDATED_REASON_MARKDOWN"
    fi
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    printf -- '- **AdGuard VPN CLI Source Version**: `%s`\n' "$SOURCE_VERSION"
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    printf -- '- **Image version**: `%s`\n' "$BUILD_VERSION_CLEAN"
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    printf -- '- **Pre-release**: `%s`\n' "$PRERELEASE"
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    printf -- '- **Changelog range**: `%s` (%s non-merge commits)\n' \
        "${PREV_TAG:+${PREV_TAG}..}${RELEASE_TAG}" "$TOTAL_COMMITS"
    if [ -n "$PROMOTED_FROM" ]; then
        printf -- '- **Promoted from**: [%s](https://github.com/%s/releases/tag/%s) (identical multi-arch image digest)\n' \
            "$PROMOTED_FROM" "${GITHUB_REPOSITORY:-supersunho/docker-adguardvpn-cli}" "$PROMOTED_FROM"
    fi
    printf '\n'

    if [ -n "$CURATED_SOURCE" ]; then
        case "$CURATED_SOURCE" in
            file:*) curated_body="$(cat "${CURATED_SOURCE#file:}")" ;;
            git:*)
                curated_spec="${CURATED_SOURCE#git:}"
                curated_ref="${curated_spec%%:*}"
                curated_path="${curated_spec#*:}"
                curated_body="$(git_repo show "${curated_ref}:${curated_path}")"
                ;;
        esac
        printf '%s\n\n' \
            "$(sed -e "s|\${RELEASE_TAG}|${RELEASE_TAG}|g" -e "s|\${PREV_TAG}|${PREV_TAG}|g" <<<"$curated_body")"
    fi

    if [ -n "$UPGRADE_SECTION" ]; then
        printf '## ⚠️ Upgrade notes\n\n%s\n\n' "${UPGRADE_SECTION%$'\n'}"
    fi

    printf '## Changelog\n\n'
    append_section() {
        local title="$1" items="$2"
        if [ -n "$items" ]; then
            printf '### %s\n\n%s\n\n' "$title" "${items%$'\n'}"
        fi
    }
    append_section '✨ Features' "$FEATURES"
    append_section '🐛 Bug Fixes' "$BUG_FIXES"
    append_section '🔧 Refactoring' "$REFACTOR"
    append_section '🧪 Tests' "$TESTS"
    append_section '📚 Documentation' "$DOCS"
    append_section '📦 Chores' "$CHORES"
    append_section '🔩 Other Changes' "$OTHERS"
} > "$OUTPUT_FILE"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        printf 'prev_tag=%s\n' "$PREV_TAG"
        printf 'commit_count=%s\n' "$TOTAL_COMMITS"
    } >> "$GITHUB_OUTPUT"
fi

if [ -n "$CURATED_SOURCE" ]; then
    echo "Included curated release notes from ${CURATED_SOURCE}"
else
    echo "No curated release notes file found at packaging/release-notes; using generated changelog only."
fi
echo "Generated release notes for ${RELEASE_TAG} (range ${PREV_TAG:-<initial>}..${TARGET_COMMIT}, ${TOTAL_COMMITS} commits) -> ${OUTPUT_FILE}"

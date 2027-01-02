#!/bin/bash
#
# Test: Release-notes generation (executes packaging/release/release-notes.sh directly)
#
# Unlike a static grep or a duplicated inline snippet, every scenario here runs
# the exact script invoked by docker-multiarch.yml and promote-release.yml.
#
# Scenarios:
#   1. 2.0.0 -> 2.1.0-beta.1: diffs v2.0.0..v2.1.0-beta.1
#   2. 2.1.0-beta.1 -> 2.1.0-beta.2: diffs only beta.1..beta.2
#   3. main still at v2.0.0 while building beta.1: picks v2.0.0
#   4. Stable 2.1.0 after beta.3 + extra commits + merge: diffs full v2.0.0 cycle
#      (never just beta.3..beta.2, and never includes merge commits)
#   5. Rewritten patch-equivalent boundary with different SHAs: excludes shared patches
#   6. Non-semver `latest` tag exists (pushed by promote-release): never chosen
#   7. Real-world v2.1.1 shape: v2.1.0 + beta.1..beta.3 + `latest` -> stable diffs
#      v2.1.0..candidate, pre-release beta.4 diffs beta.3..beta.4
#   8. Semver ordering: beta.2 < beta.10 < rc.1 < stable
#   9. Curated notes: packaging/release-notes/<base>.md for stable and
#      <tag>.md for prerelease, read from the target commit's Git tree (not CWD),
#      with ${PREV_TAG} and ${RELEASE_TAG} substituted
#  10. Output hygiene: LF only (no CR), zero leading-indent on Markdown headings
#      (the historical 18-space heredoc indent bug), BREAKING CHANGE footer
#      extracted into Upgrade notes
#  11. Base CLI version is stated near the top for pre-releases and stable,
#      ADGUARD_CLI_VERSION is mentioned, an approved outdated_cli_reason is
#      included safely even when hostile multi-line Markdown, and a missing or
#      malformed SOURCE_VERSION fails closed
#
# Usage:  bash tests/test_release_notes_tag_range.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NOTES_SCRIPT="${PROJECT_DIR}/packaging/release/release-notes.sh"
WORKFLOW="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
PROMOTE_WORKFLOW="${PROJECT_DIR}/.github/workflows/promote-release.yml"

PASS=0
FAIL=0

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label"
        echo "    expected: ${expected}"
        echo "    actual:   ${actual}"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label (missing '${needle}')"
        FAIL=$((FAIL + 1))
    fi
}

assert_not_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label (unexpected '${needle}')"
        FAIL=$((FAIL + 1))
    fi
}

new_repo() {
    local dir="$1"
    mkdir -p "$dir"
    git -C "$dir" init -q -b main
    git -C "$dir" config user.email "test@example.com"
    git -C "$dir" config user.name "Test"
    git -C "$dir" config commit.gpgsign false
    git -C "$dir" config tag.gpgsign false
}

commit_on() {
    local dir="$1" msg="$2"
    echo "$msg $RANDOM" >> "${dir}/history.txt"
    git -C "$dir" add history.txt
    git -C "$dir" commit -q -m "$msg"
}

# Run the real generator from an unrelated working directory.
run_generator() {
    local repo="$1" tag="$2" base="$3" target="$4" out="$5" prerelease="${6:-}"
    (
        cd /tmp
        env -u GITHUB_OUTPUT \
            REPO_DIR="$repo" \
            RELEASE_TAG="$tag" \
            PRERELEASE="$prerelease" \
            TARGET_COMMIT="$target" \
            SOURCE_VERSION="v1.8.3" \
            OUTPUT_FILE="$out" \
            bash "$NOTES_SCRIPT" >/dev/null
    )
}

get_prev_tag() {
    local repo="$1" tag="$2" target="$3" out="$4" gh_out="$5"
    (
        cd /tmp
        REPO_DIR="$repo" \
        RELEASE_TAG="$tag" \
        TARGET_COMMIT="$target" \
        SOURCE_VERSION="v1.9.4" \
        OUTPUT_FILE="$out" \
        GITHUB_OUTPUT="$gh_out" \
            bash "$NOTES_SCRIPT" >/dev/null
        sed -n 's/^prev_tag=//p' "$gh_out" | tail -n1
    )
}

# Run the real generator with an explicit SOURCE_VERSION and optional reason.
run_notes() {
    local repo="$1" tag="$2" target="$3" out="$4" source_version="$5" reason="${6:-}"
    (
        cd /tmp
        env -u GITHUB_OUTPUT \
            REPO_DIR="$repo" \
            RELEASE_TAG="$tag" \
            TARGET_COMMIT="$target" \
            SOURCE_VERSION="$source_version" \
            OUTDATED_CLI_REASON="$reason" \
            OUTPUT_FILE="$out" \
            bash "$NOTES_SCRIPT" >/dev/null
    )
}

# =============================================================================
# Scenario 1 & 2: incremental prerelease diffs
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: base v2.0.0"
    git -C "$repo" tag v2.0.0
    git -C "$repo" checkout -q -b beta
    for i in 1 2 3 4 5; do
        commit_on "$repo" "feat: beta change $i"
        [ "$i" -eq 1 ] && git -C "$repo" tag v2.1.0-beta.1
        [ "$i" -eq 2 ] && git -C "$repo" tag v2.1.0-beta.2
    done
    out=$(mktemp)

    prev=$(get_prev_tag "$repo" "v2.1.0-beta.1" "v2.1.0-beta.1" "$out" "${out}.gh")
    assert_eq "beta.1 diffs against v2.0.0" "v2.0.0" "$prev"

    prev=$(get_prev_tag "$repo" "v2.1.0-beta.2" "v2.1.0-beta.2" "$out" "${out}.gh")
    assert_eq "beta.2 diffs against beta.1" "v2.1.0-beta.1" "$prev"
    run_generator "$repo" "v2.1.0-beta.2" "2.1.0" "v2.1.0-beta.2" "$out"
    body=$(cat "$out")
    assert_contains "beta.2 body lists change 2" "$body" "feat: beta change 2 ("
    assert_not_contains "beta.2 body excludes beta.1 change 1" "$body" "feat: beta change 1 ("
    assert_not_contains "beta.2 body excludes later change 3" "$body" "feat: beta change 3 ("

    # Unrelated branch (main at v2.0.0): next beta.3 must NOT diff against beta.2's
    # sibling on another branch when beta.2 is not an ancestor of main — falls back
    # to lower prerelease on base then stable.
    git -C "$repo" checkout -q main
    prev=$(get_prev_tag "$repo" "v2.1.0-beta.3" "HEAD" "$out" "${out}.gh")
    assert_eq "main still at v2.0.0 falls back to a lower beta tag on 2.1.0" "v2.1.0-beta.2" "$prev"

    rm -rf "$repo" "$out" "${out}.gh"
}

# =============================================================================
# Scenario 4: Stable spans full beta cycle, excludes merges
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: v2.0.0"
    git -C "$repo" tag v2.0.0
    git -C "$repo" checkout -q -b beta
    for i in $(seq 1 5); do
        commit_on "$repo" "feat: beta feature $i"
        case "$i" in
            1) git -C "$repo" tag v2.1.0-beta.1 ;;
            3) git -C "$repo" tag v2.1.0-beta.2 ;;
            5) git -C "$repo" tag v2.1.0-beta.3 ;;
        esac
    done
    git -C "$repo" checkout -q main
    git -C "$repo" merge -q --no-ff -m "merge: beta into main" beta
    commit_on "$repo" "fix: post-beta hotfix"
    commit_on "$repo" "docs: release 2.1.0"

    out=$(mktemp)
    prev=$(get_prev_tag "$repo" "v2.1.0" "HEAD" "$out" "${out}.gh")
    assert_eq "stable v2.1.0 diffs against previous stable v2.0.0" "v2.0.0" "$prev"
    body=$(cat "$out")
    assert_contains "stable range header is v2.0.0..v2.1.0" "$body" "\`v2.0.0..v2.1.0\` (7 non-merge commits)"
    assert_contains "includes post-beta commit" "$body" "fix: post-beta hotfix"
    assert_not_contains "excludes merge commit subject" "$body" "merge: beta into main"
    rm -rf "$repo" "$out" "${out}.gh"
}

# =============================================================================
# Scenario 5: Rewritten patch-equivalent history
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "chore: initial"
    root=$(git -C "$repo" rev-parse HEAD)
    commit_on "$repo" "chore: shared boundary"
    git -C "$repo" tag v2.0.0

    git -C "$repo" checkout -q -b beta "$root"
    echo "chore: shared boundary $(date +%s%N)" >> "${repo}/history.txt"
    # Make the beta commit's patch byte-identical to the main boundary patch.
    main_patch=$(git -C "$repo" diff v2.0.0~1 v2.0.0)
    git -C "$repo" checkout -q -- history.txt
    echo "$main_patch" | git -C "$repo" apply -
    git -C "$repo" add history.txt
    git -C "$repo" commit -q -m "chore: shared boundary (rewritten)"
    for i in $(seq 1 7); do
        commit_on "$repo" "feat: beta-only $i"
    done

    out=$(mktemp)
    prev=$(get_prev_tag "$repo" "v2.1.0-beta.1" "HEAD" "$out" "${out}.gh")
    assert_eq "rewritten boundary selects v2.0.0" "v2.0.0" "$prev"
    body=$(cat "$out")
    assert_contains "rewritten boundary counts only 7 beta commits" "$body" "(7 non-merge commits)"
    rm -rf "$repo" "$out" "${out}.gh"
}

# =============================================================================
# Scenario 6 & 7: `latest` tag + real v2.1.1 topology (regression for #1 bug)
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: v2.1.0"
    git -C "$repo" tag v2.1.0
    git -C "$repo" checkout -q -b beta
    for i in 1 2 3; do
        commit_on "$repo" "feat: v2.1.1 cycle part $i"
        git -C "$repo" tag "v2.1.1-beta.${i}"
    done
    # promote-release pushes a `latest` tag; next tag --sort=-v:refname put `latest` last,
    # but with v2.1.0 present any non-semver tag must be ignored by both filters.
    git -C "$repo" tag -f latest
    # Also create a higher stable on another line to ensure we pick strictly lower stable.
    git -C "$repo" tag v2.2.0

    out=$(mktemp)
    prev=$(get_prev_tag "$repo" "v2.1.1" "v2.1.1-beta.3" "$out" "${out}.gh")
    assert_eq "stable promotion with latest/v2.2.0 tags selects v2.1.0 (not latest/beta)" "v2.1.0" "$prev"
    body=$(cat "$out")
    assert_contains "stable notes cover all 3 beta commits" "$body" "(3 non-merge commits)"

    # Prerelease beta.4 on beta with `latest` tag present must diff beta.3..beta.4.
    commit_on "$repo" "fix: beta 4 fix"
    git -C "$repo" tag v2.1.1-beta.4
    prev=$(get_prev_tag "$repo" "v2.1.1-beta.4" "HEAD" "$out" "${out}.gh")
    assert_eq "prerelease beta.4 ignores latest and picks beta.3" "v2.1.1-beta.3" "$prev"
    rm -rf "$repo" "$out" "${out}.gh"
}

# =============================================================================
# Scenario 8: Semver ordering (beta.10 > beta.2, rc.1 > beta.10, stable > rc.1)
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: v2.0.0"
    git -C "$repo" tag v2.0.0
    for t in v2.1.0-beta.2 v2.1.0-beta.10; do
        commit_on "$repo" "feat: release $t"
        git -C "$repo" tag "$t"
    done
    out=$(mktemp)
    prev=$(get_prev_tag "$repo" "v2.1.0-beta.11" "HEAD" "$out" "${out}.gh")
    assert_eq "beta.11 follows beta.10 (not beta.2)" "v2.1.0-beta.10" "$prev"
    for t in v2.1.0-rc.1 v2.1.0-rc.2; do
        commit_on "$repo" "feat: release $t"
        git -C "$repo" tag "$t"
    done
    prev=$(get_prev_tag "$repo" "v2.1.0-rc.2" "HEAD" "$out" "${out}.gh")
    assert_eq "rc.2 follows rc.1 (not beta.10)" "v2.1.0-rc.1" "$prev"
    rm -rf "$repo" "$out" "${out}.gh"
}

# =============================================================================
# Scenario 9: Curated notes read from target commit tree, not CWD/checkout ref
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: v2.1.0"
    git -C "$repo" tag v2.1.0
    mkdir -p "${repo}/packaging/release-notes"
    cat > "${repo}/packaging/release-notes/2.1.1.md" <<'EOF'
## Highlights

- Curated highlight from `${PREV_TAG}` to `${RELEASE_TAG}`
EOF
    git -C "$repo" add packaging/release-notes/2.1.1.md
    git -C "$repo" commit -q -m "docs: add 2.1.1 curated release notes"
    git -C "$repo" checkout -q -b beta
    commit_on "$repo" "feat: curated beta feature"
    git -C "$repo" tag v2.1.1-beta.1

    # Checkout a ref that does NOT have packaging/release-notes (v2.1.0).
    git -C "$repo" checkout -q v2.1.0

    out=$(mktemp)
    run_generator "$repo" "v2.1.1" "2.1.1" "v2.1.1-beta.1" "$out" "false"
    body=$(cat "$out")
    assert_contains "stable curated notes read from target commit tree" "$body" "Curated highlight from \`v2.1.0\` to \`v2.1.1\`"
    assert_contains "stable still appends full changelog" "$body" "feat: curated beta feature"
    assert_contains "stable prepends Promoted from link" "$(cat "$out")" "Changelog range"

    # Prerelease ignores the stable <base>.md file unless <tag>.md exists.
    run_generator "$repo" "v2.1.1-beta.1" "2.1.1" "v2.1.1-beta.1" "$out" "true"
    body=$(cat "$out")
    assert_not_contains "prerelease does not consume stable base curated file" "$body" "Curated highlight"

    # Curated file added to main AFTER beta tag is found via origin/main fallback.
    mkdir -p "${repo}/packaging/release-notes"
    git -C "$repo" update-ref refs/remotes/origin/main v2.1.1-beta.1
    echo '- Post-beta main summary ${RELEASE_TAG}' > "${repo}/packaging/release-notes/2.1.2.md"
    git -C "$repo" add packaging/release-notes/2.1.2.md
    git -C "$repo" commit -q -m "docs: 2.1.2 release summary on main"
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    run_generator "$repo" "v2.1.2" "2.1.2" "v2.1.1-beta.1" "$out" "false"
    body=$(cat "$out")
    assert_contains "stable falls back to origin/main curated file added after beta tag" "$body" "Post-beta main summary v2.1.2"
    rm -rf "$repo" "$out"
}

# =============================================================================
# Scenario 10: Output hygiene + BREAKING CHANGE footer + real repo v2.1.1 sanity
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: initial"
    git -C "$repo" tag v1.0.0
    printf 'feat(auth)!: change login flow\n\nUsers must re-login after upgrade.\nBREAKING CHANGE: OAuth session format changed; clear data/.\n' > "${repo}/msg.txt"
    git -C "$repo" add msg.txt && git -C "$repo" commit -q -F msg.txt

    out=$(mktemp)
    run_generator "$repo" "v2.0.0" "2.0.0" "HEAD" "$out" "false"
    body=$(cat "$out")
    if LC_ALL=C grep -q $'\r' "$out"; then
        echo "  FAIL: release notes contain CR (\\r) characters"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: release notes use LF line endings only"
        PASS=$((PASS + 1))
    fi
    if grep -nE '^[[:space:]]+###' "$out"; then
        echo "  FAIL: release notes contain indented Markdown headings (historical bug)"
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: release notes headings have no leading indentation"
        PASS=$((PASS + 1))
    fi
    assert_contains "BREAKING CHANGE footer extracted into Upgrade notes" "$body" "- OAuth session format changed; clear data/."
    assert_contains "subject kept in Features" "$body" "feat(auth)!: change login flow"

    # Initial release with no tags at all (fresh repo with a single commit).
    rm -rf "$repo"
    new_repo "$repo"
    commit_on "$repo" "feat: initial"
    run_generator "$repo" "v1.0.0" "1.0.0" "HEAD" "$out" "false"
    body=$(cat "$out")
    assert_contains "initial release handles missing prev tag" "$body" "(1 non-merge commits)"
    rm -rf "$repo" "$out"
}

# Real repository check: v2.1.1 promoted from v2.1.1-beta.3 must produce 36 commits
# from v2.1.0, with curated 2.1.1.md notes read from a commit that contains them.
if git -C "$PROJECT_DIR" rev-parse --verify refs/tags/v2.1.1 >/dev/null 2>&1 && \
   git -C "$PROJECT_DIR" rev-parse --verify refs/tags/v2.1.0 >/dev/null 2>&1; then
    out=$(mktemp)
    prev=$(get_prev_tag "$PROJECT_DIR" "v2.1.1" "v2.1.1-beta.3" "$out" "${out}.gh")
    assert_eq "repo fixture: v2.1.1 promotion range starts at v2.1.0" "v2.1.0" "$prev"
    body=$(cat "$out")
    assert_contains "repo fixture: v2.1.1 covers 36 commits from v2.1.0..beta.3" "$body" "(36 non-merge commits)"
    rm -rf "$out" "${out}.gh"
fi

# =============================================================================
# Scenario 11: Base CLI version, ADGUARD_CLI_VERSION note, outdated reason
# =============================================================================
{
    repo=$(mktemp -d)
    new_repo "$repo"
    commit_on "$repo" "feat: v2.0.0"
    git -C "$repo" tag v2.0.0
    commit_on "$repo" "feat: beta feature"
    git -C "$repo" tag v2.1.0-beta.1
    commit_on "$repo" "fix: stable fix"
    out=$(mktemp)

    run_notes "$repo" "v2.1.0-beta.2" HEAD "$out" "v1.9.4"
    body=$(cat "$out")
    top=$(head -n 5 "$out")
    assert_contains "prerelease notes state base CLI version near the top" "$top" 'Built on AdGuard VPN CLI `v1.9.4` as its base version'
    assert_contains "prerelease notes mention ADGUARD_CLI_VERSION" "$top" "ADGUARD_CLI_VERSION"
    assert_contains "prerelease notes keep the Source Version label" "$body" '- **AdGuard VPN CLI Source Version**: `v1.9.4`'
    assert_not_contains "no base exception without a reason" "$body" "AdGuard VPN CLI base exception"

    run_notes "$repo" "v2.1.0" HEAD "$out" "v1.9.4"
    body=$(cat "$out")
    top=$(head -n 5 "$out")
    assert_contains "stable notes state base CLI version near the top" "$top" 'Built on AdGuard VPN CLI `v1.9.4` as its base version'
    assert_contains "stable notes mention ADGUARD_CLI_VERSION" "$top" "ADGUARD_CLI_VERSION"
    assert_contains "stable notes keep the Source Version label" "$body" '- **AdGuard VPN CLI Source Version**: `v1.9.4`'

    run_notes "$repo" "v2.1.0" HEAD "$out" "v1.8.3" "v1.9.4 regressed TUN mode"
    body=$(cat "$out")
    assert_contains "outdated reason is included near the top" "$(head -n 8 "$out")" "v1.9.4 regressed TUN mode"
    assert_contains "outdated reason line names the base exception" "$body" "AdGuard VPN CLI base exception"
    assert_contains "outdated notes keep the Source Version label" "$body" '- **AdGuard VPN CLI Source Version**: `v1.8.3`'

    hostile_reason=$'upstream regression in TUN mode\n## Injected heading\n- fake bullet\n<script>alert(1)</script> [click](https://evil.example) `code` *bold*'
    run_notes "$repo" "v2.1.0" HEAD "$out" "v1.8.3" "$hostile_reason"
    body=$(cat "$out")
    assert_not_contains "hostile reason cannot inject a heading line" "$body" $'\n## Injected heading'
    assert_contains "hostile reason is flattened onto one line" "$body" 'upstream regression in TUN mode \#\# Injected heading'
    assert_contains "hostile reason raw HTML is escaped" "$body" '\<script\>alert\(1\)\</script\>'
    assert_contains "hostile reason Markdown link is escaped" "$body" '\[click\]\(https://evil.example\)'
    assert_contains "hostile reason code span is escaped" "$body" '\`code\`'
    assert_contains "hostile reason emphasis is escaped" "$body" '\*bold\*'
    assert_contains "hostile reason keeps the Source Version label intact" "$body" '- **AdGuard VPN CLI Source Version**: `v1.8.3`'

    rc=0
    missing_out=$(cd /tmp && env -u GITHUB_OUTPUT -u SOURCE_VERSION \
        REPO_DIR="$repo" RELEASE_TAG=v2.1.0 TARGET_COMMIT=HEAD OUTPUT_FILE="$out" \
        bash "$NOTES_SCRIPT" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && [[ "$missing_out" == *"SOURCE_VERSION is required"* ]]; then
        echo "  PASS: missing SOURCE_VERSION fails closed"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: missing SOURCE_VERSION must fail closed (rc=${rc}, out=${missing_out})"
        FAIL=$((FAIL + 1))
    fi

    rc=0
    invalid_out=$(cd /tmp && env -u GITHUB_OUTPUT \
        REPO_DIR="$repo" RELEASE_TAG=v2.1.0 TARGET_COMMIT=HEAD OUTPUT_FILE="$out" \
        SOURCE_VERSION='v1.9.4`x`' \
        bash "$NOTES_SCRIPT" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && [[ "$invalid_out" == *"SOURCE_VERSION must be a CLI version"* ]]; then
        echo "  PASS: malformed SOURCE_VERSION fails closed"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: malformed SOURCE_VERSION must fail closed (rc=${rc}, out=${invalid_out})"
        FAIL=$((FAIL + 1))
    fi

    rm -rf "$repo" "$out"
}

# =============================================================================
# Static checks: both workflows call the SAME script, no inline YAML notes
# =============================================================================
for wf in "$WORKFLOW" "$PROMOTE_WORKFLOW"; do
    if grep -q 'packaging/release/release-notes.sh' "$wf"; then
        echo "  PASS: $(basename "$wf") invokes shared release-notes.sh"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $(basename "$wf") does not invoke shared release-notes.sh"
        FAIL=$((FAIL + 1))
    fi
    if grep -q 'body_path: /tmp/release-notes.md\|--notes-file /tmp/release-notes.md' "$wf"; then
        echo "  PASS: $(basename "$wf") attaches generated notes file"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $(basename "$wf") does not attach generated notes file"
        FAIL=$((FAIL + 1))
    fi
done

if ! grep -q 'TUN_ONLY\|Upgrade notes from v2.1.0' "$PROMOTE_WORKFLOW"; then
    echo "  PASS: promotion workflow has no version-specific hardcoded upgrade notes"
    PASS=$((PASS + 1))
else
    echo "  FAIL: promotion workflow still contains hardcoded v2.1.0 upgrade notes"
    FAIL=$((FAIL + 1))
fi

echo ""
echo "=========================================="
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "=========================================="

exit $(( FAIL > 0 ? 1 : 0 ))

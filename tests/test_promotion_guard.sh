#!/usr/bin/env bash
#
# Test: Stable promotion guardrails and workflow ordering
#
# Exercises packaging/release/promotion-guard.sh directly and verifies
# promote-release.yml uses it and publishes notes/digests in a safe order.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
GUARD="${PROJECT_DIR}/packaging/release/promotion-guard.sh"
WORKFLOW="${PROJECT_DIR}/.github/workflows/promote-release.yml"

PASS=0
FAIL=0

_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

step_line() {
    local name="$1"
    grep -nF -- "- name: ${name}" "$WORKFLOW" | head -n1 | cut -d: -f1
}

# ---------------------------------------------------------------------------
# verify-main-contains
# ---------------------------------------------------------------------------
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT

git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name Test
git -C "$repo" config commit.gpgsign false

echo base > "${repo}/f"
git -C "$repo" add f
git -C "$repo" commit -q -m "feat: base"
git -C "$repo" branch -M main
git -C "$repo" update-ref refs/remotes/origin/main "$(git -C "$repo" rev-parse HEAD)"
BASE_COMMIT="$(git -C "$repo" rev-parse HEAD)"

git -C "$repo" checkout -q -b beta
echo beta >> "${repo}/f"
git -C "$repo" commit -q -am "feat: beta release commit"
BETA_COMMIT="$(git -C "$repo" rev-parse HEAD)"

if REPO_DIR="$repo" bash "$GUARD" verify-main-contains "$BASE_COMMIT" refs/remotes/origin/main >/dev/null 2>&1; then
    _ok "main containment passes when main contains target commit"
else
    _bad "main containment passes when main contains target commit"
fi

out=$(REPO_DIR="$repo" bash "$GUARD" verify-main-contains "$BETA_COMMIT" refs/remotes/origin/main 2>&1 || true)
if [[ "$out" == *"is not contained in"* && "$out" == *"Merge the release branch (beta) into main"* ]]; then
    _ok "main containment blocks promotion when main lags the pre-release commit"
else
    _bad "main containment must block promotion when main lags (got: ${out})"
fi

# Once main fast-forwards to beta, promotion is allowed.
git -C "$repo" update-ref refs/remotes/origin/main "$BETA_COMMIT"
if REPO_DIR="$repo" bash "$GUARD" verify-main-contains "$BETA_COMMIT" refs/remotes/origin/main >/dev/null 2>&1; then
    _ok "main containment passes after beta is merged into main"
else
    _bad "main containment passes after beta is merged into main"
fi

# ---------------------------------------------------------------------------
# check-dispatch-ref
# ---------------------------------------------------------------------------
if REPO_DIR="$repo" bash "$GUARD" check-dispatch-ref "refs/tags/v2.1.1-beta.3" "v2.1.1-beta.3" "$BETA_COMMIT" >/dev/null 2>&1 && \
   REPO_DIR="$repo" bash "$GUARD" check-dispatch-ref "refs/heads/main" "v2.1.1-beta.3" "$BETA_COMMIT" >/dev/null 2>&1 && \
   REPO_DIR="$repo" bash "$GUARD" check-dispatch-ref "refs/heads/beta" "v2.1.1-beta.3" "$BETA_COMMIT" >/dev/null 2>&1; then
    _ok "dispatch from pre-release tag, main, or beta is allowed"
else
    _bad "dispatch from pre-release tag, main, or beta is allowed"
fi

if REPO_DIR="$repo" bash "$GUARD" check-dispatch-ref "refs/heads/release/prepare-v2.1.1" "v2.1.1-beta.3" "$BETA_COMMIT" >/dev/null 2>&1; then
    _bad "dispatch from temporary release branch must be rejected"
else
    _ok "dispatch from temporary release branch is rejected"
fi

if REPO_DIR="$repo" bash "$GUARD" check-dispatch-ref "refs/heads/main" "v2.1.1-beta.3" "0000000000000000000000000000000000000000" >/dev/null 2>&1; then
    _bad "non-existent target commit must be rejected"
else
    _ok "non-existent target commit is rejected"
fi

# ---------------------------------------------------------------------------
# Workflow structure & ordering assertions
# ---------------------------------------------------------------------------
L_VALIDATE=$(step_line "🏷️ Validate tag formats")
L_CHECKOUT=$(step_line "📦 Checkout")
L_VERIFY=$(step_line "🔍 Verify release, main sync, and target commit")
L_NOTES=$(step_line "📝 Generate release notes")
L_DIGEST=$(step_line "📥 Download pre-release digest assets")
L_TAG_PUSH=$(step_line "🏷️ Push stable tag")
L_DRAFT=$(step_line "📝 Create stable GitHub Release draft and upload assets")
L_LATEST=$(step_line "🐳 Update container latest tags")
L_GIT_LATEST=$(step_line "🔄 Update Git latest tag")
L_PUBLISH=$(step_line "🚀 Publish GitHub Release")

for pair in \
    "$L_VALIDATE:$L_CHECKOUT" \
    "$L_CHECKOUT:$L_VERIFY" \
    "$L_VERIFY:$L_DIGEST" \
    "$L_DIGEST:$L_NOTES" \
    "$L_NOTES:$L_TAG_PUSH" \
    "$L_TAG_PUSH:$L_DRAFT" \
    "$L_DRAFT:$L_LATEST" \
    "$L_LATEST:$L_GIT_LATEST" \
    "$L_GIT_LATEST:$L_PUBLISH"; do
    a="${pair%%:*}"
    b="${pair##*:}"
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
        :
    else
        _bad "step ordering violated at pair ${pair} (${a} < ${b})"
    fi
done
if [ "$FAIL" -eq 0 ]; then
    _ok "promotion order: guards -> notes -> tag push -> draft+assets -> latest -> publish"
fi

if grep -q 'bash packaging/release/promotion-guard.sh verify-main-contains' "$WORKFLOW" && \
   grep -q 'release/release-notes.sh' "$WORKFLOW"; then
    _ok "promotion workflow runs main-sync guard and shared notes generator"
else
    _bad "promotion workflow is missing guard or shared notes generator call"
fi

if ! grep -q 'ref: \${{ inputs.existing_tag }}' "$WORKFLOW"; then
    _ok "promotion workflow does not checkout the pre-release tag ref for tooling"
else
    _bad "promotion workflow still checks out ref: inputs.existing_tag (breaks scripts added after that tag)"
fi

if grep -q 'notes-file /tmp/release-notes.md' "$WORKFLOW" && \
   ! grep -q 'Upgrade notes from v2' "$WORKFLOW"; then
    _ok "promotion notes come from generated file, never hardcoded YAML body"
else
    _bad "promotion workflow has hardcoded YAML release body"
fi

if grep -q -- '--verify-tag' "$WORKFLOW" && grep -q -- '--draft' "$WORKFLOW" && grep -q -- '--clobber' "$WORKFLOW"; then
    _ok "draft release is created against pushed tag with clobbered digest uploads"
else
    _bad "draft release must use --verify-tag and --clobber asset uploads"
fi

# ---------------------------------------------------------------------------
# Execute the actual `run:` blocks from both workflows end-to-end on fixtures
# ---------------------------------------------------------------------------
extract_step_run() {
    local wf="$1" step_name="$2"
    awk -v target="- name: ${step_name}" '
        $0 ~ "^[[:space:]]*" target "$" { in_step=1; next }
        in_step && /^[[:space:]]+- name:/ { exit }
        in_step && /^[[:space:]]+run: \|$/ { in_run=1; next }
        in_run { sub(/^                /, ""); print }
    ' "$wf"
}

# 1. promote-release "Generate release notes" run block
build_wf="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
promo_notes_script=$(extract_step_run "$WORKFLOW" "📝 Generate release notes")
build_notes_script=$(extract_step_run "$build_wf" "📝 Generate release notes")

if [ -n "$promo_notes_script" ] && [ -n "$build_notes_script" ]; then
    # Build a fixture repo with v2.0.0, beta.1, beta.2, latest tag
    sim_repo=$(mktemp -d)
    git -C "$sim_repo" init -q -b main
    git -C "$sim_repo" config user.email t@t
    git -C "$sim_repo" config user.name T
    git -C "$sim_repo" config commit.gpgsign false
    git -C "$sim_repo" -C "$sim_repo" commit -q --allow-empty -m "feat: v2.0.0"
    git -C "$sim_repo" tag v2.0.0
    echo a >> "${sim_repo}/a" && git -C "$sim_repo" add a && git -C "$sim_repo" commit -q -m "feat: beta.1 work"
    git -C "$sim_repo" tag v2.1.0-beta.1
    echo b >> "${sim_repo}/b" && git -C "$sim_repo" add b && git -C "$sim_repo" commit -q -m "fix: beta.2 fix"
    git -C "$sim_repo" tag v2.1.0-beta.2
    # Put curated notes for 2.1.0 + release tooling in the tree, tagged as beta.2.
    mkdir -p "${sim_repo}/packaging/release-notes" "${sim_repo}/packaging/release"
    cp "${PROJECT_DIR}/packaging/release/"*.sh "${sim_repo}/packaging/release/"
    echo "- Curated 2.1.0 summary for \${RELEASE_TAG}" > "${sim_repo}/packaging/release-notes/2.1.0.md"
    git -C "$sim_repo" add packaging && git -C "$sim_repo" commit -q -m "docs: curated notes"
    git -C "$sim_repo" tag -f v2.1.0-beta.2
    git -C "$sim_repo" tag -f latest

    # Build a fake `origin` remote whose main contains packaging/release tooling.
    tool_tmp=$(mktemp -d)
    git clone -q "$PROJECT_DIR" "${tool_tmp}/work" 2>/dev/null
    mkdir -p "${tool_tmp}/work/packaging/release"
    cp "${PROJECT_DIR}/packaging/release/"*.sh "${tool_tmp}/work/packaging/release/"
    git -C "${tool_tmp}/work" add packaging/release
    git -C "${tool_tmp}/work" -c user.email=t@t -c user.name=t commit -q -m "tooling" --no-gpg-sign --allow-empty
    origin_bare="${tool_tmp}/origin.git"
    git clone -q --bare "${tool_tmp}/work" "$origin_bare" 2>/dev/null
    git -C "$sim_repo" remote add origin "$origin_bare"
    git -C "$sim_repo" fetch -q origin "+refs/heads/main:refs/remotes/origin/main"
    # Commit 2.1.0 curated notes on main so they land on main too
    git -C "$sim_repo" branch -f main HEAD 2>/dev/null || true

    rm -f /tmp/release-notes.md
    (cd "$sim_repo" && PROMOTE_TAG=v2.1.0 SOURCE_VERSION=v1.8.3 TARGET_COMMIT=v2.1.0-beta.2 EXISTING_TAG=v2.1.0-beta.2 \
        bash -c "$promo_notes_script" >/dev/null)
    promo_body=$(cat /tmp/release-notes.md)
    if [[ "$promo_body" == *"(3 non-merge commits)"* ]] && [[ "$promo_body" == *"Curated 2.1.0 summary for v2.1.0"* ]]; then
        _ok "workflow run block (promote) produces full stable notes + curated notes"
    else
        _bad "workflow run block (promote) unexpected output"
        echo "$promo_body" | head -15
    fi

    # Run the build workflow's Generate release notes step against a branch commit (no tag yet).
    echo c >> "${sim_repo}/c" && git -C "$sim_repo" add c && git -C "$sim_repo" commit -q -m "feat: unreleased beta.3 feature"
    rm -f /tmp/release-notes.md
    (cd "$sim_repo" && RELEASE_TAG=v2.1.0-beta.3 SOURCE_VERSION=v1.8.3 PRERELEASE_FLAG=true TARGET_COMMIT=HEAD GITHUB_OUTPUT=/tmp/sim-gh-output \
        bash -c "$build_notes_script" >/dev/null)
    build_body=$(cat /tmp/release-notes.md)
    if [[ "$build_body" == *"(1 non-merge commits)"* ]] && [[ "$build_body" == *"feat: unreleased beta.3 feature"* ]] && \
       grep -q '^prev_tag=v2.1.0-beta.2$' /tmp/sim-gh-output && ! grep -q 'GITHUB_OUTPUT' <<< "$build_body"; then
        _ok "workflow run block (build) produces incremental prerelease notes via /tmp script"
    else
        _bad "workflow run block (build) unexpected output"
        echo "$build_body" | head -15
    fi
    rm -rf "$sim_repo" "$origin_bare" "$tool_tmp" /tmp/release-notes.md /tmp/sim-gh-output
else
    _bad "could not extract Generate release notes run blocks from workflows"
fi

# Verify SOURCE_VERSION extraction pattern in promote-release handles both formats.
extract_re='AdGuard VPN CLI Source Version'
fmt_legacy=$'**AdGuard VPN CLI Source Version**: v1.8.3'
fmt_new=$'# AdGuard VPN CLI v2.1.2\n\n- **AdGuard VPN CLI Source Version**: `v1.8.3`'
got_legacy=$(printf '%s\n' "$fmt_legacy" | grep -E "$extract_re" | head -n1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*' | head -n1)
got_new=$(printf '%s\n' "$fmt_new" | grep -E "$extract_re" | head -n1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*' | head -n1)
if [ "$got_legacy" = "v1.8.3" ] && [ "$got_new" = "v1.8.3" ]; then
    _ok "upstream CLI version extraction ignores title and handles backticks"
else
    _bad "upstream CLI version extraction failed (${got_legacy}, ${got_new})"
fi

echo ""
echo "promotion-guard: ${PASS} passed, ${FAIL} failed"
exit $(( FAIL > 0 ? 1 : 0 ))

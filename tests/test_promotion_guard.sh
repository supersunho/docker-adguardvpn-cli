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

extract_step_run() {
    local wf="$1" step_name="$2"
    awk -v target="- name: ${step_name}" '
        $0 ~ "^[[:space:]]*" target "$" { in_step=1; next }
        in_step && /^[[:space:]]+- name:/ { exit }
        in_step && /^[[:space:]]+run: \|$/ { in_run=1; next }
        in_run { sub(/^                /, ""); print }
    ' "$wf"
}

# ---------------------------------------------------------------------------
# verify-main-contains
# ---------------------------------------------------------------------------
repo=$(mktemp -d)
promo_tmp=$(mktemp -d)
trap 'rm -rf "$repo" "$promo_tmp"' EXIT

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
L_SETUP=$(step_line "🛠️ Set up registry tooling")
L_LOGIN_GHCR=$(step_line "🔑 Login to GHCR")
L_LOGIN_DOCKERHUB=$(step_line "🔑 Login to Docker Hub")
L_RESOLVE_DIGEST=$(step_line "📌 Resolve candidate image digest")
L_CLI_CHECK=$(step_line "🛡️ Check AdGuard VPN CLI base version")
L_PREPARE_TAG=$(step_line "🏷️ Prepare stable tag")
L_DIGEST=$(step_line "📥 Download pre-release digest assets")
L_NOTES=$(step_line "📝 Generate release notes")
L_VERIFY_NOTES=$(step_line "🔎 Verify generated release notes")
L_PROMOTE_IMAGES=$(step_line "🐳 Promote multi-arch container images")
L_TAG_PUSH=$(step_line "🏷️ Push stable tag")
L_DRAFT=$(step_line "📝 Create stable GitHub Release draft and upload assets")
L_LATEST=$(step_line "🐳 Update container latest tags")
L_GIT_LATEST=$(step_line "🔄 Update Git latest tag")
L_PUBLISH=$(step_line "🚀 Publish GitHub Release")

order_ok=1
for pair in \
    "$L_VALIDATE:$L_CHECKOUT" \
    "$L_CHECKOUT:$L_VERIFY" \
    "$L_VERIFY:$L_SETUP" \
    "$L_SETUP:$L_LOGIN_GHCR" \
    "$L_LOGIN_GHCR:$L_LOGIN_DOCKERHUB" \
    "$L_LOGIN_DOCKERHUB:$L_RESOLVE_DIGEST" \
    "$L_RESOLVE_DIGEST:$L_CLI_CHECK" \
    "$L_CLI_CHECK:$L_PREPARE_TAG" \
    "$L_PREPARE_TAG:$L_DIGEST" \
    "$L_DIGEST:$L_NOTES" \
    "$L_NOTES:$L_VERIFY_NOTES" \
    "$L_VERIFY_NOTES:$L_PROMOTE_IMAGES" \
    "$L_PROMOTE_IMAGES:$L_TAG_PUSH" \
    "$L_TAG_PUSH:$L_DRAFT" \
    "$L_DRAFT:$L_LATEST" \
    "$L_LATEST:$L_GIT_LATEST" \
    "$L_GIT_LATEST:$L_PUBLISH"; do
    a="${pair%%:*}"
    b="${pair##*:}"
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
        :
    else
        order_ok=0
        _bad "step ordering violated at pair ${pair} (${a} < ${b})"
    fi
done
if [ "$order_ok" -eq 1 ]; then
    _ok "promotion order: guards -> logins -> resolve digest -> CLI labels+base check -> notes+verify -> tag push -> draft+assets -> latest -> publish"
fi

if grep -q 'bash packaging/release/promotion-guard.sh verify-main-contains' "$WORKFLOW" && \
   grep -q 'release/release-notes.sh' "$WORKFLOW" && \
   grep -q 'packaging/release/check-cli-version.sh' "$WORKFLOW" && \
   grep -q 'packaging/release/release-notes-version.sh' "$WORKFLOW" && \
   grep -q 'packaging/release/verify-release-notes.sh' "$WORKFLOW"; then
    _ok "promotion workflow runs main-sync guard, CLI base check, shared notes generator/parser and notes verifier"
else
    _bad "promotion workflow is missing guard, CLI base check, notes generator/parser or notes verifier call"
fi

if grep -q '^            outdated_cli_reason:' "$WORKFLOW" && \
   grep -A4 '^            outdated_cli_reason:' "$WORKFLOW" | grep -q 'default: ""' && \
   grep -qF "OUTDATED_CLI_REASON: \${{ inputs.outdated_cli_reason || '' }}" "$WORKFLOW"; then
    _ok "promotion exposes optional outdated_cli_reason input through env"
else
    _bad "promotion must expose optional outdated_cli_reason input through env"
fi

extract_run_blocks() {
    awk '
        /^[[:space:]]*run: \|/ {
            match($0, /[^ ]/)
            indent = RSTART - 1
            in_run = 1
            next
        }
        in_run {
            if ($0 ~ /^[[:space:]]*$/) { print; next }
            match($0, /[^ ]/)
            if (RSTART - 1 <= indent) { in_run = 0; next }
            print
        }
    ' "$1"
}

if extract_run_blocks "$WORKFLOW" | grep -q 'inputs\.outdated_cli_reason'; then
    _bad "promotion interpolates outdated_cli_reason into a run script"
else
    _ok "promotion passes outdated_cli_reason through env only"
fi

promote_check_script=$(extract_step_run "$WORKFLOW" "🛡️ Check AdGuard VPN CLI base version")
if [ -n "$promote_check_script" ] && \
   ! grep -Eq 'git tag|git push|imagetools create|gh release (create|edit|upload|delete)' <<<"$promote_check_script"; then
    _ok "promotion CLI base check step has no tag, image or release mutation commands"
else
    _bad "promotion CLI base check step must exist and perform no mutations"
fi

mutation_ok=1
for marker in 'tag -a "$PROMOTE_TAG"' \
              'docker buildx imagetools create --tag "$target_ref"' \
              'git push origin "refs/tags/${PROMOTE_TAG}"' \
              'gh release edit "$PROMOTE_TAG"' \
              'gh release create "$PROMOTE_TAG"' \
              'git push origin -f refs/tags/latest'; do
    line=$(grep -nF -- "$marker" "$WORKFLOW" | head -n1 | cut -d: -f1)
    if [ -z "$line" ] || [ -z "$L_CLI_CHECK" ] || [ "$line" -le "$L_CLI_CHECK" ]; then
        mutation_ok=0
        _bad "mutation '${marker}' is not after the CLI base check"
    fi
done
if [ "$mutation_ok" -eq 1 ]; then
    _ok "promotion CLI base check runs before every tag, image and release change"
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

# Verify the shared release-notes parser used by promotion handles all formats
# and ignores decoy text outside the anchored metadata line.
PARSER="${PROJECT_DIR}/packaging/release/release-notes-version.sh"
fmt_legacy=$'**AdGuard VPN CLI Source Version**: v1.8.3'
fmt_new=$'# AdGuard VPN CLI v2.1.2\n\n- **AdGuard VPN CLI Source Version**: `v1.8.3`'
fmt_intro=$'# AdGuard VPN CLI v2.1.2\n\nBuilt on AdGuard VPN CLI `v1.9.4` as its base version.\n\n- **AdGuard VPN CLI Source Version**: `v1.9.4`'
fmt_decoy=$'# AdGuard VPN CLI v2.1.2\n\n- fix docs: AdGuard VPN CLI Source Version v9.9.9\n- **AdGuard VPN CLI Source Version**: `v1.9.4`'
got_legacy=$(printf '%s\n' "$fmt_legacy" | bash "$PARSER" 2>/dev/null || true)
got_new=$(printf '%s\n' "$fmt_new" | bash "$PARSER" 2>/dev/null || true)
got_intro=$(printf '%s\n' "$fmt_intro" | bash "$PARSER" 2>/dev/null || true)
got_decoy=$(printf '%s\n' "$fmt_decoy" | bash "$PARSER" 2>/dev/null || true)
if [ "$got_legacy" = "v1.8.3" ] && [ "$got_new" = "v1.8.3" ] && \
   [ "$got_intro" = "v1.9.4" ] && [ "$got_decoy" = "v1.9.4" ]; then
    _ok "shared release-notes parser ignores title/intro/decoys and handles backticks"
else
    _bad "shared release-notes parser failed (${got_legacy}, ${got_new}, ${got_intro}, ${got_decoy})"
fi

# ---------------------------------------------------------------------------
# Execute the promotion CLI base check run block with mocked gh/docker/API
# ---------------------------------------------------------------------------
sim_root="${promo_tmp}/root"
fake_bin="${promo_tmp}/bin"
platform_dir="${promo_tmp}/platforms"
tag_fixture_dir="${promo_tmp}/tags"
mkdir -p "${sim_root}/packaging/release" "$fake_bin" "$platform_dir" "$tag_fixture_dir"
cp "${PROJECT_DIR}/packaging/release/check-cli-version.sh" "${sim_root}/packaging/release/"
cp "${PROJECT_DIR}/packaging/release/release-notes-version.sh" "${sim_root}/packaging/release/"

cat > "${fake_bin}/gh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "release" ] && [ "${2:-}" = "view" ]; then
    cat "$FAKE_NOTES_FILE"
    exit 0
fi
echo "unexpected gh invocation: $*" >&2
exit 1
EOF
cat > "${fake_bin}/docker" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_DOCKER_FAIL:-0}" = "1" ]; then
    echo "docker: simulated registry failure" >&2
    exit 1
fi
if [ "${1:-}" = "buildx" ] && [ "${2:-}" = "imagetools" ] && [ "${3:-}" = "inspect" ]; then
    ref="$4"
    fmt="$6"
    if [[ "$ref" != *"@sha256:"* ]]; then
        echo "gate must inspect an immutable digest, got: $ref" >&2
        exit 1
    fi
    case "$fmt" in
        *'"linux/amd64"'*) platform=amd64 ;;
        *'"linux/arm64"'*) platform=arm64 ;;
        *'"linux/arm/v7"'*) platform=armv7 ;;
        *) echo "unexpected inspect format: $fmt" >&2; exit 1 ;;
    esac
    file="${FAKE_PLATFORM_DIR}/${platform}.json"
    if [ ! -f "$file" ]; then
        echo "no fixture for ${platform}" >&2
        exit 1
    fi
    cat "$file"
    exit 0
fi
echo "unexpected docker invocation: $*" >&2
exit 1
EOF
chmod +x "${fake_bin}/gh" "${fake_bin}/docker"

DIGEST_A="sha256:$(printf 'a%.0s' {1..64})"
upstream_file=$(mktemp "${promo_tmp}/upstream.XXXXXX")
jq -n '{tag_name: "v1.9.4", prerelease: false, draft: false}' > "$upstream_file"
jq -n '{tag_name: "v1.8.3", prerelease: false, draft: false}' > "${tag_fixture_dir}/v1.8.3.json"

notes_legacy="${promo_tmp}/notes-legacy.md"
cat > "$notes_legacy" <<'EOF'
# 🚀 AdGuard VPN CLI Release 2.1.1-beta.3

**Build Date**: 2026-12-15 05:14:14 UTC
**AdGuard VPN CLI Source Version**: v1.8.3
**Build/Release Version**: 2.1.1-beta.3
**Pre-release**: true
EOF

notes_new="${promo_tmp}/notes-new.md"
cat > "$notes_new" <<'EOF'
# AdGuard VPN CLI v2.1.2

Built on AdGuard VPN CLI `v1.9.4` as its base version. To select another AdGuard VPN CLI version, set `ADGUARD_CLI_VERSION`.

- **AdGuard VPN CLI Source Version**: `v1.9.4`
EOF

notes_missing="${promo_tmp}/notes-missing.md"
cat > "$notes_missing" <<'EOF'
# AdGuard VPN CLI v2.1.2-beta.1

No source version label in this body.
EOF

notes_prerelease="${promo_tmp}/notes-prerelease.md"
printf -- '- **AdGuard VPN CLI Source Version**: `v1.9.5-nightly.1`\n' > "$notes_prerelease"

label_json() {
    local version="$1"
    if [ "$version" = "NOLABEL" ]; then
        printf '%s\n' '{"org.opencontainers.image.version":"24.04"}'
    else
        jq -n --arg v "$version" \
            '{"org.opencontainers.image.version":"24.04", "org.supersunho.adguardvpn-cli.base-version":$v}'
    fi
}

set_platforms() {
    local dir="$1" amd64="$2" arm64="$3" armv7="$4" platform value
    rm -rf "$dir"
    mkdir -p "$dir"
    for platform in amd64 arm64 armv7; do
        case "$platform" in
            amd64) value="$amd64" ;;
            arm64) value="$arm64" ;;
            armv7) value="$armv7" ;;
        esac
        if [ "$value" = "MISSING" ]; then
            continue
        fi
        label_json "$value" > "${dir}/${platform}.json"
    done
}

set_platforms "${platform_dir}/match" v1.9.4 v1.9.4 v1.9.4
set_platforms "${platform_dir}/normalized" v1.9.4 1.9.4 v1.9.4-release
set_platforms "${platform_dir}/mixed" v1.9.4 v1.8.3 v1.9.4
set_platforms "${platform_dir}/missing-key" v1.9.4 v1.9.4 NOLABEL
set_platforms "${platform_dir}/missing-file" v1.9.4 v1.9.4 MISSING
set_platforms "${platform_dir}/old-nolabel" NOLABEL NOLABEL NOLABEL
set_platforms "${platform_dir}/old-base" v1.8.3 v1.8.3 v1.8.3
set_platforms "${platform_dir}/prerelease" v1.9.5-nightly.1 v1.9.5-nightly.1 v1.9.5-nightly.1

SIM_RC=0
SIM_OUT=""
SIM_GH_OUT=""
SIM_ENV_OUT=""

run_promote_check() {
    local existing_tag="$1" notes_file="$2" platforms="$3" reason="${4:-}" docker_fail="${5:-0}"
    local gh_out env_file
    gh_out="$(mktemp "${promo_tmp}/gh-out.XXXXXX")"
    env_file="$(mktemp "${promo_tmp}/env.XXXXXX")"
    SIM_RC=0
    SIM_OUT=$(cd "$sim_root" && env -u GITHUB_TOKEN \
        PATH="${fake_bin}:${PATH}" \
        GITHUB_REPOSITORY="supersunho/docker-adguardvpn-cli" \
        EXISTING_TAG="$existing_tag" \
        GH_TOKEN=dummy_token \
        GHCR_IMAGE="ghcr.io/supersunho/docker-adguardvpn-cli" \
        DOCKERHUB_IMAGE="supersunho/adguardvpn-cli" \
        CANDIDATE_DIGEST="$DIGEST_A" \
        OUTDATED_CLI_REASON="$reason" \
        UPSTREAM_RELEASE_URL="file://${upstream_file}" \
        UPSTREAM_TAG_URL_TEMPLATE="file://${tag_fixture_dir}/{tag}.json" \
        FAKE_NOTES_FILE="$notes_file" \
        FAKE_PLATFORM_DIR="$platforms" \
        FAKE_DOCKER_FAIL="$docker_fail" \
        GITHUB_OUTPUT="$gh_out" \
        GITHUB_ENV="$env_file" \
        bash -c "$promote_check_script" 2>&1) || SIM_RC=$?
    SIM_GH_OUT="$(cat "$gh_out")"
    SIM_ENV_OUT="$(cat "$env_file")"
    rm -f "$gh_out" "$env_file"
}

if [ -z "$promote_check_script" ]; then
    _bad "could not extract promotion CLI base check run block"
else
    # 1. The historical v2.1.1-beta.3 case: v1.8.3 notes, older candidate
    #    without the image label, upstream latest stable v1.9.4 on 2026-12-28.
    run_promote_check v2.1.1-beta.3 "$notes_legacy" "${platform_dir}/old-nolabel" ""
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]] && \
       [[ "$SIM_OUT" == *"has no org.supersunho.adguardvpn-cli.base-version label"* ]]; then
        _ok "v2.1.1-beta.3 simulation is blocked (missing label on candidate platforms)"
    else
        _bad "v2.1.1-beta.3 simulation must be blocked (rc=${SIM_RC}, out=${SIM_OUT})"
    fi
    if [ -z "$SIM_ENV_OUT" ]; then
        _ok "blocked promotion exports no SOURCE_VERSION"
    else
        _bad "blocked promotion exported SOURCE_VERSION: ${SIM_ENV_OUT}"
    fi

    # 2. Missing version in the notes blocks even when image labels exist.
    run_promote_check v2.1.2-beta.1 "$notes_missing" "${platform_dir}/match" ""
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"Cannot determine the AdGuard VPN CLI base version"* ]] && \
       [[ "$SIM_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]]; then
        _ok "missing base version in pre-release notes blocks promotion"
    else
        _bad "missing base version must block promotion (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 3. A candidate image label that disagrees with the notes blocks.
    run_promote_check v2.1.2-beta.1 "$notes_new" "${platform_dir}/mixed" ""
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"Candidate image linux/arm64"* ]] && \
       [[ "$SIM_OUT" == *"disagrees with the pre-release notes"* ]] && \
       [[ "$SIM_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]]; then
        _ok "mixed platform label version with pre-release notes blocks promotion"
    else
        _bad "mixed platform label version must block promotion (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 4. One platform missing the label blocks; there is no amd64 fallback.
    run_promote_check v2.1.2-beta.1 "$notes_new" "${platform_dir}/missing-key" ""
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"Candidate image linux/arm/v7 has no org.supersunho.adguardvpn-cli.base-version label"* ]] && \
       [[ "$SIM_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]]; then
        _ok "missing label on one platform blocks without fallback"
    else
        _bad "missing label on one platform must block (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 5. Matching labels across all platforms pass, with v/1.x/-release
    #    normalization, and carry the notes version to release notes.
    run_promote_check v2.1.2-beta.1 "$notes_new" "${platform_dir}/normalized" ""
    if [ "$SIM_RC" -eq 0 ] && \
       [[ "$SIM_OUT" == *"Candidate image linux/amd64 label matches the pre-release notes: v1.9.4"* ]] && \
       [[ "$SIM_OUT" == *"Candidate image linux/arm64 label matches the pre-release notes: v1.9.4"* ]] && \
       [[ "$SIM_OUT" == *"Candidate image linux/arm/v7 label matches the pre-release notes: v1.9.4"* ]] && \
       [[ "$SIM_ENV_OUT" == *"SOURCE_VERSION=v1.9.4"* ]] && \
       printf '%s\n' "$SIM_GH_OUT" | grep -Fxq 'outdated_cli_reason='; then
        _ok "matching labels on all three platforms pass and export SOURCE_VERSION"
    else
        _bad "matching platform labels should pass (rc=${SIM_RC}, out=${SIM_OUT}, env=${SIM_ENV_OUT})"
    fi

    # 6. Older candidate without any label is blocked even with a reason.
    reason="v1.9.4 regressed TUN mode; fix tracked in #42"
    run_promote_check v2.1.1-beta.3 "$notes_legacy" "${platform_dir}/old-nolabel" "$reason"
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"has no org.supersunho.adguardvpn-cli.base-version label"* ]] && \
       [[ "$SIM_OUT" != *"Allowed by outdated_cli_reason"* ]] && \
       [[ -z "$SIM_ENV_OUT" ]]; then
        _ok "older candidate without label is blocked even with outdated_cli_reason"
    else
        _bad "older candidate without label must be blocked (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 7. Older candidate with matching labels on every platform passes with a
    #    reason once the tag is confirmed published upstream.
    run_promote_check v2.1.1-beta.3 "$notes_legacy" "${platform_dir}/old-base" "$reason"
    if [ "$SIM_RC" -eq 0 ] && \
       [[ "$SIM_OUT" == *"Allowed by outdated_cli_reason: ${reason}"* ]] && \
       [[ "$SIM_ENV_OUT" == *"SOURCE_VERSION=v1.8.3"* ]] && \
       printf '%s\n' "$SIM_GH_OUT" | grep -Fxq "outdated_cli_reason=${reason}"; then
        _ok "older published candidate with matching labels passes with outdated_cli_reason"
    else
        _bad "older published candidate with reason should pass (rc=${SIM_RC}, out=${SIM_OUT}, gh=${SIM_GH_OUT})"
    fi

    # 8. Pre-release base in notes is rejected even with matching labels and a
    #    reason.
    run_promote_check v2.1.2-beta.1 "$notes_prerelease" "${platform_dir}/prerelease" "$reason"
    if [ "$SIM_RC" -ne 0 ] && [[ "$SIM_OUT" == *"is a pre-release"* ]]; then
        _ok "pre-release base in notes is blocked even with a reason"
    else
        _bad "pre-release base must be blocked (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 9. Unreadable platform labels fail closed.
    run_promote_check v2.1.2-beta.1 "$notes_new" "${platform_dir}/missing-file" ""
    if [ "$SIM_RC" -ne 0 ] && \
       [[ "$SIM_OUT" == *"Could not read the linux/arm/v7 org.supersunho.adguardvpn-cli.base-version label"* ]] && \
       [[ "$SIM_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]]; then
        _ok "unreadable platform label fails closed with rebuild guidance"
    else
        _bad "unreadable platform label must fail closed (rc=${SIM_RC}, out=${SIM_OUT})"
    fi

    # 10. Registry inspect failure fails closed.
    run_promote_check v2.1.2-beta.1 "$notes_new" "${platform_dir}/match" "" 1
    if [ "$SIM_RC" -ne 0 ] && [[ "$SIM_OUT" == *"Could not read the linux/amd64"* ]]; then
        _ok "registry inspection failure fails closed"
    else
        _bad "registry inspection failure must fail closed (rc=${SIM_RC}, out=${SIM_OUT})"
    fi
fi

echo ""
echo "promotion-guard: ${PASS} passed, ${FAIL} failed"
exit $(( FAIL > 0 ? 1 : 0 ))

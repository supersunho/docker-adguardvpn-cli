#!/usr/bin/env bash
#
# Test: release gate regressions
#
# Covers the review-driven guards that go beyond the direct version check:
#   - generated release notes must contain the anchored base-version metadata
#     line and, when an exception applies, the exact exception line with the
#     approved version and escaped reason;
#   - promote-release resolves one immutable candidate digest from both
#     registries before the gate, verifies labels on every platform at that
#     digest, fails if the mutable tag moved before promotion, and promotes
#     exactly the recorded digest;
#   - docker-multiarch rejects an existing manifest or per-architecture tag in
#     GHCR or Docker Hub during prepare, before anything is built, unless
#     force_rebuild=true; registry errors fail closed;
#   - docker-multiarch merge-manifests assembles version and latest manifests
#     from the build jobs' exported per-architecture digests, never mutable
#     architecture tags, and rejects missing, malformed, or multiple digests.
#
# All registry and API answers are mocked; no network or registry mutation is
# performed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERIFY_NOTES="${PROJECT_DIR}/packaging/release/verify-release-notes.sh"
PARSER="${PROJECT_DIR}/packaging/release/release-notes-version.sh"
NOTES_GENERATOR="${PROJECT_DIR}/packaging/release/release-notes.sh"
CHECK="${PROJECT_DIR}/packaging/release/check-cli-version.sh"
BUILD_WORKFLOW="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
PROMOTE_WORKFLOW="${PROJECT_DIR}/.github/workflows/promote-release.yml"
REAL_CURL="$(command -v curl)"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

check_rc() {
    local label="$1" expected="$2" actual="$3" out="$4"
    if [ "$expected" = "$actual" ]; then
        _ok "$label"
    else
        _bad "$label (expected exit ${expected}, got ${actual}; output: ${out})"
    fi
}

check_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        _ok "$label"
    else
        _bad "$label (missing '${needle}'; got: ${haystack})"
    fi
}

check_not_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        _ok "$label"
    else
        _bad "$label (unexpected '${needle}' in: ${haystack})"
    fi
}

extract_step_run() {
    local wf="$1" step_name="$2"
    awk -v target="- name: ${step_name}" '
        function leading(s) {
            match(s, /[^ ]/)
            return RSTART ? RSTART - 1 : length(s)
        }
        $0 ~ "^[[:space:]]*" target "$" { in_step = 1; next }
        in_step && /^[[:space:]]*- name:/ { exit }
        in_step && /^[[:space:]]+run: \|/ {
            run_indent = leading($0) + 2
            in_run = 1
            next
        }
        in_run {
            if ($0 ~ /^[[:space:]]*$/) { print ""; next }
            if (leading($0) < run_indent) { exit }
            print substr($0, run_indent + 1)
        }
    ' "$wf"
}

step_line() {
    local wf="$1" name="$2"
    grep -nF -- "- name: ${name}" "$wf" | head -n1 | cut -d: -f1
}

# ---------------------------------------------------------------------------
# verify-release-notes.sh
# ---------------------------------------------------------------------------
VERIFY_RC=0
VERIFY_OUT=""
run_verify() {
    local file="$1" source="${2:-}" reason="${3:-}"
    VERIFY_RC=0
    VERIFY_OUT=$(NOTES_FILE="$file" SOURCE_VERSION="$source" OUTDATED_CLI_REASON="$reason" \
        bash "$VERIFY_NOTES" 2>&1) || VERIFY_RC=$?
}

{
    good_notes="${TMP_DIR}/good.md"
    cat > "$good_notes" <<'EOF'
# AdGuard VPN CLI v2.1.2

Built on AdGuard VPN CLI `v1.9.4` as its base version. To select another AdGuard VPN CLI version, set `ADGUARD_CLI_VERSION`.

- **AdGuard VPN CLI Source Version**: `v1.9.4`
EOF

    run_verify "$good_notes" v1.9.4
    check_rc "verify notes accepts generated base version" 0 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "verify notes reports approved base" "$VERIFY_OUT" "approved AdGuard VPN CLI base version: v1.9.4"

    legacy_notes="${TMP_DIR}/legacy.md"
    printf '**AdGuard VPN CLI Source Version**: v1.8.3\n' > "$legacy_notes"
    run_verify "$legacy_notes" v1.8.3
    check_rc "verify notes accepts legacy bold base version label" 0 "$VERIFY_RC" "$VERIFY_OUT"

    missing_version="${TMP_DIR}/missing-version.md"
    printf '# AdGuard VPN CLI v2.1.2\n\nNo source version here.\n' > "$missing_version"
    run_verify "$missing_version" v1.9.4
    check_rc "verify notes blocks notes without base version" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "missing base version failure names the requirement" "$VERIFY_OUT" "do not contain a valid anchored 'AdGuard VPN CLI Source Version' metadata line"

    mismatch_version="${TMP_DIR}/mismatch-version.md"
    printf -- '- **AdGuard VPN CLI Source Version**: `v1.9.3`\n' > "$mismatch_version"
    run_verify "$mismatch_version" v1.9.4
    check_rc "verify notes blocks mismatched base version" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "mismatched base version failure names both versions" "$VERIFY_OUT" "state base version v1.9.3, which does not match the approved base v1.9.4"

    decoy_notes="${TMP_DIR}/decoy-label.md"
    cat > "$decoy_notes" <<'EOF'
# AdGuard VPN CLI v2.1.2

- fix docs: AdGuard VPN CLI Source Version v9.9.9
- **AdGuard VPN CLI Source Version**: `v1.9.4`
EOF
    run_verify "$decoy_notes" v1.9.4
    check_rc "verify notes anchors base parser to metadata line and ignores decoys" 0 "$VERIFY_RC" "$VERIFY_OUT"

    decoy_only_notes="${TMP_DIR}/decoy-only.md"
    cat > "$decoy_only_notes" <<'EOF'
# AdGuard VPN CLI v2.1.2

- fix docs: AdGuard VPN CLI Source Version v9.9.9
EOF
    run_verify "$decoy_only_notes" v1.9.4
    check_rc "verify notes rejects a decoy label without anchored metadata line" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "decoy-only notes fail as missing anchored metadata" "$VERIFY_OUT" "do not contain a valid anchored 'AdGuard VPN CLI Source Version' metadata line"

    parser_legacy=$(bash "$PARSER" "$legacy_notes" 2>/dev/null || true)
    parser_decoy=$(bash "$PARSER" "$decoy_notes" 2>/dev/null || true)
    parser_stdin=$(printf -- '- **AdGuard VPN CLI Source Version**: `v1.9.4`\n' | bash "$PARSER" 2>/dev/null || true)
    if [ "$parser_legacy" = "v1.8.3" ] && [ "$parser_decoy" = "v1.9.4" ] && [ "$parser_stdin" = "v1.9.4" ]; then
        _ok "shared release-notes parser accepts file/stdin metadata lines and ignores decoys"
    else
        _bad "shared release-notes parser failed (legacy=${parser_legacy}, decoy=${parser_decoy}, stdin=${parser_stdin})"
    fi

    run_verify "$good_notes" "1.9"
    check_rc "verify notes rejects malformed expected source version" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "malformed expected version is reported" "$VERIFY_OUT" "must be a stable CLI version"

    run_verify "${TMP_DIR}/does-not-exist.md" v1.9.4
    check_rc "verify notes blocks missing notes file" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "missing notes file is reported" "$VERIFY_OUT" "missing or empty"

    # Reason applied (non-empty) but notes have no exact exception line.
    run_verify "$good_notes" v1.9.4 "tracked in #42"
    check_rc "verify notes blocks notes missing an applied exception line" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "missing exception line is reported" "$VERIFY_OUT" "exact outdated-CLI exception line for approved base v1.9.4"

    # Reason marked as applied but normalizes to empty.
    run_verify "$good_notes" v1.9.4 "   "
    check_rc "verify notes blocks an applied reason that normalizes to empty" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "empty applied reason is reported" "$VERIFY_OUT" "reason is empty after normalization"

    escaped_notes="${TMP_DIR}/escaped-reason.md"
    cat > "$escaped_notes" <<'EOF'
- **AdGuard VPN CLI Source Version**: `v1.8.3`

> **⚠️ AdGuard VPN CLI base exception:** this release ships the older stable base `v1.8.3`. Reason: tracked in \#42
EOF
    run_verify "$escaped_notes" v1.8.3 "tracked in #42"
    check_rc "verify notes accepts the exact exception line with escaped reason" 0 "$VERIFY_RC" "$VERIFY_OUT"

    raw_notes="${TMP_DIR}/raw-reason.md"
    cat > "$raw_notes" <<'EOF'
- **AdGuard VPN CLI Source Version**: `v1.8.3`

> **⚠️ AdGuard VPN CLI base exception:** this release ships the older stable base `v1.8.3`. Reason: tracked in #42
EOF
    run_verify "$raw_notes" v1.8.3 "tracked in #42"
    check_rc "verify notes rejects an unescaped exception reason" 1 "$VERIFY_RC" "$VERIFY_OUT"

    wrong_version_exception="${TMP_DIR}/wrong-version-exception.md"
    cat > "$wrong_version_exception" <<'EOF'
- **AdGuard VPN CLI Source Version**: `v1.8.3`

> **⚠️ AdGuard VPN CLI base exception:** this release ships the older stable base `v1.8.2`. Reason: tracked in \#42
EOF
    run_verify "$wrong_version_exception" v1.8.3 "tracked in #42"
    check_rc "verify notes rejects an exception line naming a different base version" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "wrong-version exception line is reported" "$VERIFY_OUT" "exact outdated-CLI exception line for approved base v1.8.3"

    one_word_reason_notes="${TMP_DIR}/one-word-reason.md"
    cat > "$one_word_reason_notes" <<'EOF'
# AdGuard VPN CLI v2.1.2-beta.1

- regression: fix reconnect loop after network loss
- **AdGuard VPN CLI Source Version**: `v1.8.3`
EOF
    run_verify "$one_word_reason_notes" v1.8.3 "regression"
    check_rc "verify notes rejects a one-word reason found only in a changelog bullet" 1 "$VERIFY_RC" "$VERIFY_OUT"
    check_contains "changelog bullet reason does not satisfy exact exception line" "$VERIFY_OUT" "exact outdated-CLI exception line for approved base v1.8.3"

    # Generate notes with the real shared generator using a hostile reason and
    # confirm the verifier accepts the generated escaped form.
    genrepo="${TMP_DIR}/genrepo"
    git -C "$TMP_DIR" init -q -b main "$genrepo"
    git -C "$genrepo" config user.email test@example.com
    git -C "$genrepo" config user.name Test
    git -C "$genrepo" config commit.gpgsign false
    echo base > "${genrepo}/file"
    git -C "$genrepo" add file
    git -C "$genrepo" commit -q -m "feat: base"
    hostile_reason=$(printf 'regression #42 [link](https://evil.example)\n<script>alert(1)</script>')
    generated_notes="${TMP_DIR}/generated.md"
    if RELEASE_TAG=v2.1.2 SOURCE_VERSION=v1.8.3 PRERELEASE=false TARGET_COMMIT=HEAD \
        OUTDATED_CLI_REASON="$hostile_reason" OUTPUT_FILE="$generated_notes" REPO_DIR="$genrepo" \
        bash "$NOTES_GENERATOR" >/dev/null 2>&1; then
        run_verify "$generated_notes" v1.8.3 "$hostile_reason"
        check_rc "verify notes accepts real generated notes with hostile reason" 0 "$VERIFY_RC" "$VERIFY_OUT"
        check_contains "verify notes confirms exact hostile exception line" "$VERIFY_OUT" "Release notes include the exact approved outdated-CLI exception line"
    else
        _bad "could not generate release notes fixture with hostile reason"
    fi
}

# ---------------------------------------------------------------------------
# Workflow structure: digest gate, notes verification, build preflight
# ---------------------------------------------------------------------------
{
    # promote-release.yml ordering and contents
    L_VALIDATE=$(step_line "$PROMOTE_WORKFLOW" "🏷️ Validate tag formats")
    L_CHECKOUT=$(step_line "$PROMOTE_WORKFLOW" "📦 Checkout")
    L_VERIFY=$(step_line "$PROMOTE_WORKFLOW" "🔍 Verify release, main sync, and target commit")
    L_SETUP=$(step_line "$PROMOTE_WORKFLOW" "🛠️ Set up registry tooling")
    L_LOGIN_GHCR=$(step_line "$PROMOTE_WORKFLOW" "🔑 Login to GHCR")
    L_LOGIN_DOCKERHUB=$(step_line "$PROMOTE_WORKFLOW" "🔑 Login to Docker Hub")
    L_RESOLVE=$(step_line "$PROMOTE_WORKFLOW" "📌 Resolve candidate image digest")
    L_GATE=$(step_line "$PROMOTE_WORKFLOW" "🛡️ Check AdGuard VPN CLI base version")
    L_PREPARE_TAG=$(step_line "$PROMOTE_WORKFLOW" "🏷️ Prepare stable tag")
    L_DIGEST=$(step_line "$PROMOTE_WORKFLOW" "📥 Download pre-release digest assets")
    L_GEN_NOTES=$(step_line "$PROMOTE_WORKFLOW" "📝 Generate release notes")
    L_VERIFY_NOTES=$(step_line "$PROMOTE_WORKFLOW" "🔎 Verify generated release notes")
    L_PROMOTE_IMAGES=$(step_line "$PROMOTE_WORKFLOW" "🐳 Promote multi-arch container images")
    L_PUSH_TAG=$(step_line "$PROMOTE_WORKFLOW" "🏷️ Push stable tag")
    L_DRAFT=$(step_line "$PROMOTE_WORKFLOW" "📝 Create stable GitHub Release draft and upload assets")
    L_LATEST=$(step_line "$PROMOTE_WORKFLOW" "🐳 Update container latest tags")
    L_GIT_LATEST=$(step_line "$PROMOTE_WORKFLOW" "🔄 Update Git latest tag")
    L_PUBLISH=$(step_line "$PROMOTE_WORKFLOW" "🚀 Publish GitHub Release")

    if [ -n "$L_VALIDATE" ] && [ -n "$L_CHECKOUT" ] && [ -n "$L_VERIFY" ] && \
       [ -n "$L_SETUP" ] && [ -n "$L_LOGIN_GHCR" ] && [ -n "$L_LOGIN_DOCKERHUB" ] && \
       [ -n "$L_RESOLVE" ] && [ -n "$L_GATE" ] && [ -n "$L_PREPARE_TAG" ] && \
       [ -n "$L_DIGEST" ] && [ -n "$L_GEN_NOTES" ] && [ -n "$L_VERIFY_NOTES" ] && \
       [ -n "$L_PROMOTE_IMAGES" ] && [ -n "$L_PUSH_TAG" ] && [ -n "$L_DRAFT" ] && \
       [ -n "$L_LATEST" ] && [ -n "$L_GIT_LATEST" ] && [ -n "$L_PUBLISH" ] && \
       [ "$L_VALIDATE" -lt "$L_CHECKOUT" ] && [ "$L_CHECKOUT" -lt "$L_VERIFY" ] && \
       [ "$L_VERIFY" -lt "$L_SETUP" ] && [ "$L_SETUP" -lt "$L_LOGIN_GHCR" ] && \
       [ "$L_LOGIN_GHCR" -lt "$L_LOGIN_DOCKERHUB" ] && \
       [ "$L_LOGIN_DOCKERHUB" -lt "$L_RESOLVE" ] && \
       [ "$L_RESOLVE" -lt "$L_GATE" ] && [ "$L_GATE" -lt "$L_PREPARE_TAG" ] && \
       [ "$L_PREPARE_TAG" -lt "$L_DIGEST" ] && [ "$L_DIGEST" -lt "$L_GEN_NOTES" ] && \
       [ "$L_GEN_NOTES" -lt "$L_VERIFY_NOTES" ] && \
       [ "$L_VERIFY_NOTES" -lt "$L_PROMOTE_IMAGES" ] && \
       [ "$L_PROMOTE_IMAGES" -lt "$L_PUSH_TAG" ] && \
       [ "$L_PUSH_TAG" -lt "$L_DRAFT" ] && [ "$L_DRAFT" -lt "$L_LATEST" ] && \
       [ "$L_LATEST" -lt "$L_GIT_LATEST" ] && [ "$L_GIT_LATEST" -lt "$L_PUBLISH" ]; then
        _ok "promotion order places logins, digest resolution, gate and notes verification before mutations"
    else
        _bad "promotion step ordering is wrong (resolve=${L_RESOLVE} gate=${L_GATE} verify_notes=${L_VERIFY_NOTES} promote=${L_PROMOTE_IMAGES})"
    fi

    resolve_block=$(extract_step_run "$PROMOTE_WORKFLOW" "📌 Resolve candidate image digest")
    if [[ "$resolve_block" == *'GHCR_DIGEST=$(docker buildx imagetools inspect'* ]] && \
       [[ "$resolve_block" == *'DOCKERHUB_DIGEST=$(docker buildx imagetools inspect'* ]] && \
       [[ "$resolve_block" == *'if [ "$GHCR_DIGEST" != "$DOCKERHUB_DIGEST" ]'* ]] && \
       [[ "$resolve_block" == *'^sha256:[0-9a-f]{64}$'* ]] && \
       [[ "$resolve_block" == *'CANDIDATE_DIGEST=%s'* ]] && \
       [[ "$resolve_block" == *'$GITHUB_ENV'* ]]; then
        _ok "promotion resolves candidate digest from both registries and records it before the gate"
    else
        _bad "promotion digest resolution step is missing required registry agreement checks"
    fi

    gate_block=$(extract_step_run "$PROMOTE_WORKFLOW" "🛡️ Check AdGuard VPN CLI base version")
    if [[ "$gate_block" == *'for platform in linux/amd64 linux/arm64 linux/arm/v7'* ]] && \
       [[ "$gate_block" == *'${GHCR_IMAGE}@${CANDIDATE_DIGEST}'* ]] && \
       [[ "$gate_block" != *'.Image.Config.Labels'* ]] && \
       [[ "$gate_block" != *'${CANDIDATE_VERSION}'* ]] && \
       [[ "$gate_block" != *'an older candidate built before the label was added'* ]] && \
       [[ "$gate_block" == *'has no'* || "$gate_block" == *'has no ${IMAGE_LABEL} label'* ]] && \
       [[ "$gate_block" == *'Build and test a new beta with the current AdGuard VPN CLI'* ]]; then
        _ok "promotion gate reads labels for all three platforms at the recorded digest with no fallback"
    else
        _bad "promotion gate does not enforce immutable digest labels on every platform"
    fi

    if [[ "$gate_block" == *'bash packaging/release/release-notes-version.sh'* ]] && \
       [[ "$gate_block" != *"grep -E 'AdGuard VPN CLI Source Version'"* ]] && \
       grep -qF 'release-notes-version.sh' "$VERIFY_NOTES"; then
        _ok "promotion gate and note verifier share the anchored release-notes parser"
    else
        _bad "promotion gate and note verifier do not share the anchored parser"
    fi

    promote_block=$(extract_step_run "$PROMOTE_WORKFLOW" "🐳 Promote multi-arch container images")
    if [[ "$promote_block" == *'moved after the base-version gate'* ]] && \
       [[ "$promote_block" == *'source_ref="${image}@${CANDIDATE_DIGEST}"'* ]] && \
       [[ "$promote_block" == *'CANDIDATE_DIGEST'* ]] && \
       [[ "$promote_block" != *'SOURCE_DIGEST=$(docker'* ]] && \
       [[ "$promote_block" != *'DOCKERHUB_DIGEST=$(docker'* ]]; then
        _ok "promotion step verifies the mutable tag did not move and retags the recorded digest"
    else
        _bad "promotion step does not enforce the recorded digest"
    fi

    latest_block=$(extract_step_run "$PROMOTE_WORKFLOW" "🐳 Update container latest tags")
    if [[ "$latest_block" == *'CANDIDATE_DIGEST'* ]] && \
       [[ "$latest_block" != *'SOURCE_DIGEST'* ]]; then
        _ok "latest tag update uses the recorded candidate digest"
    else
        _bad "latest tag update does not use the recorded candidate digest"
    fi

    if [[ "$(extract_step_run "$PROMOTE_WORKFLOW" "🔎 Verify generated release notes")" == *'bash packaging/release/verify-release-notes.sh'* ]] && \
       grep -qF 'SOURCE_VERSION: ${{ env.SOURCE_VERSION }}' "$PROMOTE_WORKFLOW" && \
       grep -qF 'OUTDATED_CLI_REASON: ${{ steps.cli-version-check.outputs.outdated_cli_reason }}' "$PROMOTE_WORKFLOW"; then
        _ok "promotion verifies generated notes before promoting images"
    else
        _bad "promotion is missing generated notes verification"
    fi

    # docker-multiarch.yml ordering and contents
    L_PREPARE_JOB=$(grep -n '^    prepare:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_CLI_CHECK=$(step_line "$BUILD_WORKFLOW" "🛡️ Check AdGuard VPN CLI base version")
    L_PREFLIGHT=$(step_line "$BUILD_WORKFLOW" "🔍 Preflight existing image tags")
    L_MATRIX=$(step_line "$BUILD_WORKFLOW" "🏗️ Generate build matrix")
    L_BUILD_JOB=$(grep -n '^    build:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_MERGE_JOB=$(grep -n '^    merge-manifests:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_LOGIN_GHCR_B=$(step_line "$BUILD_WORKFLOW" "🔑 Login to GHCR")
    L_LOGIN_DOCKERHUB_B=$(step_line "$BUILD_WORKFLOW" "🔑 Login to Docker Hub")
    L_EXPORT_DIGEST=$(step_line "$BUILD_WORKFLOW" "📄 Export build digest")
    L_BUILD_NOTES=$(step_line "$BUILD_WORKFLOW" "📝 Generate release notes")
    L_VERIFY_NOTES_B=$(step_line "$BUILD_WORKFLOW" "🔎 Verify generated release notes")
    L_CREATE_DRAFT=$(step_line "$BUILD_WORKFLOW" "🏷️ Create GitHub Release draft")

    if [ -n "$L_PREPARE_JOB" ] && [ -n "$L_CLI_CHECK" ] && [ -n "$L_PREFLIGHT" ] && \
       [ -n "$L_MATRIX" ] && [ -n "$L_BUILD_JOB" ] && [ -n "$L_LOGIN_GHCR_B" ] && \
       [ -n "$L_LOGIN_DOCKERHUB_B" ] && [ -n "$L_EXPORT_DIGEST" ] && \
       [ "$L_PREPARE_JOB" -lt "$L_CLI_CHECK" ] && \
       [ "$L_CLI_CHECK" -lt "$L_PREFLIGHT" ] && \
       [ "$L_PREFLIGHT" -lt "$L_MATRIX" ] && [ "$L_MATRIX" -lt "$L_BUILD_JOB" ] && \
       [ "$L_BUILD_JOB" -lt "$L_LOGIN_GHCR_B" ] && \
       [ "$L_LOGIN_GHCR_B" -lt "$L_LOGIN_DOCKERHUB_B" ] && \
       [ "$L_LOGIN_DOCKERHUB_B" -lt "$L_EXPORT_DIGEST" ]; then
        _ok "preflight runs in prepare after the CLI check and before matrix, build, push and digest export"
    else
        _bad "preflight ordering is wrong (cli_check=${L_CLI_CHECK} preflight=${L_PREFLIGHT} matrix=${L_MATRIX} build=${L_BUILD_JOB} digest=${L_EXPORT_DIGEST})"
    fi

    preflight_block=$(extract_step_run "$BUILD_WORKFLOW" "🔍 Preflight existing image tags")
    if [[ "$preflight_block" == *'tags=("$BUILD_VERSION_TAG" "$BUILD_VERSION_TAG-amd64" "$BUILD_VERSION_TAG-arm64" "$BUILD_VERSION_TAG-armv7")'* ]] && \
       [[ "$preflight_block" == *'https://ghcr.io/token?service=ghcr.io&scope=repository:${ghcr_repo}:pull'* ]] && \
       [[ "$preflight_block" == *'https://ghcr.io/v2/${ghcr_repo}/manifests/${tag}'* ]] && \
       [[ "$preflight_block" == *'https://hub.docker.com/v2/repositories/${DOCKERHUB_REPO}/tags/${tag}'* ]] && \
       [[ "$preflight_block" == *'200) found+=("GHCR ${ghcr_repo}:${tag}")'* ]] && \
       [[ "$preflight_block" == *'200) found+=("Docker Hub ${DOCKERHUB_REPO}:${tag}")'* ]] && \
       [[ "$preflight_block" == *'fail_check "anonymous GHCR pull token request failed'* ]] && \
       [[ "$preflight_block" == *'fail_check "GHCR returned HTTP ${ghcr_status}'* ]] && \
       [[ "$preflight_block" == *'fail_check "Docker Hub returned HTTP ${hub_status}'* ]] && \
       [[ "$preflight_block" == *'if [ "$FORCE_REBUILD_INPUT" = "true" ]'* ]] && \
       [[ "$preflight_block" == *'Use a new build_version or set force_rebuild=true'* ]] && \
       [[ "$preflight_block" != *'GITHUB_TOKEN'* ]]; then
        _ok "preflight reads all four tags anonymously from both registries, distinguishes 404, and fails closed on errors"
    else
        _bad "preflight is missing anonymous registry checks, tag coverage, or fail-closed handling"
    fi

    if ! grep -Eq 'check-images|build_image|Verify reused|Resolving existing image digest' "$BUILD_WORKFLOW"; then
        _ok "docker-multiarch has no per-arch existence check, reuse path, or build_image conditions"
    else
        _bad "docker-multiarch still contains reuse-path code"
    fi

    build_job_block=$(sed -n "${L_BUILD_JOB},$((L_MERGE_JOB - 1))p" "$BUILD_WORKFLOW")
    build_if_count=$(printf '%s\n' "$build_job_block" | grep -c '^[[:space:]]*if:' || true)
    if [ "$build_if_count" -eq 1 ] && \
       printf '%s\n' "$build_job_block" | grep -qF "if: github.event.inputs.verify_build == 'true'"; then
        _ok "build job builds every matrix leg unconditionally (only optional verification is conditional)"
    else
        _bad "build job has unexpected conditionals (count=${build_if_count})"
    fi

    digest_block=$(extract_step_run "$BUILD_WORKFLOW" "📄 Export build digest")
    if [[ "$digest_block" == *'steps.build.outputs.digest'* ]] && \
       [[ "$digest_block" != *'imagetools inspect'* ]] && \
       [[ "$digest_block" != *'Resolving existing'* ]]; then
        _ok "digest export uses only the build output digest without resolving existing images"
    else
        _bad "digest export still resolves an existing image"
    fi

    if grep -qF 'Rebuild and overwrite existing image tags for this build_version' "$BUILD_WORKFLOW" && \
       ! grep -qF 'Force rebuild even if image exists' "$BUILD_WORKFLOW"; then
        _ok "force_rebuild input description explains rebuilding and overwriting existing tags"
    else
        _bad "force_rebuild input description was not updated"
    fi

    concurrency_block=$(awk '
        /^concurrency:/ { in_block = 1; print; next }
        in_block && /^[^[:space:]]/ { exit }
        in_block { print }
    ' "$BUILD_WORKFLOW")
    concurrency_group=$(printf '%s\n' "$concurrency_block" | sed -n 's/^[[:space:]]*group:[[:space:]]*//p' | head -n1)
    if [ -n "$concurrency_group" ] && \
       [[ "$concurrency_group" != *'${{'* ]] && \
       [[ "$concurrency_group" != *'inputs'* ]] && \
       [[ "$concurrency_group" != *'github'* ]] && \
       [[ "$concurrency_group" != *'ref'* ]] && \
       printf '%s\n' "$concurrency_block" | grep -Eq '^[[:space:]]*cancel-in-progress:[[:space:]]*false[[:space:]]*$'; then
        _ok "docker-multiarch concurrency is one constant group with cancellation disabled"
    else
        _bad "docker-multiarch concurrency must be a constant group with no inputs/ref expression and cancel-in-progress: false (group='${concurrency_group}')"
    fi

    merge_block=$(extract_step_run "$BUILD_WORKFLOW" "🏷️ Create multi-arch manifests")
    if printf '%s\n' "$merge_block" | grep -Fq "DIGEST_RE='^sha256:[0-9a-f]{64}$'" && \
       [[ "$merge_block" == *'DIGEST_REFS+=("${PREFIX}@${ARCH_DIGESTS[$i]}")'* ]] && \
       [[ "$merge_block" != *'${PREFIX}:${VERSION}-${arch}'* ]] && \
       [[ "$merge_block" != *':latest-${arch}'* ]] && \
       [[ "$merge_block" != *'ARCH_IMAGES'* ]]; then
        _ok "manifest assembly sources both version and latest manifests from architecture digests, not arch tags"
    else
        _bad "manifest assembly still references per-architecture tags or lacks strict digest sources"
    fi

    if [ -n "$L_BUILD_NOTES" ] && [ -n "$L_VERIFY_NOTES_B" ] && [ -n "$L_CREATE_DRAFT" ] && \
       [ "$L_BUILD_NOTES" -lt "$L_VERIFY_NOTES_B" ] && [ "$L_VERIFY_NOTES_B" -lt "$L_CREATE_DRAFT" ]; then
        _ok "docker-multiarch verifies generated notes before creating the release draft"
    else
        _bad "docker-multiarch notes verification ordering is wrong (notes=${L_BUILD_NOTES} verify=${L_VERIFY_NOTES_B} draft=${L_CREATE_DRAFT})"
    fi
    if grep -qF 'SOURCE_VERSION: ${{ needs.prepare.outputs.source_version }}' "$BUILD_WORKFLOW" && \
       grep -qF 'OUTDATED_CLI_REASON: ${{ needs.prepare.outputs.outdated_cli_reason }}' "$BUILD_WORKFLOW" && \
       grep -qF 'bash packaging/release/verify-release-notes.sh' "$BUILD_WORKFLOW"; then
        _ok "docker-multiarch notes verification receives approved base version and applied reason"
    else
        _bad "docker-multiarch notes verification is missing approved inputs"
    fi
}

# ---------------------------------------------------------------------------
# Simulated workflow run blocks
# ---------------------------------------------------------------------------
sim_root="${TMP_DIR}/sim-root"
fake_bin="${TMP_DIR}/bin"
mkdir -p "${sim_root}/packaging/release" "$fake_bin"
cp "$CHECK" "${sim_root}/packaging/release/"
cp "$VERIFY_NOTES" "${sim_root}/packaging/release/"
cp "$PARSER" "${sim_root}/packaging/release/"

cat > "${fake_bin}/curl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
url=""
for arg in "$@"; do
    case "$arg" in
        file://*|https://*) url="$arg" ;;
    esac
done
if [[ "$url" == file://* ]]; then
    exec "${REAL_CURL_PATH:-/usr/bin/curl}" "$@"
fi
if [ -n "${FAKE_CURL_LOG:-}" ]; then
    printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
fi
if [ -n "${FAKE_CURL_FAIL_MATCH:-}" ] && [[ "$url" == *"$FAKE_CURL_FAIL_MATCH"* ]]; then
    exit 28
fi
case "$url" in
    https://ghcr.io/token\?*)
        if [ "${FAKE_TOKEN_FAIL:-0}" = "1" ]; then
            printf '{"error":"unauthorized"}\n'
        else
            printf '{"token":"%s"}\n' mock
        fi
        exit 0
        ;;
    https://ghcr.io/v2/*/manifests/*)
        if [ -n "${FAKE_GHCR_STATUS:-}" ]; then
            printf '%s' "$FAKE_GHCR_STATUS"
            exit 0
        fi
        tag="${url##*/manifests/}"
        case ",${FAKE_GHCR_EXISTING:-}," in
            *",${tag},"*) printf '200' ;;
            *) printf '404' ;;
        esac
        exit 0
        ;;
    https://hub.docker.com/v2/repositories/*/tags/*)
        if [ -n "${FAKE_DOCKERHUB_STATUS:-}" ]; then
            printf '%s' "$FAKE_DOCKERHUB_STATUS"
            exit 0
        fi
        tag="${url##*/tags/}"
        case ",${FAKE_DOCKERHUB_EXISTING:-}," in
            *",${tag},"*) printf '200' ;;
            *) printf '404' ;;
        esac
        exit 0
        ;;
    *)
        echo "unexpected curl URL: ${url}" >&2
        exit 1
        ;;
esac
EOF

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
set -uo pipefail
[ -n "${FAKE_DOCKER_LOG:-}" ] && printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
mode="${FAKE_MODE:-gate}"
if [ "${1:-}" != "buildx" ] || [ "${2:-}" != "imagetools" ]; then
    echo "unexpected docker invocation: $*" >&2
    exit 1
fi
sub="${3:-}"
case "$mode" in
    gate)
        [ "$sub" = "inspect" ] || { echo "unexpected docker ${sub} in gate" >&2; exit 1; }
        ref="$4"
        fmt="$6"
        if [[ "$ref" == *"@sha256:"* ]]; then
            case "$fmt" in
                *'"linux/amd64"'*) platform=amd64 ;;
                *'"linux/arm64"'*) platform=arm64 ;;
                *'"linux/arm/v7"'*) platform=armv7 ;;
                *) echo "unexpected inspect format: $fmt" >&2; exit 1 ;;
            esac
        else
            # Legacy mutable-tag inspection: emulate an amd64-only match.
            platform=amd64
        fi
        file="${FAKE_PLATFORM_DIR}/${platform}.json"
        if [ ! -f "$file" ]; then
            echo "no fixture for ${platform}" >&2
            exit 1
        fi
        cat "$file"
        exit 0
        ;;
    promote)
        state_dir="${FAKE_STATE_DIR:?}"
        source_suffix=":${FAKE_SOURCE_TAG_SUFFIX:-2.1.2-beta.1}"
        target_suffix=":${FAKE_TARGET_TAG_SUFFIX:-2.1.2}"
        if [ "$sub" = "inspect" ]; then
            ref="$4"
            if [[ "$ref" == *"${source_suffix}" ]]; then
                if [[ "$ref" == ghcr.io/* ]]; then
                    printf '%s\n' "${FAKE_SOURCE_DIGEST_GHCR:-${FAKE_SOURCE_DIGEST:-}}"
                else
                    printf '%s\n' "${FAKE_SOURCE_DIGEST_DOCKERHUB:-${FAKE_SOURCE_DIGEST:-}}"
                fi
                exit 0
            fi
            if [[ "$ref" == *"${target_suffix}" ]]; then
                state_file="${state_dir}/$(printf '%s' "$ref" | tr '/:@' '___')"
                if [ -f "$state_file" ]; then
                    cat "$state_file"
                    exit 0
                fi
                if [ -n "${FAKE_TARGET_EXISTING_DIGEST:-}" ]; then
                    printf '%s\n' "$FAKE_TARGET_EXISTING_DIGEST"
                    exit 0
                fi
                exit 1
            fi
            echo "unexpected inspect ref: ${ref}" >&2
            exit 1
        fi
        if [ "$sub" = "create" ]; then
            target=""
            source=""
            shift 3
            while [ $# -gt 0 ]; do
                case "$1" in
                    --tag) target="$2"; shift 2 ;;
                    *) source="$1"; shift ;;
                esac
            done
            if [[ "$source" != *"@sha256:"* ]]; then
                echo "unexpected create source: ${source}" >&2
                exit 1
            fi
            digest="${source#*@}"
            printf '%s\n' "$digest" > "${state_dir}/$(printf '%s' "$target" | tr '/:@' '___')"
            exit 0
        fi
        echo "unexpected docker ${sub} in promote" >&2
        exit 1
        ;;
    merge)
        [ "$sub" = "create" ] || { echo "unexpected docker ${sub} in merge" >&2; exit 1; }
        exit 0
        ;;
    *)
        echo "unknown fake docker mode: ${mode}" >&2
        exit 1
        ;;
esac
EOF
chmod +x "${fake_bin}/gh" "${fake_bin}/docker" "${fake_bin}/curl"

DIGEST_GATED="sha256:$(printf 'a%.0s' {1..64})"
DIGEST_MOVED="sha256:$(printf 'b%.0s' {1..64})"

upstream_file="${TMP_DIR}/upstream.json"
jq -n '{tag_name: "v1.9.4", prerelease: false, draft: false}' > "$upstream_file"
tag_dir="${TMP_DIR}/tags"
mkdir -p "$tag_dir"
jq -n '{tag_name: "v1.8.3", prerelease: false, draft: false}' > "${tag_dir}/v1.8.3.json"

notes_new="${TMP_DIR}/notes-new.md"
cat > "$notes_new" <<'EOF'
# AdGuard VPN CLI v2.1.2-beta.1

- **AdGuard VPN CLI Source Version**: `v1.9.4`
EOF

label_json() {
    jq -n --arg v "$1" \
        '{"org.opencontainers.image.version":"24.04", "org.supersunho.adguardvpn-cli.base-version":$v}'
}

mixed_dir="${TMP_DIR}/platforms-mixed"
mkdir -p "$mixed_dir"
label_json v1.9.4 > "${mixed_dir}/amd64.json"
label_json v1.8.3 > "${mixed_dir}/arm64.json"
label_json v1.9.4 > "${mixed_dir}/armv7.json"

match_dir="${TMP_DIR}/platforms-match"
mkdir -p "$match_dir"
label_json v1.9.4 > "${match_dir}/amd64.json"
label_json v1.9.4 > "${match_dir}/arm64.json"
label_json v1.9.4 > "${match_dir}/armv7.json"

# ---------------------------------------------------------------------------
# Promotion gate: mixed platform label versions
# ---------------------------------------------------------------------------
promote_gate_script=$(extract_step_run "$PROMOTE_WORKFLOW" "🛡️ Check AdGuard VPN CLI base version")

GATE_RC=0
GATE_OUT=""
GATE_GH_OUT=""
GATE_ENV_OUT=""
run_gate() {
    local notes="$1" platform_dir="$2" docker_log="$3"
    local gh_out env_file
    gh_out="$(mktemp "${TMP_DIR}/gate-gh.XXXXXX")"
    env_file="$(mktemp "${TMP_DIR}/gate-env.XXXXXX")"
    : > "$docker_log"
    GATE_RC=0
    GATE_OUT=$(cd "$sim_root" && env -u GITHUB_TOKEN \
        PATH="${fake_bin}:${PATH}" \
        GITHUB_REPOSITORY="supersunho/docker-adguardvpn-cli" \
        EXISTING_TAG="v2.1.2-beta.1" \
        GH_TOKEN=dummy_token \
        GHCR_IMAGE="ghcr.io/supersunho/docker-adguardvpn-cli" \
        DOCKERHUB_IMAGE="supersunho/adguardvpn-cli" \
        CANDIDATE_DIGEST="$DIGEST_GATED" \
        OUTDATED_CLI_REASON="" \
        UPSTREAM_RELEASE_URL="file://${upstream_file}" \
        UPSTREAM_TAG_URL_TEMPLATE="file://${tag_dir}/{tag}.json" \
        FAKE_MODE="gate" \
        FAKE_NOTES_FILE="$notes" \
        FAKE_PLATFORM_DIR="$platform_dir" \
        FAKE_DOCKER_LOG="$docker_log" \
        REAL_CURL_PATH="$REAL_CURL" \
        GITHUB_OUTPUT="$gh_out" \
        GITHUB_ENV="$env_file" \
        bash -c "$promote_gate_script" 2>&1) || GATE_RC=$?
    GATE_GH_OUT="$(cat "$gh_out")"
    GATE_ENV_OUT="$(cat "$env_file")"
    rm -f "$gh_out" "$env_file"
}

if [ -z "$promote_gate_script" ]; then
    _bad "could not extract promotion gate run block"
else
    gate_log="${TMP_DIR}/gate-mixed.log"
    run_gate "$notes_new" "$mixed_dir" "$gate_log"
    if [ "$GATE_RC" -ne 0 ] && \
       [[ "$GATE_OUT" == *"Candidate image linux/arm64"* ]] && \
       [[ "$GATE_OUT" == *"disagrees with the pre-release notes"* ]] && \
       [[ "$GATE_OUT" == *"Build and test a new beta with the current AdGuard VPN CLI"* ]]; then
        _ok "mixed versions across platforms (amd64 matches, arm64 stale) are blocked"
    else
        _bad "mixed versions across platforms must be blocked (rc=${GATE_RC}, out=${GATE_OUT})"
    fi
    if [ -z "$GATE_ENV_OUT" ]; then
        _ok "mixed-platform blocked promotion exports no SOURCE_VERSION"
    else
        _bad "mixed-platform blocked promotion exported: ${GATE_ENV_OUT}"
    fi

    gate_log_match="${TMP_DIR}/gate-match.log"
    run_gate "$notes_new" "$match_dir" "$gate_log_match"
    if [ "$GATE_RC" -eq 0 ] && \
       [[ "$GATE_OUT" == *"Candidate image linux/amd64 label matches"* ]] && \
       [[ "$GATE_OUT" == *"Candidate image linux/arm64 label matches"* ]] && \
       [[ "$GATE_OUT" == *"Candidate image linux/arm/v7 label matches"* ]] && \
       [[ "$GATE_ENV_OUT" == *"SOURCE_VERSION=v1.9.4"* ]] && \
       [ "$(grep -c 'ghcr.io/supersunho/docker-adguardvpn-cli@sha256:' "$gate_log_match")" -eq 3 ]; then
        _ok "matching platform labels at the recorded digest pass and inspect all three platforms"
    else
        _bad "matching platform labels should pass (rc=${GATE_RC}, out=${GATE_OUT}, log=$(cat "$gate_log_match"))"
    fi
fi

# ---------------------------------------------------------------------------
# Promotion images: tag moved between gate and promotion
# ---------------------------------------------------------------------------
promote_images_script=$(extract_step_run "$PROMOTE_WORKFLOW" "🐳 Promote multi-arch container images")

PROMOTE_RC=0
PROMOTE_OUT=""
PROMOTE_ENV_OUT=""
PROMOTE_LOG=""
run_promote_images() {
    local source_digest="$1" docker_log="$2" state_dir="$3"
    local env_file
    env_file="$(mktemp "${TMP_DIR}/promote-env.XXXXXX")"
    rm -rf "$state_dir"
    mkdir -p "$state_dir"
    : > "$docker_log"
    PROMOTE_RC=0
    PROMOTE_OUT=$(cd "$sim_root" && env -u GITHUB_TOKEN \
        PATH="${fake_bin}:${PATH}" \
        EXISTING_TAG="v2.1.2-beta.1" \
        PROMOTE_TAG="v2.1.2" \
        GHCR_IMAGE="ghcr.io/supersunho/docker-adguardvpn-cli" \
        DOCKERHUB_IMAGE="supersunho/adguardvpn-cli" \
        CANDIDATE_DIGEST="$DIGEST_GATED" \
        FAKE_MODE="promote" \
        FAKE_STATE_DIR="$state_dir" \
        FAKE_SOURCE_DIGEST="$source_digest" \
        FAKE_SOURCE_TAG_SUFFIX="2.1.2-beta.1" \
        FAKE_TARGET_TAG_SUFFIX="2.1.2" \
        FAKE_DOCKER_LOG="$docker_log" \
        GITHUB_ENV="$env_file" \
        bash -c "$promote_images_script" 2>&1) || PROMOTE_RC=$?
    PROMOTE_ENV_OUT="$(cat "$env_file")"
    PROMOTE_LOG="$(cat "$docker_log")"
    rm -f "$env_file"
}

if [ -z "$promote_images_script" ]; then
    _bad "could not extract promotion images run block"
else
    moved_log="${TMP_DIR}/promote-moved.log"
    run_promote_images "$DIGEST_MOVED" "$moved_log" "${TMP_DIR}/state-moved"
    if [ "$PROMOTE_RC" -ne 0 ] && \
       [[ "$PROMOTE_OUT" == *"moved after the base-version gate"* ]] && \
       [[ "$PROMOTE_LOG" != *"imagetools create"* ]]; then
        _ok "tag moved between gate and promotion is blocked before any image mutation"
    else
        _bad "tag moved between gate and promotion must be blocked (rc=${PROMOTE_RC}, out=${PROMOTE_OUT}, log=${PROMOTE_LOG})"
    fi

    stable_log="${TMP_DIR}/promote-stable.log"
    run_promote_images "$DIGEST_GATED" "$stable_log" "${TMP_DIR}/state-stable"
    if [ "$PROMOTE_RC" -eq 0 ] && \
       [[ "$PROMOTE_LOG" == *"imagetools create --tag ghcr.io/supersunho/docker-adguardvpn-cli:2.1.2 ghcr.io/supersunho/docker-adguardvpn-cli@${DIGEST_GATED}"* ]] && \
       [[ "$PROMOTE_LOG" == *"imagetools create --tag supersunho/adguardvpn-cli:2.1.2 supersunho/adguardvpn-cli@${DIGEST_GATED}"* ]] && \
       [[ "$PROMOTE_OUT" == *"matches gated digest ${DIGEST_GATED}"* ]]; then
        _ok "promotion retags the recorded immutable digest when tags did not move"
    else
        _bad "promotion did not use the recorded digest (rc=${PROMOTE_RC}, out=${PROMOTE_OUT}, log=${PROMOTE_LOG})"
    fi
fi

# ---------------------------------------------------------------------------
# docker-multiarch prepare preflight: existing tags and fail-closed registry
# ---------------------------------------------------------------------------
preflight_script=$(extract_step_run "$BUILD_WORKFLOW" "🔍 Preflight existing image tags")

PREFLIGHT_RC=0
PREFLIGHT_OUT=""
PREFLIGHT_LOG=""
run_preflight() {
    local force="$1" ghcr_existing="$2" hub_existing="$3" curl_log="$4"
    shift 4
    if [ -z "$preflight_script" ]; then
        PREFLIGHT_RC=127
        PREFLIGHT_OUT="workflow has no preflight step"
        PREFLIGHT_LOG=""
        return
    fi
    : > "$curl_log"
    PREFLIGHT_RC=0
    PREFLIGHT_OUT=$(cd "$sim_root" && env \
        PATH="${fake_bin}:${PATH}" \
        BUILD_VERSION_TAG="2.1.2-beta.1" \
        FORCE_REBUILD_INPUT="$force" \
        GHCR_REPO="supersunho/docker-adguardvpn-cli" \
        DOCKERHUB_REPO="supersunho/adguardvpn-cli" \
        FAKE_GHCR_EXISTING="$ghcr_existing" \
        FAKE_DOCKERHUB_EXISTING="$hub_existing" \
        FAKE_CURL_LOG="$curl_log" \
        REAL_CURL_PATH="$REAL_CURL" \
        "$@" \
        bash -c "$preflight_script" 2>&1) || PREFLIGHT_RC=$?
    PREFLIGHT_LOG="$(cat "$curl_log" 2>/dev/null || true)"
}

clear_log="${TMP_DIR}/preflight-clear.log"
run_preflight false "" "" "$clear_log"
if [ "$PREFLIGHT_RC" -eq 0 ] && \
   [[ "$PREFLIGHT_OUT" == *"No existing image tags for build_version 2.1.2-beta.1"* ]] && \
   [ "$(grep -c 'https://ghcr.io/token?service=ghcr.io.*scope=repository:supersunho/docker-adguardvpn-cli:pull' "$clear_log")" -eq 1 ] && \
   [ "$(grep -c 'https://ghcr.io/v2/supersunho/docker-adguardvpn-cli/manifests/' "$clear_log")" -eq 4 ] && \
   [ "$(grep -c 'https://hub.docker.com/v2/repositories/supersunho/adguardvpn-cli/tags/' "$clear_log")" -eq 4 ] && \
   [ "$(grep -c -- '--head' "$clear_log")" -eq 4 ]; then
    _ok "preflight allows a new build_version after checking manifest and three arch tags in both registries anonymously"
else
    _bad "preflight clear path failed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT}, log=${PREFLIGHT_LOG})"
fi

existing_log="${TMP_DIR}/preflight-existing.log"
run_preflight false "2.1.2-beta.1" "" "$existing_log"
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"already exist: GHCR supersunho/docker-adguardvpn-cli:2.1.2-beta.1"* ]] && \
   [[ "$PREFLIGHT_OUT" == *"Use a new build_version or set force_rebuild=true"* ]]; then
    _ok "existing manifest tag without force fails before build with new build_version/force_rebuild guidance"
else
    _bad "existing manifest tag without force must fail (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

force_log="${TMP_DIR}/preflight-force.log"
run_preflight true "2.1.2-beta.1" "" "$force_log"
if [ "$PREFLIGHT_RC" -eq 0 ] && \
   [[ "$PREFLIGHT_OUT" == *"force_rebuild=true will rebuild and overwrite: GHCR supersunho/docker-adguardvpn-cli:2.1.2-beta.1"* ]] && \
   [[ "$PREFLIGHT_OUT" != *"Use a new build_version"* ]]; then
    _ok "existing tag with force_rebuild=true proceeds with overwrite notice"
else
    _bad "existing tag with force_rebuild=true should proceed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

arch_existing_log="${TMP_DIR}/preflight-arch-existing.log"
run_preflight false "2.1.2-beta.1-arm64" "" "$arch_existing_log"
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"already exist: GHCR supersunho/docker-adguardvpn-cli:2.1.2-beta.1-arm64"* ]] && \
   [[ "$PREFLIGHT_OUT" == *"Use a new build_version or set force_rebuild=true"* ]]; then
    _ok "one existing architecture tag counts as existing and fails before build"
else
    _bad "one existing architecture tag must fail (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

dockerhub_existing_log="${TMP_DIR}/preflight-dockerhub-existing.log"
run_preflight false "" "2.1.2-beta.1-amd64" "$dockerhub_existing_log"
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"already exist: Docker Hub supersunho/adguardvpn-cli:2.1.2-beta.1-amd64"* ]]; then
    _ok "one existing Docker Hub architecture tag counts as existing and fails before build"
else
    _bad "existing Docker Hub architecture tag must fail (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

token_fail_log="${TMP_DIR}/preflight-token-fail.log"
run_preflight false "" "" "$token_fail_log" FAKE_TOKEN_FAIL=1
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: anonymous GHCR pull token request failed"* ]] && \
   [[ "$PREFLIGHT_OUT" != *"No existing image tags"* ]]; then
    _ok "malformed anonymous GHCR token response fails closed"
else
    _bad "malformed GHCR token response must fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

ghcr_error_log="${TMP_DIR}/preflight-ghcr-error.log"
run_preflight false "" "" "$ghcr_error_log" FAKE_GHCR_STATUS=500
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: GHCR returned HTTP 500 for supersunho/docker-adguardvpn-cli:2.1.2-beta.1"* ]]; then
    _ok "non-404 GHCR registry answer fails closed"
else
    _bad "GHCR registry error must fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

ghcr_network_log="${TMP_DIR}/preflight-ghcr-network.log"
run_preflight false "" "" "$ghcr_network_log" FAKE_CURL_FAIL_MATCH="ghcr.io/v2/"
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: GHCR request failed for supersunho/docker-adguardvpn-cli:2.1.2-beta.1"* ]]; then
    _ok "GHCR network failure fails closed"
else
    _bad "GHCR network failure must fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

hub_error_log="${TMP_DIR}/preflight-hub-error.log"
run_preflight false "" "" "$hub_error_log" FAKE_DOCKERHUB_STATUS=403
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: Docker Hub returned HTTP 403 for supersunho/adguardvpn-cli:2.1.2-beta.1"* ]]; then
    _ok "non-404 Docker Hub registry answer fails closed"
else
    _bad "Docker Hub registry error must fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

hub_network_log="${TMP_DIR}/preflight-hub-network.log"
run_preflight false "" "" "$hub_network_log" FAKE_CURL_FAIL_MATCH="hub.docker.com/v2/repositories/"
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: Docker Hub request failed for supersunho/adguardvpn-cli:2.1.2-beta.1"* ]]; then
    _ok "Docker Hub network failure fails closed"
else
    _bad "Docker Hub network failure must fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

force_error_log="${TMP_DIR}/preflight-force-error.log"
run_preflight true "" "" "$force_error_log" FAKE_GHCR_STATUS=503
if [ "$PREFLIGHT_RC" -eq 1 ] && \
   [[ "$PREFLIGHT_OUT" == *"Could not check existing image tags: GHCR returned HTTP 503"* ]]; then
    _ok "registry errors fail closed even when force_rebuild=true"
else
    _bad "registry error with force_rebuild=true must still fail closed (rc=${PREFLIGHT_RC}, out=${PREFLIGHT_OUT})"
fi

# ---------------------------------------------------------------------------
# docker-multiarch merge-manifests: digest-pinned manifest assembly
# ---------------------------------------------------------------------------
merge_script=$(extract_step_run "$BUILD_WORKFLOW" "🏷️ Create multi-arch manifests")

DIGEST_AMD64="sha256:$(printf '1%.0s' {1..64})"
DIGEST_ARM64="sha256:$(printf '2%.0s' {1..64})"
DIGEST_ARMV7="sha256:$(printf '3%.0s' {1..64})"

make_digest_fixture() {
    local dir="$1"
    rm -rf "$dir"
    mkdir -p "$dir/digests-amd64" "$dir/digests-arm64" "$dir/digests-armv7"
    printf '%s\n' "$DIGEST_AMD64" > "$dir/digests-amd64/digest.txt"
    printf '%s\n' "$DIGEST_ARM64" > "$dir/digests-arm64/digest.txt"
    printf '%s\n' "$DIGEST_ARMV7" > "$dir/digests-armv7/digest.txt"
}

MERGE_RC=0
MERGE_OUT=""
MERGE_LOG=""
run_merge() {
    local digest_root="$1" publish_latest="$2" docker_log="$3"
    if [ -z "$merge_script" ]; then
        MERGE_RC=127
        MERGE_OUT="workflow has no merge-manifests run block"
        MERGE_LOG=""
        return
    fi
    local rendered
    rendered=$(printf '%s\n' "$merge_script" \
        | sed -e 's#\${{ needs.prepare.outputs.build_version_tag }}#2.1.2-beta.1#g' \
              -e 's#\${{ needs.prepare.outputs.publish_latest }}#__PUBLISH_LATEST__#g' \
              -e 's#\${{ env.REGISTRY }}#ghcr.io#g' \
              -e 's#\${{ env.IMAGE_NAME }}#supersunho/docker-adguardvpn-cli#g' \
              -e 's#\${{ env.DOCKERHUB_REPO }}#supersunho/adguardvpn-cli#g' \
              -e "s#/tmp/digests#${digest_root}#g")
    rendered="${rendered//__PUBLISH_LATEST__/${publish_latest}}"
    : > "$docker_log"
    MERGE_RC=0
    MERGE_OUT=$(cd "$sim_root" && env \
        PATH="${fake_bin}:${PATH}" \
        FAKE_MODE="merge" \
        FAKE_DOCKER_LOG="$docker_log" \
        bash -c "$rendered" 2>&1) || MERGE_RC=$?
    MERGE_LOG="$(cat "$docker_log")"
}

ghcr_prefix="ghcr.io/supersunho/docker-adguardvpn-cli"
hub_prefix="supersunho/adguardvpn-cli"
expected_ghcr_sources="${ghcr_prefix}@${DIGEST_AMD64} ${ghcr_prefix}@${DIGEST_ARM64} ${ghcr_prefix}@${DIGEST_ARMV7}"
expected_hub_sources="${hub_prefix}@${DIGEST_AMD64} ${hub_prefix}@${DIGEST_ARM64} ${hub_prefix}@${DIGEST_ARMV7}"

if [ -z "$merge_script" ]; then
    _bad "could not extract merge-manifests run block"
else
    full_fixture="${TMP_DIR}/digests-full"
    make_digest_fixture "$full_fixture"
    full_log="${TMP_DIR}/merge-full.log"
    run_merge "$full_fixture" true "$full_log"
    if [ "$MERGE_RC" -eq 0 ] && \
       [ "$(grep -c 'imagetools create' "$full_log")" -eq 4 ] && \
       grep -Fxq "buildx imagetools create --tag ${ghcr_prefix}:2.1.2-beta.1 ${expected_ghcr_sources}" "$full_log" && \
       grep -Fxq "buildx imagetools create --tag ${ghcr_prefix}:latest ${expected_ghcr_sources}" "$full_log" && \
       grep -Fxq "buildx imagetools create --tag ${hub_prefix}:2.1.2-beta.1 ${expected_hub_sources}" "$full_log" && \
       grep -Fxq "buildx imagetools create --tag ${hub_prefix}:latest ${expected_hub_sources}" "$full_log" && \
       ! grep -Eq -- '-amd64|-arm64|-armv7' "$full_log"; then
        _ok "version and latest manifests in both registries are assembled from per-architecture digests with no arch tags"
    else
        _bad "manifest assembly did not use digest sources for both manifests/registries (rc=${MERGE_RC}, out=${MERGE_OUT}, log=${full_log})"
    fi

    prerelease_log="${TMP_DIR}/merge-prerelease.log"
    run_merge "$full_fixture" false "$prerelease_log"
    if [ "$MERGE_RC" -eq 0 ] && \
       [ "$(grep -c 'imagetools create' "$prerelease_log")" -eq 2 ] && \
       grep -Fxq "buildx imagetools create --tag ${ghcr_prefix}:2.1.2-beta.1 ${expected_ghcr_sources}" "$prerelease_log" && \
       grep -Fxq "buildx imagetools create --tag ${hub_prefix}:2.1.2-beta.1 ${expected_hub_sources}" "$prerelease_log" && \
       ! grep -q ':latest' "$prerelease_log" && \
       [[ "$MERGE_OUT" == *"Skipping latest manifest for pre-release"* ]]; then
        _ok "pre-release assembly creates only version manifests from digests and skips latest"
    else
        _bad "pre-release manifest assembly was wrong (rc=${MERGE_RC}, out=${MERGE_OUT}, log=${prerelease_log})"
    fi

    missing_fixture="${TMP_DIR}/digests-missing"
    make_digest_fixture "$missing_fixture"
    rm -f "${missing_fixture}/digests-arm64/digest.txt"
    missing_log="${TMP_DIR}/merge-missing.log"
    run_merge "$missing_fixture" true "$missing_log"
    if [ "$MERGE_RC" -ne 0 ] && \
       [[ "$MERGE_OUT" == *"arm64 digest artifact not found"* ]] && \
       [ ! -s "$missing_log" ]; then
        _ok "missing architecture digest fails before any manifest is created"
    else
        _bad "missing digest must fail without mutations (rc=${MERGE_RC}, out=${MERGE_OUT}, log=${missing_log})"
    fi

    malformed_fixture="${TMP_DIR}/digests-malformed"
    make_digest_fixture "$malformed_fixture"
    printf 'sha256:not-a-digest\n' > "${malformed_fixture}/digests-armv7/digest.txt"
    malformed_log="${TMP_DIR}/merge-malformed.log"
    run_merge "$malformed_fixture" true "$malformed_log"
    if [ "$MERGE_RC" -ne 0 ] && \
       [[ "$MERGE_OUT" == *"armv7 digest is missing, malformed, or not a single sha256 digest"* ]] && \
       [ ! -s "$malformed_log" ]; then
        _ok "malformed architecture digest fails before any manifest is created"
    else
        _bad "malformed digest must fail without mutations (rc=${MERGE_RC}, out=${MERGE_OUT}, log=${malformed_log})"
    fi

    multiple_fixture="${TMP_DIR}/digests-multiple"
    make_digest_fixture "$multiple_fixture"
    printf '%s\n%s\n' "$DIGEST_AMD64" "$DIGEST_ARM64" > "${multiple_fixture}/digests-amd64/digest.txt"
    multiple_log="${TMP_DIR}/merge-multiple.log"
    run_merge "$multiple_fixture" true "$multiple_log"
    if [ "$MERGE_RC" -ne 0 ] && \
       [[ "$MERGE_OUT" == *"amd64 digest is missing, malformed, or not a single sha256 digest"* ]] && \
       [ ! -s "$multiple_log" ]; then
        _ok "multiple digests for one architecture fail before any manifest is created"
    else
        _bad "multiple digests must fail without mutations (rc=${MERGE_RC}, out=${MERGE_OUT}, log=${multiple_log})"
    fi
fi

echo ""
echo "release-guard-regressions: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0

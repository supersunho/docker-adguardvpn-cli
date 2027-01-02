#!/usr/bin/env bash
#
# Test: AdGuard VPN CLI base version gate
#
# Exercises packaging/release/check-cli-version.sh directly against mocked
# upstream releases/latest and releases/tags/{tag} answers (file:// fixtures):
#   equal, mirror tag, newer-than-upstream fails unverified (also with a
#   reason), older, older with reason plus published-tag confirmation,
#   pre-release base, unknown, API failure, malformed JSON, numeric comparison,
#   hostile reason.
#
# Also statically verifies that both release workflows run the check before
# building, pushing, tagging, retagging or publishing, and that the workflow
# input is only ever passed through env, never interpolated into shell.
# Promotion step ordering, registry label checks and label-mismatch
# simulations live in tests/test_promotion_guard.sh and
# tests/test_release_guard_regressions.sh.
#
# Usage:  bash tests/test_release_cli_version_check.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK="${PROJECT_DIR}/packaging/release/check-cli-version.sh"
BUILD_WORKFLOW="${PROJECT_DIR}/.github/workflows/docker-multiarch.yml"
PROMOTE_WORKFLOW="${PROJECT_DIR}/.github/workflows/promote-release.yml"

PASS=0
FAIL=0
_ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
_bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "${TMP_DIR}/tags"
TAG_URL_TEMPLATE="file://${TMP_DIR}/tags/{tag}.json"

write_release() {
    local tag="$1" prerelease="${2:-false}" draft="${3:-false}" path
    path="$(mktemp "${TMP_DIR}/release.XXXXXX")"
    jq -n --arg tag "$tag" --argjson pre "$prerelease" --argjson draft "$draft" \
        '{tag_name: $tag, prerelease: $pre, draft: $draft}' > "$path"
    printf '%s' "$path"
}

write_raw() {
    local body="$1" path
    path="$(mktemp "${TMP_DIR}/release.XXXXXX")"
    printf '%s' "$body" > "$path"
    printf '%s' "$path"
}

write_tag() {
    local tag="$1" prerelease="${2:-false}" draft="${3:-false}"
    jq -n --arg tag "$tag" --argjson pre "$prerelease" --argjson draft "$draft" \
        '{tag_name: $tag, prerelease: $pre, draft: $draft}' > "${TMP_DIR}/tags/${tag}.json"
}

write_tag_file() {
    local file_tag="$1" tag_name="$2" prerelease="${3:-false}" draft="${4:-false}"
    jq -n --arg tag "$tag_name" --argjson pre "$prerelease" --argjson draft "$draft" \
        '{tag_name: $tag, prerelease: $pre, draft: $draft}' > "${TMP_DIR}/tags/${file_tag}.json"
}

write_tag_raw() {
    local tag="$1" body="$2"
    printf '%s' "$body" > "${TMP_DIR}/tags/${tag}.json"
}

CHECK_RC=0
CHECK_OUT=""
CHECK_GH_OUT=""

run_check() {
    local cli_version="$1" url="$2" reason="${3:-}" gh_out tag_template="${4:-$TAG_URL_TEMPLATE}"
    gh_out="$(mktemp "${TMP_DIR}/gh-output.XXXXXX")"
    CHECK_RC=0
    CHECK_OUT=$(env -u GITHUB_TOKEN -u GH_TOKEN \
        CLI_VERSION="$cli_version" \
        OUTDATED_CLI_REASON="$reason" \
        UPSTREAM_RELEASE_URL="$url" \
        UPSTREAM_TAG_URL_TEMPLATE="$tag_template" \
        GITHUB_OUTPUT="$gh_out" \
        bash "$CHECK" 2>&1) || CHECK_RC=$?
    CHECK_GH_OUT="$(cat "$gh_out")"
    rm -f "$gh_out"
}

assert_rc() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        _ok "$label"
    else
        _bad "$label (expected exit ${expected}, got ${actual}; output: ${CHECK_OUT})"
    fi
}

assert_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        _ok "$label"
    else
        _bad "$label (missing '${needle}')"
    fi
}

assert_not_contains() {
    local label="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        _ok "$label"
    else
        _bad "$label (unexpected '${needle}')"
    fi
}

assert_line() {
    local label="$1" haystack="$2" line="$3"
    if printf '%s\n' "$haystack" | grep -Fxq -- "$line"; then
        _ok "$label"
    else
        _bad "$label (missing line '${line}')"
    fi
}

# ---------------------------------------------------------------------------
# Equal base passes; newer-than-upstream fails as unverified, even with reason
# ---------------------------------------------------------------------------
{
    p=$(write_release v1.9.4)
    run_check v1.9.4 "file://$p"
    assert_rc "equal base passes" 0 "$CHECK_RC"
    assert_contains "equal base reports match" "$CHECK_OUT" "matches upstream latest stable v1.9.4"
    assert_line "equal base emits normalized latest version" "$CHECK_GH_OUT" "latest_cli_version=1.9.4"
    assert_line "equal base emits empty outdated reason" "$CHECK_GH_OUT" "outdated_cli_reason="

    p=$(write_release v1.9.4-release)
    run_check v1.9.4 "file://$p"
    assert_rc "mirror upstream tag v1.9.4-release matches base v1.9.4" 0 "$CHECK_RC"

    p=$(write_release v1.9.4)
    run_check v1.9.4-release "file://$p"
    assert_rc "mirror base v1.9.4-release matches upstream v1.9.4" 0 "$CHECK_RC"

    run_check 1.9.4 "file://$p"
    assert_rc "base without v prefix passes" 0 "$CHECK_RC"

    # A higher version cannot be verified against upstream latest, even if a
    # same-named tag exists and a reason is supplied.
    write_tag v1.9.5
    p=$(write_release v1.9.4)
    run_check v1.9.5 "file://$p"
    assert_rc "newer stable base than upstream fails as unverified" 1 "$CHECK_RC"
    assert_contains "newer base failure explains unverified" "$CHECK_OUT" "is newer than upstream latest stable v1.9.4"
    assert_contains "newer base failure says unverified" "$CHECK_OUT" "cannot be verified as a published stable release"
    if [ -z "$CHECK_GH_OUT" ]; then
        _ok "newer base failure emits no outputs"
    else
        _bad "newer base failure unexpectedly emitted outputs: ${CHECK_GH_OUT}"
    fi

    run_check v1.9.5 "file://$p" "reason must not allow newer unverified base"
    assert_rc "newer stable base fails even with a reason" 1 "$CHECK_RC"
    assert_contains "reason does not permit unverified versions" "$CHECK_OUT" "outdated_cli_reason does not permit unverified versions"
    assert_not_contains "reason is not printed as applied for newer base" "$CHECK_OUT" "Allowed by outdated_cli_reason"
    if [ -z "$CHECK_GH_OUT" ]; then
        _ok "newer base with reason emits no outputs"
    else
        _bad "newer base with reason unexpectedly emitted outputs: ${CHECK_GH_OUT}"
    fi

    p=$(write_release v1.9.4)
    run_check v1.10.0 "file://$p"
    assert_rc "numeric comparison: 1.10.0 is newer than 1.9.4 and fails" 1 "$CHECK_RC"
    assert_contains "numeric newer comparison is reported" "$CHECK_OUT" "is newer than upstream latest stable v1.9.4"

    p=$(write_release v1.10.0)
    run_check v1.9.4 "file://$p"
    assert_rc "numeric comparison: 1.9.4 is older than 1.10.0" 1 "$CHECK_RC"
    assert_contains "numeric older comparison is reported" "$CHECK_OUT" "older than upstream latest stable v1.10.0"
}

# ---------------------------------------------------------------------------
# Older stable base fails unless a reason is provided and the tag is confirmed
# ---------------------------------------------------------------------------
{
    write_tag v1.8.3
    p=$(write_release v1.9.4)
    run_check v1.8.3 "file://$p"
    assert_rc "older stable base fails even when tag is published" 1 "$CHECK_RC"
    assert_contains "older failure explains the mismatch" "$CHECK_OUT" "older than upstream latest stable v1.9.4"
    assert_contains "older failure says to build and test a new beta" "$CHECK_OUT" "Build and test a new beta with the current AdGuard VPN CLI"
    if [ -z "$CHECK_GH_OUT" ]; then
        _ok "older failure does not apply an outdated reason"
    else
        _bad "older failure unexpectedly emitted outputs: ${CHECK_GH_OUT}"
    fi

    # The v2.1.1-beta.3 / v2.1.1 case: v1.8.3 shipped although v1.9.3 and
    # then v1.9.4 were upstream. It must be blocked now.
    p=$(write_release v1.9.4)
    run_check v1.8.3 "file://$p" ""
    assert_rc "v2.1.1-beta.3 case (v1.8.3 vs upstream v1.9.4) is blocked" 1 "$CHECK_RC"

    reason="v1.9.4 regressed TUN mode on Linux 6.6; tracked in #123"
    run_check v1.8.3 "file://$p" "$reason"
    assert_rc "older stable base passes with outdated_cli_reason and published tag" 0 "$CHECK_RC"
    assert_contains "published tag confirmation is reported" "$CHECK_OUT" "confirmed published upstream release v1.8.3"
    assert_contains "applied reason is printed in the job output" "$CHECK_OUT" "Allowed by outdated_cli_reason: ${reason}"
    assert_line "applied reason is emitted for release notes" "$CHECK_GH_OUT" "outdated_cli_reason=${reason}"

    run_check v1.9.4 "file://$p" "$reason"
    assert_rc "current base passes even when a reason is provided" 0 "$CHECK_RC"
    assert_line "unused reason is not emitted" "$CHECK_GH_OUT" "outdated_cli_reason="
    assert_not_contains "unused reason is not printed" "$CHECK_OUT" "Allowed by outdated_cli_reason"
}

# ---------------------------------------------------------------------------
# Older base with a reason must be a published, non-prerelease upstream tag
# ---------------------------------------------------------------------------
{
    p=$(write_release v1.9.4)

    # Neither vX.Y.Z nor vX.Y.Z-release exists upstream.
    run_check v1.8.1 "file://$p" "reason but unpublished tag"
    assert_rc "older base with reason fails when tag is not published" 1 "$CHECK_RC"
    assert_contains "unpublished tag failure explains confirmation" "$CHECK_OUT" "not a confirmed published, non-prerelease upstream release (checked v1.8.1 and v1.8.1-release)"
    assert_contains "unpublished tag failure says build and test beta" "$CHECK_OUT" "Build and test a new beta with the current AdGuard VPN CLI"
    if [ -z "$CHECK_GH_OUT" ]; then
        _ok "unpublished tag failure applies no reason output"
    else
        _bad "unpublished tag failure unexpectedly emitted outputs: ${CHECK_GH_OUT}"
    fi

    # Mirror tag vX.Y.Z-release confirms the same normalized version.
    write_tag v1.8.2-release
    run_check v1.8.2 "file://$p" "mirror tag confirmation"
    assert_rc "older base with reason passes via published vX.Y.Z-release mirror tag" 0 "$CHECK_RC"
    assert_contains "mirror tag confirmation is reported" "$CHECK_OUT" "confirmed published upstream release v1.8.2-release"

    # A prerelease tag does not confirm a stable base.
    write_tag v1.8.0 true false
    write_tag v1.8.0-release true false
    run_check v1.8.0 "file://$p" "reason but prerelease tag"
    assert_rc "older base with reason fails when upstream tag is a prerelease" 1 "$CHECK_RC"
    assert_contains "prerelease tag failure explains confirmation" "$CHECK_OUT" "not a confirmed published, non-prerelease upstream release"

    # A draft tag does not confirm a published base.
    write_tag v1.7.9 false true
    write_tag v1.7.9-release false true
    run_check v1.7.9 "file://$p" "reason but draft tag"
    assert_rc "older base with reason fails when upstream tag is a draft" 1 "$CHECK_RC"

    # A tag response naming a different version does not confirm the base.
    write_tag_file v1.7.8 v9.9.9
    write_tag_file v1.7.8-release v9.9.9
    run_check v1.7.8 "file://$p" "reason but wrong tag response"
    assert_rc "older base with reason fails when tag response names another version" 1 "$CHECK_RC"

    # Malformed tag API answers fail closed for both tag candidates.
    write_tag_raw v1.7.7 'not json'
    write_tag_raw v1.7.7-release '{}'
    run_check v1.7.7 "file://$p" "reason but malformed tag answer"
    assert_rc "older base with reason fails on malformed tag API answer" 1 "$CHECK_RC"

    # Tag API failure (unreachable) fails closed.
    run_check v1.8.3 "file://$p" "reason but unreachable tag API" "file://${TMP_DIR}/missing-tags/{tag}.json"
    assert_rc "older base with reason fails when tag API is unreachable" 1 "$CHECK_RC"
    assert_not_contains "unreachable tag API does not apply reason" "$CHECK_OUT" "Allowed by outdated_cli_reason"
}

# ---------------------------------------------------------------------------
# Pre-release and unknown bases never pass, even with a reason
# ---------------------------------------------------------------------------
{
    p=$(write_release v1.9.4)
    for base in v1.9.5-beta.1 v1.9.5-nightly.1 v1.9.5-rc.1 v1.9.4-beta.1; do
        run_check "$base" "file://$p" "reason does not permit pre-releases"
        assert_rc "pre-release base ${base} fails even with a reason" 1 "$CHECK_RC"
        assert_contains "pre-release base ${base} is reported" "$CHECK_OUT" "is a pre-release"
    done

    p=$(write_release v1.9.5-nightly.2 true false)
    run_check v1.9.4 "file://$p"
    assert_rc "prerelease upstream answer fails closed" 1 "$CHECK_RC"
    assert_contains "prerelease upstream answer is malformed" "$CHECK_OUT" "malformed upstream"

    p=$(write_release v1.9.5-nightly.2 false false)
    run_check v1.9.4 "file://$p"
    assert_rc "non-stable upstream tag fails closed" 1 "$CHECK_RC"
    assert_contains "non-stable upstream tag is rejected" "$CHECK_OUT" "is a pre-release, not a stable release"

    p=$(write_release v1.9.4)
    for base in "" latest unknown v1.9 v01.9.4 "v1.9.4 " v1.x.4; do
        run_check "$base" "file://$p" "reason does not permit unknown"
        assert_rc "unknown/malformed base '${base}' fails even with a reason" 1 "$CHECK_RC"
        assert_contains "unknown/malformed base '${base}' is reported" "$CHECK_OUT" "unknown or malformed"
    done
}

# ---------------------------------------------------------------------------
# API failure and malformed answers fail closed
# ---------------------------------------------------------------------------
{
    p=$(write_release v1.9.4)
    run_check v1.9.4 "file://${TMP_DIR}/does-not-exist.json"
    assert_rc "unreachable upstream API fails closed" 1 "$CHECK_RC"
    assert_contains "unreachable API is reported" "$CHECK_OUT" "could not fetch the upstream"

    p=$(write_raw 'not json')
    run_check v1.9.4 "file://$p"
    assert_rc "malformed JSON fails closed" 1 "$CHECK_RC"
    assert_contains "malformed JSON is reported" "$CHECK_OUT" "malformed upstream"

    for body in '{}' '[]' 'null' \
        '{"tag_name":123,"prerelease":false,"draft":false}' \
        '{"tag_name":"v1.9.4","prerelease":true,"draft":false}' \
        '{"tag_name":"v1.9.4","prerelease":false,"draft":true}' \
        '{"tag_name":"v1.9.4","prerelease":false}' \
        '{"prerelease":false,"draft":false,"tag_name":""}'; do
        p=$(write_raw "$body")
        run_check v1.9.4 "file://$p"
        assert_rc "malformed upstream answer ${body} fails closed" 1 "$CHECK_RC"
        assert_contains "malformed upstream answer ${body} is reported" "$CHECK_OUT" "malformed upstream"
    done
}

# ---------------------------------------------------------------------------
# Hostile multi-line / markdown reason is handled safely
# ---------------------------------------------------------------------------
{
    marker="${TMP_DIR}/pwned"
    hostile_reason=$(printf 'upstream regression $(touch %s) `id`; echo hacked\n## Injected heading\n- fake bullet [link](https://evil.example) <script>alert(1)</script> \033[31mred\033[0m\r\nsecond line' "$marker")
    write_tag v1.8.3
    p=$(write_release v1.9.4)
    run_check v1.8.3 "file://$p" "$hostile_reason"
    assert_rc "hostile reason still permits an older stable base" 0 "$CHECK_RC"
    if [ -e "$marker" ]; then
        _bad "hostile reason must not execute shell commands"
    else
        _ok "hostile reason does not execute shell commands"
    fi
    assert_not_contains "hostile reason log has no escape byte" "$CHECK_OUT" $'\033'
    assert_not_contains "hostile reason log has no injected heading line" "$CHECK_OUT" $'\n## Injected heading'
    assert_contains "hostile reason is flattened for logs" "$CHECK_OUT" "Allowed by outdated_cli_reason: upstream regression \$(touch ${marker})"
    assert_contains "hostile reason keeps later lines inline" "$CHECK_OUT" "second line"
    if [ "$(printf '%s\n' "$CHECK_GH_OUT" | grep -c '^outdated_cli_reason=')" -eq 1 ] && \
       printf '%s\n' "$CHECK_GH_OUT" | grep '^outdated_cli_reason=' | grep -q 'second line$' && \
       ! printf '%s\n' "$CHECK_GH_OUT" | grep -q '^## Injected heading$'; then
        _ok "hostile reason is emitted as a single GITHUB_OUTPUT line"
    else
        _bad "hostile reason broke GITHUB_OUTPUT formatting: ${CHECK_GH_OUT}"
    fi

    p=$(write_release v1.9.4)
    long_reason=$(printf 'x%.0s' $(seq 1 1500))
    run_check v1.8.3 "file://$p" "$long_reason"
    assert_rc "very long reason still permits an older stable base" 0 "$CHECK_RC"
    if [ "$(printf '%s' "$CHECK_GH_OUT" | wc -c | tr -d ' ')" -lt 1200 ]; then
        _ok "reason length is capped for logs and release notes"
    else
        _bad "reason length is not capped"
    fi
}

# ---------------------------------------------------------------------------
# Workflow gates: env-only input and check ordering before side effects
# ---------------------------------------------------------------------------
{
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

    line_of() {
        grep -nF -- "$2" "$1" | head -n1 | cut -d: -f1
    }

    for wf in "$BUILD_WORKFLOW" "$PROMOTE_WORKFLOW"; do
        name="$(basename "$wf")"

        if grep -q '^            outdated_cli_reason:' "$wf" && \
           grep -A4 '^            outdated_cli_reason:' "$wf" | grep -q 'default: ""'; then
            _ok "${name} declares optional outdated_cli_reason input with empty default"
        else
            _bad "${name} is missing the optional outdated_cli_reason input"
        fi

        if grep -qF 'packaging/release/check-cli-version.sh' "$wf"; then
            _ok "${name} invokes packaging/release/check-cli-version.sh"
        else
            _bad "${name} does not invoke packaging/release/check-cli-version.sh"
        fi

        if grep -qF "OUTDATED_CLI_REASON: \${{ inputs.outdated_cli_reason || '' }}" "$wf"; then
            _ok "${name} passes outdated_cli_reason through env"
        else
            _bad "${name} does not pass outdated_cli_reason through env"
        fi

        if extract_run_blocks "$wf" | grep -q 'inputs\.outdated_cli_reason'; then
            _bad "${name} interpolates outdated_cli_reason into a run script"
        else
            _ok "${name} never interpolates outdated_cli_reason into shell"
        fi
    done

    # docker-multiarch.yml: the check runs in prepare, after version resolution
    # and before the build matrix, the build job, manifest pushes and releases.
    L_PREPARE_JOB=$(grep -n '^    prepare:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_CHECKOUT=$(line_of "$BUILD_WORKFLOW" '- name: 📥 Checkout repository')
    L_GET=$(line_of "$BUILD_WORKFLOW" '- name: 🔍 Determine source and build versions')
    L_CHECK=$(line_of "$BUILD_WORKFLOW" '- name: 🛡️ Check AdGuard VPN CLI base version')
    L_MATRIX=$(line_of "$BUILD_WORKFLOW" '- name: 🏗️ Generate build matrix')
    L_SHELLCHECK_JOB=$(grep -n '^    shellcheck:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_BUILD_JOB=$(grep -n '^    build:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_BUILD_PUSH=$(line_of "$BUILD_WORKFLOW" 'uses: docker/build-push-action@v5')
    L_MERGE_JOB=$(grep -n '^    merge-manifests:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)
    L_RELEASE_JOB=$(grep -n '^    create-release:' "$BUILD_WORKFLOW" | head -n1 | cut -d: -f1)

    if [ -n "$L_PREPARE_JOB" ] && [ -n "$L_CHECKOUT" ] && [ -n "$L_GET" ] && \
       [ -n "$L_CHECK" ] && [ -n "$L_MATRIX" ] && [ -n "$L_SHELLCHECK_JOB" ] && \
       [ -n "$L_BUILD_JOB" ] && [ -n "$L_BUILD_PUSH" ] && [ -n "$L_MERGE_JOB" ] && \
       [ -n "$L_RELEASE_JOB" ] && \
       [ "$L_PREPARE_JOB" -lt "$L_CHECKOUT" ] && \
       [ "$L_CHECKOUT" -lt "$L_GET" ] && [ "$L_GET" -lt "$L_CHECK" ] && \
       [ "$L_CHECK" -lt "$L_MATRIX" ] && [ "$L_MATRIX" -lt "$L_SHELLCHECK_JOB" ] && \
       [ "$L_SHELLCHECK_JOB" -lt "$L_BUILD_JOB" ] && \
       [ "$L_BUILD_JOB" -lt "$L_BUILD_PUSH" ] && \
       [ "$L_BUILD_PUSH" -lt "$L_MERGE_JOB" ] && \
       [ "$L_MERGE_JOB" -lt "$L_RELEASE_JOB" ]; then
        _ok "docker-multiarch check runs in prepare before build, push and release"
    else
        _bad "docker-multiarch check ordering is wrong (prepare=${L_PREPARE_JOB} checkout=${L_CHECKOUT} get=${L_GET} check=${L_CHECK} matrix=${L_MATRIX} build=${L_BUILD_JOB} push=${L_BUILD_PUSH})"
    fi

    check_block=$(sed -n "${L_CHECK},$((L_CHECK + 12))p" "$BUILD_WORKFLOW")
    if printf '%s\n' "$check_block" | grep -q 'CLI_VERSION: \${{ steps.get-version.outputs.source_version }}'; then
        _ok "docker-multiarch checks the resolved source version"
    else
        _bad "docker-multiarch does not check the resolved source version"
    fi
    if printf '%s\n' "$check_block" | grep -Eq '(^|: )(if|continue-on-error):'; then
        _bad "docker-multiarch check step can be skipped"
    else
        _ok "docker-multiarch check step is unconditional"
    fi
    if grep -qF 'needs: [prepare, shellcheck, unit-tests, actionlint]' "$BUILD_WORKFLOW"; then
        _ok "docker-multiarch build depends on prepare"
    else
        _bad "docker-multiarch build does not depend on prepare"
    fi
}

echo ""
echo "cli-version-check: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0

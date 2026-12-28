#!/usr/bin/env bash
#
# Guardrails for stable promotion.
#
# Sourced by tests or executed directly with a subcommand:
#   promotion-guard.sh verify-main-contains <commit> [main_ref]
#   promotion-guard.sh check-dispatch-ref <github_ref> <existing_tag> <target_commit>
#
# Environment:
#   REPO_DIR   Optional. Git repository directory (default: .).

set -euo pipefail

REPO_DIR="${REPO_DIR:-.}"

guard_git() {
    git -C "$REPO_DIR" "$@"
}

guard_log() {
    echo "guard: $*"
}

guard_fail() {
    echo "guard ERROR: $*" >&2
    return 1
}

# Ensure <commit> is an ancestor of <main_ref> (default: origin/main).
# Promotion must never leave `main` behind the promoted commit: when `main` lags,
# GitHub's default branch page (README, release links, target_commitish fallback)
# diverges from what was released.
guard_verify_main_contains() {
    local commit="$1" main_ref="${2:-origin/main}"

    if ! guard_git rev-parse --verify "${commit}^{commit}" >/dev/null 2>&1; then
        guard_fail "Candidate commit ${commit} is not present in the checkout"
        return 1
    fi

    if ! guard_git merge-base --is-ancestor "$commit" "$main_ref" 2>/dev/null; then
        echo "guard ERROR: Candidate commit ${commit} is not contained in ${main_ref}." >&2
        echo "Merge the release branch (beta) into main before promoting to stable so main, README, and the release tag stay in sync." >&2
        return 1
    fi
    guard_log "Verified ${commit} is contained in ${main_ref} ($(guard_git rev-parse "$main_ref"))."
}

# Refuse to run a stable promotion from a temporary release branch.
# Allowed dispatch refs: the pre-release tag itself, refs/heads/beta, refs/heads/main.
# The release commit always comes from refs/tags/<existing_tag>, never branch HEAD,
# so main may safely be ahead of the pre-release tag with docs/tooling commits.
guard_check_dispatch_ref() {
    local github_ref="$1" existing_tag="$2" target_commit="$3"

    case "$github_ref" in
        "refs/tags/${existing_tag}")
            guard_log "Promotion dispatched from pre-release tag ${existing_tag}."
            ;;
        refs/heads/main|refs/heads/beta)
            guard_log "Promotion dispatched from branch ${github_ref#refs/heads/}; release commit comes from ${existing_tag}."
            ;;
        *)
            guard_fail "Promotion must be dispatched from ${existing_tag}, beta, or main (got '${github_ref}')."
            return 1
            ;;
    esac

    if ! guard_git rev-parse --verify "${target_commit}^{commit}" >/dev/null 2>&1; then
        guard_fail "Target commit ${target_commit} is not a commit"
        return 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    subcommand="${1:-}"
    shift || true
    case "$subcommand" in
        verify-main-contains)
            guard_verify_main_contains "$@"
            ;;
        check-dispatch-ref)
            guard_check_dispatch_ref "$@"
            ;;
        *)
            echo "Usage: $0 {verify-main-contains|check-dispatch-ref} ..." >&2
            exit 2
            ;;
    esac
fi

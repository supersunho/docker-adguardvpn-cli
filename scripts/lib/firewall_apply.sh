#!/bin/bash
#
# AdGuard VPN -- Preventive firewall application (nft side effects)
#
# Applies a validated policy batch atomically and keeps a verified
# last-known-safe generation for fail-closed rollback.  Every function returns
# non-zero and leaves the previous generation intact on any failure.
#
# State is appuser-private (0700) and container-local by default.  Candidate
# and safe generations are JSON records published with write-temp+rename, so
# a reader never observes a partial record.  Each record carries the boot id,
# netns id, cgroup namespace id, selector and (when available) the mode /
# endpoint context that was live when the generation was applied.  Rollback
# refuses a record whose context no longer matches the current container.
#
# nft is executed through `sudo -n` when the process is not root and the
# system nft binary is used (the image grants appuser NOPASSWD sudo for the
# NET_ADMIN mutations the CLI itself needs).  A caller-supplied alternate
# binary is executed directly unless FW_APPLY_USE_SUDO=1 is set; tests set
# FW_APPLY_USE_SUDO=0.  Privilege failures and unsupported-kernel failures are
# classified separately so the caller can report the real cause.
#
# Depends on firewall_policy.sh for validation and rendering.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/firewall_apply.sh
#   fw_apply_prepare_state
#   fw_apply_install "$batch" "$table" "$chain"

# Runtime configuration.  These are read at call time so callers (and tests)
# can override them after sourcing this file.
_fw_apply_state_dir() {
    if [ -n "${FW_APPLY_STATE_DIR:-}" ]; then
        printf '%s' "$FW_APPLY_STATE_DIR"
    else
        printf '%s' "${FW_ENDPOINTS_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/home/appuser}/.local/state}/adguardvpn-cli/firewall}"
    fi
}
_fw_apply_nft() { printf '%s' "${FW_APPLY_NFT:-nft}"; }

# Last nft failure classification: privilege | kernel | unknown (empty on
# success).  Exported so callers and tests can distinguish "appuser cannot
# reach netlink" from "this kernel cannot enforce socket cgroupv2".
FW_APPLY_LAST_ERROR_CLASS="${FW_APPLY_LAST_ERROR_CLASS:-}"

# Non-zero while the commit-boundary recovery is repairing the live table.  It
# keeps recovery non-recursive when the isolation install itself fails.
_FW_APPLY_RECOVERING="${_FW_APPLY_RECOVERING:-0}"

# _fw_apply_log — route messages through log() when available.
_fw_apply_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

# Portable file mode / owner helpers (GNU stat first, BSD stat fallback).
_fw_apply_stat_mode() {
    stat -Lc '%a' "$1" 2>/dev/null || stat -Lf '%Lp' "$1" 2>/dev/null
}
_fw_apply_stat_uid() {
    stat -Lc '%u' "$1" 2>/dev/null || stat -Lf '%u' "$1" 2>/dev/null
}

# _fw_apply_use_sudo — true when nft must run through the image's NOPASSWD
# sudo rule.  Root runs nft directly.  A custom FW_APPLY_NFT is treated as a
# caller-provided/test binary and runs directly; force the privilege path with
# FW_APPLY_USE_SUDO=1 when a custom path still needs root.
_fw_apply_use_sudo() {
    local uid nft
    uid=$(id -u 2>/dev/null) || return 1
    [ "$uid" -ne 0 ] || return 1
    case "${FW_APPLY_USE_SUDO:-auto}" in
        0|false|no) return 1 ;;
        1|true|yes) return 0 ;;
    esac
    nft=$(_fw_apply_nft)
    [ "$nft" = "nft" ] || return 1
    return 0
}

# _fw_apply_nft_exec <args...> — the single nft execution point.
_fw_apply_nft_exec() {
    local nft
    nft=$(_fw_apply_nft)
    if _fw_apply_use_sudo; then
        sudo -n -- "$nft" "$@"
    else
        "$nft" "$@"
    fi
}

_fw_apply_require_jq() {
    command -v jq >/dev/null 2>&1 || {
        _fw_apply_log ERROR "jq is required for firewall generation state"
        return 1
    }
    return 0
}

# _fw_apply_classify_error <text> — set FW_APPLY_LAST_ERROR_CLASS.  The
# privilege patterns deliberately come first: netlink EPERM is reported as
# "cache initialization failed: Operation not permitted" and must not be
# mistaken for a kernel capability gap.
_fw_apply_classify_error() {
    local text="${1:-}"
    case "$text" in
        *"a password is required"*|*"sudo:"*|*"Operation not permitted"*|*"Permission denied"*|*"cache initialization failed"*)
            FW_APPLY_LAST_ERROR_CLASS=privilege
            ;;
        *"No such file or directory"*|*"Protocol not supported"*|*"not supported"*|*"unknown expression"*)
            FW_APPLY_LAST_ERROR_CLASS=kernel
            ;;
        *)
            FW_APPLY_LAST_ERROR_CLASS=unknown
            ;;
    esac
    export FW_APPLY_LAST_ERROR_CLASS
    return 0
}

# fw_apply_require_nft — fail closed when nft(8) or its privilege path is
# unavailable.
fw_apply_require_nft() {
    command -v "$(_fw_apply_nft)" >/dev/null 2>&1 || {
        _fw_apply_log ERROR "nft binary not found; preventive firewall unavailable"
        return 1
    }
    if _fw_apply_use_sudo; then
        command -v sudo >/dev/null 2>&1 || {
            FW_APPLY_LAST_ERROR_CLASS=privilege
            export FW_APPLY_LAST_ERROR_CLASS
            _fw_apply_log ERROR "sudo is unavailable for the nft privilege path"
            return 1
        }
    fi
    return 0
}

# fw_apply_preflight — kernel capability gate.  ENOENT on the socket
# expression means the kernel cannot enforce cgroup identity: refuse, never
# fall back to UID or destination-only rules.  EPERM is a privilege failure,
# not a kernel limitation.
fw_apply_preflight() {
    local level="${FW_MODE_CGROUP_LEVEL:-${FW_POLICY_CGROUP_LEVEL:-0}}"
    local path="${FW_MODE_CGROUP_PATH:-${FW_POLICY_CGROUP_PATH:-.}}"
    local out rc

    FW_APPLY_LAST_ERROR_CLASS=""
    fw_apply_require_nft || return 1

    out=$(_fw_apply_nft_exec -c -f - <<EOF 2>&1
table inet fw_preflight {
    chain out {
        type filter hook output priority ${FW_POLICY_PRIORITY:-0}; policy accept;
        socket cgroupv2 level $level "$path" counter accept
    }
}
EOF
) || rc=$?
    rc=${rc:-0}
    if [ "$rc" -ne 0 ]; then
        _fw_apply_classify_error "$out"
        case "$FW_APPLY_LAST_ERROR_CLASS" in
            privilege)
                _fw_apply_log ERROR "nft privilege failure (sudo -n / NET_ADMIN): $out"
                ;;
            kernel)
                _fw_apply_log ERROR "nft kernel capability failure: socket cgroupv2 unsupported: $out"
                ;;
            *)
                _fw_apply_log ERROR "nft preflight failed (rc=$rc): $out"
                ;;
        esac
        return 1
    fi
    return 0
}

# _fw_apply_prepare_dir <dir> — create an appuser-private state directory.
# Every failure is explicit: a state directory that cannot be created, owned
# or protected must never be treated as an empty store.
_fw_apply_prepare_dir() {
    local dir="${1:-}" old_umask mode uid
    [ -n "$dir" ] || {
        _fw_apply_log ERROR "state directory path is empty"
        return 1
    }
    if [ -L "$dir" ]; then
        _fw_apply_log ERROR "state directory is a symlink: $dir"
        return 1
    fi

    old_umask=$(umask)
    umask 077
    if ! mkdir -p "$dir"; then
        umask "$old_umask"
        _fw_apply_log ERROR "cannot create state directory: $dir"
        return 1
    fi
    umask "$old_umask"

    if [ ! -d "$dir" ] || [ -L "$dir" ]; then
        _fw_apply_log ERROR "state path is not a real directory: $dir"
        return 1
    fi
    chmod 0700 "$dir" || {
        _fw_apply_log ERROR "cannot set state directory mode 0700: $dir"
        return 1
    }
    mode=$(_fw_apply_stat_mode "$dir") || mode=""
    [ "$mode" = "700" ] || {
        _fw_apply_log ERROR "state directory mode is not 0700: $dir ($mode)"
        return 1
    }
    uid=$(_fw_apply_stat_uid "$dir") || uid=""
    [ "$uid" = "$(id -u)" ] || {
        _fw_apply_log ERROR "state directory is not owned by the current user: $dir"
        return 1
    }
    return 0
}

# fw_apply_prepare_state — public state preparation used by every writer and
# by the parent runtime before the kernel gate.
fw_apply_prepare_state() {
    _fw_apply_prepare_dir "$(_fw_apply_state_dir)"
}

# fw_apply_table_exists <table> — structural presence check without counters.
# A permission failure is recorded in FW_APPLY_LAST_ERROR_CLASS so callers do
# not mistake "cannot inspect" for "absent" and render a create-only batch.
fw_apply_table_exists() {
    local out rc
    out=$(_fw_apply_nft_exec list table inet "$1" 2>&1) || rc=$?
    rc=${rc:-0}
    if [ "$rc" -eq 0 ]; then
        return 0
    fi
    _fw_apply_classify_error "$out"
    return 1
}

# _fw_apply_sha256 — portable sha256 of stdin.  macOS ships `shasum`,
# Ubuntu/RHEL ship `sha256sum`; pick whichever exists.
_fw_apply_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | cut -d' ' -f1
    else
        return 1
    fi
}

# fw_apply_hash <table> — counter-independent structural hash of the live
# table.  `nft -s` is already stateless, but a table listed with `-a` carries
# `counter packets N bytes N` inline; only the counter values are normalised
# so a rule that happens to carry counters is still part of the hash.
fw_apply_hash() {
    local dump
    dump=$(_fw_apply_nft_exec -s list table inet "$1" 2>/dev/null) || return 1
    printf '%s\n' "$dump" \
        | sed -E 's/counter[[:space:]]+packets[[:space:]]+[0-9]+[[:space:]]+bytes[[:space:]]+[0-9]+/counter/g' \
        | _fw_apply_sha256
}

# _fw_apply_generation — 128-bit hex nonce for one immutable generation.
_fw_apply_generation() {
    local generation
    generation=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || generation=""
    [ "${#generation}" -eq 32 ] || return 1
    printf '%s' "$generation"
}

# Identity helpers.  When firewall_lifecycle.sh is loaded its injectable
# helpers are reused so unit tests and the runtime observe one definition.
_fw_apply_boot_id() {
    if declare -F fw_lifecycle_boot_id >/dev/null 2>&1; then
        fw_lifecycle_boot_id 2>/dev/null || true
    else
        cat /proc/sys/kernel/random/boot_id 2>/dev/null || true
    fi
}
_fw_apply_netns_id() {
    if declare -F fw_lifecycle_netns >/dev/null 2>&1; then
        fw_lifecycle_netns 2>/dev/null || true
    else
        stat -Lc '%d %i' /proc/self/ns/net 2>/dev/null || true
    fi
}
_fw_apply_cgroup_ns_id() {
    if declare -F fw_lifecycle_cgroup_ns >/dev/null 2>&1; then
        fw_lifecycle_cgroup_ns 2>/dev/null || true
    else
        stat -Lc '%d %i' /proc/self/ns/cgroup 2>/dev/null || true
    fi
}
_fw_apply_selector() {
    if declare -F fw_lifecycle_selector >/dev/null 2>&1; then
        fw_lifecycle_selector 2>/dev/null
    else
        printf 'cgroupv2 level %s "%s"' \
            "${FW_MODE_CGROUP_LEVEL:-${FW_POLICY_CGROUP_LEVEL:-0}}" \
            "${FW_MODE_CGROUP_PATH:-${FW_POLICY_CGROUP_PATH:-.}}"
    fi
}
_fw_apply_mode_context() {
    if declare -F fw_mode_context_current >/dev/null 2>&1; then
        fw_mode_context_current 2>/dev/null || true
    fi
}

# _fw_apply_context_json — canonical context snapshot.  The mode/endpoint
# context is optional (A owns fw_mode_context_current); the immutable boot,
# netns and cgroup namespace identities plus the selector are always recorded.
_fw_apply_context_json() {
    local boot netns cgroup_ns selector mode_context
    _fw_apply_require_jq || return 1
    boot=$(_fw_apply_boot_id)
    netns=$(_fw_apply_netns_id)
    cgroup_ns=$(_fw_apply_cgroup_ns_id)
    selector=$(_fw_apply_selector) || return 1
    mode_context=$(_fw_apply_mode_context)
    jq -cn \
        --arg schema "fw-context/v1" \
        --arg boot_id "$boot" \
        --arg netns "$netns" \
        --arg cgroup_ns "$cgroup_ns" \
        --arg selector "$selector" \
        --arg mode_context "$mode_context" \
        '{schema: $schema, boot_id: $boot_id, netns: $netns,
          cgroup_ns: $cgroup_ns, selector: $selector,
          mode_context: $mode_context}'
}

# fw_apply_context — public context snapshot used by tests and callers.
fw_apply_context() {
    _fw_apply_context_json
}

# _fw_apply_context_matches <stored_json> — every recorded field must still
# match.  A changed netns/boot/cgroup namespace/selector/mode context makes a
# generation ineligible for promotion or rollback.
_fw_apply_context_matches() {
    local stored="${1:-}" current field want got schema
    schema=$(printf '%s' "$stored" | jq -r '.schema // ""' 2>/dev/null) || return 1
    [ "$schema" = "fw-context/v1" ] || {
        _fw_apply_log ERROR "stored firewall context has an unsupported schema"
        return 1
    }
    current=$(_fw_apply_context_json) || return 1
    for field in boot_id netns cgroup_ns selector mode_context; do
        want=$(printf '%s' "$stored" | jq -r --arg f "$field" '.[$f] // ""' 2>/dev/null) || return 1
        got=$(printf '%s' "$current" | jq -r --arg f "$field" '.[$f] // ""' 2>/dev/null) || return 1
        if [ "$want" != "$got" ]; then
            _fw_apply_log ERROR "firewall generation context mismatch: $field"
            return 1
        fi
    done
    return 0
}

# _fw_apply_build_record — compact immutable generation JSON.
_fw_apply_build_record() {
    local generation="$1" table="$2" chain="$3" policy_hash="$4"
    local live_hash="$5" batch="$6" context="$7" verified="$8"
    local created_at
    [[ "$generation" =~ ^[0-9a-f]{32}$ ]] || return 1
    [[ "$policy_hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    [[ "$live_hash" =~ ^[0-9a-f]{64}$ ]] || return 1
    [ -n "$table" ] && [ -n "$chain" ] && [ -n "$batch" ] || return 1
    created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || return 1
    _fw_apply_require_jq || return 1
    jq -cn \
        --arg schema "fw-generation/v1" \
        --arg generation "$generation" \
        --arg created_at "$created_at" \
        --arg table "$table" \
        --arg chain "$chain" \
        --arg policy_sha256 "$policy_hash" \
        --arg live_sha256 "$live_hash" \
        --arg batch "$batch" \
        --argjson context "$context" \
        --argjson verified "$verified" \
        '{schema: $schema, generation: $generation, created_at: $created_at,
          table: $table, chain: $chain, policy_sha256: $policy_sha256,
          live_sha256: $live_sha256, verified: $verified, batch: $batch,
          context: $context}'
}

# _fw_apply_read_record <path> — validate and print a generation record.  A
# symlink, malformed JSON or missing required field is a hard failure.
_fw_apply_read_record() {
    local path="$1" json
    if [ ! -f "$path" ] || [ -L "$path" ]; then
        _fw_apply_log ERROR "generation record missing or unsafe: $path"
        return 1
    fi
    json=$(cat "$path") || {
        _fw_apply_log ERROR "cannot read generation record: $path"
        return 1
    }
    if ! printf '%s' "$json" | jq -e '
        .schema == "fw-generation/v1" and
        (.generation | type) == "string" and (.generation | test("^[0-9a-f]{32}$")) and
        (.table | type) == "string" and (.table | length) > 0 and
        (.chain | type) == "string" and (.chain | length) > 0 and
        (.policy_sha256 | type) == "string" and (.policy_sha256 | test("^[0-9a-f]{64}$")) and
        (.live_sha256 | type) == "string" and (.live_sha256 | test("^[0-9a-f]{64}$")) and
        (.batch | type) == "string" and (.batch | length) > 0 and
        (.context | type) == "object" and
        (.verified | type) == "boolean"
    ' >/dev/null 2>&1; then
        _fw_apply_log ERROR "invalid generation record: $path"
        return 1
    fi
    printf '%s' "$json"
}

# _fw_apply_publish_file <path> <content> — atomic write-temp+rename with
# symlink and permission protection.  Never silently ignores a write error.
_fw_apply_publish_file() {
    local path="$1" content="$2" tmp parent="${1%/*}"
    if [ -L "$parent" ] || [ -L "$path" ]; then
        _fw_apply_log ERROR "refusing to publish through a symlink: $path"
        return 1
    fi
    tmp=$(mktemp "${path}.tmp.XXXXXX") || {
        _fw_apply_log ERROR "cannot create temporary state file for: $path"
        return 1
    }
    if ! chmod 0600 "$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_apply_log ERROR "cannot protect temporary state file: $tmp"
        return 1
    fi
    if ! printf '%s' "$content" >"$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_apply_log ERROR "cannot write state file: $path"
        return 1
    fi
    if ! mv -f "$tmp" "$path"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_apply_log ERROR "cannot publish state file: $path"
        return 1
    fi
    if [ ! -f "$path" ] || [ -L "$path" ]; then
        _fw_apply_log ERROR "published state path is not a regular file: $path"
        return 1
    fi
    return 0
}

# _fw_apply_publish_pair <json_path> <batch_path> <json> <batch> — publish
# the JSON commit marker and its compatibility batch projection.  The JSON
# record is authoritative; if its publication fails the previous batch
# projection is restored so the store never advertises a generation that was
# not committed.
_fw_apply_publish_pair() {
    local json_path="$1" batch_path="$2" json="$3" batch="$4" old_batch=""
    if [ -f "$json_path" ] && [ ! -L "$json_path" ]; then
        old_batch=$(jq -r '.batch // empty' "$json_path" 2>/dev/null) || old_batch=""
    fi
    _fw_apply_publish_file "$batch_path" "$batch" || return 1
    if ! _fw_apply_publish_file "$json_path" "$json"; then
        if [ -n "$old_batch" ]; then
            _fw_apply_publish_file "$batch_path" "$old_batch" \
                || _fw_apply_log ERROR "could not restore previous batch projection: $batch_path"
        else
            rm -f "$batch_path" 2>/dev/null \
                || _fw_apply_log ERROR "could not remove new batch projection: $batch_path"
        fi
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Commit boundary
# ---------------------------------------------------------------------------
#
# fw_apply_install, fw_apply_verify and fw_apply_rollback cross a commit
# boundary when `nft -f` accepts the batch: from that instant the live table is
# whatever the kernel built, and a later failure (hashing the counter-free dump,
# building or publishing the generation record, re-checking the rollback hash)
# can no longer be undone by returning an error.  A caller that only saw the
# return code would keep running with a live policy and a state record that
# disagree -- the "applied but not recorded" window this layer must never leave
# behind.
#
# The contract for every post-commit failure is therefore explicit:
#
#   1. restore — reinstall the last-known-safe generation when one is eligible
#      (fw_apply_rollback).  The live table is then the verified previous
#      policy again and the existing last-safe record already describes it.
#   2. isolate — when no eligible safe generation exists, or the restore itself
#      fails, atomically replace the table with the verified minimal isolation
#      policy (fw_apply_install_isolation).  Isolation is recorded as a
#      candidate and never promoted to last-known-safe: it is the emergency
#      floor, not a service generation, so readiness stays closed until a real
#      mode generation is installed and verified again.
#   3. report — when neither succeeds, state at ERROR that the live table is
#      unconfirmed and that the host must stop the workloads sharing this
#      network namespace.
#
# The operation still returns failure in every one of those cases: it failed
# even though the live policy was repaired.
#
# fw_apply_verify deliberately stays outside this recovery.  It only promotes
# metadata for a table it has just hash-verified, so a failed promotion leaves
# the verified (never weaker) generation live, admission closed by the missing
# safe record and the candidate intact for inspection.  Reverting a verified
# generation there would widen the window instead of closing it.

# _fw_apply_isolation_batch — print the minimal isolation batch.  The owned
# chain is rendered with `policy drop`, so these four rules are the entire
# allow set: the trusted gateway cgroup may use the loopback namespace (DNS
# proxy, daemon IPC, reverse-NATed replies) and nothing else may leave the
# container.  The batch is a fixed, self-contained constant on purpose:
# isolation must not depend on the mode/endpoint context that just failed, and
# it must be strictly narrower than every service policy so recovery can never
# downgrade protection.
_fw_apply_isolation_batch() {
    printf '%s\n' \
        "id=isolation-lo-tcp-v4 class=loopback-service proto=tcp family=ipv4 dst=any ports=any iface=loopback identity=control-cgroup stage=BOOTSTRAP guard=service-scope conntrack=none" \
        "id=isolation-lo-udp-v4 class=loopback-service proto=udp family=ipv4 dst=any ports=any iface=loopback identity=control-cgroup stage=BOOTSTRAP guard=service-scope conntrack=none" \
        "id=isolation-lo-tcp-v6 class=loopback-service proto=tcp family=ipv6 dst=any ports=any iface=loopback identity=control-cgroup stage=BOOTSTRAP guard=service-scope conntrack=none" \
        "id=isolation-lo-udp-v6 class=loopback-service proto=udp family=ipv6 dst=any ports=any iface=loopback identity=control-cgroup stage=BOOTSTRAP guard=service-scope conntrack=none"
}

# ---------------------------------------------------------------------------
# Minimal isolation variants
# ---------------------------------------------------------------------------
#
# The minimal isolation policy has two renderings.  `cgroup` is the default and
# keeps the same identity boundary as a service generation: only the trusted
# gateway cgroup may use the loopback namespace.  `cgroup-free` removes the
# `socket cgroupv2` predicate and keeps the `oifname "lo"` match, so a kernel
# that cannot evaluate the socket expression can still be put behind a
# `policy drop` chain.  The fallback is strictly narrower than any service
# policy and is installed only when the kernel proves it cannot evaluate the
# cgroup selector; it is never used for a service generation (the mode gate
# keeps refusing those, so admission never opens on such a kernel).

# FW_APPLY_SOCKET_CGROUP — memoized probe: "" not probed, 1 supported,
# 0 unsupported.  Kernel capabilities are fixed for the life of the container,
# so the probe runs at most once per process.  Tests may pre-set it to skip the
# probe (unset it to probe again).
FW_APPLY_SOCKET_CGROUP="${FW_APPLY_SOCKET_CGROUP:-}"

# fw_apply_socket_cgroup_supported — true when nft(8) can evaluate
# `socket cgroupv2` on this kernel.  The probe is the preflight expression
# itself, so the mode gate and the isolation fallback can never disagree about
# what "supported" means.  A privilege failure is not evidence about the
# kernel: it is never cached as "unsupported".
fw_apply_socket_cgroup_supported() {
    case "${FW_APPLY_SOCKET_CGROUP:-}" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    if fw_apply_preflight >/dev/null 2>&1; then
        FW_APPLY_SOCKET_CGROUP=1
        return 0
    fi
    if [ "${FW_APPLY_LAST_ERROR_CLASS:-}" = "privilege" ]; then
        # nft never reached the kernel; the apply that follows reports the real
        # cause.  Do not cache an answer the kernel did not give.
        return 1
    fi
    FW_APPLY_SOCKET_CGROUP=0
    return 1
}

# _fw_apply_has_cgroup_selector <text> — true when any line carries the socket
# cgroup selector.
_fw_apply_has_cgroup_selector() {
    case "${1:-}" in
        *"socket cgroupv2"*) return 0 ;;
    esac
    return 1
}

# _fw_apply_strip_cgroup_selector <rendered> — print the rendered isolation
# batch with the cgroup predicate removed from every allow rule.  This is a
# subtraction from the policy layer's own output, not a second renderer: the
# rules keep their id, comment, interface, family, protocol and counter, and
# the only removed term is the one the kernel cannot evaluate.  A line that
# cannot be stripped unambiguously (a selector with an unexpected shape, or a
# residue after the substitution) fails the render closed.
_fw_apply_strip_cgroup_selector() {
    local rendered="${1:-}" line stripped out="" count=0
    rendered="${rendered%$'\n'}"
    while IFS= read -r line; do
        case "$line" in
            *"socket cgroupv2"*)
                stripped=$(printf '%s\n' "$line" |
                    sed -E 's/[[:space:]]+socket cgroupv2 level [0-9]+ "[^"]*"//') || return 1
                if [ -z "$stripped" ] || [ "$stripped" = "$line" ]; then
                    return 1
                fi
                if _fw_apply_has_cgroup_selector "$stripped"; then
                    return 1
                fi
                out+="${stripped}"$'\n'
                count=$((count + 1))
                ;;
            *) out+="${line}"$'\n' ;;
        esac
    done <<<"$rendered"
    [ "$count" -gt 0 ] || return 1
    printf '%s' "$out"
}

# _fw_apply_isolation_render <table> <chain> <exists> <variant> — render the
# minimal isolation batch for one variant.  The loopback role is pinned so a
# fresh recovery shell without an interface map still renders the intended
# policy, and the caller's map is restored afterwards.
_fw_apply_isolation_render() {
    local table="$1" chain="$2" exists="$3" variant="$4" batch rendered rc
    local saved_loopback="" had_loopback=0

    batch=$(_fw_apply_isolation_batch) || return 1
    if [ -n "${FW_POLICY_IFACE[loopback]+x}" ]; then
        had_loopback=1
        saved_loopback="${FW_POLICY_IFACE[loopback]}"
    fi
    FW_POLICY_IFACE[loopback]="lo"
    rendered=$(fw_policy_render "$table" "$chain" "$batch" "$exists")
    rc=$?
    if [ "$had_loopback" -eq 1 ]; then
        FW_POLICY_IFACE[loopback]="$saved_loopback"
    else
        unset 'FW_POLICY_IFACE[loopback]'
    fi
    [ "$rc" -eq 0 ] || return 1

    case "$variant" in
        cgroup)
            printf '%s\n' "$rendered"
            ;;
        cgroup-free)
            _fw_apply_strip_cgroup_selector "$rendered" || {
                _fw_apply_log ERROR "could not render the cgroup-free minimal isolation policy"
                return 1
            }
            ;;
        *)
            _fw_apply_log ERROR "unknown minimal isolation policy variant: $variant"
            return 1
            ;;
    esac
}

# _fw_apply_isolation_apply <rendered> — apply one rendered isolation batch in
# a single transaction.  Publishes the outcome through
# _FW_APPLY_ISOLATION_OUT / _FW_APPLY_ISOLATION_RC for the caller's log line and
# classifies the failure.
_FW_APPLY_ISOLATION_OUT=""
_FW_APPLY_ISOLATION_RC=0
_fw_apply_isolation_apply() {
    local rendered="$1" out rc=0
    out=$(printf '%s\n' "$rendered" | _fw_apply_nft_exec -f - 2>&1) || rc=$?
    rc=${rc:-0}
    _FW_APPLY_ISOLATION_OUT="$out"
    _FW_APPLY_ISOLATION_RC="$rc"
    if [ "$rc" -ne 0 ]; then
        _fw_apply_classify_error "$out"
        return 1
    fi
    return 0
}

# _fw_apply_extract_chain <listing> <chain> — print one chain block out of an
# nft listing or a rendered batch.  Nothing is printed when that chain is not in
# the listing.
_fw_apply_extract_chain() {
    local listing="$1" chain="$2"
    printf '%s\n' "$listing" | awk -v want="$chain" '
        inblock {
            print
            if ($0 ~ /^[[:space:]]*\}[[:space:]]*$/) exit
            next
        }
        {
            line = $0
            if (line !~ /^[[:space:]]*chain[[:space:]]/) next
            name = line
            sub(/^[[:space:]]*chain[[:space:]]+/, "", name)
            sub(/[[:space:]]*\{.*$/, "", name)
            if (name == want) { print; inblock = 1 }
        }
    '
}

# _fw_apply_chain_dump <table> <chain> — print the named chain block from the
# kernel dump, or nothing when the table or that chain is absent.  Confirming
# the emergency isolation must be scoped to the chain that was rendered: a
# `policy drop` in another chain (or another table) proves nothing, and a policy
# replaced between the apply and the read-back must not look healthy.
_fw_apply_chain_dump() {
    local table="$1" chain="$2" dump
    dump=$(_fw_apply_nft_exec -s list table inet "$table" 2>&1) || return 1
    _fw_apply_extract_chain "$dump" "$chain"
}

# _fw_apply_accept_rules — normalize the accept rules of one chain block so a
# rendered expectation and a kernel listing can be compared as rule sets:
# counter values erased, the layer-4 protocol written canonically, horizontal
# whitespace collapsed, trailing semicolons dropped, accept rules only (the
# chain's `policy` line excluded), sorted.
#
# The protocol is canonicalized because a real `nft -s list` prints the protocol
# *number* the kernel stores (`meta l4proto tcp` reads back as `meta l4proto 6`,
# `udp` as `17`) while the renderer writes the name.  Both sides go through this
# function, so the mapping is the same on both and cannot hide a wider rule: a
# rule that drops the protocol term, switches it or changes the interface still
# differs.  Names map one-to-one onto their numbers, so no two distinct rules
# collapse into the same line.
#
# Comments are part of the compared line on purpose: dropping a comment is a
# change to the rule that was rendered.  The comparison never keys on a comment
# prefix or on a rule id, so an accept that keeps its id and comment but widens
# its match (no interface, both families, any port) is still a different line.
_fw_apply_accept_rules() {
    sed -E '
        s/counter[[:space:]]+packets[[:space:]]+[0-9]+[[:space:]]+bytes[[:space:]]+[0-9]+/counter/g
        s/(^| )meta l4proto tcp( |$)/\1meta l4proto 6\2/g
        s/(^| )meta l4proto udp( |$)/\1meta l4proto 17\2/g
        s/(^| )meta l4proto icmpv6( |$)/\1meta l4proto 58\2/g
        s/(^| )meta l4proto icmp( |$)/\1meta l4proto 1\2/g
        s/[[:blank:]]+/ /g
        s/^ //
        s/ $//
        s/;$//
    ' | grep -E '(^| )accept( |$)' | grep -v 'policy ' | LC_ALL=C sort
}

# fw_apply_install_isolation_kernel <table> [chain] — install the minimal
# isolation policy with a single `nft -f` transaction and confirm it from the
# kernel dump.  Deliberately free of the state store, jq, generation records and
# the mode layer: isolation must not be skipped because the state directory is
# unusable, unwritable or replaced by a symlink.  That combination (integrity
# loss plus a broken state store) is exactly when the container would otherwise
# be left with no policy at all.
#
# Two variants are rendered (see _fw_apply_isolation_render).  The cgroup
# variant is used whenever the preflight proves the kernel can evaluate the
# socket expression.  When it cannot -- or when the apply itself is rejected
# with a kernel-class error on a batch that carries the selector -- the
# cgroup-free variant is rendered and applied instead, and the read-back
# compares the rule set of the variant that was actually installed.  That
# comparison is never relaxed: a widened accept, a dropped comment or an extra
# rule still fails the confirmation.
#
# Dependencies that remain, and why they are safe:
#   * the policy layer (validate/render) is the only source of the rule grammar,
#     so the batch always goes through the same gate as a normal generation;
#   * the rendered loopback role is pinned to "lo" below, so a caller without an
#     interface map still gets the intended policy instead of an inert one;
#   * the cgroup selector, DNS port and hook priority keep their documented
#     defaults.  Only the *allow* rules are affected if a fresh shell disagrees
#     with the configured values (they then match nothing, i.e. stricter), and
#     the embedded-DNS line is a drop: neither can weaken the denial.
fw_apply_install_isolation_kernel() {
    local table="${1:-adguardvpn_fw}" chain="${2:-output}"
    local batch rendered live expected actual missing extra
    local exists=false variant selector_seen=0
    [ -n "$table" ] && [ -n "$chain" ] || return 1

    FW_APPLY_LAST_ERROR_CLASS=""
    batch=$(_fw_apply_isolation_batch) || return 1
    fw_policy_reset_errors
    fw_policy_validate_batch "$batch" || {
        _fw_apply_log ERROR "isolation policy rejected: $(fw_policy_errors | tr '\n' ';')"
        return 1
    }
    fw_apply_require_nft || return 1

    if fw_apply_table_exists "$table"; then
        exists=true
    elif [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
        _fw_apply_log ERROR "cannot inspect the owned table without nft privileges; refusing to render a create-only isolation batch"
        return 1
    fi

    if fw_apply_socket_cgroup_supported; then
        variant="cgroup"
    else
        variant="cgroup-free"
        _fw_apply_log WARN "kernel lacks nft socket cgroup support; using the cgroup-free minimal isolation policy (loopback allows without a cgroup selector)"
    fi

    rendered=$(_fw_apply_isolation_render "$table" "$chain" "$exists" "$variant") || return 1
    if _fw_apply_has_cgroup_selector "$rendered"; then
        selector_seen=1
    fi

    expected=$(_fw_apply_extract_chain "$rendered" "$chain" | _fw_apply_accept_rules)
    [ -n "$expected" ] || {
        _fw_apply_log ERROR "rendered isolation batch has no accept rules in chain ${chain}; refusing to confirm it"
        return 1
    }

    if ! _fw_apply_isolation_apply "$rendered"; then
        # A kernel-class rejection of a batch that carries the selector is the
        # documented "this kernel cannot evaluate socket cgroupv2" signature
        # (ENOENT/ENOTSUP from nft).  Privilege and unknown failures are never
        # retried: they say nothing about the selector.
        if [ "$variant" = "cgroup" ] && [ "$selector_seen" -eq 1 ] &&
            [ "$FW_APPLY_LAST_ERROR_CLASS" = "kernel" ]; then
            _fw_apply_log WARN "the kernel rejected the cgroup selector of the minimal isolation policy (rc=${_FW_APPLY_ISOLATION_RC}); retrying with the cgroup-free variant: ${_FW_APPLY_ISOLATION_OUT}"
            FW_APPLY_SOCKET_CGROUP=0
            variant="cgroup-free"
            rendered=$(_fw_apply_isolation_render "$table" "$chain" "$exists" "$variant") || return 1
            if _fw_apply_has_cgroup_selector "$rendered"; then
                _fw_apply_log ERROR "the cgroup-free isolation batch still carries a cgroup selector; refusing to apply it"
                return 1
            fi
            expected=$(_fw_apply_extract_chain "$rendered" "$chain" | _fw_apply_accept_rules)
            [ -n "$expected" ] || {
                _fw_apply_log ERROR "rendered cgroup-free isolation batch has no accept rules in chain ${chain}; refusing to confirm it"
                return 1
            }
            if ! _fw_apply_isolation_apply "$rendered"; then
                _fw_apply_log ERROR "cgroup-free isolation apply failed (rc=${_FW_APPLY_ISOLATION_RC}, class=$FW_APPLY_LAST_ERROR_CLASS): ${_FW_APPLY_ISOLATION_OUT}"
                return 1
            fi
        else
            _fw_apply_log ERROR "isolation apply failed (rc=${_FW_APPLY_ISOLATION_RC}, class=$FW_APPLY_LAST_ERROR_CLASS, variant=$variant): ${_FW_APPLY_ISOLATION_OUT}"
            return 1
        fi
    fi

    # Confirm from the kernel, never from the store, and only for the chain that
    # was rendered: the chain must be a filter chain on the output hook and it
    # must deny by default.
    live=$(_fw_apply_chain_dump "$table" "$chain") || {
        _fw_apply_classify_error "$live"
        _fw_apply_log ERROR "isolation could not be read back from the kernel: $live"
        return 1
    }
    [ -n "$live" ] || {
        _fw_apply_log ERROR "isolation chain ${chain} is absent from table ${table} after the apply"
        return 1
    }
    case "$live" in
        *"type filter hook output"*) ;;
        *)
            _fw_apply_log ERROR "isolation chain ${chain} is not a filter chain on the output hook"
            return 1
            ;;
    esac
    case "$live" in
        *"policy drop"*) ;;
        *)
            _fw_apply_log ERROR "isolation chain ${chain} does not deny by default"
            return 1
            ;;
    esac

    # The read-back must confirm the variant that was installed: a cgroup-free
    # policy that read back a selector (or a cgroup policy that lost it) is not
    # the rule set that was rendered.
    if [ "$variant" = "cgroup-free" ]; then
        if _fw_apply_has_cgroup_selector "$live"; then
            _fw_apply_log ERROR "the cgroup-free isolation chain ${chain} read back a cgroup selector"
            return 1
        fi
    elif ! _fw_apply_has_cgroup_selector "$live"; then
        _fw_apply_log ERROR "the cgroup isolation chain ${chain} read back without its cgroup selector"
        return 1
    fi

    # The allow rules must be exactly the rendered set: same count, same bodies,
    # same comments.  Presence of a comment or of an `isolation-` id is not
    # evidence -- an accept that keeps its id while widening its match, or an
    # extra accept tagged with an isolation id, is a different rule set.
    actual=$(_fw_apply_accept_rules <<<"$live")
    if [ "$actual" != "$expected" ]; then
        missing=$(LC_ALL=C comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | head -3)
        extra=$(LC_ALL=C comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | head -3)
        _fw_apply_log ERROR "isolation allow rules in chain ${chain} do not match the rendered policy: missing [$(printf '%s' "$missing" | tr '\n' '|')] unexpected [$(printf '%s' "$extra" | tr '\n' '|')]"
        return 1
    fi
    FW_APPLY_LAST_ERROR_CLASS=""
    return 0
}

# fw_apply_install_isolation <table> <chain> — atomically switch the live table
# to the verified minimal isolation policy.  The recorded path is tried first
# (so a healthy store keeps a candidate generation with its hash read-back);
# when that fails for any reason -- most importantly a state store that cannot
# be written -- the kernel-only path above still installs and confirms the
# policy.  A confirmed kernel policy is reported as success even when it could
# not be recorded: the packets are denied, admission stays closed, and the
# unrecorded generation is never promoted to last-known-safe.
#
# The recorded path is skipped when the kernel cannot evaluate the cgroup
# selector: a generation can only be recorded through the validated batch, and
# a record whose rules differ from the batch it names would break
# fw_apply_verify's hash contract.  The kernel-only path then installs the
# cgroup-free variant instead of spending a transaction the kernel is known to
# reject.
fw_apply_install_isolation() {
    local table="${1:-}" chain="${2:-}" batch rc=1 saved="${_FW_APPLY_RECOVERING:-0}"

    [ -n "$table" ] && [ -n "$chain" ] || return 1
    batch=$(_fw_apply_isolation_batch) || return 1

    # Isolation is itself a recovery step: a failure while installing it must
    # never start a nested restore/isolation cycle.
    _FW_APPLY_RECOVERING=1
    if fw_apply_socket_cgroup_supported; then
        if fw_apply_install "$batch" "$table" "$chain"; then
            rc=0
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        if fw_apply_install_isolation_kernel "$table" "$chain"; then
            _fw_apply_log WARN "isolation policy is installed and confirmed in the kernel but could not be recorded; admission stays closed"
            rc=0
        else
            _fw_apply_log ERROR "could not install the minimal isolation policy in the kernel — the host must stop the workloads that share this network namespace"
            rc=1
        fi
    fi
    _FW_APPLY_RECOVERING="$saved"
    return "$rc"
}

# _fw_apply_commit_recovery <table> <chain> <stage> <restore_safe>
# Repair the live table after a post-commit failure.  Returns 0 when the
# container is left in a verified protective state (previous generation or
# isolation), 1 when neither could be established.
_fw_apply_commit_recovery() {
    local table="$1" chain="$2" stage="$3" restore_safe="${4:-1}"
    local saved="${_FW_APPLY_RECOVERING:-0}" class="${FW_APPLY_LAST_ERROR_CLASS:-}"

    _FW_APPLY_RECOVERING=1
    if [ "$restore_safe" = "1" ] && fw_apply_rollback "$table" "$chain" >/dev/null; then
        _FW_APPLY_RECOVERING="$saved"
        FW_APPLY_LAST_ERROR_CLASS="$class"
        export FW_APPLY_LAST_ERROR_CLASS
        _fw_apply_log ERROR "commit boundary: ${stage} failed after the kernel accepted the batch; the verified previous generation was reinstalled"
        return 0
    fi
    if fw_apply_install_isolation "$table" "$chain" >/dev/null; then
        _FW_APPLY_RECOVERING="$saved"
        FW_APPLY_LAST_ERROR_CLASS="$class"
        export FW_APPLY_LAST_ERROR_CLASS
        _fw_apply_log ERROR "commit boundary: ${stage} failed after the kernel accepted the batch; the verified minimal isolation policy is live and admission stays closed"
        return 0
    fi
    _FW_APPLY_RECOVERING="$saved"
    FW_APPLY_LAST_ERROR_CLASS="$class"
    export FW_APPLY_LAST_ERROR_CLASS
    _fw_apply_log ERROR "commit boundary: ${stage} failed after the kernel accepted the batch and neither the previous generation nor the isolation policy could be confirmed; stop the workloads that share this network namespace"
    return 1
}

# _fw_apply_commit_failure <table> <chain> <stage> <restore_safe>
# Entry point for the post-commit failure paths.  Recovery never nests: a
# failure raised while isolating is reported as unconfirmed instead of starting
# another restore/isolation cycle.
_fw_apply_commit_failure() {
    local table="$1" chain="$2" stage="$3" restore_safe="${4:-1}"
    if [ "${_FW_APPLY_RECOVERING:-0}" -ne 0 ]; then
        _fw_apply_log ERROR "commit boundary: ${stage} failed while recovering; the isolation policy is live but unconfirmed — stop the workloads that share this network namespace if protection cannot be verified"
        return 1
    fi
    _fw_apply_commit_recovery "$table" "$chain" "$stage" "$restore_safe"
}

# fw_apply_install <batch> <table> <chain> — validate, render, apply in one
# transaction.  A failure before the commit leaves the previous table untouched;
# a failure after it repairs the table through the commit-boundary contract
# above (previous generation, else minimal isolation).  The applied generation
# becomes the candidate; it is promoted to last-known-safe only by
# fw_apply_verify after runtime verification.
fw_apply_install() {
    local batch="$1" table="${2:-adguardvpn_fw}" chain="${3:-output}"
    local rendered out rc dir exists=false context generation policy_hash live_hash json
    dir=$(_fw_apply_state_dir)

    FW_APPLY_LAST_ERROR_CLASS=""
    fw_policy_reset_errors
    fw_policy_validate_batch "$batch" || {
        _fw_apply_log ERROR "policy rejected: $(fw_policy_errors | tr '\n' ';')"
        return 1
    }

    fw_apply_prepare_state || return 1
    fw_apply_require_nft || return 1
    _fw_apply_require_jq || return 1

    context=$(_fw_apply_context_json) || {
        _fw_apply_log ERROR "could not capture the current firewall context"
        return 1
    }
    generation=$(_fw_apply_generation) || {
        _fw_apply_log ERROR "could not allocate a generation identifier"
        return 1
    }
    policy_hash=$(fw_policy_hash "$batch") || policy_hash=""
    [[ "$policy_hash" =~ ^[0-9a-f]{64}$ ]] || {
        _fw_apply_log ERROR "could not hash the policy batch"
        return 1
    }

    if fw_apply_table_exists "$table"; then
        exists=true
    elif [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
        _fw_apply_log ERROR "cannot inspect the owned table without nft privileges; refusing to render a create-only batch"
        return 1
    fi

    rendered=$(fw_policy_render "$table" "$chain" "$batch" "$exists") || return 1

    out=$(printf '%s\n' "$rendered" | _fw_apply_nft_exec -f - 2>&1) || rc=$?
    rc=${rc:-0}
    if [ "$rc" -ne 0 ]; then
        _fw_apply_classify_error "$out"
        _fw_apply_log ERROR "atomic apply failed (rc=$rc, class=$FW_APPLY_LAST_ERROR_CLASS); previous generation intact: $out"
        return 1
    fi

    # Record the candidate together with the structural hash of the table the
    # kernel accepted and the context it was applied in.  fw_apply_verify
    # re-checks both, so a candidate that was swapped, tampered with or
    # carried into a different netns cannot be promoted.
    live_hash=$(fw_apply_hash "$table") || {
        _fw_apply_log ERROR "applied table could not be hashed"
        _fw_apply_commit_failure "$table" "$chain" "post-apply hashing" 1
        return 1
    }
    json=$(_fw_apply_build_record "$generation" "$table" "$chain" \
        "$policy_hash" "$live_hash" "$batch" "$context" false) || {
        _fw_apply_log ERROR "could not build the candidate generation record"
        _fw_apply_commit_failure "$table" "$chain" "candidate record build" 1
        return 1
    }
    _fw_apply_publish_pair "$dir/candidate.json" "$dir/candidate.batch" "$json" "$batch" || {
        _fw_apply_log ERROR "could not publish the candidate generation"
        _fw_apply_commit_failure "$table" "$chain" "candidate record publication" 1
        return 1
    }
    FW_APPLY_LAST_ERROR_CLASS=""
    return 0
}

# fw_apply_verify <table> — runtime verification of the applied candidate.
# The candidate is promoted to last-known-safe only when the live table still
# hashes to the value recorded at install time, the batch still validates and
# the recorded context still matches this container.  Any mismatch leaves the
# previous safe generation untouched.
#
# A publication failure at the promotion step needs no live-table repair: the
# candidate was hash-verified immediately before it, so the live table is the
# verified generation, not an unconfirmed one.  Admission stays closed (the
# safe record still describes the older generation) and the candidate is kept
# for inspection; see the commit-boundary contract above.
fw_apply_verify() {
    local table="$1" dir json candidate policy_hash live_hash context
    local recorded_live recorded_table recorded_chain verified generation safe_json
    local candidate_policy_hash
    dir=$(_fw_apply_state_dir)

    FW_APPLY_LAST_ERROR_CLASS=""
    fw_apply_prepare_state || return 1
    _fw_apply_require_jq || return 1
    json=$(_fw_apply_read_record "$dir/candidate.json") || return 1

    verified=$(printf '%s' "$json" | jq -r '.verified') || return 1
    [ "$verified" = "false" ] || {
        _fw_apply_log ERROR "candidate record is already marked verified; refusing promotion"
        return 1
    }
    recorded_table=$(printf '%s' "$json" | jq -r '.table') || return 1
    recorded_chain=$(printf '%s' "$json" | jq -r '.chain') || return 1
    [ "$recorded_table" = "$table" ] || {
        _fw_apply_log ERROR "candidate table mismatch: $recorded_table != $table"
        return 1
    }

    candidate=$(printf '%s' "$json" | jq -j '.batch') || return 1
    policy_hash=$(printf '%s' "$json" | jq -r '.policy_sha256') || return 1
    candidate_policy_hash=$(fw_policy_hash "$candidate") || candidate_policy_hash=""
    [ "$policy_hash" = "$candidate_policy_hash" ] || {
        _fw_apply_log ERROR "candidate policy hash does not match its batch"
        return 1
    }
    fw_policy_reset_errors
    fw_policy_validate_batch "$candidate" || {
        _fw_apply_log ERROR "applied candidate is invalid; refusing promotion"
        return 1
    }

    context=$(printf '%s' "$json" | jq -c '.context') || return 1
    _fw_apply_context_matches "$context" || {
        _fw_apply_log ERROR "candidate context is stale; refusing promotion"
        return 1
    }
    fw_apply_require_nft || return 1

    fw_apply_table_exists "$table" || {
        if [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
            _fw_apply_log ERROR "cannot inspect the owned table without nft privileges; refusing promotion"
        else
            _fw_apply_log ERROR "owned firewall table absent; refusing promotion"
        fi
        return 1
    }
    live_hash=$(fw_apply_hash "$table") || {
        _fw_apply_log ERROR "live table could not be hashed; refusing promotion"
        return 1
    }
    recorded_live=$(printf '%s' "$json" | jq -r '.live_sha256') || return 1
    [ "$live_hash" = "$recorded_live" ] || {
        _fw_apply_log ERROR "live table does not match the applied candidate; refusing promotion"
        return 1
    }

    generation=$(printf '%s' "$json" | jq -r '.generation') || return 1
    safe_json=$(_fw_apply_build_record "$generation" "$table" "$recorded_chain" \
        "$policy_hash" "$live_hash" "$candidate" "$context" true) || {
        _fw_apply_log ERROR "could not build the safe generation record"
        return 1
    }
    _fw_apply_publish_pair "$dir/last-safe.json" "$dir/last-safe.batch" "$safe_json" "$candidate" || {
        _fw_apply_log ERROR "could not publish the safe generation; previous safe metadata intact"
        return 1
    }

    # The candidate is now superseded.  A failed cleanup must not invalidate
    # the safe generation that was just committed.
    rm -f "$dir/candidate.json" "$dir/candidate.batch" 2>/dev/null \
        || _fw_apply_log WARN "could not remove the superseded candidate projection"
    FW_APPLY_LAST_ERROR_CLASS=""
    return 0
}

# fw_apply_rollback — restore the last known safe generation only.  A
# permissive, absent or stale-context snapshot is refused: fail closed, never
# fail open.  This function never deletes the owned table.
#
# The rollback batch is the commit point.  Recovery cannot restore "the
# previous generation" here -- the rollback is that restore -- so a failure
# after the kernel accepted the batch (hash read-back mismatch) switches to the
# verified minimal isolation policy instead (restore_safe=0 in
# _fw_apply_commit_failure).
fw_apply_rollback() {
    local table="${1:-adguardvpn_fw}" chain="${2:-output}"
    local dir json batch policy_hash context safe_live recorded_table recorded_chain verified
    local rendered out rc exists=false live_hash batch_policy_hash

    dir=$(_fw_apply_state_dir)

    FW_APPLY_LAST_ERROR_CLASS=""
    fw_apply_prepare_state || return 1
    _fw_apply_require_jq || return 1
    json=$(_fw_apply_read_record "$dir/last-safe.json") || return 1

    verified=$(printf '%s' "$json" | jq -r '.verified') || return 1
    [ "$verified" = "true" ] || {
        _fw_apply_log ERROR "safe generation is not marked verified; refusing rollback"
        return 1
    }
    recorded_table=$(printf '%s' "$json" | jq -r '.table') || return 1
    recorded_chain=$(printf '%s' "$json" | jq -r '.chain') || return 1
    [ "$recorded_table" = "$table" ] || {
        _fw_apply_log ERROR "safe generation table mismatch: $recorded_table != $table"
        return 1
    }
    [ "$recorded_chain" = "$chain" ] || {
        _fw_apply_log ERROR "safe generation chain mismatch: $recorded_chain != $chain"
        return 1
    }

    batch=$(printf '%s' "$json" | jq -j '.batch') || return 1
    policy_hash=$(printf '%s' "$json" | jq -r '.policy_sha256') || return 1
    batch_policy_hash=$(fw_policy_hash "$batch") || batch_policy_hash=""
    [ "$policy_hash" = "$batch_policy_hash" ] || {
        _fw_apply_log ERROR "safe generation policy hash does not match its batch"
        return 1
    }
    fw_policy_reset_errors
    fw_policy_validate_batch "$batch" || {
        _fw_apply_log ERROR "stored safe generation is invalid; refusing rollback"
        return 1
    }

    # Context eligibility is checked BEFORE any nft invocation.  A generation
    # from another boot/netns/cgroup namespace/selector, or one whose mode /
    # endpoint context has drifted, must never be reinstalled blindly.
    context=$(printf '%s' "$json" | jq -c '.context') || return 1
    _fw_apply_context_matches "$context" || {
        _fw_apply_log ERROR "safe generation context is stale; refusing rollback"
        return 1
    }

    safe_live=$(printf '%s' "$json" | jq -r '.live_sha256') || return 1
    fw_apply_require_nft || return 1

    if fw_apply_table_exists "$table"; then
        exists=true
    elif [ "$FW_APPLY_LAST_ERROR_CLASS" = "privilege" ]; then
        _fw_apply_log ERROR "cannot inspect the owned table without nft privileges; refusing to render a create-only batch"
        return 1
    fi

    rendered=$(fw_policy_render "$table" "$chain" "$batch" "$exists") || return 1

    out=$(printf '%s\n' "$rendered" | _fw_apply_nft_exec -f - 2>&1) || rc=$?
    rc=${rc:-0}
    if [ "$rc" -ne 0 ]; then
        _fw_apply_classify_error "$out"
        _fw_apply_log ERROR "rollback apply failed (rc=$rc, class=$FW_APPLY_LAST_ERROR_CLASS); previous generation intact: $out"
        return 1
    fi

    live_hash=$(fw_apply_hash "$table") || {
        _fw_apply_log ERROR "rollback applied but the live table could not be hashed"
        _fw_apply_commit_failure "$table" "$chain" "rollback verification" 0
        return 1
    }
    [ "$live_hash" = "$safe_live" ] || {
        _fw_apply_log ERROR "rollback applied but the live table does not match the safe generation hash"
        _fw_apply_commit_failure "$table" "$chain" "rollback verification" 0
        return 1
    }
    FW_APPLY_LAST_ERROR_CLASS=""
    return 0
}

# fw_apply_remove <table> — delete the owned table.  This creates a measured
# leak window and is only for teardown, never for rollback or recovery.
fw_apply_remove() {
    local table="${1:-adguardvpn_fw}" dir out rc file state_rc=0
    dir=$(_fw_apply_state_dir)

    FW_APPLY_LAST_ERROR_CLASS=""
    fw_apply_require_nft || return 1
    if [ -L "$dir" ]; then
        _fw_apply_log ERROR "state directory is a symlink; refusing teardown: $dir"
        return 1
    fi

    # Remove the rollback target before the table so a failed teardown can
    # never leave a verified safe generation that a later rollback could
    # reinstall.  A state-removal failure aborts before the table is deleted.
    for file in candidate.json candidate.batch last-safe.json last-safe.batch; do
        rm -f "$dir/$file" || {
            _fw_apply_log ERROR "could not remove state file: $dir/$file"
            state_rc=1
        }
    done
    [ "$state_rc" -eq 0 ] || return 1

    out=$(_fw_apply_nft_exec delete table inet "$table" 2>&1) || rc=$?
    rc=${rc:-0}
    if [ "$rc" -ne 0 ]; then
        _fw_apply_classify_error "$out"
        _fw_apply_log WARN "owned table $table not removed (rc=$rc, class=$FW_APPLY_LAST_ERROR_CLASS): $out"
        return 1
    fi
    FW_APPLY_LAST_ERROR_CLASS=""
    return 0
}

# Safe-generation accessors used by the readiness layer.  They revalidate the
# record on every call; a missing or malformed record is a hard failure.
_fw_apply_safe_field() {
    local field="$1" json dir
    dir=$(_fw_apply_state_dir)
    _fw_apply_prepare_dir "$dir" || return 1
    json=$(_fw_apply_read_record "$dir/last-safe.json") || return 1
    printf '%s' "$json" | jq -r --arg f "$field" '.[$f] // empty'
}

fw_apply_safe_generation() { _fw_apply_safe_field generation; }
fw_apply_safe_hash() { _fw_apply_safe_field live_sha256; }

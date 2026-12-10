#!/bin/bash
#
# AdGuard VPN -- Preventive firewall readiness and admission.
#
# Firewall Ready / VPN Ready / Workload Ready are live predicates bound to
# boot id, netns id, cgroup namespace id, selector, mode/endpoint context,
# policy generation and integrity -- never markers and never `depends_on`.
# A record is a cache; every consumer revalidates what it can.
#
# fw_lifecycle_integrity() answers the narrow question the runtime needs for
# termination decisions: is the owned table still the verified generation in
# this boot/netns/cgroup identity?  A disappeared tun interface or a changed
# endpoint is ordinary VPN loss, not privileged integrity loss; the strict
# firewall/workload predicates still revalidate the full mode context.
#
# Usage:
#   source /opt/adguardvpn_cli/scripts/lib/firewall_lifecycle.sh
#   fw_lifecycle_become_firewall_ready TUN tun0 eth0 lo

# State is appuser-private and container-local by default.  When the apply
# layer is present the same directory is used unless explicitly overridden.
_fw_lifecycle_default_state_dir() {
    printf '%s' "${FW_APPLY_STATE_DIR:-${FW_ENDPOINTS_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/home/appuser}/.local/state}/adguardvpn-cli/firewall}}"
}
FW_LIFECYCLE_STATE_DIR="${FW_LIFECYCLE_STATE_DIR:-$(_fw_lifecycle_default_state_dir)}"
FW_LIFECYCLE_RECORD="${FW_LIFECYCLE_RECORD:-${FW_LIFECYCLE_STATE_DIR}/readiness.env}"
FW_LIFECYCLE_TABLE="${FW_MODE_TABLE:-adguardvpn_fw}"
FW_LIFECYCLE_CHAIN="${FW_LIFECYCLE_CHAIN:-${FW_MODE_CHAIN:-output}}"

_fw_lifecycle_log() {
    if declare -F log >/dev/null 2>&1; then
        log "$@"
    else
        printf '%s\n' "$*" >&2
    fi
}

# fw_lifecycle_netns — "dev ino" of this process's network namespace.
# Empty when /proc is unavailable (non-Linux); callers treat empty as a
# mismatch and fail closed.
fw_lifecycle_netns() {
    stat -Lc '%d %i' /proc/self/ns/net 2>/dev/null || printf ''
}

# fw_lifecycle_boot_id — host boot identifier, empty when unavailable.
fw_lifecycle_boot_id() {
    cat /proc/sys/kernel/random/boot_id 2>/dev/null || printf ''
}

# fw_lifecycle_cgroup_ns — "dev ino" of this process's cgroup namespace.
# A container that joins a different cgroup namespace cannot trust the
# previous generation even if the table bytes look identical.
fw_lifecycle_cgroup_ns() {
    stat -Lc '%d %i' /proc/self/ns/cgroup 2>/dev/null || printf ''
}

# fw_lifecycle_selector — the cgroup socket selector used by the policy.
# The apply layer reuses this definition when it is loaded.
fw_lifecycle_selector() (
    if declare -F _fw_mode_resolve_cgroup >/dev/null; then
        _fw_mode_resolve_cgroup || return 1
    fi
    printf 'cgroupv2 level %s "%s"' \
        "${FW_MODE_CGROUP_LEVEL:-${FW_POLICY_CGROUP_LEVEL:-0}}" \
        "${FW_MODE_CGROUP_PATH:-${FW_POLICY_CGROUP_PATH:-.}}"
)

# fw_lifecycle_cgroup — this process's cgroup v2 path, or empty.
fw_lifecycle_cgroup() {
    awk '/^0::/{print substr($0, 4); exit}' /proc/self/cgroup 2>/dev/null || printf ''
}

# fw_lifecycle_generation — 128-bit nonce for one readiness transition.
fw_lifecycle_generation() {
    local a b
    a=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || a=""
    b=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || b=""
    [ "${#a}" -eq 16 ] && [ "${#b}" -eq 16 ] || return 1
    printf '%s%s' "$a" "$b"
}

# fw_lifecycle_mode_context — current mode/interface/endpoint context, when
# the mode layer exposes it.  Optional: absence is recorded as empty and is
# not silently replaced with a fabricated value.
fw_lifecycle_mode_context() {
    if declare -F fw_mode_context_current >/dev/null 2>&1; then
        fw_mode_context_current 2>/dev/null || true
    fi
}

# fw_lifecycle_table_hash — counter-independent hash of the live owned table.
fw_lifecycle_table_hash() {
    fw_apply_hash "$FW_LIFECYCLE_TABLE" 2>/dev/null
}

# fw_lifecycle_table_present — structural presence of the owned table.
fw_lifecycle_table_present() {
    fw_apply_table_exists "$FW_LIFECYCLE_TABLE" >/dev/null 2>&1
}

# fw_lifecycle_netns_matches <dev> <ino> — revalidate the record's netns.
fw_lifecycle_netns_matches() {
    local want_dev="$1" want_ino="$2" now
    now=$(fw_lifecycle_netns)
    [ -n "$want_dev" ] && [ -n "$want_ino" ] && [ "$now" = "$want_dev $want_ino" ]
}

# fw_lifecycle_boot_matches <boot_id>
fw_lifecycle_boot_matches() {
    [ -n "${1:-}" ] && [ "$(fw_lifecycle_boot_id)" = "$1" ]
}

# _fw_lifecycle_prepare_state — 0700 appuser-private readiness directory.
_fw_lifecycle_prepare_state() {
    if declare -F _fw_apply_prepare_dir >/dev/null 2>&1; then
        _fw_apply_prepare_dir "$FW_LIFECYCLE_STATE_DIR"
        return $?
    fi
    local dir="$FW_LIFECYCLE_STATE_DIR" old_umask
    [ -n "$dir" ] || return 1
    [ -L "$dir" ] && return 1
    old_umask=$(umask)
    umask 077
    if ! mkdir -p "$dir"; then
        umask "$old_umask"
        return 1
    fi
    umask "$old_umask"
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    chmod 0700 "$dir" || return 1
    return 0
}

_fw_lifecycle_record_field() {
    printf '%s\n' "${1:-}" | sed -n "s/^${2}=//p" | head -n 1
}

_fw_lifecycle_b64_encode() {
    printf '%s' "${1:-}" | base64 2>/dev/null | tr -d '\n'
}

_fw_lifecycle_b64_decode() {
    printf '%s' "${1:-}" | base64 -d 2>/dev/null \
        || printf '%s' "${1:-}" | base64 -D 2>/dev/null
}

# fw_lifecycle_write_record <mode> <generation> <policy_hash>
# Atomically publish a 0600 readiness record.  Contains no secrets.
fw_lifecycle_write_record() {
    local mode generation policy_hash
    local tmp netns boot cgroup_ns selector mode_context mode_context_b64 applied_at

    mode=$(fw_mode_normalize "${1:-}") || mode=""
    generation="${2:-}"
    policy_hash="${3:-}"

    [ -n "$mode" ] || {
        _fw_lifecycle_log ERROR "readiness record requires a mode"
        return 1
    }
    [ -n "$generation" ] || {
        _fw_lifecycle_log ERROR "readiness record requires a generation"
        return 1
    }
    [[ "$generation" =~ ^[0-9a-f]{32}$ ]] || {
        _fw_lifecycle_log ERROR "readiness record generation is malformed"
        return 1
    }
    [ -n "$policy_hash" ] || {
        _fw_lifecycle_log ERROR "readiness record requires a policy hash"
        return 1
    }
    [ -n "$FW_LIFECYCLE_TABLE" ] || {
        _fw_lifecycle_log ERROR "readiness record requires a table name"
        return 1
    }
    [[ "$policy_hash" =~ ^[0-9a-f]{64}$ ]] || {
        _fw_lifecycle_log ERROR "readiness policy hash is malformed"
        return 1
    }
    case "$mode" in
        TUN|SOCKS|BOOTSTRAP) ;;
        *)
            _fw_lifecycle_log ERROR "unknown readiness mode: $mode"
            return 1
            ;;
    esac

    _fw_lifecycle_prepare_state || {
        _fw_lifecycle_log ERROR "could not prepare private readiness state: $FW_LIFECYCLE_STATE_DIR"
        return 1
    }
    if [ -L "$FW_LIFECYCLE_RECORD" ] || [ -L "${FW_LIFECYCLE_RECORD%/*}" ]; then
        _fw_lifecycle_log ERROR "readiness record path is a symlink; refusing to publish"
        return 1
    fi

    netns=$(fw_lifecycle_netns)
    boot=$(fw_lifecycle_boot_id)
    cgroup_ns=$(fw_lifecycle_cgroup_ns)
    selector=$(fw_lifecycle_selector) || return 1
    mode_context=$(fw_lifecycle_mode_context)
    applied_at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || {
        _fw_lifecycle_log ERROR "could not timestamp the readiness record"
        return 1
    }

    command -v base64 >/dev/null 2>&1 || {
        _fw_lifecycle_log ERROR "base64 is required for the readiness record"
        return 1
    }
    mode_context_b64=$(_fw_lifecycle_b64_encode "$mode_context")
    if [ -n "$mode_context" ] && [ -z "$mode_context_b64" ]; then
        _fw_lifecycle_log ERROR "could not encode the mode context"
        return 1
    fi

    # Plain KEY=value lines (no shell quoting): the record is a cache read
    # with sed, and quoting would corrupt values containing spaces.  The
    # free-form mode context is base64-encoded so a newline cannot corrupt
    # the record.
    case "$selector" in
        *$'\n'*)
            _fw_lifecycle_log ERROR "selector contains a newline; refusing to publish"
            return 1
            ;;
    esac
    case "$mode$generation$policy_hash$FW_LIFECYCLE_TABLE" in
        *$'\n'*)
            _fw_lifecycle_log ERROR "readiness record field contains a newline; refusing to publish"
            return 1
            ;;
    esac

    tmp=$(mktemp "${FW_LIFECYCLE_RECORD}.tmp.XXXXXX") || {
        _fw_lifecycle_log ERROR "could not create a temporary readiness record"
        return 1
    }
    if ! chmod 0600 "$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_lifecycle_log ERROR "could not protect the readiness record"
        return 1
    fi
    if ! {
        printf 'FW_READY_SCHEMA=2\n'
        printf 'FW_READY_MODE=%s\n' "$mode"
        printf 'FW_READY_GENERATION=%s\n' "$generation"
        printf 'FW_READY_POLICY_SHA256=%s\n' "$policy_hash"
        printf 'FW_READY_TABLE=%s\n' "$FW_LIFECYCLE_TABLE"
        printf 'FW_READY_NETNS=%s\n' "$netns"
        printf 'FW_READY_BOOT_ID=%s\n' "$boot"
        printf 'FW_READY_CGROUP_NS=%s\n' "$cgroup_ns"
        printf 'FW_READY_SELECTOR=%s\n' "$selector"
        printf 'FW_READY_MODE_CONTEXT_B64=%s\n' "$mode_context_b64"
        printf 'FW_READY_APPLIED_AT=%s\n' "$applied_at"
    } >"$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_lifecycle_log ERROR "could not write the readiness record"
        return 1
    fi
    if ! mv -f "$tmp" "$FW_LIFECYCLE_RECORD"; then
        rm -f "$tmp" 2>/dev/null || true
        _fw_lifecycle_log ERROR "could not publish the readiness record"
        return 1
    fi
    if [ ! -f "$FW_LIFECYCLE_RECORD" ] || [ -L "$FW_LIFECYCLE_RECORD" ]; then
        _fw_lifecycle_log ERROR "published readiness record is not a regular file"
        return 1
    fi
    return 0
}

# fw_lifecycle_read_record — print the record, or fail when absent/unsafe.
fw_lifecycle_read_record() {
    if [ -L "${FW_LIFECYCLE_RECORD%/*}" ]; then
        return 1
    fi
    if [ ! -f "$FW_LIFECYCLE_RECORD" ] || [ -L "$FW_LIFECYCLE_RECORD" ]; then
        return 1
    fi
    cat "$FW_LIFECYCLE_RECORD"
}

# fw_lifecycle_integrity — narrow privileged-integrity predicate.  Checks
# the immutable boot/netns/cgroup namespace identity, selector, record schema,
# table presence and structural hash.  It deliberately does NOT inspect the
# tunnel interface, listener or endpoint context: those change during ordinary
# VPN loss and must not be classified as table tampering.
fw_lifecycle_integrity() {
    local rec schema mode generation policy_hash table netns boot cgroup_ns
    local live_hash

    rec=$(fw_lifecycle_read_record) || {
        _fw_lifecycle_log DEBUG "no readiness record"
        return 1
    }
    schema=$(_fw_lifecycle_record_field "$rec" FW_READY_SCHEMA)
    mode=$(_fw_lifecycle_record_field "$rec" FW_READY_MODE)
    generation=$(_fw_lifecycle_record_field "$rec" FW_READY_GENERATION)
    policy_hash=$(_fw_lifecycle_record_field "$rec" FW_READY_POLICY_SHA256)
    table=$(_fw_lifecycle_record_field "$rec" FW_READY_TABLE)
    netns=$(_fw_lifecycle_record_field "$rec" FW_READY_NETNS)
    boot=$(_fw_lifecycle_record_field "$rec" FW_READY_BOOT_ID)
    cgroup_ns=$(_fw_lifecycle_record_field "$rec" FW_READY_CGROUP_NS)

    [ "$schema" = "2" ] || {
        _fw_lifecycle_log WARN "unsupported readiness record schema — firewall not ready"
        return 1
    }
    [ -n "$mode" ] && [ -n "$generation" ] && [ -n "$policy_hash" ] && [ -n "$table" ] || {
        _fw_lifecycle_log ERROR "readiness record is incomplete — fail closed"
        return 1
    }
    [[ "$generation" =~ ^[0-9a-f]{32}$ ]] || {
        _fw_lifecycle_log ERROR "readiness record generation is malformed — fail closed"
        return 1
    }
    case "$mode" in
        TUN|SOCKS|BOOTSTRAP) ;;
        *)
            _fw_lifecycle_log ERROR "readiness record has an unknown mode — fail closed"
            return 1
            ;;
    esac
    [ "$table" = "$FW_LIFECYCLE_TABLE" ] || {
        _fw_lifecycle_log ERROR "readiness record table mismatch — fail closed"
        return 1
    }

    # Immutable identity must be available and match.  An empty value is a
    # mismatch, never a wildcard.  The selector is a config/context field and
    # is validated by the strict predicate, not classified as tampering here.
    [ -n "$netns" ] && [ -n "$boot" ] && [ -n "$cgroup_ns" ] || {
        _fw_lifecycle_log ERROR "readiness identity is unavailable — fail closed"
        return 1
    }
    case "$netns" in
        *" "*) ;;
        *)
            _fw_lifecycle_log ERROR "readiness record netns is malformed — fail closed"
            return 1
            ;;
    esac
    fw_lifecycle_netns_matches "${netns% *}" "${netns#* }" || {
        _fw_lifecycle_log WARN "readiness record netns mismatch — firewall not ready"
        return 1
    }
    fw_lifecycle_boot_matches "$boot" || {
        _fw_lifecycle_log WARN "readiness record boot id mismatch — firewall not ready"
        return 1
    }
    [ "$(fw_lifecycle_cgroup_ns)" = "$cgroup_ns" ] || {
        _fw_lifecycle_log WARN "readiness record cgroup namespace mismatch — firewall not ready"
        return 1
    }

    if declare -F fw_apply_require_nft >/dev/null 2>&1; then
        fw_apply_require_nft || {
            _fw_lifecycle_log ERROR "nft privilege path unavailable — fail closed"
            return 1
        }
    fi
    fw_lifecycle_table_present || {
        _fw_lifecycle_log ERROR "owned firewall table absent or unreadable — fail closed"
        return 1
    }
    live_hash=$(fw_lifecycle_table_hash) || live_hash=""
    [ "$live_hash" = "$policy_hash" ] || {
        _fw_lifecycle_log ERROR "policy hash mismatch — fail closed"
        return 1
    }
    return 0
}

# fw_lifecycle_context_matches [mode] — strict mode/context predicate.  This
# is intentionally separate from fw_lifecycle_integrity so the runtime can
# quarantine an ordinary VPN/context loss without treating it as tampering.
fw_lifecycle_context_matches() {
    local expected_mode="${1:-}" rec rec_mode rec_generation safe_generation
    local rec_ctx_b64 rec_ctx cur_ctx expected_normalized rec_selector

    rec=$(fw_lifecycle_read_record) || return 1
    rec_mode=$(_fw_lifecycle_record_field "$rec" FW_READY_MODE)
    rec_generation=$(_fw_lifecycle_record_field "$rec" FW_READY_GENERATION)
    rec_selector=$(_fw_lifecycle_record_field "$rec" FW_READY_SELECTOR)

    [ -n "$rec_selector" ] && [ "$(fw_lifecycle_selector)" = "$rec_selector" ] || {
        _fw_lifecycle_log WARN "readiness record selector mismatch — strict readiness closed"
        return 1
    }

    # The readiness generation must be the generation the apply layer verified
    # and published as last-known-safe.  This is a strict-readiness check, not
    # an integrity-loss signal: a normal policy refresh changes it.
    if declare -F fw_apply_safe_generation >/dev/null 2>&1; then
        safe_generation=$(fw_apply_safe_generation 2>/dev/null) || safe_generation=""
        [ "$rec_generation" = "$safe_generation" ] || {
            _fw_lifecycle_log WARN "readiness generation is not the verified safe generation — strict readiness closed"
            return 1
        }
    fi

    if [ -n "$expected_mode" ]; then
        expected_normalized=$(fw_mode_normalize "$expected_mode") || expected_normalized=""
        [ "$rec_mode" = "$expected_normalized" ] || {
            _fw_lifecycle_log WARN "readiness mode mismatch — strict readiness closed"
            return 1
        }
    fi
    if [ -n "${FW_MODE_ACTIVE_MODE:-}" ]; then
        expected_normalized=$(fw_mode_normalize "$FW_MODE_ACTIVE_MODE") || expected_normalized=""
        [ "$rec_mode" = "$expected_normalized" ] || {
            _fw_lifecycle_log WARN "active mode differs from readiness record — strict readiness closed"
            return 1
        }
    fi

    rec_ctx_b64=$(_fw_lifecycle_record_field "$rec" FW_READY_MODE_CONTEXT_B64)
    if [ -n "$rec_ctx_b64" ]; then
        rec_ctx=$(_fw_lifecycle_b64_decode "$rec_ctx_b64") || {
            _fw_lifecycle_log ERROR "could not decode recorded mode context — fail closed"
            return 1
        }
    else
        rec_ctx=""
    fi
    cur_ctx=$(fw_lifecycle_mode_context)
    if [ -n "$rec_ctx" ] || [ -n "$cur_ctx" ]; then
        [ "$rec_ctx" = "$cur_ctx" ] || {
            _fw_lifecycle_log WARN "mode/endpoint context changed — strict readiness closed"
            return 1
        }
    fi
    return 0
}

# fw_lifecycle_firewall_ready [mode] — live predicate.  Rejects a record
# from a previous boot/netns/cgroup namespace, an absent table, a hash
# mismatch and (when a mode is known) a mode/context mismatch.
fw_lifecycle_firewall_ready() {
    fw_lifecycle_integrity || return 1
    fw_lifecycle_context_matches "${1:-}" || return 1
    return 0
}

# _fw_lifecycle_isolate_after_install — commit-boundary contract of
# fw_lifecycle_become_firewall_ready.  The generation is installed and verified
# before the readiness record is published, so a failure after that point would
# otherwise leave a *new* policy live while the state that binds admission to a
# generation still describes the previous one: the previous generation is gone
# and nobody can prove what is installed.
#
# The chosen contract is the atomic switch to the verified minimal isolation
# policy (firewall_apply.sh's commit boundary) rather than a restore of the
# previous generation: the mode context has already been persisted by the
# install, so reinstalling the older policy would leave the live policy and the
# persisted mode disagreeing.  Isolation is strictly narrower than any service
# policy, it is recorded as a candidate (never promoted), and the readiness
# record is removed by the caller -- the container keeps denying packets with
# no admission path claiming readiness, and a later mode install replaces it
# like any other generation.
_fw_lifecycle_isolate_after_install() {
    if declare -F fw_apply_install_isolation >/dev/null 2>&1; then
        fw_apply_install_isolation "$FW_LIFECYCLE_TABLE" "$FW_LIFECYCLE_CHAIN" && return 0
        _fw_lifecycle_log ERROR "the installed generation is live but unrecorded and the isolation policy could not be installed"
        return 1
    fi
    _fw_lifecycle_log ERROR "the apply layer is unavailable; the installed generation is live but unrecorded"
    return 1
}

# _fw_lifecycle_fail_closed_after_install <reason> — every failure after
# fw_mode_install succeeded (missing table, unhashable table, no verified safe
# generation, readiness record that cannot be published) ends the same way:
# admission stays closed, the stale record is removed and the live table is the
# verified isolation policy.  Always returns 1 so callers keep failing closed.
_fw_lifecycle_fail_closed_after_install() {
    local reason="$1"
    _fw_lifecycle_log ERROR "firewall transition failed after installation: ${reason} — admission stays closed"
    if _fw_lifecycle_isolate_after_install; then
        _fw_lifecycle_log WARN "the verified minimal isolation policy is live; a mode install must be verified again before admission reopens"
    fi
    fw_lifecycle_invalidate \
        || _fw_lifecycle_log ERROR "could not remove the stale readiness record — admission stays closed"
    return 1
}

# fw_lifecycle_become_firewall_ready <mode> — install and verify a generation,
# then publish the readiness record.  The readiness record is the commit
# boundary: once the policy is installed the previous generation is gone, so
# any later failure switches to the verified isolation policy instead of
# returning with an unrecorded table (see _fw_lifecycle_isolate_after_install).
fw_lifecycle_become_firewall_ready() {
    local mode tunnel control loopback generation hash safe_hash safe_generation
    mode=$(fw_mode_normalize "${1:-}") || mode=""
    tunnel="${2:-}"
    control="${3:-eth0}"
    loopback="${4:-lo}"

    [ -n "$mode" ] || {
        _fw_lifecycle_log ERROR "firewall readiness requires a mode"
        return 1
    }

    fw_mode_install "$mode" "$tunnel" "$control" "$loopback" || {
        _fw_lifecycle_log ERROR "firewall installation failed — admission stays closed"
        return 1
    }

    fw_lifecycle_table_present || {
        _fw_lifecycle_fail_closed_after_install "the installed firewall table is not present"
        return 1
    }
    hash=$(fw_lifecycle_table_hash) || hash=""
    [ -n "$hash" ] || {
        _fw_lifecycle_fail_closed_after_install "the applied generation could not be hashed"
        return 1
    }

    if declare -F fw_apply_safe_generation >/dev/null 2>&1; then
        safe_generation=$(fw_apply_safe_generation) || safe_generation=""
        safe_hash=$(fw_apply_safe_hash) || safe_hash=""
        [ -n "$safe_generation" ] || {
            _fw_lifecycle_fail_closed_after_install "no verified safe generation exists"
            return 1
        }
        [ "$safe_hash" = "$hash" ] || {
            _fw_lifecycle_fail_closed_after_install "the live table does not match the verified safe generation"
            return 1
        }
        generation="$safe_generation"
    else
        generation=$(fw_lifecycle_generation) || generation=""
        [ -n "$generation" ] || {
            _fw_lifecycle_fail_closed_after_install "no readiness generation could be allocated"
            return 1
        }
    fi

    fw_lifecycle_write_record "$mode" "$generation" "$hash" || {
        _fw_lifecycle_fail_closed_after_install "the readiness record could not be published"
        return 1
    }
    return 0
}

# fw_lifecycle_republish_ready <mode> — republish the readiness record for the
# verified generation that is live right now.  Used after a rollback or any
# recovery that reinstalls the safe generation: the table is protected again,
# but the record still describes the lost generation, so admission would stay
# closed.  The live table must match the verified safe generation.
#
# Unlike fw_lifecycle_become_firewall_ready this path installs nothing, so its
# commit boundary is the record write alone: a publication failure leaves the
# verified safe generation live with admission closed, which is already
# fail-closed and needs no isolation switch here.  The activation path is
# responsible for the stronger posture and does it from the state-independent
# apply path (fw_runtime_activate), so a broken state store cannot leave the
# service policy applying with no admission path bound to it.
fw_lifecycle_republish_ready() {
    local mode hash generation safe_hash safe_generation
    mode=$(fw_mode_normalize "${1:-}") || mode=""

    [ -n "$mode" ] || {
        _fw_lifecycle_log ERROR "republish requires a mode"
        return 1
    }
    fw_lifecycle_table_present || {
        _fw_lifecycle_log ERROR "no owned table to publish — admission stays closed"
        return 1
    }
    hash=$(fw_lifecycle_table_hash) || hash=""
    [ -n "$hash" ] || {
        _fw_lifecycle_log ERROR "could not hash the live generation — admission stays closed"
        return 1
    }

    if declare -F fw_apply_safe_hash >/dev/null 2>&1; then
        safe_hash=$(fw_apply_safe_hash) || safe_hash=""
        [ -n "$safe_hash" ] || {
            _fw_lifecycle_log ERROR "no verified safe generation — admission stays closed"
            return 1
        }
        [ "$safe_hash" = "$hash" ] || {
            _fw_lifecycle_log ERROR "live table does not match the safe generation — admission stays closed"
            return 1
        }
        safe_generation=$(fw_apply_safe_generation) || safe_generation=""
    fi
    if [ -n "$safe_generation" ]; then
        generation="$safe_generation"
    else
        generation=$(fw_lifecycle_generation) || generation=""
        [ -n "$generation" ] || {
            _fw_lifecycle_log ERROR "could not allocate a readiness generation — admission stays closed"
            return 1
        }
    fi

    fw_lifecycle_write_record "$mode" "$generation" "$hash" || {
        _fw_lifecycle_log ERROR "could not publish the readiness record — admission stays closed"
        return 1
    }
    return 0
}

# _fw_lifecycle_socks_listener_fallback — /proc listener check used when the
# kill-switch helper is not loaded.
_fw_lifecycle_socks_listener_fallback() {
    local port="${ADGUARD_SOCKS5_PORT:-1080}" hex dir="${KS_PROC_NET_DIR:-/proc/net}"
    hex=$(printf '%04X' "$port" 2>/dev/null) || return 1
    awk -v want="$hex" \
        '$2 ~ /:'"$hex"'$/ && $4 == "0A" {found=1; exit} END{exit !found}' \
        "$dir/tcp" "$dir/tcp6" 2>/dev/null
}

# _fw_lifecycle_socks_probe <host> <port> — bounded TCP connect.  When no
# bounded primitive exists the /proc listener check above is the available
# proof and this returns success without inventing a second signal.
_fw_lifecycle_socks_probe() {
    local host="$1" port="$2" err rc
    [ -n "$host" ] && [ -n "$port" ] || return 1
    # Bash /dev/tcp does not reliably accept an IPv6 literal.  The /proc
    # listener check already covers tcp6, so do not invent a false negative.
    case "$host" in
        *:*) return 0 ;;
    esac
    if command -v timeout >/dev/null 2>&1 && command -v bash >/dev/null 2>&1; then
        # shellcheck disable=SC2016  # $1/$2 expand inside the child bash, not here.
        err=$(timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>&1) || rc=$?
        rc=${rc:-0}
        [ "$rc" -eq 0 ] && return 0
        # A shell without /dev/tcp support reports ENOENT; the listener check
        # remains the available proof rather than closing admission falsely.
        case "$err" in
            *"No such file or directory"*) return 0 ;;
        esac
        return 1
    fi
    return 0
}

# fw_lifecycle_vpn_ready <mode> <tunnel_iface> — live VPN predicate bound to
# the current firewall generation.  A listener or marker alone is not enough:
# the CLI must report Connected, and the configured SOCKS listener must accept
# (with a bounded probe).  TUN additionally requires the live tunnel device.
fw_lifecycle_vpn_ready() {
    local mode tunnel host port probe_host
    mode=$(fw_mode_normalize "${1:-${FW_MODE_ACTIVE_MODE:-}}") || mode=""
    tunnel="${2:-}"

    [ -n "$mode" ] || {
        _fw_lifecycle_log WARN "VPN readiness requires a mode — VPN not ready"
        return 1
    }
    if [ "$mode" = "BOOTSTRAP" ]; then
        _fw_lifecycle_log WARN "bootstrap policy is not VPN readiness — workload stays closed"
        return 1
    fi
    case "$mode" in
        TUN|SOCKS) ;;
        *)
            _fw_lifecycle_log WARN "unsupported mode for VPN readiness: $mode"
            return 1
            ;;
    esac
    fw_lifecycle_firewall_ready "$mode" || return 1

    if fw_mode_is_socks "$mode"; then
        host="${ADGUARD_SOCKS5_HOST:-127.0.0.1}"
        port="${ADGUARD_SOCKS5_PORT:-1080}"

        declare -F check_adguard_vpn_status >/dev/null 2>&1 || {
            _fw_lifecycle_log ERROR "CLI status helper unavailable — VPN not ready"
            return 1
        }
        check_adguard_vpn_status >/dev/null 2>&1 || {
            _fw_lifecycle_log WARN "CLI does not report Connected — VPN not ready"
            return 1
        }
        if declare -F ks_socks_port_listening >/dev/null 2>&1; then
            ks_socks_port_listening >/dev/null 2>&1 || {
                _fw_lifecycle_log WARN "SOCKS listener ${port} not listening — VPN not ready"
                return 1
            }
        else
            _fw_lifecycle_socks_listener_fallback || {
                _fw_lifecycle_log WARN "SOCKS listener ${port} not listening — VPN not ready"
                return 1
            }
        fi

        case "$host" in
            0.0.0.0|"") probe_host=127.0.0.1 ;;
            ::|::0) probe_host=::1 ;;
            *) probe_host="$host" ;;
        esac
        _fw_lifecycle_socks_probe "$probe_host" "$port" || {
            _fw_lifecycle_log WARN "SOCKS listener probe failed — VPN not ready"
            return 1
        }
        return 0
    fi

    [ -n "$tunnel" ] || {
        _fw_lifecycle_log WARN "TUN mode without a tunnel interface — VPN not ready"
        return 1
    }
    ip -o link show "$tunnel" type tun >/dev/null 2>&1 || {
        _fw_lifecycle_log WARN "tunnel interface ${tunnel} missing — VPN not ready"
        return 1
    }
    declare -F check_adguard_vpn_status >/dev/null 2>&1 || {
        _fw_lifecycle_log ERROR "CLI status helper unavailable — VPN not ready"
        return 1
    }
    check_adguard_vpn_status >/dev/null 2>&1 || {
        _fw_lifecycle_log WARN "CLI does not report Connected — VPN not ready"
        return 1
    }
    return 0
}

# fw_lifecycle_workload_ready <mode> <tunnel_iface> — admission gate.
# Fail-closed: exit 70 when the workload must not start.
fw_lifecycle_workload_ready() {
    local mode tunnel
    mode=$(fw_mode_normalize "${1:-${FW_MODE_ACTIVE_MODE:-}}") || mode=""
    tunnel="${2:-}"

    [ -n "$mode" ] || {
        _fw_lifecycle_log ERROR "workload admission denied: no firewall mode"
        return 70
    }
    if ! fw_lifecycle_integrity; then
        _fw_lifecycle_log ERROR "workload admission denied: firewall integrity failure (table/hash/identity)"
        return 70
    fi
    if ! fw_lifecycle_firewall_ready "$mode"; then
        _fw_lifecycle_log ERROR "workload admission denied: firewall mode/context not ready"
        return 70
    fi
    if ! fw_lifecycle_vpn_ready "$mode" "$tunnel"; then
        _fw_lifecycle_log ERROR "workload admission denied: VPN not ready"
        return 70
    fi
    return 0
}

# fw_lifecycle_invalidate — close admission after a netns, boot, table or hash
# change.  Removes the record; it never deletes the table and never claims
# packet denial when the table is already absent.
fw_lifecycle_invalidate() {
    if [ -L "${FW_LIFECYCLE_RECORD%/*}" ]; then
        _fw_lifecycle_log ERROR "readiness state directory is a symlink; refusing invalidation"
        return 1
    fi
    if [ -e "$FW_LIFECYCLE_RECORD" ] || [ -L "$FW_LIFECYCLE_RECORD" ]; then
        rm -f "$FW_LIFECYCLE_RECORD" || {
            _fw_lifecycle_log ERROR "could not remove the readiness record — admission may stay open"
            return 1
        }
    fi

    if fw_lifecycle_table_present; then
        _fw_lifecycle_log INFO "admission closed; the existing firewall table remains installed"
    else
        _fw_lifecycle_log WARN "admission closed; owned firewall table absent — this firewall is not denying packets"
    fi
    return 0
}

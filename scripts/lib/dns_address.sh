#!/bin/bash
#
# AdGuard VPN -- canonical DNS upstream address parsing.
#
# Docker's embedded resolver (127.0.0.11) must never be used as a DNS upstream,
# and that decision has to run on a *canonical* address: libc reaches the same
# socket for "127.0.0.011" as for "127.0.0.11" (a leading zero is read as
# octal), and an IPv4-mapped IPv6 literal ("::ffff:127.0.0.11") reaches it too,
# so a raw string comparison lets the embedded resolver back in through a user
# misconfiguration.
#
# This module is the single implementation of that policy.  It is loaded by
# both consumers instead of being copied into them:
#   scripts/lib/firewall_dns.sh      -- configuration path (upstream selection)
#   scripts/firewall-dns-query.sh    -- per-query path (standalone worker)
# The query worker is exec'd by socat and does not load the lifecycle library,
# so the shared parser lives in its own module rather than in either caller.
#
# Load order: registered in scripts/utils.sh immediately before firewall_dns.sh,
# which uses it.  Consumers that load firewall_dns.sh directly (the DNS test
# harnesses) bypass that loader; firewall_dns.sh loads this module as a fallback
# in that case, and the standalone query worker loads it itself.

# _fw_dns_addr_ipv4_mapped <ipv6> -- print the IPv4 address carried by an
# IPv4-mapped (::ffff:a.b.c.d) or IPv4-compatible (::a.b.c.d) IPv6 literal, as
# canonical dotted decimal text.  ::1 is excluded: RFC 4291 makes it the IPv6
# loopback, not an IPv4-compatible address.
#
# Returns 0 with the address, 1 for a valid IPv6 that carries no IPv4 address,
# and 2 for malformed text (a dotted tail that is not four canonical octets in
# range), which the caller must refuse rather than pass on.
_fw_dns_addr_ipv4_mapped() {
    local addr="$1" head tail quad a b c d o g6 g7 mapped
    local -a head_groups=() tail_groups=() groups=()
    local i total fill

    addr=$(printf '%s' "$addr" | tr '[:upper:]' '[:lower:]')

    # A trailing dotted quad occupies the last two 16-bit groups.  Every octet is
    # range checked: an out-of-range value must fail here instead of being
    # arithmetically folded into a different address.
    if [[ $addr == *.* ]]; then
        quad="${addr##*:}"
        IFS='.' read -r a b c d <<<"$quad" || return 2
        for o in "$a" "$b" "$c" "$d"; do
            case "$o" in
                ''|*[!0-9]*) return 2 ;;
            esac
            [ "${#o}" -le 3 ] || return 2
            [ "$o" -le 255 ] || return 2
            case "$o" in
                0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
                *) return 2 ;;
            esac
        done
        addr="${addr%"$quad"}$(printf '%x:%x' $((a * 256 + b)) $((c * 256 + d)))"
    fi

    case "$addr" in
        *::*::*) return 1 ;;
        *::*)
            head="${addr%%::*}"
            tail="${addr#*::}"
            [ -n "$head" ] && { IFS=':' read -r -a head_groups <<<"$head" || return 1; }
            [ -n "$tail" ] && { IFS=':' read -r -a tail_groups <<<"$tail" || return 1; }
            total=$(( ${#head_groups[@]} + ${#tail_groups[@]} ))
            [ "$total" -le 7 ] || return 1
            fill=$(( 8 - total ))
            groups=(${head_groups[@]+"${head_groups[@]}"})
            for ((i = 0; i < fill; i++)); do groups+=(0); done
            groups+=(${tail_groups[@]+"${tail_groups[@]}"})
            ;;
        *)
            IFS=':' read -r -a groups <<<"$addr" || return 1
            ;;
    esac
    [ "${#groups[@]}" -eq 8 ] || return 1

    # Only the ::/96 block carries an IPv4 address: its first five groups are
    # zero and the sixth is ffff (mapped) or 0 (compatible).  Groups are compared
    # by value, not by spelling, so 0, 00 and 0000 are the same group.
    for i in 0 1 2 3 4 5 6 7; do
        case "${groups[$i]}" in
            ''|*[!0-9a-f]*) return 1 ;;
        esac
        [ "${#groups[$i]}" -le 4 ] || return 1
    done
    for i in 0 1 2 3 4; do
        [ $((16#${groups[$i]})) -eq 0 ] || return 1
    done
    mapped=$((16#${groups[5]}))
    [ "$mapped" -eq 0 ] || [ "$mapped" -eq 65535 ] || return 1
    # RFC 4291: ::1 is the IPv6 loopback, not an IPv4-compatible address.
    if [ "$mapped" -eq 0 ] && [ $((16#${groups[6]})) -eq 0 ] && [ $((16#${groups[7]})) -eq 1 ]; then
        return 1
    fi
    g6=$((16#${groups[6]}))
    g7=$((16#${groups[7]}))
    printf '%s.%s.%s.%s' "$((g6 >> 8))" "$((g6 & 255))" "$((g7 >> 8))" "$((g7 & 255))"
}

# _fw_dns_normalize_target <target> -- canonical text used for every address
# comparison, printed on stdout.
#
#   IPv6 and hostnames are returned unchanged, except that an IPv4-mapped or
#   IPv4-compatible IPv6 literal is reduced to the IPv4 address it names, so the
#   embedded-resolver guard cannot be walked around with another spelling.  A
#   dotted quad is returned as canonical decimal text.
#
#   Anything numeric-looking that is not a canonical dotted quad is refused
#   (non-zero status): "127.0.0.011" and "127.1" reach the same socket through
#   libc (leading zero = octal, short form = inet_aton), so choosing one reading
#   would be a guess, and guessing is exactly the silent redirect this guard
#   exists to prevent.
_fw_dns_normalize_target() {
    local target="$1" v4 mapped_rc a b c d o

    case "$target" in
        *:*)
            v4=$(_fw_dns_addr_ipv4_mapped "$target")
            mapped_rc=$?
            if [ "$mapped_rc" -eq 0 ]; then
                printf '%s' "$v4"
                return 0
            fi
            if [ "$mapped_rc" -eq 2 ]; then
                # Malformed IPv6 text (e.g. an out-of-range dotted tail): refuse
                # instead of forwarding a different address than the one meant.
                return 1
            fi
            printf '%s' "$target"
            return 0
            ;;
    esac

    case "$target" in
        *[!0-9.]*) printf '%s' "$target"; return 0 ;;
    esac

    IFS='.' read -r a b c d <<<"$target" || return 1
    for o in "$a" "$b" "$c" "$d"; do
        case "$o" in
            0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
            *) return 1 ;;
        esac
    done

    printf '%s.%s.%s.%s' "$a" "$b" "$c" "$d"
}

# _fw_dns_is_embedded_resolver <canonical target> -- true for Docker's embedded
# resolver.  Callers pass the normalised address, never the raw configuration
# text.
_fw_dns_is_embedded_resolver() {
    [ "$1" = "127.0.0.11" ]
}

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | Authoritative DNS Record Set Editing                                    |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

# The caller holds the operation lock, verifies the tenant grant and pins the
# enrollment. The only source is the current core-enrolled immutable revision.
function lemper_dns_edit_source() {
    local tree="$1" domain="$2" base="$3" dir="$1/etc/knot/lemper/zones/$2" committed digest size
    lemper_dns_zone_paths "$tree" "$domain" && [[ -f "$tree/etc/knot/lemper/enabled" && ! -e "$dir/retired" ]] &&
        lemper_dns_zone_ref "$dir/owner" '^[a-z_][a-z0-9_-]{0,31}$' >/dev/null &&
        lemper_dns_zone_ref "$dir/incarnation" '^[a-f0-9]{32}$' >/dev/null || return 3
    [[ "$base" =~ ^[a-f0-9]{64}$ ]] || return 6
    [[ ! -e "$dir/pending" && ! -L "$dir/pending" ]] || return 4
    [[ -e "$dir/committed" || -L "$dir/committed" ]] || return 4
    committed=$(lemper_dns_zone_ref "$dir/committed" '^[a-f0-9]{64}$') || return 3
    [[ "$committed" == "$base" ]] || return 4
    lemper_dns_root_file "$dir/$base.zone" || return 3
    size=$(stat -c %s -- "$dir/$base.zone") || return 1
    ((size > 0 && size <= 262144)) || return 6
    digest=$(sha256sum -- "$dir/$base.zone") && [[ "${digest%% *}" == "$base" ]] || return 1
    printf '%s\n' "$dir/$base.zone"
}

# Accept an edit object or the validated gateway envelope. Count the original
# JSON leaves before jq normalizes duplicate members (including values arrays).
function lemper_dns_edit_request() {
    local raw="$1" base="$2" file="$3" leaves kind value LC_ALL=C
    ((${#raw} <= 32768)) || return 6
    leaves=$(jq --stream -n 'reduce (inputs | select(length == 2)) as $leaf (0; . + 1)' \
        <<< "$raw" 2>/dev/null) || return 6
    jq -ces --arg base "$base" --argjson leaves "$leaves" '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def uint: type == "number" and . >= 0 and . <= 2147483647 and floor == .;
        select(length == 1) | .[0] | select(type == "object")
        | (keys - ["owner","type","ttl","values"]) as $extra
        | select($extra == [] or (
            ($extra == ["base","generation","incarnation","subject","zone"] or
             $extra == ["base","candidate","generation","incarnation","subject","zone"])
            and .base == $base and (.subject | id) and (.zone | id) and (.generation | uint and . > 0)
            and (.incarnation | type == "string" and test("\\A[a-f0-9]{32}\\z"))
            and ((has("candidate") | not) or (.candidate | type == "string" and test("\\A[a-f0-9]{64}\\z")))))
        | select(.owner | type == "string")
        | select(.type | IN("A","AAAA","CNAME","MX","TXT"))
        | select(.ttl | uint)
        | select(.values | type == "array" and length <= 16
            and all(.[]; type == "string" and test("\\A[ -~]{0,260}\\z")))
        | select(.type != "TXT" or all(.values[]; length <= 255))
        | select(.type != "CNAME" or (.values | length) <= 1)
        | select(.values != [] or .ttl == 0)
        | select((keys | length) - 1 + ([1, (.values | length)] | max) == $leaves)
        | {owner,type,ttl,values}' <<< "$raw" >"$file" 2>/dev/null || return 6
    kind=$(jq -r .type "$file") || return 1
    case "$kind" in
        A|AAAA)
            jq -r '.values[]' "$file" >"$file.addresses" || return 1
            while IFS= read -r value; do
                if [[ "$kind" == A ]]; then
                    core_is_valid_ipv4 "$value" && [[ ! "$value" =~ (^|\.)0[0-9] ]] || return 6
                else
                    core_is_valid_ipv6 "$value" || return 6
                fi
            done <"$file.addresses"
            ;;
    esac
}

function lemper_dns_edit_filter() {
    local mode="$1" domain="$2" source="$3" policy="$4" edit="$5" rc
    jq -Rces --arg mode "$mode" --arg apex "$domain." --rawfile policy "$policy" --slurpfile edit "$edit" \
        -f "${BASH_SOURCE[0]%/*}/records.jq" "$source" 2>/dev/null && return 0
    rc=$?
    case "$rc" in 3|6) return "$rc" ;; *) return 1 ;; esac
}

function lemper_dns_edit_policy() {
    local policy="$1" size
    if [[ ! -e "$policy" && ! -L "$policy" ]]; then printf '/dev/null\n'; return 0; fi
    lemper_dns_root_file "$policy" || return 3
    size=$(stat -c %s -- "$policy") && ((size <= 16384)) || return 3
    printf '%s\n' "$policy"
}

# Recompile in the same isolated input tree and with the same flags as apply.
# Only full, already canonical revisions are eligible for this limited editor.
function lemper_dns_edit_canonical() {
    local domain="$1" source="$2" work="$3"
    mkdir -m 0700 -- "$work" || return 1
    lemper_dns_compile "$domain" "$source" "$work" >/dev/null 2>&1 && cmp -s -- "$source" "$work/zone" || return 6
}

function lemper_dns_edit_records() (
    [[ $# == 3 ]] || return 6
    local domain="$2" source policy work
    umask 077
    command -v jq >/dev/null && lemper_load_module services/dns/zones || return 1
    source=$(lemper_dns_edit_source "$@") || return $?
    policy=$(lemper_dns_edit_policy "${source%/*}/panel-reserved") || return $?
    work=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work"' EXIT
    lemper_dns_edit_filter list "$domain" "$source" "$policy" /dev/null >"$work/list" || return $?
    command -v named-compilezone >/dev/null || return 1
    lemper_dns_edit_canonical "$domain" "$source" "$work/check" || return $?
    cat -- "$work/list"
)

function lemper_dns_edit_candidate() (
    [[ $# == 5 ]] || return 6
    local tree="$1" domain="$2" base="$3" out="$5" source policy work digest result
    umask 077
    command -v jq >/dev/null && lemper_load_module services/dns/zones || return 1
    source=$(lemper_dns_edit_source "$tree" "$domain" "$base") || return $?
    policy=$(lemper_dns_edit_policy "${source%/*}/panel-reserved") || return $?
    lemper_directory_trusted "$out" && [[ "$(stat -c '%u:%a' -- "$out")" == 0:700 ]] || return 1
    work=$(mktemp -d -- "$out/.edit.XXXXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    lemper_dns_edit_request "$4" "$base" "$work/request" || return $?
    lemper_dns_edit_filter merge "$domain" "$source" "$policy" "$work/request" >"$work/plan" || return $?
    command -v named-compilezone >/dev/null && command -v kzonecheck >/dev/null || return 1
    lemper_dns_edit_canonical "$domain" "$source" "$work/check" || return $?
    jq -r '.lines[]' "$work/plan" >"$work/merged" && mkdir -m0700 -- "$work/build" || return 1
    lemper_dns_compile "$domain" "$work/merged" "$work/build" >/dev/null 2>&1 &&
        kzonecheck -o "$domain" "$work/build/zone" >/dev/null 2>&1 || return 6
    [[ "$(stat -c %s -- "$work/build/zone")" -le 262144 ]] || return 6
    lemper_dns_edit_filter inspect "$domain" "$work/build/zone" "$policy" "$work/request" >"$work/actual" || return $?
    lemper_dns_edit_canonical "$domain" "$work/build/zone" "$work/publish" || return $?
    digest=$(sha256sum -- "$work/publish/zone") || return 1
    result=$(jq -cne --arg candidate "${digest%% *}" --slurpfile plan "$work/plan" \
        --slurpfile actual "$work/actual" --slurpfile edit "$work/request" '
        $plan[0] as $p | $actual[0] as $a
        | select($p.serial == $a.serial and $p.unchanged == $a.unchanged and $a.set.ttl == $edit[0].ttl)
        | select(($a.set.values | length) == ($edit[0].values | length))
        | select($p.set != $a.set) | {$candidate,serial:$a.serial,before:$p.set,after:$a.set}') || return 6
    mv -fT -- "$work/publish/zone" "$out/candidate.zone" || return 1
    printf '%s\n' "$result"
)

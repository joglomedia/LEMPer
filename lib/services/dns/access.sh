#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | Verified Hosting DNS Access                                             |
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

# Callers hold the shared core lock for the full read or change.
function lemper_dns_access_path() {
    local dir="$1/etc/lemper/dns-access" file="$1/etc/lemper/dns-access/$2.json"
    [[ "$EUID" == 0 && "$2" == "${2,,}" && ${#2} -le 250 ]] && core_is_valid_fqdn "$2" &&
        lemper_directory_trusted "$dir" || return 1
    if [[ -d "$dir" ]]; then [[ "$(stat -c '%u:%a' -- "$dir")" == 0:700 ]] || return 1; fi
    if [[ -e "$file" || -L "$file" ]]; then
        [[ -f "$file" && ! -L "$file" && "$(stat -c '%u:%a:%h' -- "$file")" == 0:600:1 ]] || return 1
    fi
    printf '%s\n' "$file"
}

function lemper_dns_access_ipv4() {
    core_is_valid_ipv4 "$1" && [[ ! "$1" =~ (^|\.)0[0-9] ]]
}

function lemper_dns_access_uid() {
    local login="$1" entry name uid
    core_is_valid_username "$login" && [[ "$login" != root && "$login" != nobody ]] || return 1
    entry=$(getent passwd "$login") && [[ "$entry" != *$'\n'* ]] || return 1
    IFS=: read -r name _ uid _ <<< "$entry"
    [[ "$name" == "$login" && "$uid" =~ ^[1-9][0-9]{0,9}$ && "$uid" -ge 1000 &&
        "$uid" != 65534 && "$uid" -lt 4294967295 && "$(getent passwd "$uid")" == "$entry" ]] || return 1
    printf '%s\n' "$uid"
}

# Rebuild all authority-bearing fields from the requested intent, NSS and the
# current independent core enrollment. Use the same checks for enrollment and reads.
function lemper_dns_access_intent() {
    local tree="$1" domain="$2" login="$3" subject="$4" resource="$5" ipv4="$6" mail="$7" provider="$8"
    local uid core="$1/etc/knot/lemper" zone="$1/etc/knot/lemper/zones/$2" pin="" server active=false LC_ALL=C
    shift 8
    [[ "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$resource" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    uid=$(lemper_dns_access_uid "$login") && lemper_load_module services/dns/zones &&
        lemper_dns_zone_paths "$tree" "$domain" || return 1
    if [[ -f "$core/enabled" && -f "$zone/owner" && ! -e "$zone/retired" ]]; then active=true; fi
    case "$provider" in
        external)
            [[ "$active" == false && $# -ge 1 && $# -le 2 ]] && lemper_dns_access_ipv4 "$ipv4" || return 1
            if [[ -n "$mail" ]]; then [[ "$mail" == "${mail,,}" ]] && core_is_valid_fqdn "$mail" || return 1; fi
            for server in "$@"; do
                lemper_dns_access_ipv4 "$server" || core_is_valid_ipv6 "$server" || return 1
            done
            [[ $# == 1 || "${1,,}" != "${2,,}" ]] || return 1 ;;
        knot)
            [[ "$active" == true && -z "$ipv4" && -z "$mail" && $# == 0 &&
                "$(lemper_dns_zone_ref "$zone/owner" '^[a-z_][a-z0-9_-]{0,31}$')" == "$login" ]] || return 1
            pin=$(lemper_dns_zone_ref "$zone/incarnation" '^[a-f0-9]{32}$') || return 1 ;;
        *) return 1 ;;
    esac
    jq -nc --arg domain "$domain" --arg subject "$subject" --arg login "$login" --argjson uid "$uid" \
        --arg resource "$resource" --arg provider "$provider" --arg ipv4 "$ipv4" --arg mail_host "$mail" \
        --arg knot_incarnation "$pin" --args \
        '{version:1,$domain,$subject,$login,$uid,$resource,$provider,$ipv4,$mail_host,servers:$ARGS.positional,$knot_incarnation}' "$@"
}

function lemper_dns_access_match() {
    [[ "$(stat -c %s -- "$1")" -le 4096 ]] || return 1
    jq -cse --argjson intent "$2" 'select(length == 1) | .[0]
        | select(del(.incarnation) == $intent and (.incarnation | type == "string" and test("\\A[a-f0-9]{32}\\z")))' "$1"
}

# Print exactly one validated compact descriptor. No profile or DNS key is needed.
function lemper_dns_access_read() {
    local tree="$1" domain="$2" file fields intent
    local values=()
    file=$(lemper_dns_access_path "$tree" "$domain") && [[ -f "$file" && "$(stat -c %s -- "$file")" -le 4096 ]] || return 1
    fields=$(jq -ers 'select(length == 1) | .[0] | select(.servers | type == "array" and length <= 2)
        | [.login,.subject,.resource,.ipv4,.mail_host,.provider,.servers[]]
        | select(all(.[]; type == "string" and test("\\A[!-~]*\\z"))) | .[]' "$file") || return 1
    mapfile -t values <<< "$fields"
    (( ${#values[@]} >= 6 )) || return 1
    intent=$(lemper_dns_access_intent "$tree" "$domain" "${values[@]}") || return 1
    lemper_dns_access_match "$file" "$intent"
}

function lemper_dns_access_enroll() (
    local file dir intent descriptor pin temp
    if ! file=$(lemper_dns_access_path "$1" "$2") || ! intent=$(lemper_dns_access_intent "$@"); then
        error "Invalid DNS access enrollment, hosting account or provider settings."
        return 1
    fi
    dir="${file%/*}"
    if [[ -f "$file" ]]; then
        descriptor=$(lemper_dns_access_match "$file" "$intent") ||
            { error "DNS access enrollment changed. Revoke and verify again."; return 1; }
        pin=$(jq -er .incarnation <<< "$descriptor") || return 1
    else
        [[ "${DRYRUN:-false}" != true ]] || { info "Would enroll DNS access for $2."; return 0; }
        pin=$(openssl rand -hex 16) && [[ "$pin" =~ ^[a-f0-9]{32}$ ]] || return 1
        if [[ ! -d "$dir" ]]; then
            lemper_exec install -d -m0700 -- "$dir" && lemper_exec sync -- "${dir%/*}" || return 1
        fi
        temp=$(lemper_exec mktemp "$dir/.enroll.XXXXXXXX") || return 1
        trap 'rm -f -- "$temp"' EXIT
        jq -ce --arg incarnation "$pin" '. + {$incarnation}' <<< "$intent" > "$temp" &&
            lemper_exec chmod 0600 -- "$temp" && lemper_exec sync -- "$temp" &&
            lemper_exec mv -T -- "$temp" "$file" || return 1
    fi
    [[ "${DRYRUN:-false}" == true ]] || lemper_exec sync -- "$dir" || return 1
    printf 'incarnation %s\n' "$pin"
)

function lemper_dns_access_revoke() {
    local file
    file=$(lemper_dns_access_path "$1" "$2") || return 1
    [[ -d "${file%/*}" ]] || return 0
    [[ "${DRYRUN:-false}" != true ]] || { info "Would revoke DNS access for $2."; return 0; }
    lemper_exec rm -f -- "$file" && lemper_exec sync -- "${file%/*}"
}

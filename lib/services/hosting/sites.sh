#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Hosting Site Limits                                          |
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


# Provisioning callers hold the core operation lock from reservation through
# registration. Readers count a hostname once even if its receipt persists.
function lemper_hosting_site_domain() {
    [[ ${#1} -le 250 && "$1" == "${1,,}" ]] && core_is_valid_fqdn "$1"
}

function lemper_hosting_site_file() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%g:%a:%h' -- "$1")" == 0:0:600:1 &&
        "$(stat -c '%s' -- "$1")" -le 8192 ]]
}

function lemper_hosting_site_paths() {
    local nginx="${LEMPER_NGINX_DIR:-/etc/nginx}" state="${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}"
    lemper_directory_trusted "$state" && lemper_directory_trusted "$nginx/sites-available" &&
        lemper_directory_trusted "$nginx/sites-enabled" && lemper_directory_trusted "$1/site-reservations"
}

function lemper_hosting_site_present() {
    local nginx="${LEMPER_NGINX_DIR:-/etc/nginx}" dir suffix file
    for dir in sites-available sites-enabled; do
        for suffix in conf ssl-conf nonssl-conf; do
            file="$nginx/$dir/$1.$suffix"
            [[ ! -e "$file" && ! -L "$file" ]] || return 0
        done
    done
    return 1
}

function lemper_hosting_site_owner() {
    local domain="$1" state="${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}" owner
    lemper_hosting_site_file "$state/$domain.conf" || return 1
    owner=$(awk -F= -v domain="$domain" '
        $1 == "OWNER_MARKER" {marker=substr($0,index($0,"=")+1); m++}
        $1 == "DOMAIN" {name=substr($0,index($0,"=")+1); d++}
        $1 == "OWNER" {owner=substr($0,index($0,"=")+1); o++}
        END {
            if (m != 1 || d != 1 || o != 1 || marker != "lemper-site-v1" || name != domain) exit 1
            print owner
        }
    ' "$state/$domain.conf") && is_valid_username "$owner" || return 1
    printf '%s\n' "$owner"
}

function lemper_hosting_site_reservation() {
    local row
    lemper_hosting_site_file "$1" || return 1
    row=$(<"$1") || return 1
    [[ "$row" =~ ^([a-z_][a-z0-9_-]{0,31})\ ([1-9][0-9]{0,9})$ ]] || return 1
    printf '%s\n' "$row"
}

function lemper_hosting_site_usage() {
    local user="$1" uid="$2" detail="${3:-false}" root state file domain owner row
    local -A registered=()
    local -a reserved=()
    is_valid_username "$user" && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    root=$(lemper_hosting_root) && lemper_hosting_site_paths "$root" || return 1
    state="${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}"
    for file in "$state"/*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        domain="${file##*/}" domain="${domain%.conf}"
        core_is_valid_fqdn "$domain" || return 1
        lemper_hosting_site_present "$domain" || continue
        owner=$(lemper_hosting_site_owner "$domain") || return 1
        if [[ "$owner" == "$user" ]]; then registered[$domain]=1; fi
    done
    for file in "$root/site-reservations"/*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        domain="${file##*/}" domain="${domain%.conf}"
        lemper_hosting_site_domain "$domain" && row=$(lemper_hosting_site_reservation "$file") || return 1
        [[ "${row% *}" == "$user" ]] || continue
        [[ "$row" == "$user $uid" ]] || return 1
        if [[ -z "${registered[$domain]+set}" ]]; then reserved+=("$domain"); fi
    done
    printf '%s %s\n' "${#registered[@]}" "${#reserved[@]}"
    if [[ "$detail" == true && "${#reserved[@]}" -gt 0 ]]; then printf 'Reserved %s\n' "${reserved[@]}"; fi
}

# Admission takes the current assignment, including retired plans, from disk.
# Verify any existing reservation before treating it as this caller's slot.
function lemper_hosting_site_admit() {
    local user="$1" domain="$2" operation="$3" root assignment policy limit uid registered reserved receipt owner
    local LEMPER_HOSTING_STATE=()
    root=$(lemper_hosting_root) || return 1
    assignment="$root/assignments/$user.conf"
    receipt="$root/site-reservations/${domain,,}.conf"
    is_valid_username "$user" && core_is_valid_fqdn "$domain" || return 1
    lemper_directory_trusted "$root/assignments" && lemper_directory_trusted "$root/site-reservations" || return 1
    if [[ ! -e "$assignment" && ! -L "$assignment" && ! -e "$receipt" && ! -L "$receipt" ]]; then return 0; fi
    uid=$(id -u -- "$user") && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    if [[ -e "$receipt" || -L "$receipt" ]]; then
        [[ "$domain" == "${domain,,}" && "$(lemper_hosting_site_reservation "$receipt")" == "$user $uid" ]] || {
            error "The hostname has a managed site reservation for a different hosting identity."
            return 1
        }
    fi
    if [[ ! -e "$assignment" && ! -L "$assignment" ]]; then return 0; fi
    lemper_hosting_site_file "$assignment" && lemper_hosting_state_read "$user" &&
        [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] || {
        error "Reconcile the hosting assignment before registering a site."
        return 1
    }
    lemper_hosting_site_file "$root/plans/${LEMPER_HOSTING_STATE[1]}.conf" &&
        policy=$(lemper_hosting_plan_read "${LEMPER_HOSTING_STATE[1]}" policy) || return 1
    policy="${policy% *}" limit="${policy##* }"
    [[ "$limit" != 0 ]] || return 0
    lemper_hosting_site_domain "$domain" || {
        error "Managed site limits require a lowercase hostname of at most 250 characters."
        return 1
    }
    lemper_hosting_site_paths "$root" || return 1
    if [[ "$operation" == adopt || "$operation" == provision ]] && lemper_hosting_site_present "$domain" &&
        [[ -e "${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}/$domain.conf" ||
           -L "${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}/$domain.conf" ]]; then
        owner=$(lemper_hosting_site_owner "$domain") || return 1
        [[ "$owner" == "$user" ]] || { error "The site is registered to a different owner."; return 1; }
        return 0
    fi
    if [[ -e "$receipt" ]]; then return 0; fi
    read -r registered reserved <<< "$(lemper_hosting_site_usage "$user" "$uid")" || return 1
    [[ "$registered:$reserved" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    (( registered + reserved < limit )) || {
        error "Managed site limit reached for $user ($registered registered, $reserved reserved, limit $limit)."
        return 4
    }
    [[ "$operation" != adopt && "${DRYRUN:-false}" != true ]] || return 0
    lemper_hosting_write "$receipt" "$user $uid" &&
        lemper_exec sync -- "$receipt" "${receipt%/*}"
}

function lemper_hosting_site_finish() {
    local user="$1" domain="$2" action="$3" root file uid
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/site-reservations" || return 1
    is_valid_username "$user" && core_is_valid_fqdn "$domain" || return 1
    file="$root/site-reservations/${domain,,}.conf"
    if [[ ! -e "$file" && ! -L "$file" ]]; then return 0; fi
    [[ "$domain" == "${domain,,}" ]] || return 1
    lemper_hosting_site_paths "$root" || return 1
    uid=$(id -u -- "$user") && [[ "$(lemper_hosting_site_reservation "$file")" == "$user $uid" ]] || return 1
    if [[ "$action" == committed ]]; then
        lemper_hosting_site_present "$domain" && [[ "$(lemper_hosting_site_owner "$domain")" == "$user" ]] || return 1
    elif lemper_hosting_site_present "$domain"; then
        error "The hostname has an Nginx registration. Reconcile it with site adopt or site remove."
        return 1
    fi
    [[ "${DRYRUN:-false}" != true ]] || return 0
    lemper_exec rm -f -- "$file" && lemper_exec sync -- "${file%/*}"
}

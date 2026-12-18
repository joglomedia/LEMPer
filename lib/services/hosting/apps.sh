#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Hosting Application Limits                                    |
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


# The parent site owner supplies the plan for both the root app and its mounts.
# Provisioning callers hold the shared core lock while checking and committing.
function lemper_hosting_app_paths() {
    local tree="${LEMPER_HOSTING_TREE:-}" nginx="${LEMPER_NGINX_DIR:-${LEMPER_HOSTING_TREE:-}/etc/nginx}"
    lemper_hosting_site_paths "$1" &&
        lemper_directory_trusted "${LEMPER_SITE_APP_STATE_DIR:-$tree/etc/lemper/site-apps}" &&
        lemper_directory_trusted "$nginx/site-apps" && lemper_directory_trusted "$tree/etc/lemper/vhost.d" &&
        lemper_directory_trusted "$tree/var/lib/lemper-panel-apps" && lemper_directory_trusted "$1/app-reservations"
}

function lemper_hosting_app_mount() { [[ "$1" == / || "$1" =~ ^/[a-z][a-z0-9_-]{0,63}$ ]]; }

function lemper_hosting_app_cli_receipt() {
    local digest
    digest=$(printf '%s\n' "${2,,}" "$3" | sha256sum) || return 1
    printf '%s/app-reservations/%s.conf\n' "$1" "${digest%% *}"
}

function lemper_hosting_app_file_exists() { [[ -e "$1" || -L "$1" ]]; }

function lemper_hosting_app_mount_present() {
    local tree="${LEMPER_HOSTING_TREE:-}" nginx="${LEMPER_NGINX_DIR:-${LEMPER_HOSTING_TREE:-}/etc/nginx}"
    lemper_hosting_app_file_exists "${LEMPER_SITE_APP_STATE_DIR:-$tree/etc/lemper/site-apps}/$1/${2#/}.conf" ||
        lemper_hosting_app_file_exists "$nginx/site-apps/$1/${2#/}.conf"
}

# A prior panel pilot already keeps protected authorization and deployment
# receipts. The published directory identity survives normal tenant writes.
function lemper_hosting_app_panel_usage() {
    local user="$1" uid="$2" adopting="$3" tree="${LEMPER_HOSTING_TREE:-}" directory journal job row phase
    local login account_uid domain site project public current pending
    directory="$tree/var/lib/lemper-panel-apps"
    for journal in "$directory"/*/deploy.json; do
        lemper_hosting_app_file_exists "$journal" || continue
        job="${journal%/*}"
        lemper_directory_trusted "$job" && lemper_hosting_site_file "$journal" &&
            lemper_hosting_site_file "$job/phase" || return 1
        [[ "${job##*/}" =~ ^[a-f0-9]{32}$ ]] || return 1
        phase=$(<"$job/phase") || return 1
        case "$phase" in prepared|applying|recovery_required|deployed) ;; conflict) continue ;; *) return 1 ;; esac
        row=$(jq -er '
            .release as $r | $r.target as $t
            | select($r.application == "snappymail" and ($t.uid | type == "number" and floor == . and . > 0))
            | [$t.login,$t.uid,$t.domain,$t.site,$r.project,$t.root] | @tsv
        ' "$journal") || return 1
        IFS=$'\t' read -r login account_uid domain site project public <<< "$row" || return 1
        core_is_valid_fqdn "$domain" && [[ "$site" =~ ^[a-z][a-z0-9_-]{0,63}$ &&
            "$public" == "$tree/var/www/lemper-panel-projects/$site/public" ]] || return 1
        pending="$directory/$site.deploy.pending"
        if [[ "$phase" != deployed ]]; then
            if lemper_hosting_app_file_exists "$pending"; then
                lemper_hosting_site_file "$pending" || return 1
                if [[ "$(< "$pending")" == "${job##*/}" ]]; then
                    if [[ "$login" == "$user" || "$domain" == "$adopting" ]]; then
                        [[ "$login" == "$user" && "$account_uid" == "$uid" ]] || return 1
                        printf 'reserved %s /\n' "$domain"
                    fi
                elif [[ "$phase" != prepared ]]; then
                    return 1
                fi
            elif [[ "$phase" != prepared ]]; then
                return 1
            fi
            continue
        fi
        if lemper_hosting_site_present "$domain"; then
            lemper_directory_trusted "${public%/*}" || return 1
            [[ -d "$public" && ! -L "$public" ]] || continue
            current=$(LC_ALL=C TZ=UTC0 stat -c '%d:%i:%w:%u' -- "$public") || return 1
            if [[ "$current" == "$project" ]] &&
                { [[ "$domain" == "$adopting" ]] || [[ "$(lemper_hosting_site_owner "$domain")" == "$user" ]]; }; then
                printf 'registered %s /\n' "$domain"
            fi
        fi
    done
}

function lemper_hosting_app_usage() {
    local user="$1" uid="$2" detail="${3:-false}" adopting="${4:-}" tree="${LEMPER_HOSTING_TREE:-}"
    local root file domain owner row key mount source fragment
    local nginx="${LEMPER_NGINX_DIR:-${LEMPER_HOSTING_TREE:-}/etc/nginx}"
    local site_state="${LEMPER_SITE_STATE_DIR:-${LEMPER_HOSTING_TREE:-}/etc/lemper/sites}"
    local mounts="${LEMPER_SITE_APP_STATE_DIR:-${LEMPER_HOSTING_TREE:-}/etc/lemper/site-apps}"
    local -A registered=() reserved=()
    local -a site_files=()
    is_valid_username "$user" && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    root=$(lemper_hosting_root) && lemper_hosting_app_paths "$root" || return 1
    site_files=("$site_state"/*.conf)
    if [[ -n "$adopting" ]]; then site_files+=("$site_state/$adopting.conf"); fi
    for file in "${site_files[@]}"; do
        domain="${file##*/}" domain="${domain%.conf}"
        [[ "$domain" == "$adopting" ]] || lemper_hosting_app_file_exists "$file" || continue
        core_is_valid_fqdn "$domain" || return 1
        lemper_hosting_site_present "$domain" || continue
        if [[ "$domain" != "$adopting" ]]; then
            owner=$(lemper_hosting_site_owner "$domain") || return 1
            [[ "$owner" == "$user" ]] || continue
        fi
        if lemper_hosting_app_file_exists "$tree/etc/lemper/vhost.d/$domain.conf"; then
            # Only the presence of protected installation metadata is needed.
            lemper_hosting_site_file "$tree/etc/lemper/vhost.d/$domain.conf" || return 1
            registered["$domain /"]=1
        fi
        for source in "$mounts/$domain" "$nginx/site-apps/$domain"; do
            lemper_directory_trusted "$source" || return 1
            for fragment in "$source"/*.conf; do
                lemper_hosting_app_file_exists "$fragment" || continue
                [[ -f "$fragment" && ! -L "$fragment" && "$(stat -c '%u:%g:%h' -- "$fragment")" == 0:0:1 ]] || return 1
                mount="${fragment##*/}" mount="/${mount%.conf}"
                lemper_hosting_app_mount "$mount" || return 1
                registered["$domain $mount"]=1
            done
        done
    done
    row=$(lemper_hosting_app_panel_usage "$user" "$uid" "$adopting") || return 1
    if [[ -n "$row" ]]; then
        while read -r source domain mount; do
            if [[ "$source" == registered ]]; then
                registered["$domain $mount"]=1
            else
                reserved["$domain $mount"]=1
            fi
        done <<< "$row"
    fi
    for file in "$root/app-reservations"/*.conf; do
        lemper_hosting_app_file_exists "$file" || continue
        lemper_hosting_site_file "$file" || return 1
        read -r owner source domain mount < "$file" || return 1
        is_valid_username "$owner" && [[ "$source" =~ ^[1-9][0-9]{0,9}$ ]] &&
            lemper_hosting_site_domain "$domain" && lemper_hosting_app_mount "$mount" &&
            [[ "$file" == "$(lemper_hosting_app_cli_receipt "$root" "$domain" "$mount")" ]] || return 1
        [[ "$owner" == "$user" || "$domain" == "$adopting" ]] || continue
        [[ "$owner" == "$user" && "$source" == "$uid" ]] || return 1
        reserved["$domain $mount"]=1
    done
    for key in "${!registered[@]}"; do
        if [[ -n "${reserved[$key]:-}" ]]; then unset 'reserved[$key]'; fi
    done
    printf '%s %s\n' "${#registered[@]}" "${#reserved[@]}"
    if [[ "$detail" == true && "${#reserved[@]}" -gt 0 ]]; then printf 'Reserved %s\n' "${!reserved[@]}" | LC_ALL=C sort; fi
}

function lemper_hosting_app_limit() {
    local owner="$1" uid="$2" root="$3" assignment="$3/assignments/$1.conf" plan row limit
    local LEMPER_HOSTING_STATE=()
    lemper_directory_trusted "${assignment%/*}" || return 1
    if ! lemper_hosting_app_file_exists "$assignment"; then printf '0\n'; return 0; fi
    lemper_hosting_site_file "$assignment" && lemper_hosting_state_read "$owner" &&
        [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] || return 1
    plan="${LEMPER_HOSTING_STATE[1]}"
    lemper_directory_trusted "$root/plans" && lemper_hosting_site_file "$root/plans/$plan.conf" &&
        row=$(lemper_hosting_plan_read "$plan" entitlements) || return 1
    read -r _ _ _ _ _ limit _ <<< "$row" || return 1
    printf '%s\n' "$limit"
}

# CLI failures retain a receipt. The panel keeps its own protected pending
# receipt, so it only checks capacity here and publishes that receipt itself.
function lemper_hosting_app_admit() {
    local owner="$1" domain="$2" mount="$3" source="$4" root file assignment limit uid registered reserved
    is_valid_username "$owner" && core_is_valid_fqdn "$domain" && lemper_hosting_app_mount "$mount" || return 1
    root=$(lemper_hosting_root) && file=$(lemper_hosting_app_cli_receipt "$root" "$domain" "$mount") || return 1
    assignment="$root/assignments/$owner.conf"
    lemper_directory_trusted "$root/assignments" && lemper_directory_trusted "$root/app-reservations" || return 1
    if ! lemper_hosting_app_file_exists "$assignment" && ! lemper_hosting_app_file_exists "$file"; then return 0; fi
    uid=$(id -u -- "$owner") && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    limit=$(lemper_hosting_app_limit "$owner" "$uid" "$root") || return 1
    if lemper_hosting_app_file_exists "$file"; then
        lemper_hosting_site_file "$file" && [[ "$source" == cli && "$(< "$file")" == "$owner $uid $domain $mount" ]] || return 4
        return 0
    fi
    [[ "$limit" != 0 ]] || return 0
    lemper_hosting_site_domain "$domain" || { error "App limits require a lowercase site hostname."; return 4; }
    read -r registered reserved <<< "$(lemper_hosting_app_usage "$owner" "$uid")" &&
        [[ "$registered:$reserved" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    (( registered + reserved < limit )) || {
        error "Managed app limit reached for $owner ($registered registered, $reserved reserved, limit $limit)."
        return 6
    }
    [[ "$source" == cli && "${DRYRUN:-false}" != true ]] || return 0
    lemper_hosting_write "$file" "$owner $uid $domain $mount" && lemper_exec sync -- "$file" "${file%/*}"
}

function lemper_hosting_app_finish() {
    local owner="$1" domain="$2" mount="$3" action="$4" root file uid tree="${LEMPER_HOSTING_TREE:-}"
    is_valid_username "$owner" && core_is_valid_fqdn "$domain" && lemper_hosting_app_mount "$mount" || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/app-reservations" &&
        file=$(lemper_hosting_app_cli_receipt "$root" "$domain" "$mount") || return 1
    lemper_hosting_app_file_exists "$file" || return 0
    uid=$(id -u -- "$owner") && lemper_hosting_site_file "$file" &&
        [[ "$(< "$file")" == "$owner $uid $domain $mount" ]] && lemper_hosting_app_paths "$root" || return 1
    if [[ "$action" == committed ]]; then
        if [[ "$mount" == / ]]; then
            lemper_hosting_site_present "$domain" &&
                lemper_hosting_site_file "$tree/etc/lemper/vhost.d/$domain.conf" || return 1
        else
            lemper_hosting_app_mount_present "$domain" "$mount" || return 1
        fi
    else
        if [[ "$mount" == / ]]; then
            ! lemper_hosting_site_present "$domain" || return 1
        else
            ! lemper_hosting_app_mount_present "$domain" "$mount" || return 1
        fi
    fi
    [[ "${DRYRUN:-false}" != true ]] || return 0
    lemper_exec rm -- "$file" && lemper_exec sync -- "${file%/*}"
}

# Adoption can register several existing apps at once. Include them in the
# projected count and deduplicate any reservations already held for the site.
function lemper_hosting_app_check_adoption() {
    local owner="$1" domain="$2" root limit uid registered reserved
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/assignments" || return 1
    lemper_hosting_app_file_exists "$root/assignments/$owner.conf" || return 0
    uid=$(id -u -- "$owner") && limit=$(lemper_hosting_app_limit "$owner" "$uid" "$root") || return 1
    [[ "$limit" != 0 ]] || return 0
    read -r registered reserved <<< "$(lemper_hosting_app_usage "$owner" "$uid" false "$domain")" &&
        [[ "$registered:$reserved" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    (( registered + reserved <= limit )) || {
        error "Adopting this site would exceed the managed app limit for $owner."
        return 4
    }
}

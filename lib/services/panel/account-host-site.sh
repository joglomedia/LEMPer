#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Hosting Account Websites                                    |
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

function lemper_panel_host_nginx_dump() (
    set -o pipefail
    timeout --foreground -k 1s 5s /usr/sbin/nginx -T | head -c 2097153
)

# Inspect the active configuration, including files outside sites-enabled.
# Exact names take precedence over wildcards and regexes in Nginx.
function lemper_panel_host_nginx_names() {
    local domain="$1" enabled="$2" conf="$3" required="$4" nodename
    nodename=$(hostname) || return 1
    awk -v domain="$domain" -v enabled="$enabled" -v conf="$conf" -v required="$required" -v nodename="$nodename" '
        function consume(    name) {
            if (!present) return
            if (tokens++ == 0) directive = token
            else if (directive == "server_name") {
                name = tolower(token)
                if (name == "$hostname") name = tolower(nodename)
                sub(/\.$/, "", name)
                if (file == enabled || file == conf) {
                    if (name == domain) found = 1
                } else if (name == domain || name ~ /^~/ ||
                    (substr(name,1,1) == "." && (substr(name,2) == domain || ends(domain,name))) ||
                    (substr(name,1,2) == "*." && ends(domain,substr(name,2))) ||
                    (substr(name,length(name)-1) == ".*" && index(domain,substr(name,1,length(name)-1)) == 1)) {
                    conflict = 1
                }
            }
            present = 0
            token = ""
        }
        function ends(a,b) { return length(a) > length(b) && substr(a,length(a)-length(b)+1) == b }
        /^# configuration file .*:$/ && !quote && !present && !tokens {
            file = substr($0,22,length($0)-22)
            next
        }
        {
            for (i=1; i<=length($0); i++) {
                c = substr($0,i,1)
                if (escaped) { token = token c; escaped = 0 }
                else if (c == "\\") { present = escaped = 1 }
                else if (quote) {
                    if (c == quote) quote = ""
                    else token = token c
                } else if (c == "\"" || c == "\047") { present = 1; quote = c }
                else if (c == "#" && !present) break
                else if (c ~ /[[:space:]]/) consume()
                else if (c == "{" && token ~ /\$$/) { variable = 1; token = token c }
                else if (c == "}" && variable) { variable = 0; token = token c }
                else if (c ~ /[;{}]/) { consume(); tokens = 0 }
                else { present = 1; token = token c }
            }
            if (quote) token = token "\n"
            else if (!escaped) consume()
        }
        END {
            if (conflict) exit 4
            if (quote || escaped || tokens || (required == "true" && !found)) exit 1
        }
    '
}

function lemper_panel_host_nginx_check() {
    local tree="$1" domain="$2" enabled="$3" conf="$4" required="$5" dump
    lemper_directory_trusted "$tree/etc/nginx" &&
        lemper_panel_publication_root_file "$tree/etc/nginx/nginx.conf" || return 4
    dump=$(lemper_panel_host_nginx_dump) || return 1
    [[ -n "$dump" && ${#dump} -le 2097152 ]] || return 1
    lemper_panel_host_nginx_names "$domain" "$enabled" "$conf" "$required" <<< "$dump"
}

function lemper_panel_host_site_root() {
    local tree="$1" login="$2" uid="$3" root="$4" owner group mode mount device
    [[ "$root" == "$tree/home/$login/"* && "$root" =~ ^[A-Za-z0-9_./-]+$ &&
        "$(realpath -e -- "$root")" == "$root" && -d "$root" && ! -L "$root" ]] || return 4
    lemper_directory_trusted "${root%/*}" || return 4
    read -r owner group mode < <(stat -c '%u %g %a' -- "$root") || return 1
    [[ "$owner:$group" == "$uid:$uid" ]] && (( (8#$mode & 0027) == 0005 )) || return 4
    mount=$(lemper_panel_host_mount "$tree") || return 1
    [[ "$(findmnt -rn -T "$root" -o TARGET)" == "$mount" ]] || return 4
    device=$(stat -c %d -- "$root") || return 1
    lemper_panel_publication_quota "$tree" "$login" "$uid" "$device" >/dev/null || return 1
}

function lemper_panel_host_site_enabled() {
    local available="$1" enabled="$2" conf="$3" link
    [[ -L "$enabled" && "$(stat -c '%u:%g' -- "$enabled")" == 0:0 ]] || return 4
    IFS= read -r -d '' link < <(readlink -z -- "$enabled") || return 4
    case "$link" in
        "$available"|"../sites-available/${available##*/}") ;;
        *) return 4 ;;
    esac
    [[ "$(realpath -e -- "$enabled")" == "$conf" ]] || return 4
}

function lemper_panel_host_site_existing() {
    local tree="$1" login="$2" uid="$3" domain="$4" available="$5" enabled="$6" root conf
    local -A record=()
    lemper_panel_publication_record "$tree/etc/lemper/sites/$domain.conf" record || return 4
    [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" &&
        "${record[OWNER]:-}" == "$login" ]] || return 4
    root="${record[WEBROOT]:-}"
    lemper_panel_host_site_root "$tree" "$login" "$uid" "$root" || return $?
    conf=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$root" "$tree") || return 4
    lemper_panel_host_site_enabled "$available" "$enabled" "$conf" || return $?
    lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$conf" true || return $?
    printf '%s\n' "$root"
}

function lemper_panel_host_site_vhost() {
    local domain="$1" root="$2"
    printf 'server {\n    listen 80;\n    listen [::]:80;\n    server_name %s;\n    root %s;\n' "$domain" "$root"
    # shellcheck disable=SC2016 # Nginx expands the literal variables.
    printf '%s\n' \
        '    index index.html;' \
        '    autoindex off;' \
        '    disable_symlinks on;' \
        '    location ~ /\. { return 404; }' \
        '    location ~* \.(php[0-9]*|phtml|phar)$ { return 404; }' \
        '    location / { try_files $uri $uri/ =404; }' \
        '}'
}

function lemper_panel_host_site_directory() {
    local tree="$1" root="$2" uid="$3" mode="$4" mount
    lemper_directory_trusted "${root%/*}" && [[ -d "${root%/*}" ]] || return 4
    if ! lemper_panel_host_exists "$root"; then
        lemper_exec mkdir -m "$mode" -- "$root" || return 1
    fi
    [[ -d "$root" && ! -L "$root" && "$(realpath -e -- "$root")" == "$root" ]] || return 4
    mount=$(lemper_panel_host_mount "$tree") || return 1
    [[ "$(findmnt -rn -T "$root" -o TARGET)" == "$mount" ]] || return 4
    if [[ "$(stat -c '%u:%g:%a' -- "$root")" == "0:0:$mode" ]]; then
        lemper_exec chown -h -- "$uid:$uid" "$root" || return 1
    fi
    [[ "$(stat -c '%u:%g:%a' -- "$root")" == "$uid:$uid:$mode" ]] || return 4
    lemper_exec sync -- "$root" "${root%/*}"
}

function lemper_panel_host_site_reload() {
    lemper_exec timeout --foreground -k 1s 10s /usr/bin/systemctl reload nginx.service >/dev/null
}

function lemper_panel_host_site_name_free() {
    local domain="$1" directory candidate
    shift
    for directory in "$@"; do
        lemper_directory_trusted "$directory" || return 4
        for candidate in "$directory"/*; do
            lemper_panel_host_exists "$candidate" || continue
            candidate="${candidate##*/}"
            case "${candidate,,}" in
                "$domain"|"$domain.conf"|"$domain.ssl-conf"|"$domain.nonssl-conf") return 4 ;;
            esac
        done
    done
}

function lemper_panel_account_preflight() {
    local login="${1:-}" domain="${2:-}" tree state uid status=0
    local -A record=()
    [[ $# == 2 && "$domain" == "${domain,,}" && ${#domain} -le 250 ]] &&
        lemper_panel_host_login "$login" && core_is_valid_fqdn "$domain" || return 4
    lemper_panel_host_ready || return 1
    tree=$(lemper_panel_host_tree) || return 1
    state="$tree/etc/lemper/sites"
    lemper_directory_trusted "$state" || return 4
    if lemper_panel_host_exists "$state/$domain.conf"; then
        lemper_panel_publication_record "$state/$domain.conf" record &&
            [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" &&
                "${record[OWNER]:-}" == "$login" ]] || return 4
        uid=$(id -u "$login") || return 4
        lemper_panel_publication_site "$domain" "$login" "$uid" "${record[WEBROOT]:-}" "$tree" >/dev/null || return 4
        return 0
    fi
    lemper_panel_host_site_name_free "$domain" "$state" "$tree/etc/nginx/sites-available" \
        "$tree/etc/nginx/sites-enabled" || return $?
    lemper_panel_host_nginx_check "$tree" "$domain" '' '' false || status=$?
    # A corrupt or stopped Nginx can be repaired before resuming the site step.
    [[ "$status" != 4 ]] || return 4
}

function lemper_panel_account_site() {
    local login="${1:-}" uid="${2:-}" domain="${3:-}" request="${4:-}" tree state journal loaded evidence
    local available enabled marker workspace root path config record status=0
    [[ $# == 4 && "$domain" == "${domain,,}" ]] && core_is_valid_fqdn "$domain" || return 4
    # The host journal filename has a prefix and must fit NAME_MAX.
    [[ ${#domain} -le 250 ]] || return 4
    lemper_panel_account_verify_user "$login" "$uid" "$request" || return $?
    tree=$(lemper_panel_host_tree) || return 1
    state=$(lemper_panel_host_state_read "$tree") || return $?
    # shellcheck disable=SC2034 # The shared hosting capacity driver reads these paths.
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting" LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites"
    # shellcheck disable=SC2034 # The slot is shared with CLI site registration.
    local LEMPER_NGINX_DIR="$tree/etc/nginx"
    lemper_load_module services/hosting/sites || return 1
    journal="$state/site-$domain"
    loaded="$state/live-$domain"
    evidence="1 $request $uid $login"
    available="$tree/etc/nginx/sites-available/$domain.conf"
    enabled="$tree/etc/nginx/sites-enabled/$domain.conf"
    marker="$tree/etc/lemper/sites/$domain.conf"
    workspace="$tree/home/$login/webapps/$domain"
    root="$workspace/public"
    for path in "$available" "$enabled" "$marker"; do
        lemper_directory_trusted "${path%/*}" || return 4
    done
    [[ -d "${available%/*}" && -d "${enabled%/*}" ]] || return 1
    if ! lemper_panel_host_exists "$journal" && lemper_panel_host_exists "$marker"; then
        local existing
        existing=$(lemper_panel_host_site_existing "$tree" "$login" "$uid" "$domain" "$available" "$enabled") &&
            lemper_hosting_site_admit "$login" "$domain" provision &&
            lemper_hosting_site_finish "$login" "$domain" committed &&
            printf '%s\n' "$existing"
        return $?
    fi
    if ! lemper_panel_host_exists "$journal"; then
        if lemper_panel_host_exists "$workspace"; then return 4; fi
        lemper_panel_host_site_name_free "$domain" "${marker%/*}" "${available%/*}" "${enabled%/*}" || return $?
        lemper_panel_host_nginx_check "$tree" "$domain" '' '' false || return $?
        lemper_hosting_site_admit "$login" "$domain" provision || return "$?"
        lemper_panel_host_install "$journal" 600 "$evidence" || return $?
    fi
    lemper_panel_host_file "$journal" 600 && cmp -s -- "$journal" <(printf '%s\n' "$evidence") || return 4
    lemper_hosting_site_admit "$login" "$domain" provision || return "$?"
    config=$(lemper_panel_host_site_vhost "$domain" "$root") || return 1
    record=$(printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=%s\nOWNER=%s\nWEBROOT=%s\nRUNTIME=static\nDATABASE=' \
        "$domain" "$login" "$root") || return 1
    if lemper_panel_host_exists "$loaded"; then
        lemper_panel_host_file "$loaded" 600 && cmp -s -- "$loaded" <(printf '%s\n' "$evidence") || return 4
        lemper_hosting_site_finish "$login" "$domain" committed &&
            lemper_panel_host_site_existing "$tree" "$login" "$uid" "$domain" "$available" "$enabled"
        return $?
    fi
    # Before writing, distinguish our partial artifacts from a conflicting site.
    if lemper_panel_host_exists "$available"; then
        lemper_panel_host_file "$available" 644 && cmp -s -- "$available" <(printf '%s\n' "$config") || return 4
    fi
    if lemper_panel_host_exists "$marker"; then
        lemper_panel_host_file "$marker" 600 && cmp -s -- "$marker" <(printf '%s\n' "$record") || return 4
    fi
    if lemper_panel_host_exists "$enabled"; then
        lemper_panel_host_site_enabled "$available" "$enabled" "$available" || return $?
    fi
    lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$available" false || return $?
    lemper_directory_trusted "$workspace" || return 4
    if ! lemper_panel_host_exists "$workspace"; then
        lemper_exec mkdir -m 0711 -- "$workspace" && lemper_exec sync -- "${workspace%/*}" || return 1
    fi
    [[ "$(stat -c '%u:%g:%a' -- "$workspace")" == 0:0:711 ]] || return 4
    lemper_panel_host_site_directory "$tree" "$workspace/private" "$uid" 700 || return $?
    lemper_panel_host_site_directory "$tree" "$root" "$uid" 755 || return $?
    lemper_panel_host_site_root "$tree" "$login" "$uid" "$root" || return $?
    if ! lemper_panel_host_exists "${marker%/*}"; then
        lemper_exec mkdir -m 0700 -- "${marker%/*}" && lemper_exec sync -- "$tree/etc/lemper" || return 1
    fi
    lemper_panel_host_install "$available" 644 "$config" || return $?
    lemper_panel_host_install "$marker" 600 "$record" || return $?
    if ! lemper_panel_host_exists "$enabled"; then
        lemper_exec ln -sT -- "../sites-available/$domain.conf" "$enabled" || return 1
        lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$available" true || status=$?
        if ((status != 0)); then
            lemper_exec rm -- "$enabled" || return 1
            return "$status"
        fi
        lemper_exec sync -- "${enabled%/*}" || return 1
    else
        lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$available" true || return $?
    fi
    lemper_panel_host_site_reload || return 1
    lemper_panel_host_install "$loaded" 600 "$evidence" || return $?
    lemper_hosting_site_finish "$login" "$domain" committed &&
        lemper_panel_host_site_existing "$tree" "$login" "$uid" "$domain" "$available" "$enabled"
}

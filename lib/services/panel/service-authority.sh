#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Nginx Service Authority                                    |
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

# The publication stores the operator's login/UID separately from the sanitized
# admin grants. Both must still agree with independent current bindings and NSS.
function lemper_panel_service_authority() (
    set -o pipefail
    local tree="$1" subject="$2" action="${3:-service.nginx.reload}" inputs="$1/etc/lemper/panel" store="$1/run/lemper-panel-inventory/current"
    local identity="$store/account-operators/$subject.json" snapshot="$store/admin/$subject.json" file login uid gid
    local installation="${LEMPER_PANEL_INSTALLATION:-}" observations grant current
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] && current=$(lemper_panel_site_installation "$tree") &&
        [[ "$current" == "$installation" ]] && lemper_panel_publication_installed "$tree" || return 3
    for file in "$inputs/enrollments.json" "$inputs/current-bindings.json" "$identity"; do
        lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
            [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    gid=$(lemper_panel_publication_gid admin) && lemper_panel_root_file "$snapshot" &&
        [[ "$(stat -c '%g:%a' -- "$snapshot")" == "$gid:640" && "$(stat -c %s -- "$snapshot")" -le 2097152 ]] || return 3
    observations=$(lemper_panel_publication_bindings "$inputs/current-bindings.json" |
        jq -ce --arg subject "$subject" --slurpfile published "$identity" '
            [.identities[] | select(.subject == $subject and .login != "root")] as $actor
            | select(($actor|length) == 1 and $actor == $published)
            | {version:1,identities:$actor,aliases:[],resources:[.resources[] | select(.kind == "stack" and .key == "localhost")]}'
    ) || return 3
    IFS=$'\t' read -r login uid < <(jq -er '.identities[0] | [.login,.uid] | @tsv' <<< "$observations") &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null || return 3
    grant=$(lemper_panel_inventory "$inputs/enrollments.json" <(printf '%s' "$observations") "$subject" |
        jq -ce --arg subject "$subject" --arg action "$action" --slurpfile published "$snapshot" '
            def stack: select(.version == 1 and .subject == $subject and .role == "operator")
                | [.grants[] | select(.kind == "stack" and .name == "localhost")]
                | select(length == 1) | .[0]
                | select((.actions | index("health.read")) != null and (.actions | index($action)) != null)
                | {id,generation};
            stack as $live | select(($published|length) == 1 and ($published[0] | stack) == $live) | $live'
    ) || return 3
    jq -ncS --argjson grant "$grant" --arg subject "$subject" --arg login "$login" --argjson uid "$uid" \
        '$grant + {$subject,$login,$uid}'
)

# A registered enabled site has both the core ownership marker and the selector
# pointing to its own vhost. Unknown listeners are outside this domain list.
function lemper_panel_service_sites() (
    set -o pipefail
    local tree="$1" registered="$1/etc/lemper/sites" enabled="$1/etc/nginx/sites-enabled" scratch="$2"
    local file name domain available target total=0
    local -A record=()
    : > "$scratch/domains" || return 1
    lemper_directory_trusted "$registered" && lemper_directory_trusted "$enabled" || return 1
    if [[ -d "$registered" && -d "$enabled" ]]; then
        # Cap the directory walk before expanding names or performing per-site reads.
        find "$enabled" -mindepth 1 -maxdepth 1 -name '*.conf' -printf '%f\0' |
            head -c 262145 > "$scratch/selectors" || return 1
        [[ "$(stat -c %s -- "$scratch/selectors")" -le 262144 ]] || return 1
        while IFS= read -r -d '' name; do
            domain="${name%.conf}" file="$registered/$name"
            core_is_valid_fqdn "$domain" || continue
            [[ -e "$file" || -L "$file" ]] || continue
            ((++total <= 256)) || return 1
            [[ "$(stat -c %s -- "$file")" -le 16384 ]] && lemper_panel_publication_record "$file" record identity &&
                [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" ]] || return 1
            [[ -L "$enabled/$name" && "$(stat -c %u -- "$enabled/$name")" == 0 ]] || return 1
            target=$(readlink -- "$enabled/$name") && [[ "$target" == "../sites-available/$name" ||
                "$target" == "$tree/etc/nginx/sites-available/$name" ]] || return 1
            available=$(lemper_panel_publication_vhost "$tree" "$domain") &&
                [[ "$(realpath -e -- "$enabled/$name")" == "$available" ]] || return 1
            printf '%s\n' "${domain,,}" >> "$scratch/domains" || return 1
        done < "$scratch/selectors"
    fi
    jq -Rsc 'split("\n") | map(select(length>0)) | sort | select(length == (unique|length))' "$scratch/domains"
)

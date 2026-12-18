#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Application Authority                                      |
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

# Normalize only the grant fields relevant to the application gateway.
function lemper_panel_apps_claims() {
    local enrollment="$1" bindings="$2" subject="$3"
    jq -nec --arg subject "$subject" --slurpfile enrolled "$enrollment" --slurpfile bound "$bindings" '
        ($enrolled[0].subjects[] | select(.id == $subject and .role == "hosting")
            | {subject:.id, login, uid}) as $actor
        | select(any($bound[0].identities[]; . == $actor))
        | INDEX($bound[0].resources[]; .id) as $bindings
        | $actor + {resources:[$enrolled[0].resources[] | select(.owner == $subject)
            | {id, kind, key, owner, root, generation,
               actions:(.actions | sort), runtimes:((.runtimes // []) | sort)}
            | select(({id, kind, key, owner, root}) == $bindings[.id])
            | if .kind == "site" and (.actions | index("site.read") != null
                     and length == (unique | length)
                     and (. - ["site.read","files.list","files.download","files.write",
                               "site.database.read","site.database.create","site.database.rotate","site.database.delete","site.database.login.delete","site.database.export","site.database.download","site.database.restore","site.backup.read","site.backup.restore","site.app.deploy"] | length == 0))
              then .actions |= map(select(. == "site.read" or . == "site.app.deploy" or
                    . == "site.database.read" or . == "site.database.create" or . == "site.database.rotate" or . == "site.database.delete" or . == "site.database.login.delete" or . == "site.database.export" or . == "site.database.download" or . == "site.database.restore" or
                    . == "site.backup.read" or . == "site.backup.restore"))
              elif .kind == "app" and (.actions | index("app.read")) != null
              then .runtimes as $runtimes
                 | .actions |= map(select(. == "app.read" or
                    (. == "app.runtime.switch" and ($runtimes | length) > 0)))
              else empty end] | sort_by(.id)}
    '
}

function lemper_panel_apps_authorized() {
    local tree="$1" subject="$2" inputs="$1/etc/lemper/panel" current="$1/run/lemper-panel-inventory/current"
    local enrollment="$inputs/enrollments.json" bindings="$inputs/current-bindings.json"
    local snapshot="$current/tenant/$subject.json" companion="$current/apps/$subject.json"
    local file normalized claims result login uid empty_observations
    [[ "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 3
    lemper_panel_publication_installed "$tree" || return 1
    for file in "$inputs" "$current/tenant" "$current/apps"; do
        lemper_directory_trusted "$file" || return 1
    done
    [[ -f "$snapshot" && -f "$companion" ]] || return 3
    lemper_panel_publication_root_file "$snapshot" && lemper_panel_publication_private_file "$companion" || return 1
    for file in "$enrollment" "$bindings"; do
        [[ -e "$file" || -L "$file" ]] || return 3
        lemper_panel_publication_private_file "$file" || return 1
    done
    for file in "$enrollment" "$bindings" "$snapshot" "$companion"; do
        [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 1
    done
    empty_observations='{"version":1,"identities":[],"resources":[],"aliases":[]}'
    lemper_panel_review_legacy "$enrollment" <(printf '%s\n' "$empty_observations") <(printf '[]\n') >/dev/null ||
        return 1
    normalized=$(lemper_panel_publication_bindings "$bindings") || return 1
    claims=$(lemper_panel_apps_claims "$enrollment" <(printf '%s\n' "$normalized") "$subject") || return 3
    result=$(jq -nec --arg subject "$subject" --slurpfile enrolled <(printf '%s\n' "$claims") \
        --slurpfile approved "$companion" --slurpfile published "$snapshot" '
        $enrolled[0] as $claims
        | select(($published | length) == 1 and ($approved | length) == 1
            and ($published[0] | .version == 1 and .role == "hosting" and .subject == $subject)
            and ($approved[0] | {subject, login, uid}) == ($claims | {subject, login, uid}))
        | INDEX($published[0].grants[]; .id) as $public
        | INDEX($approved[0].resources[]; .id) as $private
        | $claims | .resources |= map(select(. as $r | $public[$r.id] as $g
            | $private[$r.id] == $r and $g.kind == $r.kind and $g.name == $r.key
              and $g.generation == $r.generation
              and all($r.actions[]; . as $action | $g.actions | index($action) != null)))
    ') || return 3
    login=$(jq -er '.login' <<< "$result") && uid=$(jq -er '.uid' <<< "$result") &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null || return 3
    printf '%s\n' "$result"
}

# Check the selector separately from the available config so disabling a site
# or redirecting the link to another vhost immediately withdraws app authority.
function lemper_panel_apps_enabled_vhost() {
    local tree="$1" domain="$2" nginx="$1/etc/nginx" enabled conf target main="$1/etc/nginx/nginx.conf"
    core_is_valid_fqdn "$domain" && lemper_directory_trusted "$nginx/sites-enabled" &&
        lemper_panel_publication_root_file "$main" || return 1
    awk '
        $1 == "include" && ($2 == "/etc/nginx/sites-enabled/*;" || $2 == "/etc/nginx/sites-enabled/*.conf;") {
            if (NF == 2 || $3 ~ /^#/) found++
        }
        END { exit (found != 1) }
    ' "$main" || return 1
    enabled="$nginx/sites-enabled/$domain.conf"
    [[ -L "$enabled" && "$(stat -c %u -- "$enabled")" == 0 ]] || return 1
    target=$(readlink -- "$enabled") || return 1
    case "$target" in
        "$nginx/sites-available/$domain.conf"|../sites-available/"$domain.conf") ;;
        *) return 1 ;;
    esac
    conf=$(lemper_panel_publication_vhost "$tree" "$domain") || return 1
    [[ "$(realpath -e -- "$enabled")" == "$conf" ]] || return 1
    printf '%s\n' "$conf"
}

# The core mount parser establishes the containing server block. LEMPer
# declares server_name and listen as literal directives in these vhosts.
function lemper_panel_apps_server() {
    local conf="$1" domain="$2" anchor="${3:-0}"
    awk -v domain="$domain" -v anchor="$anchor" '
        function finish() {
            if (owns_name && ((anchor && contains_anchor) || (!anchor && has_root))) {
                found++
                http = loopback_http && !redirect
            }
        }
        /^[[:space:]]*server[[:space:]]*\{[[:space:]]*(#.*)?$/ {
            finish()
            owns_name = contains_anchor = loopback_http = redirect = has_root = 0
            active = 1
        }
        active && NR == anchor { contains_anchor = 1 }
        active && $1 == "root" { has_root = 1 }
        active && $1 == "server_name" {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) break
                name = $i
                sub(/;$/, "", name)
                if (tolower(name) == tolower(domain)) owns_name = 1
                if ($i ~ /;$/) break
            }
        }
        active && $1 == "listen" && $2 ~ /^(80|\*:80|0\.0\.0\.0:80|127\.0\.0\.1:80);?$/ {
            loopback_http = 1
            for (i = 3; i <= NF && $i !~ /^#/; i++)
                if ($i ~ /^ssl;?$/) redirect = 1
        }
        active && $1 == "return" && $2 == "301" { redirect = 1 }
        END { finish(); if (found != 1) exit 1; print http ? "true" : "false" }
    ' "$conf"
}

# Include inode and timestamps as well as bytes so replacing a managed
# registration or editing and restoring it still expires an outstanding review.
function lemper_panel_apps_file_facts() (
    set -o pipefail
    {
        stat -c '%d:%i:%u:%g:%a:%y:%z' -- "$@" && sha256sum -- "$@"
    } | sha256sum | cut -d ' ' -f 1
)

function lemper_panel_apps_digest() (
    set -o pipefail
    printf '%s\n' "$@" | sha256sum | cut -d ' ' -f 1
)

# Protect installed includes before the core app parser reads their contents.
function lemper_panel_apps_nginx_config() (
    set -o pipefail
    local nginx="$1" directory file
    for directory in "$nginx/includes" "$nginx/vhost"; do
        lemper_directory_trusted "$directory" || return 1
        [[ -d "$directory" ]] || continue
        find "$directory" \( -type d -o -type l -o -name '*.conf' -o -name '*.stub' \) -print0 |
            LC_ALL=C sort -z |
            while IFS= read -r -d '' file; do
                [[ "$file" != *[[:cntrl:]]* ]] || return 1
                if [[ -d "$file" ]]; then
                    lemper_directory_trusted "$file" || return 1
                else
                    lemper_panel_publication_root_file "$file" || return 1
                    printf '%s\n' "$file"
                fi
            done || return 1
    done
)

# Recovery may call this while the protected fragment and metadata disagree
# about runtime. Project identity and the active parent route still have to agree.
function lemper_panel_apps_route() {
    local tree="$1" domain="$2" mount="$3" login="$4" uid="$5" public="$6"
    local nginx="$1/etc/nginx" sites="$1/etc/lemper/sites" conf fragment state project parent_uid
    local inspection anchor hooked http fingerprint identity candidate enabled selector
    # shellcheck disable=SC2034 # Read by the core Nginx mount helpers.
    local LEMPER_NGINX_DIR="$nginx"
    local -A parent_record=()
    local -a files=()
    [[ "$mount" =~ ^/[a-z][a-z0-9_-]{0,63}$ && "$public" =~ ^/[A-Za-z0-9_./\ -]+/public$ ]] &&
        is_valid_username "$login" && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    conf=$(lemper_panel_apps_enabled_vhost "$tree" "$domain") || return 1
    lemper_directory_trusted "$sites" && lemper_panel_publication_record "$sites/$domain.conf" parent_record &&
        is_valid_username "${parent_record[OWNER]:-}" || return 1
    parent_uid=$(id -u "${parent_record[OWNER]}") &&
        lemper_panel_publication_account "${parent_record[OWNER]}" "$parent_uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "${parent_record[OWNER]}" "$parent_uid" \
            "${parent_record[WEBROOT]:-}" "$tree" >/dev/null || return 1

    fragment="$nginx/site-apps/$domain/${mount#/}.conf"
    state="$tree/etc/lemper/site-apps/$domain/${mount#/}.conf"
    lemper_directory_trusted "${fragment%/*}" && lemper_directory_trusted "${state%/*}" &&
        lemper_panel_publication_root_file "$fragment" && lemper_panel_publication_private_file "$state" || return 1
    project="${public%/public}"
    [[ "$(safe_webroot "$project" "$login")" == "$project" &&
        "$(safe_webroot "$public" "$login")" == "$public" && -f "$public/index.php" &&
        ! -L "$public/index.php" && "$(stat -c %u -- "$public/index.php")" == "$uid" ]] || return 1
    identity=$(stat -c '%d:%i:%u' -- "$project" "$public" "$public/index.php") || return 1
    [[ "$(stat -c %u -- "$project")" == "$uid" && "$(stat -c %u -- "$public")" == "$uid" ]] || return 1

    inspection=$(lemper_panel_apps_nginx_config "$nginx") || return 1
    while IFS= read -r candidate; do
        [[ -z "$candidate" ]] || files+=("$candidate")
    done <<< "$inspection"
    if [[ -e "$nginx/fastcgi_params" || -L "$nginx/fastcgi_params" ]]; then
        lemper_panel_publication_root_file "$nginx/fastcgi_params" || return 1
        files+=("$nginx/fastcgi_params")
    fi
    for candidate in "${fragment%/*}"/*.conf; do
        [[ -e "$candidate" || -L "$candidate" ]] || continue
        lemper_panel_publication_root_file "$candidate" || return 1
        [[ "$candidate" == "$fragment" ]] || files+=("$candidate")
    done
    lemper_load_module services/nginx/apps || return 1
    inspection=$(lemper_nginx_app_inspect "$domain" "$conf") && read -r anchor hooked <<< "$inspection" &&
        [[ "$hooked" != 0 ]] || return 1
    lemper_nginx_app_check_include "$nginx/includes/fastcgi.conf" &&
        lemper_nginx_app_check_include "$nginx/includes/rules_restriction.conf" || return 1
    http=$(lemper_panel_apps_server "$conf" "$domain" "$anchor") || return 1
    fingerprint=$(lemper_panel_apps_file_facts "$nginx/nginx.conf" "$conf" "$sites/$domain.conf" "${files[@]}") &&
        enabled=$(stat -c '%d:%i:%z' -- "$nginx/sites-enabled/$domain.conf") &&
        selector=$(stat -c '%d:%i:%z' -- "$nginx/sites-available/$domain.conf") &&
        fingerprint=$(lemper_panel_apps_digest "$fingerprint" "$identity" "$enabled" "$selector") || return 1
    jq -nc --arg project "$project" --arg fragment "$fragment" --arg metadata "$state" --argjson http "$http" \
        --arg host_fingerprint "$fingerprint" '{project:$project, fragment:$fragment, metadata:$metadata,
                                              http:$http, host_fingerprint:$host_fingerprint}'
}

# The socket must be listening under the installed FPM service. A leftover
# pathname after a stop or a socket served by another process is insufficient.
function lemper_panel_apps_fpm_listener() {
    local binary="$1/usr/local/lib/lemper-panel/lemper-panel" version="$2" socket="$3" pool="$4" uid="$5"
    local pid children worker name
    local -a workers=()
    pid=$(systemctl show --property=MainPID --value "php$version-fpm.service") &&
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] && lemper_directory_trusted "${binary%/*}" &&
        lemper_panel_publication_root_file "$binary" &&
        "$binary" probe-fpm-peer "$socket" "$pid" || return 1
    # The peer credential proves the listener belongs to the root master.
    # Verify the selected pool's effective UID independently in procfs.
    children=$(cat -- "/proc/$pid/task/$pid/children") && read -r -a workers <<< "$children" || return 1
    for worker in "${workers[@]}"; do
        [[ "$worker" =~ ^[1-9][0-9]*$ && "$worker" != "$pid" ]] || continue
        IFS= read -r -d '' name < "/proc/$worker/cmdline" || continue
        [[ "$name" == "php-fpm: pool $pool" ]] || continue
        if awk -v uid="$uid" -v pid="$pid" '
            $1 == "Uid:" { expected_uid = ($2 == uid && $3 == uid) }
            $1 == "PPid:" { expected_parent = ($2 == pid) }
            END { exit !(expected_uid && expected_parent) }
        ' "/proc/$worker/status"; then
            printf '%s\n' "$pid"
            return 0
        fi
    done
    return 1
}

function lemper_panel_apps_pool_facts() {
    local tree="$1" login="$2" uid="$3" runtime="$4" version pool file main socket actual pid
    local fingerprint identity web_account owner gid directory directory_owner mode
    local LEMPER_PHP_DIR="$1/etc/php"
    local -a configs=()
    [[ "$runtime" =~ ^php@(8\.[2-5])$ ]] || return 1
    version="${BASH_REMATCH[1]}"
    is_valid_username "$login" && [[ "$login" != root ]] || return 1
    lemper_panel_publication_account "$login" "$uid" >/dev/null || return 1
    pool="$login"
    main="$LEMPER_PHP_DIR/$version/fpm/php-fpm.conf"
    file="${main%/*}/pool.d/$pool.conf"
    if [[ "$login" == www-data && ! -e "$file" && ! -L "$file" ]]; then
        pool=www
        file="${file%/*}/www.conf"
    fi
    lemper_directory_trusted "${file%/*}" &&
        lemper_panel_publication_root_file "$main" && lemper_panel_publication_root_file "$file" || return 1
    awk -v pattern="/etc/php/$version/fpm/pool.d/*.conf" '
        /^[[:space:]]*include[[:space:]]*=/ {
            sub(/^[[:space:]]*include[[:space:]]*=[[:space:]]*/, "")
            sub(/[[:space:]]*;.*$/, "")
            sub(/[[:space:]]+$/, "")
            if ($0 != pattern) exit 1
            includes++
        }
        END { if (includes != 1) exit 1 }
    ' "$main" || return 1
    configs=("${file%/*}"/*.conf)
    local candidate
    for candidate in "${configs[@]}"; do
        lemper_panel_publication_root_file "$candidate" || return 1
    done
    awk -v pool="$pool" -v selected="$file" '
        /^[[:space:]]*([;#]|$)/ { next }
        /^[[:space:]]*include[[:space:]]*=/ { exit 1 }
        /^[[:space:]]*\[/ {
            name=$0; sub(/^[[:space:]]*\[/, "", name); sub(/\][[:space:]]*$/, "", name)
            if (name == pool) { if (FILENAME != selected || section++) exit 1 }
            else if (FILENAME == selected) exit 1
        }
        FILENAME == selected && /^[[:space:]]*user[[:space:]]*=/ { if (!section || users++) exit 1 }
        FILENAME == selected && /^[[:space:]]*listen[[:space:]]*=/ { if (!section || sockets++) exit 1 }
        END { if (section != 1 || users != 1 || sockets != 1) exit 1 }
    ' "${configs[@]}" || return 1
    lemper_load_module services/php/lifecycle || return 1
    socket=$(lemper_php_pool_socket "$version" "$login") || return 1
    case "$socket" in
        "/run/php/php$version-fpm.$login.sock"|"/var/run/php/php$version-fpm.$login.sock") ;;
        "/run/php/php$version-fpm.sock"|"/var/run/php/php$version-fpm.sock")
            [[ "$pool" == www ]] || return 1 ;;
        *) return 1 ;;
    esac
    actual="$tree/run/php/${socket##*/}"
    directory="${actual%/*}"
    web_account=$(getent passwd www-data) &&
        [[ "$web_account" == www-data:* && "$web_account" != *$'\n'* ]] || return 1
    IFS=: read -r _ _ owner gid _ <<< "$web_account"
    # Debian's tmpfiles configuration can give /run/php to the web server.
    # The tenant itself must not be able to replace a pathname in that directory.
    lemper_directory_trusted "${directory%/*}" && [[ -d "$directory" && ! -L "$directory" ]] &&
        read -r directory_owner mode < <(stat -c '%u %a' -- "$directory") &&
        [[ "$directory_owner" == 0 || ( "$directory_owner" == "$owner" && "$uid" != "$owner" ) ]] &&
        (( (8#$mode & 0022) == 0 )) && [[ -S "$actual" && ! -L "$actual" ]] || return 1
    if [[ -z "$tree" ]]; then
        [[ "$(realpath -e -- "$socket")" == "$actual" ]] || return 1
    fi
    identity=$(stat -c '%d:%i:%u:%g:%a:%h' -- "$actual") || return 1
    case "$identity" in
        *:"$owner":"$gid":660:1|*:0:"$gid":660:1) ;;
        *) return 1 ;;
    esac
    pid=$(lemper_panel_apps_fpm_listener "$tree" "$version" "$actual" "$pool" "$uid") &&
        [[ "$(stat -c '%d:%i:%u:%g:%a:%h' -- "$actual")" == "$identity" ]] &&
        fingerprint=$(lemper_panel_apps_file_facts "$main" "$file") &&
        fingerprint=$(lemper_panel_apps_digest "$fingerprint" "$identity" "$pid") || return 1
    jq -nc --arg socket "$socket" --arg fingerprint "$fingerprint" '{socket:$socket, pool_fingerprint:$fingerprint}'
}

function lemper_panel_apps_mount() {
    local tree="$1" domain="$2" mount="$3" login="$4" uid="$5" public="$6"
    local route facts state fragment socket fingerprint
    local -A record=()
    route=$(lemper_panel_apps_route "$@") &&
        state=$(jq -er '.metadata' <<< "$route") && fragment=$(jq -er '.fragment' <<< "$route") &&
        lemper_panel_publication_record "$state" record || return 1
    [[ "${record[OWNER_MARKER]:-}" == lemper-app-v1 && "${record[DOMAIN]:-}" == "$domain" &&
        "${record[MOUNT]:-}" == "$mount" && "${record[TYPE]:-}" == laravel && "${record[OWNER]:-}" == "$login" &&
        "${record[WEBROOT]:-}" == "${public%/public}" && "${record[PUBLIC_ROOT]:-}" == "$public" ]] || return 1
    facts=$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "${record[RUNTIME]:-}") &&
        socket=$(jq -er '.socket' <<< "$facts") && lemper_load_module services/nginx/apps || return 1
    cmp -s -- "$fragment" <(lemper_nginx_app_render "$mount" "$public" "$socket") || return 1
    fingerprint=$(lemper_panel_apps_file_facts "$state" "$fragment") || return 1
    jq -nc --argjson route "$route" --argjson pool "$facts" --arg runtime "${record[RUNTIME]}" \
        --arg mount_fingerprint "$fingerprint" \
        '$route + $pool + {runtime:$runtime, mount_fingerprint:$mount_fingerprint}'
}

function lemper_panel_apps_grant() {
    local tree="$1" subject="$2" app="$3" claims grant
    [[ "$app" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 3
    claims=$(lemper_panel_apps_authorized "$tree" "$subject") || return "$?"
    grant=$(lemper_panel_apps_grant_row "$claims" "$app") || return "$?"
    jq -ec 'select(.actions | index("app.runtime.switch") != null)' <<< "$grant" || return 3
}

function lemper_panel_apps_grant_row() {
    local claims="$1" app="$2" row fingerprint domain
    row=$(jq -ecS --arg app "$app" '
        {login, uid} as $actor | .resources[] | select(.id == $app and .kind == "app")
        | (.key | split("/")) as $parts | select($parts | length == 2)
        | {id, owner, domain:$parts[0], mount:("/" + $parts[1]),
           document_root:.root, generation, runtimes, actions} + $actor
    ' <<< "$claims") || return 3
    domain=$(jq -er '.domain' <<< "$row") && core_is_valid_fqdn "$domain" || return 3
    fingerprint=$(lemper_panel_apps_digest "$row") || return 1
    jq -ec --arg fingerprint "$fingerprint" '. + {grant_fingerprint:$fingerprint}' <<< "$row"
}

function lemper_panel_apps_app_details() {
    local tree="$1" grant="$2" domain mount login uid public details effective http runtime facts fingerprint
    local revision=""
    local choices=() pools=()
    IFS=$'\t' read -r domain mount login uid public < <(jq -r '
        [.domain, .mount, .login, .uid, .document_root] | join("\t")
    ' <<< "$grant") || return 1
    details=$(lemper_panel_apps_mount "$tree" "$domain" "$mount" "$login" "$uid" "$public") || return 4
    effective=$(jq -er '.runtime' <<< "$details") && http=$(jq -r '.http' <<< "$details") || return 1
    if [[ "$http" == true ]] && jq -e '.actions | index("app.runtime.switch") != null' <<< "$grant" >/dev/null; then
        while IFS= read -r runtime; do
            [[ "$runtime" != "$effective" ]] || continue
            facts=$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "$runtime") || continue
            pools+=("$runtime:$facts")
            choices+=("$runtime")
        done < <(jq -r '.runtimes[]' <<< "$grant")
        if (( ${#choices[@]} )); then
            fingerprint=$(jq -ecS '{
                host_fingerprint, pool_fingerprint, mount_fingerprint, runtime
            }' <<< "$details") || return 1
            revision=$(lemper_panel_apps_digest "$grant" "$fingerprint" "${pools[@]}") || return 1
        fi
    fi
    jq -nec --argjson grant "$grant" --argjson host "$details" --arg revision "$revision" \
        '$grant + $host + {revision:$revision, choices:$ARGS.positional}' --args "${choices[@]}"
}

function lemper_panel_apps_target() {
    local grant
    grant=$(lemper_panel_apps_grant "$@") || return "$?"
    lemper_panel_apps_app_details "$1" "$grant"
}

function lemper_panel_apps_site_details() {
    local tree="$1" domain="$2" login="$3" uid="$4" root="$5" conf actual type runtime
    local state="$1/etc/lemper/sites/$2.conf"
    local -A record=()
    conf=$(lemper_panel_apps_enabled_vhost "$tree" "$domain") &&
        actual=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$root" "$tree") &&
        [[ "$conf" == "$actual" ]] &&
        lemper_panel_apps_server "$conf" "$domain" >/dev/null &&
        lemper_panel_publication_record "$state" record &&
        lemper_load_module services/nginx/vhost || return 1
    type=$(lemper_nginx_vhost_type "$conf") || return 1
    runtime=$(lemper_panel_publication_runtime "$state" "$conf" "$login") || runtime=unknown
    if [[ "${record[RUNTIME]:-}" == static ]] && [[ "$type" == static ]]; then
        runtime=static
    fi
    jq -nc --arg app_type "${type:-website}" --arg runtime "$runtime" '{app_type:$app_type, runtime:$runtime}'
}

# shellcheck source=lib/services/panel/app-deploy-authority.sh
. "${BASH_SOURCE[0]%/*}/app-deploy-authority.sh" || return 1

function lemper_panel_apps_catalog() {
    local tree="$1" subject="$2" claims login uid entries id kind domain document_root generation grant details
    local deploy preview
    local resources=()
    claims=$(lemper_panel_apps_authorized "$tree" "$subject") || return "$?"
    IFS=$'\t' read -r login uid < <(jq -r '[.login, .uid] | join("\t")' <<< "$claims") || return 1
    entries=$(jq -r '.resources[] | [.id, .kind, .key, .root, .generation,
        (.actions | index("site.app.deploy") != null)] | join("\t")' <<< "$claims") || return 1
    while IFS=$'\t' read -r id kind domain document_root generation deploy; do
        case "$kind" in
            site)
                details=$(lemper_panel_apps_site_details "$tree" "$domain" "$login" "$uid" "$document_root") ||
                    continue
                details=$(jq -ec --arg id "$id" --arg name "$domain" --arg root "$document_root" \
                    --argjson generation "$generation" '. + {id:$id, kind:"site", name:$name, mount:"/",
                        document_root:$root, generation:$generation, revision:"", choices:[]}' <<< "$details") ||
                    return 1
                if [[ "$deploy" == true && "$(jq -r '.app_type' <<< "$details")" == snappymail ]] &&
                    preview=$(lemper_panel_deploy_preview "$tree" "$subject" "$id"); then
                    details=$(jq -ec --argjson deployment "$preview" '. + {$deployment}' <<< "$details") || return 1
                fi ;;
            app)
                grant=$(lemper_panel_apps_grant_row "$claims" "$id") || continue
                details=$(lemper_panel_apps_app_details "$tree" "$grant") || continue
                details=$(jq -ec '{id, kind:"app", name:.domain, app_type:"laravel", document_root,
                    mount, runtime, generation, revision, choices}' <<< "$details") || return 1 ;;
            *) continue ;;
        esac
        resources+=("$details")
    done <<< "$entries"
    printf '%s\n' "${resources[@]}" | jq -sc '{resources:.}'
}

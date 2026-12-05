#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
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

# Dedicated cache declarations and their consumers live in one HTTP-scope
# vhost file, so the installed config never has a partial declaration.
function lemper_nginx_cache_command() {
    local DRYRUN="${DRYRUN:-false}" action domain operand
    if [[ "${1:-}" == --dry-run ]]; then DRYRUN=true; shift; fi
    if (( $# > 0 )) && [[ "${!#}" == --dry-run ]]; then DRYRUN=true; set -- "${@:1:$#-1}"; fi
    action="${1:-}" domain="${2:-}" operand="${3:-}"
    if [[ "$action" == job ]]; then
        (( $# > 0 )) && shift
        [[ "$DRYRUN" != true ]] || { info "Would access the dedicated cache job service."; return 0; }
        /usr/local/lib/lemper-cache/lemper-panel cache-job "$@"
        return "$?"
    fi
    case "$action" in
        enable) [[ $# == 3 && "$operand" =~ ^(fastcgi|proxy)$ ]] || return 1 ;;
        purge-url)
            if [[ $# != 3 ]] || ! lemper_nginx_cache_path_valid "$operand"; then
                error "Invalid local cache URL path."
                return 1
            fi ;;
        disable|purge|status) [[ $# == 2 ]] || return 1 ;;
        *) error "Use site cache enable DOMAIN fastcgi|proxy, purge-url DOMAIN PATH, or status/purge/disable DOMAIN."; return 1 ;;
    esac
    if ! core_is_valid_fqdn "$domain" || [[ "$domain" != "${domain,,}" ]]; then
        error "Use the registered lowercase site hostname."
        return 1
    fi
    if [[ "$action" == status ]]; then lemper_nginx_cache_change "$action" "$domain" "$operand"; return "$?"; fi
    lemper_with_lock lemper_nginx_cache_change "$action" "$domain" "$operand"
}

function lemper_nginx_cache_path_valid() {
    local path="$1" lower="${1,,}" LC_ALL=C
    [[ ${#path} -le 2048 && "$path" =~ ^/([a-zA-Z0-9._~/-]|%[0-9a-fA-F]{2})*$ && "$path" != *//* ]] || return 1
    [[ ! "$lower" =~ %(0[0-9a-f]|1[0-9a-f]|7f|2f|5c|3f|23|25) &&
        ! "${lower//%2e/.}" =~ (^|/)[.]{1,2}(/|$) ]]
}

function lemper_nginx_cache_file_trusted() {
    local file="$1" owner mode links
    [[ -f "$file" && ! -L "$file" ]] &&
        read -r owner mode links < <(stat -c '%u %a %h' -- "$file") &&
        [[ "$owner:$links" == 0:1 ]] && (( (8#$mode & 0022) == 0 ))
}

# An installation reserves a fixed allocation per enrolled vhost, including a
# temporarily disabled site. Legacy zones are budgeted separately.
function lemper_nginx_cache_budget() {
    local dir="$1" limit file count=0
    case "$(detect_resource_profile)" in micro) limit=4 ;; small) limit=8 ;; *) limit=32 ;; esac
    for file in "$dir"/*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        lemper_nginx_cache_file_trusted "$file" || return 1
        if grep -q '^# LEMPer managed cache ' "$file"; then count=$((count + 1)); fi
    done
    (( count < limit )) || { error "Dedicated cache capacity is exhausted ($limit vhosts)."; return 1; }
}

function lemper_nginx_cache_policy() {
    local backend="$1" zone="$2" nginx_root="$3" work="$4" source
    source=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../etc/nginx/includes" && pwd -P) || return 1
    if [[ "$backend" == fastcgi ]]; then
        awk '/^## Purging FastCGI cache ##/ { found=1; exit } { print } END { exit !found }' \
            "$source/rules_fastcgi_cache.conf" >"$work/rules_fastcgi_cache" || return 1
        # shellcheck disable=SC2016 # Nginx expands these literal variables.
        awk -v zone="$zone" -v dir="$nginx_root" '
            $0 == "fastcgi_cache LEMPERCACHE;" {
                print "fastcgi_cache " zone ";"
                print "fastcgi_cache_key \"lemper-cache-v1:$" zone "_epoch:$scheme|$host|$server_port|$cache_uri\";"
                found++
                next
            }
            { sub("/etc/nginx/includes/", dir "/includes/"); print }
            END { exit found != 1 }
        ' "$source/fastcgi_cache.conf" >"$work/fastcgi_cache"
    else
        # shellcheck disable=SC2016 # Nginx expands these literal variables.
        awk -v zone="$zone" '
            $0 == "proxy_cache PROXYCACHE;" {
                print "proxy_cache " zone ";"
                print "proxy_cache_use_stale error timeout invalid_header updating http_500 http_502 http_503 http_504;"
                zone_count++
                next
            }
            /^proxy_cache_key / {
                print "proxy_cache_key \"lemper-cache-v1:$" zone "_epoch:$scheme|$host|$server_port|$proxy_host|$request_uri\";"
                key_count++
                next
            }
            { sub(/proxy_cache_server_error/, zone "_error"); print }
            END { exit zone_count != 1 || key_count != 1 }
        ' "$source/proxy_cache.conf" >"$work/proxy_cache"
    fi
}

function lemper_nginx_cache_render() {
    local action="$1" vhost="$2" work="$3" backend="$4" zone="$5" epoch="$6" cache_path="$7" root="$8"
    if [[ "$action" == enable ]]; then
        lemper_nginx_cache_policy "$backend" "$zone" "$root" "$work" || return 1
        printf '# LEMPer managed cache %s %s\n' "$backend" "$epoch"
        printf '%s_cache_path %s levels=1:2 keys_zone=%s:2m max_size=64m inactive=60m use_temp_path=off;\n' \
            "$backend" "$cache_path" "$zone"
        if [[ "$backend" == proxy ]]; then
            # shellcheck disable=SC2016 # Nginx expands $upstream_status.
            printf 'map $upstream_status $%s_error {\n    default 0;\n    ~5[0-9][0-9]$ 1;\n}\n' "$zone"
        fi
        # shellcheck disable=SC2016 # Nginx expands $request_uri.
        printf '# LEMPer begin cache keys\nmap $request_uri $%s_epoch {\n    default %s;\n}\n# LEMPer end cache keys\n' "$zone" "$epoch"
        printf '# LEMPer end cache http\n'
    fi
    awk -v action="$action" -v work="$work" -v backend="$backend" -v root="$root" '
        function managed(hook) {
            return backend == "proxy" ? hook == "proxy_cache" : hook == "fastcgi_cache" || hook == "rules_fastcgi_cache"
        }
        /^# LEMPer managed cache / && action == "disable" { block="http"; next }
        block == "http" && $0 != "# LEMPer end cache http" { next }
        /^[[:blank:]]*# LEMPer begin cache / && action == "disable" {
            if (block != "" || !managed($NF)) exit 1
            block=$NF
            match($0, /^[[:blank:]]*/)
            print substr($0, 1, RLENGTH) "#include " root "/includes/" block ".conf;"
            next
        }
        /^[[:blank:]]*# LEMPer end cache / && action == "disable" {
            if (block == "" || block != $NF) exit 1
            seen[block]++
            block=""
            next
        }
        block != "" { next }
        action == "enable" {
            if ($0 ~ /# LEMPer (managed|begin|end) cache /) exit 1
            if (match($0, /^[[:blank:]]*#?[[:blank:]]*include[[:blank:]]+/)) {
                rest=substr($0, RLENGTH+1)
                prefix=root "/includes/"
                hook=rest
                sub(/[.]conf;[[:blank:]]*(#.*)?$/, "", hook)
                hook=substr(hook, length(prefix)+1)
                if (index(rest, prefix) == 1 && rest != prefix hook && managed(hook)) {
                    match($0, /^[[:blank:]]*/)
                    indent=substr($0, 1, RLENGTH)
                    print indent "# LEMPer begin cache " hook
                    while ((result=getline line < (work "/" hook)) > 0) {
                        if (line != "") print indent line
                        else print ""
                    }
                    close(work "/" hook)
                    if (result < 0) exit 1
                    print indent "# LEMPer end cache " hook
                    seen[hook]++
                    next
                }
            }
        }
        { print }
        END {
            if (block != "" || (action == "disable" && seen["http"] != 1)) exit 1
            if (backend == "proxy" && seen["proxy_cache"] != 1) exit 1
            if (backend == "fastcgi" && (seen["fastcgi_cache"] != 1 || seen["rules_fastcgi_cache"] != 1)) exit 1
        }
    ' "$vhost"
}

function lemper_nginx_cache_invalidate() {
    local vhost="$1" action="$2" old="$3" new="$4" path="$5" pattern
    # Preserve the exact escaped path bytes, with a boundary before any query.
    pattern="~^${path//./[.]}"'(?:[?]|$)'
    awk -v site="$action" -v old="$old" -v new="$new" -v pattern="$pattern" '
        /^# LEMPer managed cache / && site == "purge" { sub(old "$", new); header++ }
        /^# LEMPer begin cache keys$/ { inside=1; start++ }
        /^# LEMPer end cache keys$/ { inside=0; end++ }
        inside && $1 == "default" {
            if (NF != 2 || $2 != old ";") exit 1
            default_seen++
            if (site == "purge") { print "    default " new ";"; next }
        }
        inside && /^    ~\^/ {
            if (site == "purge") next
            if ($1 == pattern) { replaced++; next }
            kept++
        }
        inside && /^}$/ && site == "purge-url" { print "    " pattern " " new ";" }
        { print }
        END {
            if (start != 1 || end != 1 || default_seen != 1 || replaced > 1 || kept >= 64 ||
                (site == "purge" && header != 1)) exit 1
        }
    ' "$vhost"
}

# Use the ordinary main config and include ordering, substituting only the
# enabled entry for this candidate. Keep the temporary main file beside it so
# main-config-relative includes retain their usual prefix.
function lemper_nginx_cache_test_config() {
    local root="$1" enabled="$2" candidate="$3" main_test="$4" entry pattern matched=false
    local -a includes=()
    pattern=$(awk -v prefix="$root/sites-enabled/" '
        $1 == "include" && ($2 == prefix "*;" || $2 == prefix "*.conf;") && (NF == 2 || $3 ~ /^#/) {
            file=$2; sub(/;$/, "", file); print file; count++
        }
        END { exit count != 1 }
    ' "$root/nginx.conf") || return 1
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        [[ "$entry" =~ ^/[A-Za-z0-9_./-]+$ ]] || return 1
        if [[ "$entry" == "$enabled" ]]; then entry="$candidate"; matched=true; fi
        includes+=("$entry")
    done < <(compgen -G "$pattern" | LC_ALL=C sort)
    [[ "$matched" == true ]] || return 1
    awk -v pattern="$pattern;" '
        FNR == NR { includes[++count]=$0; next }
        $1 == "include" && $2 == pattern {
            for (i=1; i<=count; i++) printf "    include \"%s\";\n", includes[i]
            next
        }
        { print }
    ' <(printf '%s\n' "${includes[@]}") "$root/nginx.conf" >"$main_test" &&
        nginx -t -c "$main_test"
}

function lemper_nginx_cache_workers() {
    local master="$1" children pid title
    children=$(cat "/proc/$master/task/$master/children") || return 1
    for pid in $children; do
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        if IFS= read -r -d '' title 2>/dev/null < "/proc/$pid/cmdline" && [[ "$title" == 'nginx: worker process' ]]; then
            printf '%s\n' "$pid"
        fi
    done
}

function lemper_nginx_cache_reload() {
    local master previous active pid _attempt
    master=$(systemctl show --value -p MainPID nginx.service) && [[ "$master" =~ ^[1-9][0-9]*$ ]] || return 1
    previous=$(lemper_nginx_cache_workers "$master") && [[ -n "$previous" ]] || return 1
    lemper_nginx_site_reload || return 1
    for _attempt in {1..50}; do
        active=$(lemper_nginx_cache_workers "$master") || return 1
        for pid in $previous; do
            if [[ $'\n'"$active"$'\n' == *$'\n'"$pid"$'\n'* ]]; then active=''; break; fi
        done
        [[ -z "$active" ]] || return 0
        sleep .1
    done
    error "Nginx did not confirm a replacement worker generation."
    return 1
}

function lemper_nginx_cache_change() (
    local action="$1" domain="$2" requested="$3" root="${LEMPER_NGINX_DIR:-/etc/nginx}"
    # The Nginx installer gives www-data ownership of /var/cache/nginx.
    # Keep dedicated zones under a root-controlled parent.
    local base="${LEMPER_NGINX_CACHE_ROOT:-/var/cache/lemper/nginx-sites}" vhost enabled target
    local state kind epoch generation="${4:-}" zone path work='' main_test='' published=false completed=false
    vhost="$root/sites-available/$domain.conf" enabled="$root/sites-enabled/$domain.conf"
    set -o pipefail
    if ! { [[ "$root:$base" =~ ^/[A-Za-z0-9_./-]+:/[A-Za-z0-9_./-]+$ ]] &&
        lemper_directory_trusted "$root/sites-available" && lemper_directory_trusted "$root/sites-enabled" &&
        lemper_nginx_cache_file_trusted "$vhost"; }; then
        error "The registered site configuration is unavailable or untrusted."
        return 1
    fi
    state=$(awk '/^# LEMPer managed cache / {
        if (++n > 1 || NF != 6 || $5 !~ /^(fastcgi|proxy)$/ || $6 !~ /^[0-9a-f]+$/ || length($6) != 32) exit 1
        print $5, $6
    }' "$vhost") || { error "Invalid dedicated cache record."; return 1; }
    read -r kind epoch <<< "$state"
    case "$action" in
        status)
            printf '%s: %s\n' "$domain" "${kind:-no dedicated cache}"; return 0 ;;
        enable)
            [[ -z "$kind" || "$kind" == "$requested" ]] || { error "Disable the current cache before switching backend."; return 1; }
            [[ -z "$kind" ]] || { info "$domain already has a dedicated $kind cache."; return 0; }
            kind="$requested"
            lemper_nginx_cache_budget "${vhost%/*}" || return 1 ;;
        disable)
            [[ -n "$kind" ]] || { info "$domain has no dedicated cache."; return 0; } ;;
        purge|purge-url)
            [[ -n "$kind" ]] || { error "$domain has no dedicated cache."; return 1; } ;;
    esac
    if ! awk -v host="$domain" '
        $1 == "server_name" {
            for (i=2; i<=NF && $i !~ /^#/; i++) {
                name=$i; sub(/;$/, "", name)
                if (tolower(name) == host) found=1
                if ($i ~ /;$/) break
            }
        }
        END { exit !found }
    ' "$vhost"; then
        error "The enabled vhost must declare the registered hostname."
        return 1
    fi
    if ! { target=$(realpath -e -- "$enabled") && [[ -L "$enabled" && "$target" == "$vhost" &&
        "$(stat -c %u -- "$enabled")" == 0 ]] && lemper_nginx_cache_file_trusted "$root/nginx.conf"; }; then
        error "Enable the registered vhost before changing its cache."
        return 1
    fi
    path="$base/$kind/$domain"
    lemper_directory_trusted "${path%/*}" && [[ ! -L "$path" ]] &&
        { [[ ! -e "$path" ]] || { [[ -d "$path" ]] && ! mountpoint -q -- "$path"; }; } || return 1
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would $action the dedicated $kind cache for $domain."; return 0; fi
    umask 077
    if [[ -z "$generation" ]]; then generation=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || return 1; fi
    [[ "$generation" =~ ^[0-9a-f]{32}$ && "$generation" != "$epoch" ]] || return 1
    zone=$(printf '%s' "$domain" | sha256sum | cut -c 1-24) || return 1
    zone="lemper_${kind}_$zone"
    work=$(lemper_exec mktemp -d -- "${vhost%/*}/.lemper-cache.XXXXXXXX") || return 1
    trap '
        if [[ "$published:$completed" == true:false ]]; then
            if ! lemper_exec cp -p -- "$work/old" "$work/restore" ||
                ! lemper_exec mv -fT -- "$work/restore" "$vhost" ||
                ! lemper_exec sync -- "${vhost%/*}" || ! lemper_nginx_cache_reload; then
                error "Cache rollback needs operator attention. Recovery directory: $work"
                exit 1
            fi
        fi
        [[ -z "$main_test" ]] || lemper_exec rm -f -- "$main_test"
        lemper_exec rm -r -- "$work"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    main_test=$(lemper_exec mktemp -- "$root/.lemper-cache-test.XXXXXXXX") &&
        lemper_exec cp -p -- "$vhost" "$work/old" || return 1
    if [[ "$action" == purge || "$action" == purge-url ]]; then
        # Old workers can finish filling their old key. A reload publishes a
        # new key to new workers without walking the cache directory.
        lemper_nginx_cache_invalidate "$vhost" "$action" "$epoch" "$generation" "$requested" >"$work/new" ||
            { error "Invalid cache key record or URL limit reached. Use a site-wide purge to retire the URL overrides."; return 1; }
    else
        lemper_nginx_cache_render "$action" "$vhost" "$work" "$kind" "$zone" "$generation" "$path" "$root" >"$work/new" ||
            { error "The site needs one supported $kind cache hook per required include."; return 1; }
        if [[ "$kind" == fastcgi ]] && grep -Fqx "    include $root/includes/cors-$domain.conf;" "$vhost"; then
            lemper_load_module services/nginx/features &&
                lemper_nginx_render_site_cors_includes "$domain" "$work/new" "$root" >"$work/cors" &&
                lemper_exec mv -fT -- "$work/cors" "$work/new" || return 1
        fi
    fi
    if [[ "$action" == enable ]]; then
        lemper_exec install -d -m 0755 -- "${path%/*}" || return 1
    fi
    lemper_exec chmod --reference="$vhost" "$work/new" && lemper_exec chown --reference="$vhost" "$work/new" &&
        lemper_nginx_cache_test_config "$root" "$enabled" "$work/new" "$main_test" &&
        lemper_exec sync -- "$work"/{old,new} || return 1
    published=true
    if ! lemper_exec mv -fT -- "$work/new" "$vhost" || ! lemper_exec sync -- "${vhost%/*}" || ! lemper_nginx_cache_reload; then
        error "Applying the cache configuration failed. Restoring the previous vhost."
        return 1
    fi
    completed=true
    success "Applied $action for the dedicated $kind cache on $domain."
)

# A durable job carries the original vhost digest and a unique epoch. After
# interruption replay can re-confirm an installed epoch without restoring a
# superseded key. The caller holds the shared lock for prepare and invalidate.
function lemper_nginx_operator_cache_job() {
    local verb="$1" request="$2" bindings="$3"
    local site proof domain kind op path epoch baseline file binding_hash vhost current expected pattern action
    IFS=$'\t' read -r site proof domain kind op epoch baseline path < <(
        jq -r '[.site,.binding,.domain,.backend,.operation,.epoch,.baseline,.path] | @tsv' <<< "$request"
    ) || return 3
    [[ "$site" =~ ^[a-z][a-z0-9_-]{0,47}$ && "$proof" =~ ^[a-f0-9]{64}$ && "$kind" =~ ^(fastcgi|proxy)$ ]] &&
        core_is_valid_fqdn "$domain" && [[ "$domain" == "${domain,,}" ]] || return 3
    file="$bindings/$site.json"
    lemper_directory_trusted "$bindings" && lemper_nginx_cache_file_trusted "$file" &&
        [[ "$(stat -c '%g:%a:%s' -- "$file")" =~ ^0:600:[0-9]{1,5}$ ]] || return 3
    binding_hash=$(sha256sum < "$file") && [[ "${binding_hash%% *}" == "$proof" ]] || return 3
    jq -e --arg site "$site" --arg domain "$domain" --arg backend "$kind" \
        '.site_id == $site and .domain == $domain and .backend == $backend' "$file" >/dev/null || return 3
    if [[ "$verb" == authorize ]]; then
        lemper_nginx_wordpress_cache_owner "$domain" "$file" || return 3
        printf '{}\n'
        return
    fi
    local root="${LEMPER_NGINX_DIR:-/etc/nginx}"
    vhost="$root/sites-available/$domain.conf"
    lemper_directory_trusted "$root/sites-available" && lemper_directory_trusted "$root/sites-enabled" &&
        lemper_nginx_cache_file_trusted "$vhost" &&
        [[ -L "$root/sites-enabled/$domain.conf" && "$(realpath -e -- "$root/sites-enabled/$domain.conf")" == "$vhost" &&
        "$(stat -c %u -- "$root/sites-enabled/$domain.conf")" == 0 ]] || return 4
    expected=$(awk '/^# LEMPer managed cache / {
        if (++count > 1 || NF != 6 || $6 !~ /^[a-f0-9]+$/ || length($6) != 32) exit 1
        print $5
    }' "$vhost") && [[ "$expected" == "$kind" ]] || return 4
    current=$(sha256sum < "$vhost") || return 1
    current="${current%% *}"
    if [[ "$verb" == prepare ]]; then
        jq -nc --arg baseline "$current" '{$baseline}'
        return "$?"
    fi
    [[ "$verb" == invalidate && "$epoch" =~ ^[a-f0-9]{32}$ && "$baseline" =~ ^[a-f0-9]{64}$ ]] || return 3
    local actor
    actor=$(jq -r '.actor // ""' <<< "$request") || return 3
    if [[ "$actor" == wordpress ]]; then
        lemper_nginx_wordpress_cache_owner "$domain" "$file" || return 3
    fi
    case "$op" in
        purge_site) [[ -z "$path" ]] || return 3; action=purge; pattern=default ;;
        purge_url)
            lemper_nginx_cache_path_valid "$path" || return 3
            action=purge-url; pattern="~^${path//./[.]}"'(?:[?]|$)' ;;
        *) return 3 ;;
    esac
    if [[ "$current" == "$baseline" ]]; then
        [[ -z "$actor" ]] || lemper_nginx_wordpress_cache_rate || return 5
        lemper_nginx_cache_change "$action" "$domain" "$path" "$epoch" >/dev/null || return 1
    elif awk -v pattern="$pattern" -v epoch="$epoch;" '
        /^# LEMPer begin cache keys$/ { inside=1 }
        /^# LEMPer end cache keys$/ { inside=0 }
        inside && NF == 2 && $1 == pattern && $2 == epoch { count++ }
        END { exit count != 1 }
    ' "$vhost"; then
        [[ -z "$actor" ]] || lemper_nginx_wordpress_cache_rate || return 5
        lemper_nginx_cache_reload >/dev/null || return 1
    else
        return 4
    fi
    printf '{}\n'
}

# Check the core ownership record again while holding the same lock as apply.
function lemper_nginx_wordpress_cache_owner() {
    local domain="$1" binding="$2" state="${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}" owner uid gid actual
    # shellcheck disable=SC2034 # The state reader sets these within this function's scope.
    local LEMPER_SITE_OWNER LEMPER_SITE_WEBROOT LEMPER_SITE_DATABASE
    IFS=$'\t' read -r owner uid gid < <(jq -er '.wordpress | [.login,.uid,.gid] | @tsv' "$binding") || return 1
    lemper_directory_trusted "$state" && lemper_nginx_cache_file_trusted "$state/$domain.conf" &&
        lemper_load_module runtime/site/state && lemper_site_read_state "$domain" || return 1
    actual=$(id -u -- "$owner") && [[ "$LEMPER_SITE_OWNER" == "$owner" && "$actual" == "$uid" ]] &&
        [[ "$(id -g -- "$owner")" == "$gid" ]]
}

# Paired with the host operation lock, this bounds reload attempts across all
# delegated sites. Operator requests retain their existing recovery path.
function lemper_nginx_wordpress_cache_rate() (
    local directory="${LEMPER_OPERATION_LOCK%/*}" stamp previous=0 temp
    stamp="$directory/cache-wordpress-apply"
    lemper_directory_trusted "$directory" || return 1
    if [[ -e "$stamp" || -L "$stamp" ]]; then
        lemper_nginx_cache_file_trusted "$stamp" && IFS= read -r previous < "$stamp" &&
            [[ "$previous" =~ ^[0-9]{1,12}$ ]] || return 1
    fi
    (( EPOCHSECONDS - 10#$previous >= 3 )) || return 1
    umask 077
    temp=$(lemper_exec mktemp -- "$directory/.cache-wordpress.XXXXXXXX") || return 1
    trap 'lemper_exec rm -f -- "$temp"' EXIT
    printf '%s\n' "$EPOCHSECONDS" >"$temp" && lemper_exec mv -fT -- "$temp" "$stamp"
)

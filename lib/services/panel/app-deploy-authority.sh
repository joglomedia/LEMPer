#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel SnappyMail Deployment Authority                            |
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

# Only the core SnappyMail server is eligible. Keep its complete location order,
# exact PHP handler, document root and mount hook. The provisioner can select
# listen addresses, enable its WAF and convert the server to HTTPS.
function lemper_panel_apps_deploy_profile() (
    set -o pipefail
    local tree="$1" domain="$2" public_root="$3" login="$4" runtime="$5" conf="$6" stage="$7"
    local LEMPER_NGINX_DIR="$tree/etc/nginx" directory include relative address host
    local -a includes=(fastcgi_params includes/{compression_gzip,rules_security,rules_restriction,fastcgi,rules_staticfiles}.conf)
    local -a files=("$conf" "$LEMPER_NGINX_DIR/includes/cache_static.conf" "$LEMPER_NGINX_DIR/includes/security_headers.conf")
    lemper_load_module services/nginx/vhost && lemper_load_module services/nginx/apps &&
        [[ "$(lemper_nginx_vhost_type "$conf")" == snappymail ]] && directory=$(lemper_nginx_vhost_dir) || return 1
    # Render from the versioned templates, independently of any installed override.
    LEMPER_NGINX_DIR="${directory%/vhost}" lemper_nginx_render_site snappymail "$domain" "$public_root" "$login" \
        "${runtime#php@}" > "$stage/http" || return 1
    if grep -Eq '^[[:space:]]*listen .*443 ssl;' "$conf"; then
        includes+=(includes/ssl.conf)
        awk -v domain="$domain" '
            /listen 80;/ {sub(/80;/,"443 ssl;"); print; print "    http2 on;"; next}
            /listen \[::\]:80;/ {sub(/:80;/,":443 ssl;")}
            /#ssl_(certificate|trusted_certificate)|#include \/etc\/nginx\/includes\/ssl.conf;/ {sub(/#/,"")}
            {print}
            END {print "server {\n    listen 80;\n    listen [::]:80;\n    server_name " domain ";"
                 print "    location / {\n        return 301 https://$server_name$request_uri;\n    }\n}"}
        ' "$stage/http" > "$stage/profile" || return 1
    else
        cp -- "$stage/http" "$stage/profile" || return 1
    fi
    # Only complete directives produced by LEMPer can vary. Keep the rest
    # of the server literal, including the placement of every location block.
    if grep -Eq '^[[:space:]]*include /etc/nginx/includes/modsec\.conf;$' "$conf"; then
        include="$LEMPER_NGINX_DIR/includes/modsec.conf"
        files+=("$include")
        lemper_panel_publication_root_file "$include" &&
            cmp -s <(sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d' "$include") \
                <(printf '%s\n' 'modsecurity on;' 'modsecurity_rules_file /etc/modsecurity/modsecurity.conf;') || return 1
        sed -i '0,/^    server_name /{ /^    server_name /a\    include /etc/nginx/includes/modsec.conf;
        }' "$stage/profile" || return 1
    fi
    local -a normalize=(-E -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' -e 's/^[[:space:]]+//')
    while IFS= read -r address; do
        case "$address" in
            \[*\]:*) host="${address#\[}"; core_is_valid_ipv6 "${host%\]:*}" || return 1 ;;
            *:*) core_is_valid_ipv4 "${address%:*}" || return 1 ;;
        esac
    done < <(awk '$1=="listen" {sub(/;$/,"",$2); print $2}' "$conf")
    sed "${normalize[@]}" -e 's/^listen ([0-9]{1,3}\.){3}[0-9]{1,3}:(80|443 ssl);$/listen \2;/' \
        -e 's/^listen \[[0-9A-Fa-f:.]+\]:(80|443 ssl);$/listen [::]:\1;/' "$conf" > "$stage/serving" &&
        sed "${normalize[@]}" "$stage/profile" > "$stage/expected" &&
        cmp -s "$stage/serving" "$stage/expected" || return 1
    for relative in "${includes[@]}"; do
        include="$LEMPER_NGINX_DIR/$relative"
        files+=("$include")
        if [[ "$relative" == includes/rules_security.conf ]] && cmp -s "$include" \
            <(sed -e 's/^#limit_req zone=/limit_req zone=/' -e 's/^#limit_conn conn=/limit_conn conn=/' \
                "${directory%/vhost}/$relative"); then
            lemper_nginx_app_check_include "$LEMPER_NGINX_DIR/includes/security_headers.conf" || return 1
        else
            lemper_nginx_app_check_include "$include" || return 1
        fi
    done
    if grep -q '^include /etc/nginx/includes/rules_archives.conf;' "$LEMPER_NGINX_DIR/includes/rules_restriction.conf"; then
        files+=("$LEMPER_NGINX_DIR/includes/rules_archives.conf")
    fi
    lemper_panel_apps_file_facts "${files[@]}"
)

# Inspect complete directives from the trusted Nginx include graph. A second
# hostname or filesystem route can be in conf.d, an included fragment, or a
# nonstandard enabled filename, independently of LEMPer's registrations.
function lemper_panel_apps_deploy_other_roots() {
    local domain="$1" nodename
    shift
    (( $# )) || return 0
    nodename=$(hostname) || return 1
    LC_ALL=C awk -v domain="${domain,,}" -v hostname="$nodename" '
        function finish(    i,name,path) {
            push()
            if (t[1]=="server_name") for (i=2; i<=n; i++) {
                name=tolower(t[i]); sub(/\.$/,"",name)
                if (name=="$hostname") name=tolower(hostname)
                if (name==domain || name=="." domain || name ~ /^~/) exit 1
                if (substr(name,1,2)=="*.") name=substr(name,2)
                if (substr(name,1,1)=="." && length(domain)>length(name) &&
                    substr(domain,length(domain)-length(name)+1)==name) exit 1
                if (name ~ /\.\*$/ && index(domain,substr(name,1,length(name)-1))==1) exit 1
            }
            if (t[1]=="root" || t[1]=="alias" || (t[1]=="set" && t[2]=="$root_path")) {
                if (n != (t[1]=="set" ? 3 : 2)) exit 1
                path=t[n]
                if (path=="$root_path" && t[1]=="root") used[FILENAME]=1
                else {
                    if (path !~ /^\// || path ~ /[$\\[:cntrl:]]/) exit 1
                    if (t[1]=="set") bound[FILENAME]=1
                    print path
                }
            }
            delete t; n=0
        }
        function push() {if (started) t[++n]=word; started=0; word=""}
        FNR==1 && (n || started || quote || escaped) {exit 1}
        {
            for (i=1;i<=length($0);i++) {
                c=substr($0,i,1)
                if (escaped) {word=word "\\" c; escaped=0}
                else if (c=="\\") {escaped=1; started=1}
                else if (quote) {if (c==quote) quote=""; else word=word c}
                else if (!started && c=="#") break
                else if (!started && (c=="\"" || c=="\047")) {started=1; quote=c}
                else if (c ~ /[[:space:]]/) push()
                else if (c==";" || c=="{" || c=="}") finish()
                else {started=1; word=word c}
            }
            if (quote || escaped) {word=word "\n"; escaped=0} else push()
        }
        END {if (n || started || quote || escaped) exit 1
            for (f in used) if (!(f in bound)) exit 1}
    ' "$@"
}

# A long-running systemd service can retain an older bind mount after an
# operator changes the host. Compare filesystem coordinates in both tables,
# allowing the service's read-only remounts of the same files and directories.
function lemper_panel_apps_deploy_mount_views() {
    local stage="$1" project="$2" coordinates="$3" device
    device=$(stat -c '%Hd:%Ld' -- "$project") &&
        lemper_panel_publication_mount_table "$stage/mount-table" &&
        lemper_panel_publication_mount_table "$stage/host-mounts" --task 1 || return 1
    local table
    for table in "$stage/mount-table" "$stage/host-mounts"; do
        lemper_panel_publication_check_mounts "$stage" "$project" "$project" "$coordinates" '' "$table" || return 1
    done
    jq -ne --arg project "$project" --arg private "${coordinates%/}/.stage/" --arg device "$device" \
        --rawfile files "$stage/view-paths" --rawfile roots "$stage/roots" \
        --slurpfile service "$stage/mount-table" --slurpfile host "$stage/host-mounts" '
        def coordinate($table; $path):
            [$table[0].filesystems[] | .target as $t | select($path==$t or ($path|startswith(($t|rtrimstr("/"))+"/")))]
            | sort_by(.target|length) | .[-1] as $m
            | if $m==null or (length>1 and .[-2].target==$m.target)
                or ($m["maj:min"] | type!="string" or (test("^[0-9]+:[0-9]+$") | not))
                or ($m.fsroot | type!="string" or (startswith("/") | not))
                or ($path==$project and ([$m["vfs-options"], $m["fs-options"]]
                    | all(.[]; split(",") | map(select(.=="ro" or .=="rw"))==["rw"]) | not))
              then error("ambiguous mount") else
                [$m["maj:min"], (($m.fsroot + "/" + ($path | ltrimstr($m.target))) |
                    split("/") | map(select(length>0)) | join("/"))] end;
        (($files|split("\n")) + ($roots|split("\n")|map(select(length>0)|split("\t")[2])) + [$project] | unique) as $paths
        | all(($host[0],$service[0]).filesystems[]; .["maj:min"]!=$device or (.fsroot|startswith($private)|not))
          and all($paths[] | select(length>0); . as $path | coordinate($service; $path)==coordinate($host; $path))
    ' >/dev/null
}

function lemper_panel_apps_deploy_isolated() (
    set -o pipefail
    local tree="$1" domain="$2" public_root="$3" conf="$4" stage="$5" project="${3%/public}"
    local enabled="$tree/etc/nginx/sites-enabled/$domain.conf" kind key path pin fsroot coordinates device
    local file item matched=0 graph identity nearest other
    local -a files=()
    local -A seen=()
    lemper_load_module services/panel/service-config &&
        graph=$(lemper_panel_service_config_graph "$tree" "$stage") || return 1
    printf '%s\n' "$public_root" "$tree/etc/lemper/sites" "$tree/etc/lemper/sites/$domain.conf" \
        "$tree/etc/nginx/sites-available" "$tree/etc/nginx/sites-enabled" "$tree/etc/nginx/conf.d" \
        "$tree/etc/lemper/site-apps/$domain" "$tree/etc/nginx/site-apps/$domain" "$tree/etc/lemper/panel" \
        "$tree/etc/lemper/panel/enrollments.json" "$tree/etc/lemper/panel/current-bindings.json" \
        "${@:6}" > "$stage/view-paths" || return 1
    # The graph records each selector and resolved filename as NUL-delimited
    # strings, followed by its checksum line on the first visit to a file.
    while IFS= read -r -d '' item && IFS= read -r -d '' file; do
        printf '%s\n' "$item" "$file" >> "$stage/view-paths" || return 1
        if [[ "$file" == "$conf" ]]; then
            [[ "$item" == "$enabled" ]] || return 1
            ((++matched == 1)) || return 1
        fi
        [[ ! -v 'seen[$file]' ]] || continue
        seen[$file]=1
        IFS= read -r _ || return 1
        [[ "$file" == "$conf" ]] || files+=("$file")
    done < "$stage/graph"
    [[ "$matched" == 1 && "$graph" =~ ^[a-f0-9]{64}$ ]] || return 1
    lemper_panel_apps_deploy_other_roots "$domain" "${files[@]}" | LC_ALL=C sort -u > "$stage/active-roots" ||
        return 1
    lemper_panel_publication_bindings "$tree/etc/lemper/panel/current-bindings.json" > "$stage/bindings" &&
        jq -e --arg prefix "$domain/" 'all(.resources[]; .kind != "app" or (.key | startswith($prefix) | not))' \
            "$stage/bindings" >/dev/null &&
        lemper_panel_publication_root_index "$tree" "$stage" > "$stage/roots" || return 1
    coordinates=$(lemper_panel_publication_fsroot "$project") && device=$(stat -c %d -- "$project") &&
        identity=$(stat -c '%d:%i' -- "$public_root") || return 1
    while IFS=$'\t' read -r kind key path pin fsroot; do
        if [[ "$kind" == site && "$key" == "$domain" && "$path" == "$public_root" && "$pin" == "$identity" &&
            "$fsroot" == "${coordinates%/}/public" ]]; then continue; fi
        if lemper_panel_publication_overlap "$path" "$project" || { [[ "${pin%:*}" == "$device" ]] &&
            lemper_panel_publication_overlap "$fsroot" "$coordinates"; }; then return 1; fi
    done < "$stage/roots"
    while IFS= read -r other; do
        path=$(realpath -m -- "$other") || return 1
        lemper_panel_publication_overlap "$path" "$project" && return 1
        nearest="$path"
        while [[ ! -d "$nearest" ]]; do nearest="${nearest%/*}"; nearest="${nearest:-/}"; done
        if [[ "$(stat -c %d -- "$nearest")" == "$device" ]]; then
            fsroot=$(lemper_panel_publication_fsroot "$nearest") || return 1
            fsroot="${fsroot%/}/${path#"$nearest"}"
            fsroot=$(realpath -ms -- "$fsroot") || return 1
            lemper_panel_publication_overlap "$fsroot" "$coordinates" && return 1
        fi
        printf 'active\t-\t%s\t-\t-\n' "$path" >> "$stage/roots" || return 1
    done < "$stage/active-roots"
    lemper_panel_apps_deploy_mount_views "$stage" "$project" "$coordinates"
)

# Core pools normally restrict PHP to the tenant home and runtime state. The
# operator must explicitly add this site's public path to that pool's policy.
function lemper_panel_apps_deploy_pool_root() {
    local public_root="$4" file="$1/etc/php/${2#php@}/fpm/pool.d/$3.conf"
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_root_file "$file" || return 1
    awk -v root="$public_root" '
        /^[[:space:]]*[;#]/ {next}
        tolower($0) ~ /^[[:space:]]*chroot[[:space:]]*=/ {exit 1}
        tolower($0) ~ /^[[:space:]]*php_(admin_)?(value|flag)\[open_basedir\][[:space:]]*=/ {
            if ($0 !~ /^[[:space:]]*php_admin_value\[/ || ++rules>1) exit 1
            sub(/^[^=]+=[[:space:]]*/, ""); sub(/[[:space:]]*;.*$/, ""); sub(/[[:space:]]+$/, "")
            n=split($0, paths, ":")
            for (i=1; i<=n; i++) if (paths[i]==root) found++
        }
        END {if (rules!=1 || found!=1) exit 1}
    ' "$file"
}

# Reads only current, independently published authority. The executor binds the
# empty target and the staged candidate separately. A successful replacement
# must retain this authority for verification and exact request replay.
function lemper_panel_apps_deploy_site() (
    [[ $# == 3 && "$EUID" == 0 ]] || return 3
    export LC_ALL=C TZ=UTC0
    local tree="$1" subject="$2" id="$3" claims grant login uid gid public_root domain state conf runtime pool
    local stage file directory selector project_identity fingerprint facts profile mode
    [[ "$id" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 3
    claims=$(lemper_panel_apps_authorized "$tree" "$subject") || return "$?"
    grant=$(jq -ecS --arg id "$id" '
        {subject, login, uid} as $actor | .resources[] | select(.kind == "site" and .id == $id
            and (.actions | contains(["site.read","site.app.deploy"])))
        | $actor + {site:.id, generation, domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r login uid public_root domain < <(jq -r '[.login,.uid,.root,.domain] | @tsv' <<< "$grant") || return 1
    [[ "$login" != www-data && "$public_root" == "$tree/var/www/lemper-panel-projects/$id/public" ]] &&
        lemper_directory_trusted "${public_root%/*}" &&
        conf=$(lemper_panel_apps_enabled_vhost "$tree" "$domain") &&
        [[ "$(lemper_panel_publication_site "$domain" "$login" "$uid" "$public_root" "$tree")" == "$conf" ]] || return 4
    mode=$(stat -c %a -- "$public_root") && (( (8#$mode & 0022) == 0 )) || return 4
    state="$tree/etc/lemper/sites/$domain.conf"
    runtime=$(lemper_panel_publication_runtime "$state" "$conf" "$login") &&
        pool=$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "$runtime") &&
        lemper_panel_apps_deploy_pool_root "$tree" "$runtime" "$login" "$public_root" &&
        jq -e --arg sock "/run/php/php${runtime#php@}-fpm.$login.sock" '
            .socket == $sock or .socket == ("/var" + $sock)' <<< "$pool" >/dev/null || return 4
    for directory in "$tree/etc/lemper/site-apps/$domain" "$tree/etc/nginx/site-apps/$domain"; do
        lemper_directory_trusted "$directory" || return 4
        for file in "$directory"/*.conf; do [[ ! -e "$file" && ! -L "$file" ]] || return 4; done
    done
    lemper_directory_trusted "$tree/run/lemper" || return 1
    stage=$(lemper_exec mktemp -d "$tree/run/lemper/.deploy-authority.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf --one-file-system -- "$stage"' EXIT
    lemper_panel_apps_deploy_isolated "$tree" "$domain" "$public_root" "$conf" "$stage" \
        "$tree/run/lemper-panel-inventory/current/tenant/$subject.json" "$tree/run/lemper-panel-inventory/current/apps/$subject.json" \
        "$tree/etc/php/${runtime#php@}/fpm/php-fpm.conf" "$tree/etc/php/${runtime#php@}/fpm/pool.d/$login.conf" \
        "$tree/run/php/php${runtime#php@}-fpm.$login.sock" ||
        return 4
    profile=$(lemper_panel_apps_deploy_profile "$tree" "$domain" "$public_root" "$login" "$runtime" "$conf" "$stage") || return 4
    gid=$(lemper_panel_publication_account "$login" "$uid") &&
        facts=$(lemper_panel_apps_file_facts "$state" "$tree/etc/nginx/nginx.conf") &&
        selector=$(stat -c '%d:%i:%z' -- "$tree/etc/nginx/sites-available/$domain.conf" \
            "$tree/etc/nginx/sites-enabled/$domain.conf") &&
        project_identity=$(stat -c '%d:%i:%u:%g:%a' -- "${public_root%/*}") &&
        fingerprint=$(lemper_panel_apps_digest "$grant" "$gid" "$facts" "$profile" "$selector" "$project_identity" "$pool") ||
        return 1
    jq -ecS --arg runtime "$runtime" --arg fingerprint "$fingerprint" '. + {$runtime, $fingerprint}' <<< "$grant"
)

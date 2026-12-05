#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Cache Control                                              |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud for a copy immediately.                          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

function lemper_panel_cache_digest() {
    local digest
    digest=$(sha256sum) || return 1
    printf '%s\n' "${digest%% *}"
}

function lemper_panel_cache_control_target() {
    local subject="$1" site="$2" generation="$3" store="$4" files=/etc/lemper/panel
    local snapshot="$store/current/tenant/$subject.json" file selected domain login uid webroot conf account
    lemper_directory_trusted "$files" && lemper_directory_trusted "${snapshot%/*}" || return 3
    for file in "$files/enrollments.json" "$files/current-bindings.json"; do
        lemper_panel_publication_private_file "$file" && [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    lemper_panel_publication_root_file "$snapshot" && [[ "$(stat -c %s -- "$snapshot")" -le 2097152 ]] || return 3
    selected=$(jq -nec --arg subject "$subject" --arg site "$site" --argjson generation "$generation" \
        --slurpfile enroll "$files/enrollments.json" --slurpfile binds "$files/current-bindings.json" \
        --slurpfile published "$snapshot" '
        def one: select(length == 1) | .[0];
        def read_grant: .actions | index("site.read") != null;
        ($enroll | one | select(.version == 1)) as $en
        | ($binds | one | select(.version == 1)) as $bo
        | [$en.subjects[] | select(.id == $subject and .role == "hosting") | {subject:.id, login, uid}]
        | one | select(.uid > 0) as $who | select(any($bo.identities[]; . == $who))
        | [$en.resources[] | select(.id == $site and .kind == "site" and .owner == $subject
            and .generation == $generation and read_grant) | {id,kind,key,owner,root}]
        | one as $resource | select(any($bo.resources[]; {id,kind,key,owner,root} == $resource))
        | ($published | one | select(.version == 1 and .subject == $subject and .role == "hosting")).grants
        | [.[] | select(.id == $site and .kind == "site" and .name == $resource.key and
            .generation == $generation and read_grant)] | one
        | $who + {domain:$resource.key, root:$resource.root,
            domains:[$en.resources[] | select(.kind == "site" and .owner == $subject) | .key] | unique}
    ') || return 3
    login=$(jq -er .login <<< "$selected") && uid=$(jq -er .uid <<< "$selected") &&
        domain=$(jq -er .domain <<< "$selected") && webroot=$(jq -er .root <<< "$selected") || return 3
    lemper_panel_publication_account "$login" "$uid" >/dev/null &&
        conf=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$webroot" '') &&
        account=$(lemper_panel_access_command active-revision tenant "$subject" '') &&
        [[ "$account" =~ ^[1-9][0-9]{0,18}$ ]] || return 3
    jq -ce --arg conf "$conf" --arg account "$account" --arg inode "$(stat -c '%d:%i' -- "$webroot")" \
        '. + {$conf,$account,$inode}' <<< "$selected"
}

# The host policy is a root-owned allowlist and per-account capacity ceiling.
function lemper_panel_cache_self_service_policy() {
    local subject="$1" file=/etc/lemper/panel/cache-self-service.json
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
        [[ "$(stat -c '%g:%s' -- "$file")" =~ ^0:[0-9]{1,5}$ ]] || return 1
    jq -ces --arg subject "$subject" '
        select(length == 1) | .[0] | select(keys == ["max_sites_per_account","subjects","version"] and .version == 1
        and (.max_sites_per_account | type == "number" and floor == . and . >= 1 and . <= 32)
        and (.subjects | type == "array" and length == (unique | length) and
            all(.[]; type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and index($subject) != null))
    ' "$file"
}

function lemper_panel_cache_control_origin() {
    local conf="$1" domain="$2"
    awk -v domain="$domain" '
        function finish() {
            if (name && root) {
                count++
                if (tls) scheme="https"; else if (plain && !redirect) scheme="http"
            }
        }
        /^[[:blank:]]*server[[:blank:]]*\{[[:blank:]]*(#.*)?$/ {
            finish(); name=root=tls=plain=redirect=0; active=1
        }
        active && $1 == "root" { root=1 }
        active && $1 == "server_name" {
            for (i=2; i<=NF && $i !~ /^#/; i++) {
                token=$i; sub(/;$/, "", token); if (token == domain) name=1
            }
        }
        active && $1 == "listen" {
            if ($2 ~ /^(80|\*:80|0\.0\.0\.0:80|127\.0\.0\.1:80);?$/) plain=1
            if ($2 ~ /^(443|\*:443|0\.0\.0\.0:443|127\.0\.0\.1:443);?$/)
                for (i=3; i<=NF && $i !~ /^#/; i++) if ($i ~ /^ssl;?$/) tls=1
        }
        active && $1 == "return" && $2 ~ /^30[1278]$/ { redirect=1 }
        END { finish(); if (count != 1 || scheme == "") exit 1; print scheme }
    ' "$conf"
}

function lemper_panel_cache_control_host_ready() {
    local site="$1" root="$2" type unit file fragment
    local worker=/usr/local/lib/lemper-cache/lemper-panel
    lemper_panel_root_file "$worker" && [[ -x "$worker" ]] &&
        lemper_directory_trusted /etc/lemper/cache-operator && [[ -d /etc/lemper/cache-operator ]] &&
        lemper_directory_trusted /var/lib/lemper/cache-operator && [[ -d /var/lib/lemper/cache-operator ]] || return 1
    for type in service socket; do
        unit="lemper-cache-operator@$site.$type"
        file="/etc/systemd/system/lemper-cache-operator@.$type"
        fragment=$(systemctl show --value -p FragmentPath -- "$unit") || return 1
        lemper_panel_root_file "$file" && [[ "$fragment" == "$file" ]] &&
            cmp -s -- "$file" "$root/etc/systemd/${file##*/}" &&
            [[ -z "$(systemctl show --value -p DropInPaths -- "$unit")" ]] || return 1
    done
}

function lemper_panel_cache_control_write() {
    local target="$1" value="$2" temp
    temp=$(lemper_exec mktemp -- "${target%/*}/.cache-control.XXXXXXXX") || return 1
    if ! printf '%s\n' "$value" > "$temp" || ! lemper_exec sync -- "$temp" ||
        ! lemper_exec mv -Tf -- "$temp" "$target" || ! lemper_exec sync -- "${target%/*}"; then
        lemper_exec rm -f -- "$temp"
        return 1
    fi
}

function lemper_panel_cache_control_capacity() {
    local target="$1" policy="$2" domain file total=0 limit
    limit=$(jq -er .max_sites_per_account <<< "$policy") || return 1
    while IFS= read -r domain; do
        core_is_valid_fqdn "$domain" || continue
        file="/etc/nginx/sites-available/$domain.conf"
        if lemper_nginx_cache_file_trusted "$file" && grep -q '^# LEMPer managed cache ' "$file"; then
            ((total+=1))
        fi
    done < <(jq -r '.domains[]' <<< "$target")
    (( total < limit )) && lemper_nginx_cache_budget /etc/nginx/sites-available >/dev/null
}

# The caller has the core and inventory locks. Keep the latest receipt and
# enough state to reconcile a killed operation without replaying a newer one.
function lemper_panel_cache_control() {
    local request="$1" release="$2" verified="${3:-}" store=/run/lemper-panel-inventory
    local state_dir=/var/lib/lemper-panel-cache-control
    local bindings=/etc/lemper/cache-operator fence=/var/lib/lemper-panel-installation inventory_fd
    local subject site generation operation id input_path target domain conf inode installation scheme
    local receipt='null' owner='null' policy='' state authority revision config live managed owned=false result
    local owner_file receipt_file manifest sidecar current_binding worker_generation=0 worker
    read -r subject site generation operation < <(jq -r '[.subject,.site,.generation,.operation] | @tsv' <<< "$request") || return 3
    id=$(jq -r '.request_id // ""' <<< "$request") && input_path=$(jq -r '.path // ""' <<< "$request") || return 3
    lemper_directory_trusted "$store" && exec {inventory_fd}<"$store" || return 3
    flock -sn "$inventory_fd" || return 1
    lemper_directory_trusted "$state_dir" && [[ "$(stat -c '%u:%g:%a' -- "$state_dir")" == 0:0:700 ]] &&
        lemper_panel_publication_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] || return 1
    read -r installation < "$fence" &&
        [[ "$installation" =~ ^[a-f0-9]{64}$ && "$installation" == "${LEMPER_PANEL_CACHE_INSTALLATION:-}" ]] || return 3
    target=$(lemper_panel_cache_control_target "$subject" "$site" "$generation" "$store") || return "$?"
    domain=$(jq -er .domain <<< "$target") && conf=$(jq -er .conf <<< "$target") &&
        inode=$(jq -er .inode <<< "$target") && [[ "$inode" =~ ^[0-9]+:[1-9][0-9]*$ ]] || return 3
    policy=$(lemper_panel_cache_self_service_policy "$subject") || policy=''
    authority=$(printf '%s\n' "$installation" "$subject" "$site" "$generation" "$domain" "$inode" "$policy" \
        "$(jq -ec '{login,uid,account}' <<< "$target")" | lemper_panel_cache_digest) || return 1
    receipt_file="$state_dir/$site.json"
    owner_file="$state_dir/$site.owner.json"
    manifest="$bindings/$site.json"
    sidecar="$bindings/$site.panel.json"
    worker="/var/lib/lemper/cache-operator/$site"
    if [[ -e "$receipt_file" || -L "$receipt_file" ]]; then
        lemper_panel_publication_private_file "$receipt_file" || return 1
        receipt=$(jq -c --arg authority "$authority" 'if .authority == $authority then . else null end' "$receipt_file") || return 1
    fi
    managed=$(jq -nc --arg subject "$subject" --arg domain "$domain" --arg inode "$inode" \
        --argjson generation "$generation" --arg installation "$installation" '{$subject,$domain,$inode,$generation,$installation}') || return 1
    if [[ -e "$owner_file" || -L "$owner_file" ]]; then
        lemper_panel_publication_private_file "$owner_file" || return 1
        owner=$(jq -ce . "$owner_file") || return 1
        if jq -e --argjson managed "$managed" '.target == $managed' <<< "$owner" >/dev/null &&
            lemper_panel_publication_private_file "$manifest" &&
            current_binding=$(lemper_panel_cache_digest < "$manifest") &&
            [[ "$current_binding" == "$(jq -er .binding <<< "$owner")" ]]; then owned=true; fi
    fi
    config=$(lemper_panel_cache_digest < "$conf") || return 1
    live=$(awk '/^# LEMPer managed cache / { if (++n > 1 || NF != 6) exit 1; print $5, $6 }' "$conf") || return 1
    scheme=$(lemper_panel_cache_control_origin "$conf" "$domain") || scheme=''
    state=review
    if [[ -z "$policy" ]]; then state=excluded
    elif [[ "$live" == proxy* || ( "$owned" != true && ( -e "$manifest" || -L "$manifest" || -e "$sidecar" || -L "$sidecar" ) ) ]]; then
        state=provider
    elif [[ -n "$scheme" && "$conf" == "/etc/nginx/sites-available/$domain.conf" ]] &&
        lemper_panel_cache_control_standalone "$domain" &&
        lemper_panel_apps_enabled_vhost '' "$domain" >/dev/null; then
        if ! lemper_panel_cache_control_host_ready "$site" "$release"; then state=unavailable
        elif [[ "$live" == fastcgi* ]]; then
            if [[ "$owned" == true ]]; then state=on; else state=provider; fi
        elif [[ -z "$live" ]] && lemper_panel_cache_control_hooks "$conf"; then
            if lemper_panel_cache_control_capacity "$target" "$policy"; then state=off; else state=capacity; fi
        fi
    fi
    revision=$(printf '%s\n' "$authority" "$config" "$state" "$receipt" | lemper_panel_cache_digest) || return 1
    if [[ "$operation" == read ]]; then
        if [[ -n "$id" ]] && ! jq -e --arg id "$id" '.request.request_id == $id' <<< "$receipt" >/dev/null; then return 5; fi
    else
        [[ -n "$policy" ]] || return 3
        if jq -e --arg id "$id" '.request.request_id == $id' <<< "$receipt" >/dev/null; then
            jq -e --argjson request "$request" '.request == $request' <<< "$receipt" >/dev/null || return 4
        else
            [[ -z "$verified" ]] || return 4
            jq -e '.outcome != "pending" and .outcome != "checking"' <<< "$receipt" >/dev/null || return 4
            [[ "$(jq -er .revision <<< "$request")" == "$revision" ]] || return 4
            [[ "$operation:$state" == enable:off || "$operation:$state" == disable:on ]] || return 4
            if [[ "$owned" == true ]]; then
                worker_generation=$(jq -er '.generation | select(type == "number" and floor == . and . >= 1 and . < 2147483647)' "$manifest") || return 1
            fi
            receipt=$(jq -nc --argjson request "$request" --arg authority "$authority" --arg config "$config" \
                --argjson worker_generation "$((worker_generation + 1))" \
                '{$request,$authority,$config,$worker_generation,outcome:"pending"}') || return 1
            lemper_panel_cache_control_write "$receipt_file" "$receipt" || return 1
        fi
        if [[ -n "$verified" ]]; then
            [[ "$verified" == verified || "$verified" == unverified ]] && [[ "$state" == on ]] &&
                jq -e --arg config "$config" '.outcome == "checking" and .published == $config' <<< "$receipt" >/dev/null ||
                return 4
            receipt=$(jq -ce --arg result "$verified" '.outcome = $result' <<< "$receipt") || return 1
            lemper_panel_cache_control_write "$receipt_file" "$receipt" || return 1
        elif jq -e '.outcome == "pending"' <<< "$receipt" >/dev/null; then
            [[ -n "$scheme" && "$conf" == "/etc/nginx/sites-available/$domain.conf" ]] &&
                lemper_panel_cache_control_standalone "$domain" &&
                lemper_panel_apps_enabled_vhost '' "$domain" >/dev/null &&
                lemper_panel_cache_control_host_ready "$site" "$release" || return 4
            result=$(lemper_panel_cache_control_apply) || return "$?"
            config=$(lemper_panel_cache_digest < "$conf") || return 1
            receipt=$(jq -ce --arg result "$result" --arg config "$config" \
                '.outcome = $result | if $result == "checking" then .published = $config else . end' <<< "$receipt") || return 1
            lemper_panel_cache_control_write "$receipt_file" "$receipt" || return 1
        elif jq -e '.outcome == "checking"' <<< "$receipt" >/dev/null; then
            [[ "$state" == on ]] &&
                jq -e --arg config "$config" '.published == $config' <<< "$receipt" >/dev/null || return 4
        fi
    fi
    jq -nc --arg state "$state" --arg revision "$revision" --argjson receipt "$receipt" '
        {$state,$revision} + (if $receipt == null then {} else {receipt:(
            $receipt.request | {request_id,operation,revision,path:(.path // ""),outcome:$receipt.outcome})} end)
    '
}

function lemper_panel_cache_control_hooks() {
    awk '
        /^[[:blank:]]*#include \/etc\/nginx\/includes\/rules_fastcgi_cache\.conf;[[:blank:]]*$/ { rules++ }
        /^[[:blank:]]*#include \/etc\/nginx\/includes\/fastcgi_cache\.conf;[[:blank:]]*$/ { cache++ }
        /^[[:blank:]]*(fastcgi_cache|proxy_cache)[[:blank:]]/ { unsafe++ }
        END { exit !(rules == 1 && cache == 1 && !unsafe) }
    ' "$1"
}

function lemper_panel_cache_control_standalone() {
    local dir="/etc/nginx/site-apps/$1" file
    lemper_directory_trusted "$dir" || return 1
    for file in "$dir"/*.conf; do
        [[ ! -e "$file" && ! -L "$file" ]] || return 1
    done
}

# Local variables come from the locked controller above. Emit only an outcome.
function lemper_panel_cache_control_apply() {
    local base epoch manifest_data grant owner_data port=80
    local unit="lemper-cache-operator@$site" digest
    base=$(jq -er .config <<< "$receipt") || return 1
    if [[ "$operation" == disable ]]; then
        [[ "$owned" == true ]] || return 4
        if [[ -n "$live" ]]; then
            [[ "$live" == fastcgi* && "$base" == "$config" ]] || return 4
            if ! lemper_nginx_cache_change disable "$domain" '' >/dev/null; then printf 'failed\n'; return; fi
        else
            lemper_panel_cache_control_hooks "$conf" && lemper_nginx_cache_reload >/dev/null || return 1
        fi
        lemper_exec rm -f -- "$sidecar" &&
            lemper_exec systemctl disable --now -- "$unit.socket" "$unit.service" >/dev/null || return 1
        printf 'verified\n'
        return
    fi
    epoch="${id//-/}"
    if [[ -z "$live" ]]; then
        [[ "$base" == "$config" ]] && lemper_panel_cache_control_hooks "$conf" &&
            lemper_panel_cache_control_capacity "$target" "$policy" || return 4
        if ! lemper_nginx_cache_change enable "$domain" fastcgi "$epoch" >/dev/null; then printf 'failed\n'; return; fi
    else
        [[ "$live" == "fastcgi $epoch" ]] || return 4
        lemper_nginx_cache_reload >/dev/null || return 1
    fi
    [[ "$scheme" != https ]] || port=443
    worker_generation=$(jq -er .worker_generation <<< "$receipt") || return 1
    manifest_data=$(jq -nc --arg site_id "$site" --argjson generation "$worker_generation" --arg domain "$domain" \
        --arg scheme "$scheme" --argjson port "$port" --arg path "$input_path" \
        '{version:1,$site_id,$generation,$domain,backend:"fastcgi",$scheme,$port,warm_paths:[$path]}') || return 1
    lemper_directory_trusted "$worker" && lemper_exec install -d -o root -g root -m 0700 -- "$worker" || return 1
    lemper_panel_cache_control_write "$manifest" "$manifest_data" || return 1
    digest=$(lemper_panel_cache_digest < "$manifest") || return 1
    owner_data=$(jq -nc --argjson target "$managed" --arg binding "$digest" '{$target,$binding}') &&
        lemper_panel_cache_control_write "$owner_file" "$owner_data" || return 1
    grant=$(jq -nc --arg subject "$subject" --argjson generation "$generation" --arg binding "$digest" \
        --arg installation "$installation" --arg root_identity "$inode" \
        '{version:1,$subject,$generation,$binding,$installation,$root_identity,actions:["read","purge_url","purge_site"]}') &&
        lemper_panel_cache_control_write "$sidecar" "$grant" || return 1
    lemper_exec systemctl enable --now -- "$unit.socket" "$unit.service" >/dev/null || return 1
    lemper_exec systemctl restart -- "$unit.service" >/dev/null || return 1
    local _attempt
    for _attempt in {1..20}; do
        [[ -S "/run/lemper-cache-panel/$site/tenant.sock" ]] && break
        sleep 0.1
    done
    [[ -S "/run/lemper-cache-panel/$site/tenant.sock" ]] || return 1
    printf 'checking\n'
}

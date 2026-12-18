#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Hosting Plans                                              |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain a copy through the world-wide-web, please send an email          |
# | to license@lemper.cloud for a copy immediately.                          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

# The locked account adapter supplies the authorized request and host context.
# shellcheck disable=SC2154
function lemper_panel_plans_request() {
    local body decoded count
    body=$(head -c 2049 | jq -eRrs 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 4
    decoded=$(jq -ces '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def rev: type == "string" and test("\\A[a-f0-9]{64}\\z");
        def number: type == "number" and floor == . and . >= 0 and . <= 999999999999;
        def blank: all(.limits[]; . == 0);
        select(length == 1) | .[0]
        | select(keys == ["action","actor","limits","name","request_id","revision","subject"] and (.actor | id)
            and (.limits | (keys - ["max_apps","max_sites","max_databases","max_db_users","max_mailboxes","max_aliases"])
                    == ["disk_hard","disk_soft","inode_hard","inode_soft"]
                and all(.[]; number) and
                all([.max_sites,.max_apps,.max_databases,.max_db_users,.max_mailboxes,.max_aliases][]; (. // 0) <= 999999)))
        | select(if .action == "catalog" then .name == "" and .subject == "" and .request_id == "" and .revision == "" and blank
            else (.name | id and length <= 32)
            and (if .action == "save" then .subject == "" and .request_id == "" and (.revision == "" or (.revision | rev))
                and (.limits | .disk_hard > 0 and .inode_hard > 0 and .disk_soft <= .disk_hard and .inode_soft <= .inode_hard)
            elif .action == "review" then (.subject | id) and .request_id == "" and .revision == "" and blank
            elif .action == "assign" then (.subject | id) and (.request_id | test("\\A[a-f0-9]{32}\\z")) and (.revision | rev) and blank
            elif .action == "retire" or .action == "delete" then .subject == "" and .request_id == "" and (.revision | rev) and blank
            else false end) end)
    ' <<< "$body") || return 4
    count=$(jq -er '.limits | length + 6' <<< "$decoded") || return 4
    jq -e --stream -s --argjson count "$count" '[.[] | select(length == 2)] | length == $count' <<< "$body" >/dev/null ||
        return 4
    printf '%s\n' "$decoded"
}

function lemper_panel_plans_snapshot() {
    local name="$1" file="$LEMPER_HOSTING_ROOT/plans/$1.conf" row revision facts
    local disk_soft disk_hard inode_soft inode_hard max_sites max_apps max_databases max_db_users status referenced=false
    local max_mailboxes max_aliases
    lemper_hosting_name "$name" || return 4
    if [[ ! -e "$file" && ! -L "$file" ]]; then printf 'null\n'; return; fi
    lemper_panel_accounts_private "$file" 1024 &&
        row=$(lemper_hosting_plan_read "$name" resources) &&
        facts=$(stat -c '%d:%i:%s:%y:%z' -- "$file") &&
        revision=$(printf '%s\n' "$facts" "$row" | sha256sum) || return 1
    read -r disk_soft disk_hard inode_soft inode_hard max_sites max_apps max_databases max_db_users max_mailboxes max_aliases status <<< "$row"
    if lemper_hosting_plan_used "$name"; then referenced=true; fi
    jq -nc --arg name "$name" --arg revision "${revision%% *}" --arg status "$status" --argjson referenced "$referenced" \
        --argjson disk_soft "$disk_soft" --argjson disk_hard "$disk_hard" \
        --argjson inode_soft "$inode_soft" --argjson inode_hard "$inode_hard" --argjson max_sites "$max_sites" \
        --argjson max_apps "$max_apps" --argjson max_databases "$max_databases" --argjson max_db_users "$max_db_users" \
        --argjson max_mailboxes "$max_mailboxes" --argjson max_aliases "$max_aliases" \
        '{$name,$revision,$referenced,retired:($status == "retired"),
          limits:{$disk_soft,$disk_hard,$inode_soft,$inode_hard,$max_sites,$max_apps,$max_databases,$max_db_users,$max_mailboxes,$max_aliases}}'
}

function lemper_panel_plans_catalog() {
    local file row name plans=()
    for file in "$LEMPER_HOSTING_ROOT"/plans/*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        (("${#plans[@]}" < 512)) || return 1
        name="${file##*/}"
        row=$(lemper_panel_plans_snapshot "${name%.conf}") || return 1
        plans+=("$row")
    done
    printf '%s\n' "${plans[@]}" | jq -cs '{plans:sort_by(.name)}'
}

function lemper_panel_plans_change() {
    local action="$1" name="$2" observed="$3" proof
    proof=$(jq -r '.revision // ""' <<< "$observed") || return 1
    [[ "$proof" == "$(jq -er .revision <<< "$request")" ]] || return 4
    jq -e --arg name "$name" '
        all(.requests[]; (.input.plan != $name or .stage == "complete" or .stage == "invitation_recovery"
            or .stage == "rejected" or .stage == "superseded"))
    ' <<< "$ledger" >/dev/null || return 4
    case "$action" in
        save)
            local limits=()
            read -r -a limits < <(jq -r '.limits |
                [.disk_soft,.disk_hard,.inode_soft,.inode_hard,(.max_sites // 0),(.max_apps // 0),
                    (.max_databases // 0),(.max_db_users // 0),(.max_mailboxes // 0),(.max_aliases // 0)] | @tsv' <<< "$request") ||
                return 4
            lemper_hosting_plan_put "$name" "${limits[@]}" >/dev/null || return 4 ;;
        retire) lemper_hosting_plan_retire "$name" >/dev/null || return 4 ;;
        delete) lemper_hosting_plan_delete "$name" >/dev/null || return 4 ;;
    esac
    jq -nc --arg saved "$name" '{$saved}'
}

function lemper_panel_plans_assignment() {
    # shellcheck disable=SC2034 # The existing account authority helper reads these scoped values.
    local action="$1" plan="$2" destination="$3" subject operation=plan phase="" account
    local expected revision current login uid usage receipt_id recorded inner result registered=0 reserved=0 max_sites
    local apps_registered=0 apps_reserved=0 max_apps
    local databases_registered=0 databases_reserved=0 db_users_registered=0 db_users_reserved=0
    local max_databases max_db_users database_usage
    local max_mailboxes max_aliases mail_usage mailboxes=0 aliases=0
    subject=$(jq -er .subject <<< "$request") && receipt_id=$(jq -er .request_id <<< "$request") || return 4
    account=$(jq -ce --arg id "$subject" --arg installation "$installation" '
        .accounts[$id] | select(.installation == $installation)
    ' <<< "$ledger") || return 4
    recorded=$(jq -c --arg id "$receipt_id" '.requests[$id] // null' <<< "$ledger") || return 1
    if [[ "$recorded" == null ]]; then
        jq -e '.state == "active" and .pending == ""' <<< "$account" >/dev/null || return 4
        revision=$(jq -er .revision <<< "$account") || return 1
    else
        revision=$(jq -er .input.revision <<< "$recorded") || return 4
    fi
    if [[ "$recorded" == null ]] || ! jq -e '.stage == "complete"' <<< "$recorded" >/dev/null; then
        jq -e '. != null and .retired == false' <<< "$destination" >/dev/null || return 4
        expected=$(jq -cer .revision <<< "$destination") || return 1
        expected=$(printf '%s\n' "$installation" "$subject" "$revision" "$expected" | sha256sum) || return 1
        expected="${expected%% *}"
        if [[ "$action" == assign ]]; then
            [[ "$expected" == "$(jq -er .revision <<< "$request")" ]] || return 4
        fi
    fi
    if [[ "$recorded" == null ]]; then
        lemper_panel_accounts_verify_target || return "$?"
        read -r login uid current < <(jq -r '[.login,.uid,.plan] | @tsv' <<< "$account") || return 1
        [[ "$(lemper_panel_accounts_assignment "$login" "$uid")" == "$current:active" ]] || return 4
        usage=$(lemper_panel_publication_quota "$tree" "$login" "$uid") || return 4
        jq -e '.disk_used_kib >= 0 and .inodes_used >= 0' <<< "$usage" >/dev/null || return 1
        max_sites=$(jq -er '.limits.max_sites' <<< "$destination") || return 1
        max_apps=$(jq -er '.limits.max_apps' <<< "$destination") || return 1
        max_databases=$(jq -er '.limits.max_databases' <<< "$destination") &&
            max_db_users=$(jq -er '.limits.max_db_users' <<< "$destination") || return 1
        max_mailboxes=$(jq -er '.limits.max_mailboxes' <<< "$destination") &&
            max_aliases=$(jq -er '.limits.max_aliases' <<< "$destination") || return 1
        if ((max_sites > 0)); then
            lemper_load_module services/hosting/sites &&
                read -r registered reserved <<< "$(lemper_hosting_site_usage "$login" "$uid")" &&
                [[ "$registered:$reserved" =~ ^[0-9]+:[0-9]+$ ]] || return 4
        fi
        if ((max_apps > 0)); then
            lemper_load_module services/hosting/sites && lemper_load_module services/hosting/apps &&
                read -r apps_registered apps_reserved <<< "$(lemper_hosting_app_usage "$login" "$uid")" &&
                [[ "$apps_registered:$apps_reserved" =~ ^[0-9]+:[0-9]+$ ]] || return 4
        fi
        if ((max_databases || max_db_users)); then
            lemper_load_module services/hosting/database &&
                database_usage=$(lemper_hosting_database_usage "$login" "$uid") &&
                read -r databases_registered databases_reserved db_users_registered db_users_reserved <<< "$database_usage" ||
                return 4
        fi
        if ((max_mailboxes || max_aliases)); then
            lemper_load_module services/hosting/mail && mail_usage=$(lemper_hosting_mail_usage "$login" "$uid") &&
                read -r mailboxes aliases <<< "$mail_usage" || return 4
        fi
        if [[ "$action" == review ]]; then
            jq -nc --arg subject "$subject" --arg current "$current" --arg revision "$expected" \
                --argjson destination "$destination" --argjson usage "$usage" \
                --argjson sites_registered "$registered" --argjson sites_reserved "$reserved" \
                --argjson apps_registered "$apps_registered" --argjson apps_reserved "$apps_reserved" \
                --argjson databases_registered "$databases_registered" --argjson databases_reserved "$databases_reserved" \
                --argjson db_users_registered "$db_users_registered" --argjson db_users_reserved "$db_users_reserved" \
                --argjson mailboxes "$mailboxes" --argjson aliases "$aliases" \
                '{review:{$subject,$current,$revision,$destination,$sites_registered,$sites_reserved,$apps_registered,$apps_reserved,
                    $databases_registered,$databases_reserved,$db_users_registered,$db_users_reserved,
                    $mailboxes,$aliases,
                    disk_used:$usage.disk_used_kib,inodes_used:$usage.inodes_used}}'
            return "$?"
        fi
        jq -e --argjson d "$destination" '.disk_used_kib <= $d.limits.disk_hard and .inodes_used <= $d.limits.inode_hard' \
            <<< "$usage" >/dev/null || return 4
        ((max_sites == 0 || registered + reserved <= max_sites)) || return 4
        ((max_apps == 0 || apps_registered + apps_reserved <= max_apps)) || return 4
        ((max_databases == 0 || databases_registered + databases_reserved <= max_databases)) || return 4
        ((max_db_users == 0 || db_users_registered + db_users_reserved <= max_db_users)) || return 4
        ((max_mailboxes == 0 || mailboxes <= max_mailboxes)) || return 4
        ((max_aliases == 0 || aliases <= max_aliases)) || return 4
    fi
    [[ "$action" == assign ]] || return 4
    inner=$(jq -nc --arg actor "$actor" --arg id "$receipt_id" --arg subject "$subject" --arg plan "$plan" --arg revision "$revision" \
        '{$actor,request_id:$id,operation:"plan",$subject,login:"",domain:"",$plan,$revision}') || return 1
    local request="$inner"
    result=$(lemper_panel_accounts_apply) || return "$?"
    jq -nc --argjson result "$result" '{$result}'
}

function lemper_panel_plans_execute() {
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting" action name observed
    # shellcheck disable=SC2034 # Read by the shared site capacity driver.
    local LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" LEMPER_NGINX_DIR="$tree/etc/nginx"
    # shellcheck disable=SC2034 # Read by the shared application capacity driver.
    local LEMPER_HOSTING_TREE="$tree" LEMPER_HOSTING_DB_PANEL=true
    lemper_directory_trusted "$LEMPER_HOSTING_ROOT/plans" &&
        lemper_directory_trusted "$LEMPER_HOSTING_ROOT/assignments" || return 1
    action=$(jq -er .action <<< "$request") || return 4
    if [[ "$action" == catalog ]]; then lemper_panel_plans_catalog; return "$?"; fi
    name=$(jq -er .name <<< "$request") && observed=$(lemper_panel_plans_snapshot "$name") || return "$?"
    case "$action" in
        save|retire|delete) lemper_panel_plans_change "$action" "$name" "$observed" ;;
        review|assign) lemper_panel_plans_assignment "$action" "$name" "$observed" ;;
    esac
}

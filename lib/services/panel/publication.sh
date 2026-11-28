#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Inventory Publication                                      |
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

function lemper_panel_publication_private_file() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%a:%h' -- "$1")" == 0:600:1 ]]
}

function lemper_panel_publication_installed() {
    local tree="$1" marker="$1/etc/lemper/installed/panel" name file mode receipt
    local templates=(lemper-panel@.socket lemper-panel@.service lemper-panel-worker@.socket lemper-panel-worker@.service)
    # The lifecycle receipt renderer reads these dynamically scoped paths.
    local names=(lemper-panel "${templates[@]}" lemper-panel-tenant.conf lemper-panel-admin.conf)
    local -A destination=(
        [lemper-panel]="$tree/usr/local/lib/lemper-panel/lemper-panel"
        [lemper-panel-tenant.conf]="$tree/etc/nginx/conf.d/lemper-panel-tenant.conf"
        [lemper-panel-admin.conf]="$tree/etc/nginx/conf.d/lemper-panel-admin.conf"
    )
    lemper_directory_trusted "${marker%/*}" && lemper_panel_publication_private_file "$marker" || return 1
    for name in "${templates[@]}"; do destination[$name]="$tree/etc/systemd/system/$name"; done
    for name in "${names[@]}"; do
        file="${destination[$name]}"
        mode=644
        [[ "$name" != lemper-panel ]] || mode=755
        lemper_panel_root_file "$file" && [[ "$(stat -c %a -- "$file")" == "$mode" ]] || return 1
    done
    receipt=$(lemper_panel_receipt) && cmp -s -- "$marker" <(printf '%s\n' "$receipt")
}

function lemper_panel_publication_account() {
    local login="$1" uid="$2" record
    record=$(getent passwd "$login") || return 1
    [[ "$record" == "$login":*:"$uid":*:*:*:* && "$record" != *$'\n'* &&
        "$(getent passwd "$uid")" == "$record" ]]
}

function lemper_panel_publication_site() {
    local domain="$1" login="$2" uid="$3" root="$4" tree="$5" conf resolved vhost target owner mode links
    local LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites"
    # shellcheck disable=SC2034 # Contain the state reader's dynamically scoped outputs.
    local LEMPER_SITE_OWNER LEMPER_SITE_WEBROOT LEMPER_SITE_DATABASE
    core_is_valid_fqdn "$domain" && lemper_directory_trusted "$LEMPER_SITE_STATE_DIR" || return 1
    lemper_panel_publication_private_file "$LEMPER_SITE_STATE_DIR/$domain.conf" || return 1
    lemper_site_read_state "$domain" && [[ "$LEMPER_SITE_OWNER" == "$login" ]] || return 1
    resolved=$(safe_webroot "$LEMPER_SITE_WEBROOT" "$login") || return 1
    [[ "$resolved" == "$root" && "$(stat -c %u -- "$resolved")" == "$uid" ]] || return 1

    # Core retains the ownership record after a non-purge unregister.
    vhost="$tree/etc/nginx/sites-available/$domain"
    conf="$vhost.conf"
    lemper_directory_trusted "${vhost%/*}" || return 1
    if [[ -L "$conf" ]]; then
        [[ "$(stat -c %u -- "$conf")" == 0 ]] || return 1
        IFS= read -r -d '' target < <(readlink -z -- "$conf") || return 1
        case "${target#./}" in
            "$domain.ssl-conf"|"$domain.nonssl-conf"|"$vhost.ssl-conf"|"$vhost.nonssl-conf")
                conf="${vhost%/*}/${target##*/}" ;;
            *) return 1 ;;
        esac
    fi
    [[ -f "$conf" && ! -L "$conf" ]] || return 1
    read -r owner mode links < <(stat -c '%u %a %h' -- "$conf") || return 1
    [[ "$owner:$links" == 0:1 ]] && (( (8#$mode & 0022) == 0 )) || return 1
    [[ "$(lemper_nginx_site_webroots "$conf")" == "$LEMPER_SITE_WEBROOT" ]]
}

function lemper_panel_publication_bindings() {
    jq -ec -s '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def login: type == "string" and test("\\A[a-z_][a-z0-9_-]{0,31}\\z");
        def uid: type == "number" and floor == . and . > 0 and . < 4294967295;
        def distinct_by(f): length == (unique_by(f) | length);
        def text: type == "string" and length > 0 and (explode | all(.[]; . >= 32 and . != 127));
        def root: text and startswith("/")
          and (split("/")[1:] | all(.[]; length > 0 and . != "." and . != ".."));
        select(length == 1) | .[0]
        | select(type == "object" and .version == 1
            and (.identities | type == "array" and distinct_by(.subject) and distinct_by(.login) and distinct_by(.uid)
                 and all(.[]; (.subject | id) and (.login | login) and (.uid | uid)))
            and (.resources | type == "array" and distinct_by(.id) and distinct_by([.kind, .key])
                 and all(.[]; (.id | id) and (.owner | id) and (.kind | text) and (.key | text)
                          and (if .kind == "site" then (.root | root) else true end))))
        | {identities: [.identities[] | {subject, login, uid}],
           resources: [.resources[] | select(.kind == "site") | {id, kind, key, owner, root}]}
    ' "$1"
}

function lemper_panel_publication_observe() {
    local tree="$1" stage="$2" id login uid domain subject root
    local -A logins=() uids=()
    jq -r '.identities[] | [.subject, .login, .uid] | join("\t")' "$stage/bindings" > "$stage/accounts" &&
        jq -r '.resources[] | [.id, .key, .owner, .root] | join("\t")' "$stage/bindings" > "$stage/sites" || return 1
    : > "$stage/identities" && : > "$stage/resources" || return 1
    while IFS=$'\t' read -r subject login uid; do
        lemper_panel_publication_account "$login" "$uid" || continue
        logins[$subject]="$login"
        uids[$subject]="$uid"
        jq -nc --arg subject "$subject" --arg login "$login" --argjson uid "$uid" \
            '{subject:$subject, login:$login, uid:$uid}' >> "$stage/identities" || return 1
    done < "$stage/accounts"
    while IFS=$'\t' read -r id domain subject root; do
        [[ -n "${uids[$subject]:-}" ]] || continue
        uid="${uids[$subject]}"
        lemper_panel_publication_site "$domain" "${logins[$subject]}" "$uid" "$root" "$tree" || continue
        jq -nc --arg id "$id" --arg key "$domain" --arg owner "$subject" --arg root "$root" --argjson uid "$uid" \
            '{id:$id, kind:"site", key:$key, owner:$owner, root:$root, root_uid:$uid}' >> "$stage/resources" || return 1
    done < "$stage/sites"
    jq -n --slurpfile identities "$stage/identities" --slurpfile resources "$stage/resources" \
        '{version:1, identities:$identities, resources:$resources, aliases:[]}' > "$stage/observations"
}

function lemper_panel_publication_gid() {
    local role="$1" record group gid
    record=$(getent group "lemper-panel-$role") || return 1
    [[ "$record" != *$'\n'* ]] || return 1
    IFS=: read -r group _ gid _ <<< "$record"
    [[ "$group" == "lemper-panel-$role" && "$gid" =~ ^[1-9][0-9]{0,9}$ && "$gid" -lt 4294967295 &&
        "$(getent group "$gid")" == "$record" ]] || return 1
    printf '%s\n' "$gid"
}

function lemper_panel_publication_build() {
    local tree="$1" stage="$2" current="$3" file role subject gid tenant_gid admin_gid
    local inputs="$tree/etc/lemper/panel" enrollment="$tree/etc/lemper/panel/enrollments.json"
    local bindings="$tree/etc/lemper/panel/current-bindings.json"
    lemper_panel_publication_installed "$tree" || return 1
    lemper_directory_trusted "$inputs" || return 1
    for file in "$enrollment" "$bindings"; do
        [[ -e "$file" || -L "$file" ]] || continue
        lemper_panel_publication_private_file "$file" || return 1
    done
    [[ -e "$enrollment" && -e "$bindings" ]] || return 0
    lemper_panel_publication_bindings "$bindings" > "$stage/bindings" &&
        lemper_panel_publication_observe "$tree" "$stage" || return 1

    # An empty legacy review runs the shared v1 input validation even with no verified subjects.
    printf '[]\n' > "$stage/empty" &&
        lemper_panel_review_legacy "$enrollment" "$stage/observations" "$stage/empty" > /dev/null || return 1
    # The complete set of marked site and app roots is needed before authorizing any file action.
    jq '
        .resources |= map(select(.kind == "site") | .actions -= ["files.list", "files.download"])
    ' "$enrollment" > "$stage/enrollments" &&
        jq -r --slurpfile live "$stage/observations" '
            INDEX($live[0].identities[]; .subject) as $current
            | .subjects[] | select($current[.id] == {subject:.id, login, uid})
            | [(.role | if . == "hosting" then "tenant" else "admin" end), .id] | @tsv
        ' "$stage/enrollments" > "$stage/subjects" || return 1
    [[ -s "$stage/subjects" ]] || return 0
    tenant_gid=$(lemper_panel_publication_gid tenant) && admin_gid=$(lemper_panel_publication_gid admin) &&
        [[ "$tenant_gid" != "$admin_gid" ]] || return 1
    lemper_exec mkdir -m 0711 -- "$stage/current" &&
        lemper_exec install -d -o 0 -g "$tenant_gid" -m 0710 -- "$stage/current/tenant" &&
        lemper_exec install -d -o 0 -g "$admin_gid" -m 0710 -- "$stage/current/admin" || return 1
    while IFS=$'\t' read -r role subject; do
        file="$stage/current/$role/$subject.json"
        gid="$tenant_gid"
        [[ "$role" != admin ]] || gid="$admin_gid"
        lemper_panel_inventory "$stage/enrollments" "$stage/observations" "$subject" > "$stage/snapshot" &&
            lemper_exec install -o 0 -g "$gid" -m 0640 -- "$stage/snapshot" "$file" || return 1
    done < "$stage/subjects"
    lemper_exec mv -T -- "$stage/current" "$current"
}

function lemper_panel_publish_inventory() (
    [[ $# == 1 && "$EUID" == 0 ]] || return 1
    local tree="$1" store="$1/run/lemper-panel-inventory" stage fd current
    # shellcheck disable=SC2034 # Used by the core execution and lock helpers.
    local DRYRUN=false LEMPER_OPERATION_LOCK="$1/run/lemper/operation.lock"
    umask 077
    lemper_directory_trusted "$store" || return 1
    if [[ ! -d "$store" ]]; then lemper_exec install -d -m 0711 -- "$store" || return 1; fi
    # Lifecycle holds the core lock while taking this store lock. Core acquisition below is nonblocking.
    exec {fd}<"$store" && flock "$fd" || return 1
    current="$store/current"
    if [[ -e "$current" || -L "$current" ]]; then
        lemper_directory_trusted "$current" &&
            lemper_exec chmod 0000 -- "$current" && lemper_exec rm -rf --one-file-system -- "$current" || return 1
    fi
    stage=$(lemper_exec mktemp -d "$store/.stage.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf --one-file-system -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    lemper_with_lock lemper_panel_publication_build "$tree" "$stage" "$current"
)

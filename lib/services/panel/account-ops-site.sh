#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Managed Site Jobs                                           |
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


# Shared by the locked account adapter and managed account lifecycle.
# shellcheck disable=SC2154

function lemper_panel_managed_site_request() {
    local verb="${1:-site}" body
    body=$(head -c 2049 | jq -eRrs 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 4
    jq -e --stream -s '[.[] | select(length == 2)] | length == 5' <<< "$body" >/dev/null || return 4
    jq -cse --arg verb "$verb" '
        def id: test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["actor","operation","request_id","revision","subject"]
            and all(.[]; type == "string") and (.actor | id) and (.subject | id))
        | select(if (.operation == "read" and $verb == "site") or (.operation == "review" and $verb == "lifecycle")
                    or (.operation == "retention_review" and $verb == "retention")
                 then .request_id == "" and .revision == ""
                 elif ($verb == "site" and (.operation == "pause" or .operation == "resume"))
                      or ($verb == "lifecycle" and (.operation == "suspend" or .operation == "reinstate"))
                      or ($verb == "retention" and (.operation == "terminate" or .operation == "recover")) then
                     (.request_id | test("\\A[a-f0-9]{32}\\z")) and (.revision | test("\\A[a-f0-9]{64}\\z"))
                 else false end)
    ' <<< "$body" || return 4
}

function lemper_panel_managed_site_maintenance() {
    lemper_nginx_site_pause_marker
    printf 'server {\n    listen 80;\n    listen [::]:80;\n    server_name %s;\n' "$1"
    printf '    add_header Cache-Control "no-store" always;\n    return 503;\n}\n'
}

function lemper_panel_managed_site_observe() {
    if lemper_panel_host_site_enabled "$available" "$enabled" "$available"; then
        printf 'live\n'
    elif lemper_nginx_site_paused "$enabled" &&
        cmp -s -- "$enabled" <(lemper_panel_managed_site_maintenance "$domain"); then
        printf 'paused\n'
    else
        return 4
    fi
}

function lemper_panel_managed_site_write() (
    local target="$1" scratch
    [[ "${DRYRUN:-false}" != true ]] || return 1
    # Stage outside the Nginx sites-enabled include glob. Refuse split mounts
    # so the final rename cannot degrade into a copy.
    local nginx_mount enabled_mount
    nginx_mount=$(findmnt -rn -T "$tree/etc/nginx" -o ID) &&
        enabled_mount=$(findmnt -rn -T "${enabled%/*}" -o ID) &&
        [[ -n "$nginx_mount" && "$nginx_mount" == "$enabled_mount" ]] || return 1
    scratch=$(lemper_exec mktemp -d -- "$tree/etc/nginx/.panel-site.XXXXXXXX") || return 1
    trap 'lemper_exec rm -f -- "$scratch/vhost"; lemper_exec rmdir -- "$scratch"' EXIT
    if [[ "$target" == paused ]]; then
        lemper_panel_managed_site_maintenance "$domain" > "$scratch/vhost" &&
            lemper_exec sync -- "$scratch/vhost" || return 1
    else
        lemper_exec ln -s -- "$available" "$scratch/vhost" || return 1
    fi
    lemper_exec mv -Tf -- "$scratch/vhost" "$enabled" &&
        lemper_exec sync -- "${enabled%/*}"
)

function lemper_panel_managed_site_instance() {
    local tree="$1" domain="$2" enabled="$3" instance status
    lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$enabled" true || return "$?"
    lemper_panel_service_pid_target "$tree/etc/nginx/nginx.conf" || return 4
    instance=$(lemper_panel_service_instance "$tree") || {
        status=$?
        if [[ "$status" == 3 ]]; then return 4; fi
        return 1
    }
    [[ "$instance" =~ ^active\ [1-9][0-9]{0,8}\ [a-f0-9]{64}$ ]] || return 1
    printf '%s\n' "$instance"
}

# The caller holds the shared host lock and has verified the managed site.
# Always reload and confirm workers, including when resuming a staged vhost.
function lemper_panel_managed_site_transition() {
    local tree="$1" domain="$2" available="$3" enabled="$4" before="$5" target="$6" instance="$7"
    local pid workers
    IFS=' ' read -r _ pid _ <<< "$instance" || return 1
    workers=$(set -o pipefail; lemper_panel_service_workers "$pid" | LC_ALL=C sort) || return 1
    if [[ "$before" != "$target" ]]; then
        lemper_panel_managed_site_write "$target" || return 1
        if ! lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$enabled" true; then
            lemper_panel_managed_site_write "$before"
            return 1
        fi
    fi
    [[ "$(lemper_panel_service_instance "$tree")" == "$instance" ]] &&
        lemper_panel_service_signal "$tree" >/dev/null &&
        lemper_panel_service_confirm "$tree" "$pid" "$workers" "$instance" &&
        [[ "$(lemper_panel_managed_site_observe)" == "$target" ]]
}

function lemper_panel_managed_site_receipt() {
    local next
    next=$(jq -c --arg birth "$birth" --argjson record "$record" \
        '.site_changes[$birth] = $record' <<< "$ledger") &&
        lemper_panel_accounts_save "$next"
}

function lemper_panel_managed_site_result() {
    local observed="$1" revision="$2"
    jq -cn --arg subject "$subject" --arg domain "$domain" --arg state "$observed" --arg revision "$revision" \
        --arg actor "$actor" --arg operator "$operator" --argjson record "$record" '
        {$subject,$domain,$state,$revision}
        | if $state == "pending" and $record.input.actor == $actor and $record.operator == $operator
          then .retry = $record.input else . end
    '
}

function lemper_panel_managed_site_revision() {
    local physical digest
    physical=$(stat -c '%d:%i:%z' -- "$available" "$enabled") || return 1
    digest=$(printf '%s\n' "$installation" "$signature" "$physical" "$observed" "$last" | sha256sum) || return 1
    printf '%s\n' "${digest%% *}"
}

function lemper_panel_managed_site_execute() {
    # Account authority helpers consume the scoped account and operation.
    # shellcheck disable=SC2034
    local subject account operation phase=""
    local birth domain public available enabled signature observed record last revision requested target stage instance status
    subject=$(jq -er .subject <<< "$request") && operation=$(jq -er .operation <<< "$request") || return 4
    account=$(jq -ce --arg subject "$subject" --arg installation "$installation" '
        .accounts[$subject] | select(.installation == $installation and .state == "active" and .pending == "")
    ' <<< "$ledger") || return 4
    lemper_panel_accounts_verify_target || return "$?"
    IFS=$'\t' read -r birth domain public < <(jq -r '[.birth,.domain,.public] | @tsv' <<< "$account") || return 1
    available="$tree/etc/nginx/sites-available/$domain.conf"
    enabled="$tree/etc/nginx/sites-enabled/$domain.conf"
    lemper_directory_trusted "${available%/*}" && lemper_directory_trusted "${enabled%/*}" &&
        lemper_panel_publication_root_file "$available" &&
        cmp -s -- "$available" <(lemper_panel_host_site_vhost "$domain" "$public") || return 4
    signature=$( {
        printf '%s\n' "$birth" "$domain" "$public" &&
            sha256sum -- "$available" && stat -c '%d:%i' -- "$public"
    } | sha256sum) || return 1
    signature="${signature%% *}"
    observed=$(lemper_panel_managed_site_observe) || return "$?"
    record=$(jq -c --arg birth "$birth" '.site_changes[$birth]' <<< "$ledger") || return 1
    [[ "$observed" != paused || "$record" != null ]] || return 4
    stage=$(jq -r '.stage // ""' <<< "$record") && last=$(jq -r '.input.request_id // ""' <<< "$record") || return 1
    revision=$(lemper_panel_managed_site_revision) || return 1
    if [[ "$operation" == read ]]; then
        if [[ "$stage" == pending ]]; then observed=pending; fi
        lemper_panel_managed_site_result "$observed" "$revision"
        return "$?"
    fi

    [[ "${DRYRUN:-false}" != true ]] || return 1
    target=live
    if [[ "$operation" == pause ]]; then target=paused; fi
    requested=$(jq -er .request_id <<< "$request") || return 4
    if [[ "$last" == "$requested" ]]; then
        jq -es --arg operator "$operator" --arg signature "$signature" \
            '.[0] | .operator == $operator and .signature == $signature' <<< "$record" >/dev/null &&
            jq -es '.[0].input == .[1]' <<< "$record"$'\n'"$request" >/dev/null || return 4
        if [[ "$stage" == complete ]]; then
            [[ "$observed" == "$target" && "$(jq -r .confirmed <<< "$record")" == "$revision" ]] || return 4
            lemper_panel_managed_site_result "$observed" "$revision"
            return "$?"
        fi
        [[ "$stage" == pending ]] || return 4
    else
        [[ "$stage" != pending && "$observed" != "$target" &&
            "$revision" == "$(jq -er .revision <<< "$request")" ]] || return 4
    fi
    instance=$(lemper_panel_managed_site_instance "$tree" "$domain" "$enabled") || {
        status=$?
        if [[ "$stage" != pending ]]; then return "$status"; fi
        lemper_panel_managed_site_result pending "$revision"
        return "$?"
    }
    if [[ "$last" != "$requested" ]]; then
        record=$(jq -c --arg operator "$operator" --arg signature "$signature" --argjson at "$EPOCHSECONDS" \
            '{input:.,$operator,$signature,$at,stage:"pending"}' <<< "$request") &&
            lemper_panel_managed_site_receipt || return 1
    fi
    if ! lemper_panel_managed_site_transition "$tree" "$domain" "$available" "$enabled" "$observed" "$target" "$instance"; then
        lemper_panel_managed_site_result pending "$revision"
        return "$?"
    fi
    observed="$target" last="$requested"
    revision=$(lemper_panel_managed_site_revision) || return 1
    record=$(jq -c --arg confirmed "$revision" --argjson time "$EPOCHSECONDS" \
        '. + {stage:"complete",$confirmed,completed_at:$time}' <<< "$record") &&
        lemper_panel_managed_site_receipt || return 1
    lemper_panel_managed_site_result "$observed" "$revision"
}

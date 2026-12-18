#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Retention                                           |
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


# Scoped by the locked account adapter, including during retries.
# shellcheck disable=SC2154,SC2034

function lemper_panel_retention_snapshot() {
    jq -nce --arg subject "$subject" --arg site "$site" --arg login "$login" --argjson uid "$uid" \
        --slurpfile en "$enrollment" --slurpfile bo "$bindings" '
        def owned: map(select(.owner == $subject)) | sort_by(.id);
        ($en[0].resources | owned) as $grants
        | ($bo[0].resources | owned) as $resources
        | ($bo[0].identities | map(select(.subject == $subject))) as $identities
        | select(($identities | map({subject,login,uid})) == [{$subject,$login,$uid}])
        | select(all(($grants + $resources)[]; .kind != "site" or .id == $site))
        | select(all($grants[]; . as $grant | all($resources[] | select(.id == $grant.id);
             {kind,key,owner,root} == ($grant | {kind,key,owner,root}))))
        | select(($grants + $resources | unique_by(.id) | length) <= 128)
        | ($grants + $resources | map(.id)) as $ids
        | ($en[0].tls_renewals // [] | map(select(.actor == $subject or (.site as $id | $ids | index($id) != null)))
           | sort_by(.actor,.site)) as $tls
        | select(($tls | length) <= 256)
        | {grants:$grants,resources:$resources,identities:$identities,tls:$tls}
    '
}

# Project an entire protected document before replacing it. Each managed subset
# is either the exact archive or empty, allowing interrupted renames to replay.
function lemper_panel_retention_project() {
    local kind="$1" direction="$2" input="$3"
    jq -ce --arg kind "$kind" --arg direction "$direction" --arg subject "$subject" --argjson archive "$archive" '
        def resources:
            map(. as $row | select(.owner == $subject or any(($archive.grants + $archive.resources)[];
                .id == $row.id or (.kind == $row.kind and (.key | ascii_downcase) == ($row.key | ascii_downcase)))))
            | sort_by(.id);
        def identities:
            map(. as $row | select(.subject == $subject or any($archive.identities[];
                .login == $row.login or .uid == $row.uid)));
        def tls:
            ($archive.grants + $archive.resources | map(.id)) as $ids
            | map(. as $row | select(.actor == $subject or (.site as $id | $ids | index($id) != null) or
                any($archive.tls[]; .actor == $row.actor and .site == $row.site))) | sort_by(.actor,.site);
        def valid($expected): . == [] or . == $expected;
        def move($observed; $expected):
            if ($observed | valid($expected) | not) then error("retained registration conflicts")
            elif $direction == "remove" then map(. as $row | select($observed | index($row) == null))
            elif $observed == [] then . + $expected else . end;
        if $kind == "bindings" then
            .resources |= move(resources; $archive.resources)
            | .identities |= move(identities; $archive.identities)
          else
            if any(.subjects[]; .id == $subject or (. as $row | any($archive.identities[];
                .uid == $row.uid or .login == $row.login))) then error("retained identity is enrolled") else . end
            | .resources |= move(resources; $archive.grants)
            | if has("tls_renewals") or ($archive.tls | length > 0)
              then .tls_renewals = ((.tls_renewals // []) | move(tls; $archive.tls))
              else . end
          end
    ' "$input"
}

function lemper_panel_retention_documents() {
    local direction="$1"
    next_enrollment=$(lemper_panel_retention_project enrollment "$direction" "$enrollment") &&
        next_bindings=$(lemper_panel_retention_project bindings "$direction" "$bindings") &&
        (( ${#next_enrollment} < 1048576 && ${#next_bindings} < 1048576 )) || return 4
    lemper_panel_publication_bindings <(printf '%s\n' "$next_bindings") >/dev/null &&
        lemper_panel_review_legacy <(printf '%s\n' "$next_enrollment") \
            <(printf '%s\n' '{"version":1,"identities":[],"resources":[],"aliases":[]}') \
            <(printf '[]\n') >/dev/null || return 4
}

function lemper_panel_retention_site() {
    lemper_panel_lifecycle_site_standard || return 4
    if [[ ! -e "$enabled" && ! -L "$enabled" ]]; then
        lemper_panel_host_nginx_check "$tree" "$domain" '' '' false || return 4
        printf 'disabled\n'
    else
        [[ "$(lemper_panel_managed_site_observe)" == paused ]] &&
            lemper_panel_host_nginx_check "$tree" "$domain" "$enabled" "$enabled" true || return 4
        printf 'paused\n'
    fi
}

function lemper_panel_retention_status() {
    local result="$1"
    jq -cn --arg subject "$subject" --arg domain "$domain" --arg state "$result" --arg revision "$proof" \
        --arg actor "$actor" --arg operator "$operator" --argjson receipt "$receipt" --argjson archive "$archive" '
        {$subject,$domain,$state,$revision,retention:{
            until:($archive.until // 0), site:$archive.site_state,
            resources:([$archive.grants[], $archive.resources[]] | unique_by(.id) | map({id,kind,name:.key})),
            tls_approvals:($archive.tls | map({actor,site}))
        }}
        | if $state == "pending" and $receipt.operator == $operator and $receipt.input.actor == $actor
          then .retry = $receipt.input else . end
    '
}

function lemper_panel_retention_apply() {
    local final patch
    [[ "${DRYRUN:-false}" != true ]] || return 1
    lemper_panel_accounts_confirm_quota "$login" "$uid" "$plan" || return 1
    lemper_panel_publication_withdraw_locked "$tree" "$subject" "$uid" &&
        lemper_panel_accounts_auth_disable || return 1
    case "$phase" in
        archive_registrations)
            lemper_panel_accounts_replace "$enrollment" "$next_enrollment" &&
                lemper_panel_accounts_replace "$bindings" "$next_bindings" || return 1
            final=retained
            ;;
        restore_registrations)
            lemper_panel_accounts_replace "$bindings" "$next_bindings" &&
                lemper_panel_accounts_replace "$enrollment" "$next_enrollment" || return 1
            final=suspended
            ;;
        *) return 1 ;;
    esac
    patch=$(jq -cn --arg state "$final" --arg revision "$request_id" --argjson archive "$archive" '
        {$state,$revision,pending:"",retention:(if $state == "retained" then $archive else null end)}
    ') &&
        lemper_panel_accounts_mark complete "$patch"
}

function lemper_panel_retention_execute() {
    local subject operation request_id phase='' account state login uid plan site domain public
    local available enabled site_state receipt archive proof hash direction next_bindings next_enrollment
    IFS='|' read -r subject operation request_id < <(jq -r '[.subject,.operation,.request_id] | join("|")' <<< "$request") ||
        return 4
    account=$(jq -ce --arg subject "$subject" --arg installation "$installation" '
        .accounts[$subject] | select(.installation == $installation and (.suspension.enrollment | type == "object"))
    ' <<< "$ledger") || return 4
    state=$(jq -er .state <<< "$account") || return 1
    [[ "$state" =~ ^(suspended|retained|pending)$ ]] || return 4
    lemper_panel_accounts_verify_host || return "$?"
    IFS=$'\t' read -r login uid plan site domain public < <(
        jq -r '[.login,.uid,.plan,.site,.domain,.public] | @tsv' <<< "$account"
    ) || return 1
    available="$tree/etc/nginx/sites-available/$domain.conf"
    enabled="$tree/etc/nginx/sites-enabled/$domain.conf"
    site_state=$(lemper_panel_retention_site) || return "$?"
    [[ "$(lemper_panel_lifecycle_subject)" == null ]] || return 4

    if [[ "$operation" != retention_review && "$(jq -r .revision <<< "$account")" == "$request_id" && "$state" != pending ]]; then
        receipt=$(jq -ce --arg id "$request_id" --arg operator "$operator" --arg installation "$installation" \
            --argjson request "$request" '.requests[$id] | select(.stage == "complete" and
                .operator == $operator and .installation == $installation and .input == $request)' <<< "$ledger") || return 4
        archive=$(jq -ce .selected <<< "$receipt") && proof=$(jq -er .input.revision <<< "$receipt") || return 1
        [[ "$site_state" == "$(jq -er .site_state <<< "$archive")" ]] || return 4
        lemper_panel_retention_status "$state"
        return "$?"
    fi
    if [[ "$state" == pending ]]; then
        receipt=$(jq -ce --argjson account "$account" --arg installation "$installation" '
            .requests[$account.pending] | select(.installation == $installation and
                (.stage == "archive_registrations" or .stage == "restore_registrations"))
        ' <<< "$ledger") || return 4
        archive=$(jq -ce .selected <<< "$receipt") && proof=$(jq -er .input.revision <<< "$receipt") &&
            phase=$(jq -er .stage <<< "$receipt") || return 1
        if [[ "$operation" == retention_review ]]; then lemper_panel_retention_status pending; return "$?"; fi
        jq -e --arg operator "$operator" --argjson request "$request" '.operator == $operator and .input == $request' \
            <<< "$receipt" >/dev/null || return 4
    else
        receipt=null
        if [[ "$state" == suspended ]]; then
            [[ "$operation" == retention_review || "$operation" == terminate ]] || return 4
            lemper_panel_lifecycle_binding "$uid" "$login" "$domain" "$public" "$site" || return 4
            archive=$(lemper_panel_retention_snapshot) &&
                archive=$(jq -c --arg site_state "$site_state" '. + {$site_state}' <<< "$archive") || return 4
            phase=archive_registrations
        else
            [[ "$operation" == retention_review || "$operation" == recover ]] || return 4
            archive=$(jq -ce '.retention | objects' <<< "$account") || return 4
            phase=restore_registrations
        fi
        (( ${#archive} <= 65536 )) || return 4
        hash=$(printf '%s\n' "$account" "$archive" "$site_state" | sha256sum) || return 1
        proof="${hash%% *}"
    fi
    [[ "$site_state" == "$(jq -er .site_state <<< "$archive")" ]] || return 4
    direction=remove
    if [[ "$phase" == restore_registrations ]]; then direction=add; fi
    lemper_panel_retention_documents "$direction" || return "$?"
    if [[ "$operation" == retention_review ]]; then lemper_panel_retention_status "$state"; return "$?"; fi
    if [[ "$state" != pending ]]; then
        [[ "$proof" == "$(jq -er .revision <<< "$request")" && "${DRYRUN:-false}" != true ]] || return 4
        jq -e --arg id "$request_id" '.requests[$id] == null' <<< "$ledger" >/dev/null || return 4
        lemper_panel_accounts_confirm_quota "$login" "$uid" "$plan" || return "$?"
        if [[ "$phase" == archive_registrations ]]; then
            archive=$(jq -c --argjson until "$((EPOCHSECONDS + 30 * 86400))" '. + {$until}' <<< "$archive") || return 1
        fi
        lemper_panel_accounts_begin "$phase" '{}' "$archive" || return 1
        receipt=$(jq -ce --arg id "$request_id" '.requests[$id]' <<< "$ledger") || return 1
    fi
    if ! lemper_panel_retention_apply; then lemper_panel_retention_status pending; return "$?"; fi
    state=$(jq -er .state <<< "$account") || return 1
    lemper_panel_retention_status "$state"
}

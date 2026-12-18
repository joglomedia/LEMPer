#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Suspension                                           |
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

function lemper_panel_lifecycle_binding() {
    local uid="$1" login="$2" domain="$3" public="$4" site="$5"
    jq -e --arg subject "$subject" --arg login "$login" --arg domain "$domain" --arg public "$public" \
        --arg site "$site" --argjson uid "$uid" '
        any(.identities[]; {subject,login,uid} == {$subject,$login,$uid})
        and any(.resources[]; {id,kind,key,owner,root} ==
            {id:$site,kind:"site",key:$domain,owner:$subject,root:$public})
    ' "$bindings" >/dev/null &&
        jq -e --arg site "$site" --arg subject "$subject" --arg domain "$domain" --arg public "$public" '
            any(.resources[]; {id,kind,key,owner,root} ==
                {id:$site,kind:"site",key:$domain,owner:$subject,root:$public})
        ' "$enrollment" >/dev/null || return 4
}

function lemper_panel_lifecycle_subject() {
    jq -c --arg subject "$subject" 'first(.subjects[] | select(.id == $subject)) // null' "$enrollment"
}

function lemper_panel_lifecycle_site_standard() {
    lemper_directory_trusted "${available%/*}" && lemper_directory_trusted "${enabled%/*}" &&
        lemper_panel_publication_root_file "$available" &&
        cmp -s -- "$available" <(lemper_panel_host_site_vhost "$domain" "$public")
}

function lemper_panel_lifecycle_site() {
    local target="$1" observed instance
    lemper_panel_lifecycle_site_standard || return 1
    observed=$(lemper_panel_managed_site_observe) || return 1
    instance=$(lemper_panel_managed_site_instance "$tree" "$domain" "$enabled") || return 1
    lemper_panel_managed_site_transition "$tree" "$domain" "$available" "$enabled" "$observed" "$target" "$instance"
}

function lemper_panel_lifecycle_status() {
    local display_state="$1"
    jq -cn --arg subject "$subject" --arg domain "$domain" --arg state "$display_state" --arg revision "$proof" \
        --arg impact "$impact" --arg actor "$actor" --arg operator "$operator" --argjson receipt "$receipt" '
        {$subject,$domain,$state,$revision,$impact}
        | if $state == "pending" and $receipt.operator == $operator and $receipt.input.actor == $actor
          then .retry = $receipt.input else . end
    '
}

function lemper_panel_lifecycle_restrict() {
    local enrolled next
    enrolled=$(lemper_panel_lifecycle_subject) || return 1
    if [[ "$enrolled" != null ]]; then
        jq -e --argjson enrolled "$enrolled" '.enrollment == $enrolled' <<< "$selected" >/dev/null || return 1
        next=$(jq -ce --arg subject "$subject" '.subjects |= map(select(.id != $subject))' "$enrollment") &&
            lemper_panel_accounts_replace "$enrollment" "$next" || return 1
    fi
    lemper_panel_publication_withdraw_locked "$tree" "$subject" "$uid" &&
        lemper_panel_accounts_auth_disable
}

function lemper_panel_lifecycle_restore_grants() {
    local saved enrolled next
    saved=$(jq -ce '.enrollment | objects' <<< "$selected") &&
        enrolled=$(lemper_panel_lifecycle_subject) || return 1
    if [[ "$enrolled" != null ]]; then
        # The protected source replacement may have committed before the next
        # receipt. The insertion and all generation changes are one rename.
        [[ "$enrolled" == "$saved" ]]
        return "$?"
    fi
    next=$(jq -ce --arg subject "$subject" --argjson saved "$saved" '
        if any(.subjects[]; .login == $saved.login or .uid == $saved.uid) or
           any(.resources[]; .owner == $subject and .generation >= 2147483647) then error("conflict") else . end
        | INDEX(.resources[] | select(.owner == $subject); .id) as $prior
        | .subjects += [$saved]
        | .resources |= map(if .owner == $subject then .generation += 1 else . end)
        | if has("tls_renewals") then
             .tls_renewals |= map(if $prior[.site] != null and $prior[.site].generation == .generation
                                   then .generation += 1 else . end)
          else . end
    ' "$enrollment") || return 1
    (( ${#next} < 1048576 )) && lemper_panel_accounts_replace "$enrollment" "$next"
}

function lemper_panel_lifecycle_steps() {
    if [[ "$phase" == restrict ]]; then
        # Source denial precedes manifest/credential revocation. Completing the
        # withdrawal first fences queued grants even if the site reload fails.
        lemper_panel_lifecycle_restrict && lemper_panel_accounts_mark suspend_site || return 1
    fi
    if [[ "$phase" == suspend_site ]]; then
        [[ "$(lemper_panel_lifecycle_subject)" == null ]] || return 1
        if [[ "$impact" == pause ]]; then lemper_panel_lifecycle_site paused || return 1; fi
        lemper_panel_accounts_finish complete suspended "$plan"
        return "$?"
    fi
    if [[ "$phase" == restore_site ]]; then
        [[ "$(lemper_panel_lifecycle_subject)" == null ]] || return 1
        lemper_panel_accounts_confirm_quota "$login" "$uid" "$plan" || return 1
        if [[ "$impact" == restore ]]; then lemper_panel_lifecycle_site live || return 1; fi
        lemper_panel_accounts_mark restore_grants || return 1
    fi
    if [[ "$phase" == restore_grants ]]; then
        lemper_panel_lifecycle_restore_grants && lemper_panel_accounts_mark publish_access || return 1
    fi
    [[ "$phase" == publish_access ]] || return 1
    lemper_panel_publication_tenant_locked "$tree" "$subject" "$uid" || return 1
    local patch
    patch=$(jq -cn --arg revision "$request_id" '{revision:$revision,state:"active",pending:"",suspension:null}') &&
        lemper_panel_accounts_mark complete "$patch"
}

function lemper_panel_lifecycle_execute() {
    local subject operation phase="" request_id account receipt selected state login uid plan site public domain birth
    local available enabled observed='retain' impact proof digest enrolled saved fields outcome stat_site monitor
    IFS='|' read -r subject operation request_id < <(jq -r '[.subject,.operation,.request_id] | join("|")' <<< "$request") ||
        return 4
    account=$(jq -ce --arg subject "$subject" --arg installation "$installation" '
        .accounts[$subject] | select(.installation == $installation)
    ' <<< "$ledger") || return 4
    state=$(jq -er .state <<< "$account") || return 1
    [[ "$state" =~ ^(active|suspended|pending)$ ]] || return 4
    lemper_panel_accounts_verify_target || return "$?"
    IFS=$'\t' read -r login uid plan site public domain birth < <(
        jq -r '[.login,.uid,.plan,.site,.public,.domain,.birth] | @tsv' <<< "$account"
    ) || return 1
    available="$tree/etc/nginx/sites-available/$domain.conf"
    enabled="$tree/etc/nginx/sites-enabled/$domain.conf"
    enrolled=$(lemper_panel_lifecycle_subject) || return 1
    saved=$(jq -c '.suspension // null' <<< "$account") || return 1
    fields='{}'
    if [[ "$state" != pending && "$operation" != review && "$(jq -r .revision <<< "$account")" == "$request_id" ]]; then
        receipt=$(jq -ce --arg id "$request_id" --arg operator "$operator" --arg installation "$installation" \
            --argjson request "$request" '.requests[$id] | select(.stage == "complete" and
                .operator == $operator and .installation == $installation and .input == $request)' <<< "$ledger") || return 4
        impact=$(jq -er .selected.impact <<< "$receipt") && proof=$(jq -er .input.revision <<< "$receipt") || return 1
        lemper_panel_lifecycle_status "$state"
        return "$?"
    fi
    if [[ "$state" == pending ]]; then
        receipt=$(jq -ce --argjson account "$account" --arg installation "$installation" '
            .requests[$account.pending] | select(.installation == $installation and
                (.input.operation == "suspend" or .input.operation == "reinstate"))
        ' <<< "$ledger") || return 4
        selected=$(jq -ce '.selected | objects' <<< "$receipt") &&
            impact=$(jq -er .impact <<< "$selected") && proof=$(jq -er .input.revision <<< "$receipt") || return 1
        if [[ "$operation" == review ]]; then lemper_panel_lifecycle_status pending; return "$?"; fi
        jq -e --arg operator "$operator" --argjson request "$request" '.operator == $operator and .input == $request' \
            <<< "$receipt" >/dev/null || return 4
        phase=$(jq -er .stage <<< "$receipt") || return 1
    else
        receipt=null
        if [[ "$state" == active ]]; then
            [[ "$enrolled" != null && ( "$operation" == review || "$operation" == suspend ) ]] || return 4
            jq -e --arg birth "$birth" '.site_changes[$birth].stage != "pending"' <<< "$ledger" >/dev/null || return 4
            if lemper_panel_lifecycle_site_standard; then
                observed=$(lemper_panel_managed_site_observe) || observed=retain
            fi
            impact=retain
            if [[ "$observed" == live ]]; then impact=pause; fi
            selected=$(jq -cn --argjson enrollment "$enrolled" --arg impact "$impact" '{$enrollment,$impact}') || return 1
            fields=$(jq -cn --argjson suspension "$selected" '{$suspension}') || return 1
            phase=restrict
        else
            [[ "$enrolled" == null && "$saved" != null && ( "$operation" == review || "$operation" == reinstate ) ]] || return 4
            impact=$(jq -er 'if .impact == "pause" then "restore" else "retain" end' <<< "$saved") || return 1
            selected=$(jq -c --arg impact "$impact" '.impact = $impact' <<< "$saved") || return 1
            phase=restore_site
        fi
        stat_site=$(stat -c '%d:%i:%z' -- "$available" "$enabled" 2>/dev/null) || true
        monitor=$(jq -c --arg subject "$subject" '[.resources[] | select(.owner == $subject)]' "$enrollment") || return 1
        digest=$(printf '%s\n' "$account" "$selected" "$stat_site" "$monitor" | sha256sum) || return 1
        proof="${digest%% *}"
        if [[ "$operation" == review ]]; then lemper_panel_lifecycle_status "$state"; return "$?"; fi
        [[ "$proof" == "$(jq -er .revision <<< "$request")" ]] || return 4
        jq -e --arg id "$request_id" '.requests[$id] == null' <<< "$ledger" >/dev/null || return 4
        if [[ "$impact" != retain ]]; then
            lemper_panel_lifecycle_site_standard &&
                lemper_panel_managed_site_instance "$tree" "$domain" "$enabled" >/dev/null || return 4
        fi
        lemper_panel_accounts_begin "$phase" "$fields" "$selected" || return 1
        receipt=$(jq -ce --arg id "$request_id" '.requests[$id]' <<< "$ledger") || return 1
    fi
    if ! lemper_panel_lifecycle_steps; then lemper_panel_lifecycle_status pending; return "$?"; fi
    outcome=$(jq -er .state <<< "$account") || return 1
    lemper_panel_lifecycle_status "$outcome"
}

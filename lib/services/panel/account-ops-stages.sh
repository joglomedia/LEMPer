#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Provisioning                                       |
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


# The locked account adapter scopes the request context for each stage.
# shellcheck disable=SC2154

# The panel access command creates this file with O_EXCL and mode 0600.
# It is temporary in /run, never part of the durable receipt.
function lemper_panel_accounts_issue() (
    local dir="$store/.account-invitation-$request_id" token contents output
    output="$dir/invitation"
    trap 'lemper_exec rm -f -- "$output"; lemper_exec rmdir -- "$dir"' EXIT
    lemper_exec mkdir -m 0700 -- "$dir" &&
        lemper_panel_access_command issue tenant "$subject" "$output" >/dev/null || return 1
    lemper_panel_accounts_private "$output" 128 || return 1
    contents=$(< "$output") || return 1
    lemper_exec rm -- "$output" || return 1
    [[ "$contents" == "subject=$subject"$'\ntoken='* ]] || return 1
    token="${contents#"subject=$subject"$'\ntoken='}"
    [[ "$token" =~ ^[a-zA-Z0-9_-]{42}[AEIMQUYcgkosw048]$ ]] || return 1
    printf '%s' "$token"
)

function lemper_panel_accounts_auth_unused() {
    lemper_panel_access_command check-unused tenant "$subject" '' >/dev/null
    case "$?" in
        0) return 0 ;;
        4) return 4 ;;
        *) return 1 ;;
    esac
}

function lemper_panel_accounts_auth_disable() {
    local status=0
    lemper_panel_accounts_auth_unused || status=$?
    case "$status" in
        0) return 0 ;;
        4) lemper_panel_access_command disable tenant "$subject" '' >/dev/null ;;
        *) return 1 ;;
    esac
}

function lemper_panel_accounts_enroll() {
    local next_bindings next_enrollment status=0
    lemper_panel_accounts_rows >/dev/null || return "$?"
    # Verify uniqueness of all host coordinates before producing either source.
    next_bindings=$(jq -ce --arg subject "$subject" --argjson account "$account" '
        $account as {$uid,$login,$domain,$public,$site}
        | if any(.identities[]; .subject == $subject) then .
          else .identities += [{$subject,$login,$uid}] end
        | if any(.resources[]; .id == $site) then .
          else .resources += [{id:$site,kind:"site",key:$domain,owner:$subject,root:$public}] end
    ' "$bindings") || return 1
    next_enrollment=$(jq -ce --arg subject "$subject" --argjson account "$account" '
        $account as {$uid,$login,$domain,$public,$site}
        | if any(.subjects[]; .id == $subject) then .
          else .subjects += [{id:$subject,role:"hosting",$login,$uid}] end
        | if any(.resources[]; .id == $site) then .
          else .resources += [{id:$site,kind:"site",key:$domain,owner:$subject,root:$public,
                               generation:1,actions:["site.read"]}] end
    ' "$enrollment") || return 1
    (( ${#next_bindings} < 1048576 && ${#next_enrollment} < 1048576 )) || return 1
    lemper_panel_accounts_auth_unused || status=$?
    (( status == 0 )) || return "$status"
    # If stopped between replacements, no new inventory was published. Resume
    # merges the two expected rows into the latest protected source documents.
    lemper_panel_accounts_replace "$bindings" "$next_bindings" &&
        lemper_panel_accounts_replace "$enrollment" "$next_enrollment"
}

function lemper_panel_accounts_withdraw() {
    local uid bound_ids next_bindings next_enrollment
    uid=$(jq -er '.uid' <<< "$account") || return 1
    next_bindings=$(jq -ce --arg subject "$subject" '
        .identities |= map(select(.subject != $subject))
        | .resources |= map(select(.owner != $subject))
    ' "$bindings") || return 1
    bound_ids=$(jq -c --arg subject "$subject" '[.resources[] | select(.owner == $subject) | .id]' "$bindings") ||
        return 1
    next_enrollment=$(jq -ce --arg subject "$subject" --argjson bound "$bound_ids" '
        ([$bound[], (.resources[] | select(.owner == $subject) | .id)] | unique) as $ids
        | .subjects |= map(select(.id != $subject))
        | .resources |= map(select(.owner != $subject))
        | if has("tls_renewals") then
            .tls_renewals |= map(select(.actor != $subject and (.site as $site | $ids | index($site) == null)))
          else . end
    ' "$enrollment") || return 1
    # Commit the denial before removing the active manifest so an interrupted
    # offboard cannot republish it from the old source inputs.
    lemper_panel_accounts_replace "$enrollment" "$next_enrollment" || return 1
    lemper_panel_publication_withdraw_locked "$tree" "$subject" "$uid" || return "$?"
    lemper_panel_accounts_replace "$bindings" "$next_bindings"
}

function lemper_panel_accounts_recover_invitation() {
    local dir="$store/.account-invitation-$request_id"
    if [[ -e "$dir" || -L "$dir" ]]; then
        lemper_directory_trusted "$dir" &&
            [[ "$(stat -c '%u:%g:%a' -- "$dir")" == 0:0:700 ]] &&
            lemper_exec rm -f -- "$dir/invitation" && lemper_exec rmdir -- "$dir" || return 1
    fi
    # The previous publisher may have been killed anywhere around SQLite's
    # commit. Never recover automatically or return a prior invitation token.
    lemper_panel_accounts_finish invitation_recovery active "$plan"
}

function lemper_panel_accounts_onboard() {
    local uid public inode patch site token assignment
    if [[ "$phase" == user ]]; then
        lemper_panel_accounts_unclaimed || return "$?"
        lemper_panel_accounts_verify_plan || return "$?"
        uid=$(lemper_panel_account_user "$login" "$plan" "$request_id") || return "$?"
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ && "$uid" -lt 4294967295 ]] || return 1
        patch=$(jq -cn --argjson uid "$uid" '{$uid}') &&
            lemper_panel_accounts_mark quota "$patch" || return 1
    fi
    uid=$(jq -er '.uid' <<< "$account") || return 1
    if [[ "$phase" == quota ]]; then
        lemper_panel_accounts_unclaimed || return "$?"
        lemper_panel_account_verify_user "$login" "$uid" "$request_id" || return "$?"
        lemper_panel_accounts_verify_plan || return "$?"
        lemper_panel_account_plan "$login" "$uid" "$plan" >/dev/null || return "$?"
        lemper_panel_accounts_mark site || return 1
    fi
    if [[ "$phase" == site ]]; then
        lemper_panel_accounts_unclaimed || return "$?"
        lemper_panel_account_verify_user "$login" "$uid" "$request_id" || return "$?"
        assignment=$(lemper_panel_accounts_assignment "$login" "$uid") || return "$?"
        [[ "$assignment" == "$plan:active" ]] || return 4
        public=$(lemper_panel_account_site "$login" "$uid" "$domain" "$request_id") || return "$?"
        inode=$(lemper_panel_accounts_site_identity "$public" "$login" "$uid" "$domain") || return "$?"
        patch=$(jq -cn --arg public "$public" --arg inode "$inode" '{$public,$inode}') &&
            lemper_panel_accounts_mark enroll "$patch" || return 1
    fi
    lemper_panel_accounts_verify_target || return "$?"
    if [[ "$phase" == enroll ]]; then
        # A crash may have installed either exact source row already.
        lemper_panel_accounts_enroll || return "$?"
        lemper_panel_accounts_mark publish || return 1
        lemper_panel_accounts_verify_target || return "$?"
    fi
    if [[ "$phase" == publish ]]; then
        lemper_panel_accounts_auth_unused || return "$?"
        site=$(jq -er '.site' <<< "$account") || return 1
        lemper_panel_accounts_confirm_quota "$login" "$uid" "$plan" || return "$?"
        lemper_panel_publication_tenant_locked "$tree" "$subject" "$uid" "$site" || return "$?"
        lemper_panel_accounts_mark inviting || return 1
        if token=$(lemper_panel_accounts_issue); then
            lemper_panel_accounts_finish complete active "$plan" || return 1
            lemper_panel_accounts_result complete complete "$token"
            return "$?"
        fi
    fi
    [[ "$phase" == inviting ]] || return 1
    lemper_panel_accounts_recover_invitation &&
        lemper_panel_accounts_result complete invitation_recovery
}

function lemper_panel_accounts_change_plan() {
    local uid owner original assignment status=0
    IFS=$'\t' read -r uid owner original < <(jq -r '[.uid,.login,.plan] | @tsv' <<< "$account") || return 1
    lemper_panel_accounts_verify_target || return "$?"
    if [[ "$phase" == quota ]]; then
        assignment=$(lemper_panel_accounts_assignment "$owner" "$uid") || return "$?"
        [[ "$assignment" == "$original:active" || "$assignment" == "$plan:pending" ||
            "$assignment" == "$plan:active" ]] || return 4
        lemper_panel_accounts_verify_plan &&
            lemper_panel_account_plan "$owner" "$uid" "$plan" >/dev/null || status=$?
        if ((status == 4)); then
            lemper_panel_accounts_mark rejected '{"state":"active","pending":""}' || return 1
            return 4
        fi
        ((status == 0)) || return 1
        lemper_panel_accounts_mark publish || return 1
    fi
    [[ "$phase" == publish ]] || return 1
    lemper_panel_accounts_confirm_quota "$owner" "$uid" "$plan" || return "$?"
    lemper_panel_publication_tenant_locked "$tree" "$subject" "$uid" || return "$?"
    lemper_panel_accounts_finish complete active "$plan" &&
        lemper_panel_accounts_result complete complete
}

function lemper_panel_accounts_offboard() {
    local existing_plan
    lemper_panel_accounts_verify_target || return "$?"
    if [[ "$phase" == disable ]]; then
        lemper_panel_accounts_auth_disable || return 1
        lemper_panel_accounts_mark withdraw || return 1
    fi
    [[ "$phase" == withdraw ]] || return 1
    existing_plan=$(jq -er '.plan' <<< "$account") || return 1
    lemper_panel_accounts_withdraw || return "$?"
    lemper_panel_accounts_finish complete offboarded "$existing_plan" &&
        lemper_panel_accounts_result complete complete
}

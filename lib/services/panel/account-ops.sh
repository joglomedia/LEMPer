#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Operations                                         |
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


function lemper_panel_accounts_request() {
    local verb="$1" body
    body=$(head -c 2049 | jq -eRrs 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 4
    jq -cse --arg verb "$verb" '
        def id: test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def login: test("\\A[a-z_][a-z0-9_-]{0,31}\\z") and . != "root";
        def plan: test("\\A[a-z][a-z0-9_-]{0,31}\\z");
        def domain: (length >= 4 and length <= 250) and test("\\A[a-z0-9.-]+\\z");
        def hex: test("\\A[a-f0-9]{32}\\z");
        select(length == 1) | .[0]
        | select(type == "object" and all(.[]; type == "string"))
        | select((.actor | id) and
             if $verb == "catalog" then keys == ["actor"]
             else keys == ["actor","domain","login","operation","plan","request_id","revision","subject"]
                  and (.subject | id) and (.request_id | hex)
                  and (if .operation == "onboard" then
                         (.login | login) and (.domain | domain) and (.plan | plan) and .revision == ""
                       elif .operation == "plan" or .operation == "offboard" then
                         .login == "" and .domain == "" and (.revision | hex)
                         and (if .operation == "plan" then (.plan | plan) else .plan == "" end)
                       else false end)
             end)
    ' <<< "$body" || return 4
    # jq's object decoder keeps the last duplicate key. Inspect the original
    # leaf records to ensure the validated request had each field exactly once.
    jq -e --stream -s --arg verb "$verb" '
        [.[] | select(length == 2)] | length == (if $verb == "catalog" then 1 else 8 end)
    ' <<< "$body" >/dev/null || return 4
}

function lemper_panel_accounts_plans() {
    lemper_panel_account_plans | jq -ces '
        def limit: type == "number" and floor == . and . >= 1 and . <= 999999999999;
        select(length == 1) | .[0]
        | select(type == "array" and length == (unique_by(.name) | length)
                 and all(.[]; keys == ["disk_hard_kib","inode_hard","name"]
                        and (.name | type == "string" and test("\\A[a-z][a-z0-9_-]{0,31}\\z"))
                        and (.disk_hard_kib | limit) and (.inode_hard | limit)))
        | sort_by(.name)
    '
}

function lemper_panel_accounts_selected_plan() {
    local available choice
    available=$(lemper_panel_accounts_plans) || return 1
    choice=$(jq -c --arg plan "$plan" '.[] | select(.name == $plan)' <<< "$available") || return 1
    [[ -n "$choice" ]] || return 4
    printf '%s\n' "$choice"
}

function lemper_panel_accounts_verify_plan() {
    local observed
    observed=$(lemper_panel_accounts_selected_plan) || return "$?"
    [[ "$observed" == "$selected" ]] || return 4
}

function lemper_panel_accounts_assignment() {
    local login="$1" uid="$2"
    # shellcheck disable=SC2034 # The core hosting state reader uses these scoped values.
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting" LEMPER_HOSTING_STATE=()
    lemper_panel_accounts_private "$LEMPER_HOSTING_ROOT/assignments/$login.conf" 1024 &&
        lemper_hosting_state_read "$login" && [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" ]] || return 4
    printf '%s:%s\n' "${LEMPER_HOSTING_STATE[1]}" "${LEMPER_HOSTING_STATE[17]}"
}

function lemper_panel_accounts_confirm_quota() {
    local assignment
    assignment=$(lemper_panel_accounts_assignment "$1" "$2") || return "$?"
    [[ "$assignment" == "$3:active" ]] || return 4
    lemper_panel_publication_quota "$tree" "$1" "$2" >/dev/null
}

function lemper_panel_accounts_catalog() {
    local plans
    plans=$(lemper_panel_accounts_plans) || return 1
    jq -c --arg installation "$installation" --arg operator "$operator" --arg actor "$actor" --argjson plans "$plans" '
        .requests as $requests
        | {$plans, accounts:[.accounts | to_entries[] | select(.value.installation == $installation)
             | $requests[.value.pending] as $pending
             | {subject:.key} + (.value | {login,domain,plan,state,revision})
             | if .state == "pending" and ($pending.input.operation == "suspend" or $pending.input.operation == "reinstate")
               then .lifecycle_pending = true
               elif .state == "pending" and ($pending.input.operation == "terminate" or $pending.input.operation == "recover")
               then .retention_pending = true
               elif .state == "pending" and $pending.installation == $installation and $pending.operator == $operator
                  and $pending.input.actor == $actor
               then .resume = ($pending.input | {actor,request_id,operation,subject,login,domain,plan,revision})
               else . end] | sort_by(.subject)}
    ' <<< "$ledger"
}

function lemper_panel_accounts_unclaimed() {
    local uid
    uid=$(jq -c '.uid // null' <<< "$account") || return 1
    jq -ne --arg subject "$subject" --arg login "$login" --arg domain "$domain" --arg site "site-$request_id" \
        --argjson uid "$uid" --slurpfile enrollment "$enrollment" --slurpfile bindings "$bindings" '
        ($enrollment[0].subjects + $bindings[0].identities
         | all(.[]; (.id // .subject) != $subject and .login != $login and .uid != $uid))
        and ($enrollment[0].resources + $bindings[0].resources
              | all(.[]; .owner != $subject and .id != $site
                     and (.kind != "site" or (.key | ascii_downcase) != $domain)))
    ' >/dev/null || return 4
}

function lemper_panel_accounts_start() {
    local fields='{}' start
    case "$operation" in
        onboard)
            [[ "$account" == null ]] || return 4
            jq -e --arg login "$login" --arg domain "$domain" '
                all(.accounts[]; .login != $login and .domain != $domain)
            ' <<< "$ledger" >/dev/null || return 4
            lemper_panel_accounts_unclaimed && lemper_panel_accounts_auth_unused || return "$?"
            lemper_panel_account_preflight "$login" "$domain" >/dev/null || return "$?"
            selected=$(lemper_panel_accounts_selected_plan) || return "$?"
            fields=$(jq -cn --arg installation "$installation" --arg login "$login" --arg domain "$domain" \
                --arg plan "$plan" --arg birth "$request_id" \
                '{$installation,$login,$domain,$plan,$birth,site:("site-" + $birth),revision:$birth}') || return 1
            start=user
            ;;
        plan|offboard)
            jq -e --arg installation "$installation" --arg revision "$revision" --arg operation "$operation" '
                . as $ledger | .accounts[$subject] as $target
                | $target.installation == $installation and $target.revision == $revision
                  and ($target.state == "active"
                       or ($operation == "offboard" and $target.state == "pending"
                           and $ledger.requests[$target.pending].input.operation == "plan"))
            ' --arg subject "$subject" <<< "$ledger" >/dev/null || return 4
            lemper_panel_accounts_verify_target || return "$?"
            if [[ "$operation" == plan ]]; then
                local owner uid original assignment
                IFS=$'\t' read -r owner uid original < <(
                    jq -r '[.login,.uid,.plan] | @tsv' <<< "$account"
                ) || return 1
                assignment=$(lemper_panel_accounts_assignment "$owner" "$uid") || return "$?"
                [[ "$assignment" == "$original:active" ]] || return 4
                selected=$(lemper_panel_accounts_selected_plan) || return "$?"
                start=quota
            else
                local site_domain birth
                site_domain=$(jq -er .domain <<< "$account") && birth=$(jq -er .birth <<< "$account") || return 1
                if lemper_nginx_site_paused "$tree/etc/nginx/sites-enabled/$site_domain.conf" ||
                    jq -e --arg birth "$birth" '.site_changes[$birth].stage == "pending"' <<< "$ledger" >/dev/null; then
                    return 4
                fi
                selected=null
                start=disable
            fi
            ;;
        *) return 1 ;;
    esac
    lemper_panel_accounts_begin "$start" "$fields" "$selected" || return 1
    phase="$start"
}

function lemper_panel_accounts_apply() {
    local request_id operation subject login domain plan revision receipt account phase="" selected status=0
    # | is absent from all validated fields and preserves empty operands.
    IFS='|' read -r request_id operation subject login domain plan revision < <(
        jq -r '[.request_id,.operation,.subject,.login,.domain,.plan,.revision] | join("|")' <<< "$request"
    ) || return 4
    [[ "$operation" != onboard ]] || core_is_valid_fqdn "$domain" || return 4
    account=$(jq -c --arg subject "$subject" '.accounts[$subject]' <<< "$ledger") &&
        receipt=$(jq -c --arg id "$request_id" '.requests[$id]' <<< "$ledger") || return 1
    if [[ "$receipt" == null ]]; then
        lemper_panel_accounts_start || return "$?"
    else
        jq -e --arg installation "$installation" --arg operator "$operator" --argjson request "$request" '
            .installation == $installation and .operator == $operator and .input == $request
        ' <<< "$receipt" >/dev/null || return 4
        phase=$(jq -er '.stage' <<< "$receipt") && selected=$(jq -c '.selected' <<< "$receipt") || return 1
        case "$phase" in
            complete|invitation_recovery)
                jq -e --arg installation "$installation" --arg id "$request_id" '
                    .installation == $installation and .revision == $id and .pending == ""
                ' <<< "$account" >/dev/null || return 4
                lemper_panel_accounts_result complete "$phase"
                return "$?"
                ;;
            rejected|superseded) return 4 ;;
        esac
        jq -e --arg installation "$installation" --arg id "$request_id" '
            .installation == $installation and .pending == $id
        ' <<< "$account" >/dev/null || return 4
    fi
    case "$operation" in
        onboard) lemper_panel_accounts_onboard || status=$? ;;
        plan) lemper_panel_accounts_change_plan || status=$? ;;
        offboard) lemper_panel_accounts_offboard || status=$? ;;
    esac
    case "$status" in
        0|4) return "$status" ;;
        *) lemper_panel_accounts_result pending "$phase" ;;
    esac
}

function lemper_panel_accounts_entry() (
    # shellcheck disable=SC2034 # Shared with the authority and durable receipt modules.
    local tree="$1" lock="$2" verb="$3" request actor operator installation
    local fd panel_accounts_store_fd status ledger
    local inputs="$1/etc/lemper/panel" store="$1/run/lemper-panel-inventory"
    # shellcheck disable=SC2034 # The receipt module reads this path.
    local state="$1/var/lib/lemper-panel-accounts" ledger_file="$1/var/lib/lemper-panel-accounts/ledger.json"
    local enrollment="$inputs/enrollments.json" bindings="$inputs/current-bindings.json"
    [[ $# == 3 && "$EUID" == 0 && "$verb" =~ ^(catalog|apply|plans|contact|site|lifecycle|retention)$ ]] || return 4
    umask 077
    ulimit -c 0 || return 1
    case "$verb" in
        plans) request=$(lemper_panel_plans_request) || return "$?" ;;
        contact) request=$(lemper_panel_contacts_request) || return "$?" ;;
        site|lifecycle|retention) request=$(lemper_panel_managed_site_request "$verb") || return "$?" ;;
        *) request=$(lemper_panel_accounts_request "$verb") || return "$?" ;;
    esac
    actor=$(jq -er '.actor' <<< "$request") || return 4
    installation="${LEMPER_PANEL_ACCOUNTS_INSTALLATION:-}"
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || { status=$?; [[ "$status" != 5 ]] || return 5; return 1; }
    trap 'flock -u "$fd"' EXIT
    lemper_directory_trusted "$store" && [[ -d "$store" ]] || return 3
    exec {panel_accounts_store_fd}<"$store" || return 1
    # The standalone publisher takes the inventory store first and tries the
    # core lock nonblockingly. Avoid waiting in the opposite lock order.
    flock -n -E 5 "$panel_accounts_store_fd" || { status=$?; [[ "$status" != 5 ]] || return 5; return 1; }
    # readlink/stat process substitutions may outlive their final read briefly.
    trap 'flock -u "$panel_accounts_store_fd"; flock -u "$fd"' EXIT
    lemper_panel_accounts_authorize || return "$?"
    lemper_directory_trusted "$state" || return 1
    if [[ ! -d "$state" && ( "$verb" == apply || "$verb" == plans ) ]]; then
        lemper_exec mkdir -m 0700 -- "$state" || return 1
    fi
    if [[ -d "$state" ]]; then
        [[ "$(stat -c '%u:%g:%a' -- "$state")" == 0:0:700 ]] || return 1
    fi
    lemper_panel_accounts_read_ledger || return 1
    case "$verb" in
        catalog) lemper_panel_accounts_catalog ;;
        apply) lemper_panel_accounts_apply ;;
        plans) lemper_panel_plans_execute ;;
        contact) lemper_panel_contacts_execute ;;
        site) lemper_panel_managed_site_execute ;;
        lifecycle) lemper_panel_lifecycle_execute ;;
        retention) lemper_panel_retention_execute ;;
    esac
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Receipts                                           |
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


# The locked account adapter and its stages share request and receipt state.
# shellcheck disable=SC2154,SC2034

function lemper_panel_accounts_read_ledger() {
    ledger='{"version":1,"requests":{},"accounts":{}}'
    [[ ! -e "$ledger_file" && ! -L "$ledger_file" ]] && return 0
    lemper_panel_accounts_private "$ledger_file" 16777216 || return 1
    ledger=$(jq -ces '
        select(length == 1) | .[0]
        | select(.version == 1 and (.requests | type == "object") and (.accounts | type == "object")
                 and ((has("contacts") | not) or (.contacts | type == "object"))
                 and ((has("site_changes") | not) or (.site_changes | type == "object")))
    ' "$ledger_file")
}

function lemper_panel_accounts_replace() (
    local target="$1" content="$2" tmp
    tmp=$(lemper_exec mktemp -- "${target%/*}/.accounts.XXXXXXXX") || return 1
    trap 'lemper_exec rm -f -- "$tmp"' EXIT
    printf '%s\n' "$content" > "$tmp" &&
        lemper_exec sync -- "$tmp" &&
        lemper_exec mv -Tf -- "$tmp" "$target" &&
        lemper_exec sync -- "${target%/*}"
)

function lemper_panel_accounts_save() {
    local next="$1"
    (( ${#next} < 16777216 )) || return 1
    lemper_panel_accounts_replace "$ledger_file" "$next" || return 1
    ledger="$next"
    account=$(jq -c --arg subject "$subject" '.accounts[$subject]' <<< "$ledger")
}

function lemper_panel_accounts_mark() {
    local step="$1" patch='{}' next
    if [[ $# == 2 ]]; then patch="$2"; fi
    next=$(jq -ce --arg id "$request_id" --arg subject "$subject" --arg step "$step" \
        --argjson patch "$patch" --argjson time "$EPOCHSECONDS" '
        .requests[$id] |= (.stage = $step | .history += [{stage:$step, at:$time}])
        | .accounts[$subject] += $patch
    ' <<< "$ledger") && lemper_panel_accounts_save "$next" || return 1
    phase="$step"
}

function lemper_panel_accounts_finish() {
    local step="$1" state="$2" plan="$3" changes
    changes=$(jq -nc --arg state "$state" --arg plan "$plan" --arg revision "$request_id" \
        '{$state,$plan,$revision,pending:""}') && lemper_panel_accounts_mark "$step" "$changes"
}

function lemper_panel_accounts_begin() {
    local phase="$1" fields="$2" selected="$3" next
    next=$(jq -c --arg id "$request_id" --arg subject "$subject" --arg installation "$installation" \
        --arg stage "$phase" --arg operator "$operator" --argjson input "$request" --argjson fields "$fields" \
        --argjson selected "$selected" --argjson time "$EPOCHSECONDS" '
        (.accounts[$subject].pending // "") as $previous
        | if $previous != "" then
              .requests[$previous] |= (.stage = "superseded" | .history += [{stage:"superseded", at:$time}])
          else . end
        | .requests[$id] = {$installation,$operator,$input,$stage,$selected,history:[{stage:$stage, at:$time}]}
        | .accounts[$subject] += ($fields + {pending:$id,state:"pending"})
    ' <<< "$ledger") && lemper_panel_accounts_save "$next"
}

function lemper_panel_accounts_result() {
    local state="$1" step="$2"
    # The optional token stays in shell memory and stdin, never in an argument list.
    if [[ -n "${3:-}" ]]; then
        printf '%s' "$3" | jq -cRs --arg state "$state" --arg stage "$step" --arg subject "$subject" \
            '{$state,$stage,$subject,invitation:.}'
    else
        jq -cn --arg state "$state" --arg stage "$step" --arg subject "$subject" '{$state,$stage,$subject}'
    fi
}

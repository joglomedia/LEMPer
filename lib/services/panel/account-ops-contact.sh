#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Contacts                                           |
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


# The locked account adapter scopes the installation and ledger context.
# shellcheck disable=SC2154

function lemper_panel_contacts_request() {
    local body
    body=$(head -c 2049 | jq -eRrs 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 4
    jq -e --stream -s '[.[] | select(length == 2)] | length == 6' <<< "$body" >/dev/null || return 4
    jq -cse '
        def id: test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def name: utf8bytelength <= 120 and (test("\\A | \\z|[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]") | not);
        def email: . == "" or (length <= 254 and (split("@") | length == 2 and
            (.[0] | length <= 64 and test("\\A[A-Za-z0-9!#$%&\u0027*+/=?^_`{|}~-]+(\\.[A-Za-z0-9!#$%&\u0027*+/=?^_`{|}~-]+)*\\z")) and
            (.[1] | test("\\A([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\z"))));
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["action","actor","display_name","email","revision","subject"]
            and all(.[]; type == "string") and (.actor | id) and (.subject | id))
        | select(if .action == "read" then .revision == "" and .display_name == "" and .email == ""
                 elif .action == "save" then (.revision | test("\\A[a-f0-9]{32}\\z")) and (.display_name | name) and (.email | email)
                 else false end)
    ' <<< "$body" || return 4
}

function lemper_panel_contacts_execute() {
    # Target verification shares this scoped state with account lifecycle operations.
    # shellcheck disable=SC2034
    local subject account operation=contact phase=""
    local birth current action revision next unchanged
    subject=$(jq -er .subject <<< "$request") || return 4
    account=$(jq -ce --arg subject "$subject" --arg installation "$installation" '
        .accounts[$subject] | select(.installation == $installation and .state == "active" and .pending == "")
    ' <<< "$ledger") || return 4
    lemper_panel_accounts_verify_target || return "$?"
    birth=$(jq -er .birth <<< "$account") || return 1
    current=$(jq -ce --arg birth "$birth" --arg subject "$subject" '
        ((.contacts // {}) | if has($birth) then .[$birth] else {revision:$birth,display_name:"",email:""} end)
        | {subject:$subject,revision,display_name,email}
        | select((.revision | type == "string" and test("\\A[a-f0-9]{32}\\z"))
            and (.display_name | type == "string") and (.email | type == "string"))
    ' <<< "$ledger") || return 1
    action=$(jq -er .action <<< "$request") || return 1
    if [[ "$action" == save ]]; then
        jq -es '.[0].revision == .[1].revision' <<< "$current"$'\n'"$request" >/dev/null || return 4
        unchanged=$(jq -cs '(.[0] | {display_name,email}) == (.[1] | {display_name,email})' \
            <<< "$current"$'\n'"$request") || return 1
        if [[ "$unchanged" == false ]]; then
            revision=$(openssl rand -hex 16) || return 1
            # Keep contact details in protected files and stdin, including during updates.
            next=$(jq -cse --arg birth "$birth" --arg revision "$revision" --argjson time "$EPOCHSECONDS" '
                .[1] as $input | .[0]
                | .contacts[$birth] = ($input | {display_name,email,$revision,updated_by:.actor,updated_at:$time})
            ' <<< "$ledger"$'\n'"$request") && lemper_panel_accounts_save "$next" || return 1
            current=$(jq -c --arg subject "$subject" --arg revision "$revision" \
                '{display_name,email,$subject,$revision}' <<< "$request") || return 1
        fi
    fi
    printf '%s\n' "$current"
}

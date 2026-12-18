#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Mailbox Authority                                          |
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

# Read a single immutable core generation while the caller holds the core lock.
# Only routing metadata, enabled addresses and non-secret IDs leave this reader.
function lemper_panel_mail_observation() (
    set -o pipefail
    local root="$1/etc/lemper-mail" bound generation file meta revision owners
    bound=$(cat -- "$2") || return 1
    if [[ ! -e "$root/managed" ]] || ! jq -e 'any(.resources[]; .kind == "mailbox")' <<< "$bound" >/dev/null; then
        printf '%s\n' '{"resources":[],"aliases":[],"revision":""}'
        return 0
    fi
    lemper_directory_trusted "$root/generations" && lemper_panel_publication_root_file "$root/managed" &&
        [[ -L "$root/current" && "$(stat -c %u -- "$root/current")" == 0 ]] || return 1
    generation=$(readlink -- "$root/current") || return 1
    [[ "${generation%/*}" == "$root/generations" && "${generation##*/}" =~ ^\.(stage|mail-v1)\.[a-zA-Z0-9]+$ ]] &&
        lemper_directory_trusted "$generation" || return 1
    if [[ "${generation##*/}" == .stage.* && ! -e "$generation/mailbox-ids" ]]; then
        printf '%s\n' '{"resources":[],"aliases":[],"revision":""}'
        return 0
    fi
    for file in accounts mailbox-ids aliases; do
        lemper_panel_publication_root_file "$generation/$file" &&
            [[ "$(stat -c %s -- "$generation/$file")" -le 16777216 ]] || return 1
    done
    lemper_panel_publication_private_file "$generation/accounts" && lemper_load_module services/mail/store &&
        lemper_mail_ids_valid "$generation/mailbox-ids" "$generation/accounts" &&
        owners=$(lemper_mail_owner_rows "$generation") || return 1
    meta=$(awk -F '\t' '
        FILENAME == ARGV[1] {ids[$1] = $2; next}
        NF != 3 || ($3 != "disabled" && $3 != "enabled") {exit 1}
        $3 == "enabled" {print $1 "\t" ids[$1]}
    ' "$generation/mailbox-ids" "$generation/accounts") || return 1
    revision=$(printf '%s' "$generation" | sha256sum) || return 1
    jq -ne --arg revision "${revision%% *}" --slurpfile bound <(printf '%s' "$bound") --rawfile active <(printf '%s' "$meta") \
        --rawfile aliases "$generation/aliases" --rawfile owners <(printf '%s' "$owners") '
        def rows: split("\n") | map(select(length > 0) | split("\t"));
        def addr: type == "string" and length <= 254 and test("\\A[a-z0-9][a-z0-9._+-]*@[a-z0-9.-]+\\z");
        ($active | rows | INDEX(.[]; .[0])) as $accounts
        | ($owners | rows | INDEX(.[]; .[0])) as $assigned
        | ($bound[0].identities | INDEX(.[]; .subject)) as $identities
        | ($aliases | rows) as $routes
        | if ($routes | all(.[]; length == 2 and (.[0] | addr) and (.[1] | addr))
                       and length == (unique_by(.[0]) | length)) then . else error("invalid mail routing") end
        | [$bound[0].resources[] | select(.kind == "mailbox" and $accounts[.key][1] == .incarnation)
            | $assigned[.key] as $assignment | $identities[.owner] as $identity
            | select($assignment == null or
                ($assignment[1] == $identity.login and $assignment[2] == ($identity.uid | tostring)))] as $resources
        | ($resources | INDEX(.[]; .key)) as $known
        | {resources:$resources, aliases:[$routes[] | select($known[.[1]]) | {address:.[0],target:.[1]}], revision:$revision}'
)

# Intersect the published snapshot with current account bindings, enrollment and live routing.
function lemper_panel_mail_catalog() (
    set -o pipefail
    local tree="$1" subject="$2" directory="$1/etc/lemper/panel" current="$1/run/lemper-panel-inventory/current/tenant"
    local snapshot="$current/$subject.json" dashboard="$current/$subject.dashboard.json" file identity login uid bound mail live
    for file in "$directory/enrollments.json" "$directory/current-bindings.json"; do
        lemper_directory_trusted "$directory" && lemper_panel_publication_private_file "$file" &&
            [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    for file in "$snapshot" "$dashboard"; do
        lemper_directory_trusted "$current" && lemper_panel_publication_root_file "$file" &&
            [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    bound=$(lemper_panel_publication_bindings "$directory/current-bindings.json") || return 3
    identity=$(jq -ce --arg subject "$subject" --slurpfile bound <(printf '%s' "$bound") '
        select(.subject == $subject and .version == 1) | {subject,login,uid} as $i
        | select(any($bound[0].identities[]; . == $i)) | $i' "$dashboard") || return 3
    login=$(jq -er .login <<< "$identity") && uid=$(jq -er .uid <<< "$identity") &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null || return 3
    mail=$(lemper_panel_mail_observation "$tree" <(printf '%s' "$bound")) || return 1
    live=$(jq --argjson identity "$identity" '. + {version:1, identities:[$identity]}' <<< "$mail") || return 1
    live=$(lemper_panel_inventory "$directory/enrollments.json" <(printf '%s' "$live") "$subject") || return 3
    jq -ne --arg subject "$subject" --slurpfile current <(printf '%s' "$live") --slurpfile published "$snapshot" \
        --arg revision "$(jq -r .revision <<< "$mail")" '
        ($published[0] | select(.version == 1 and .role == "hosting" and .subject == $subject)
            | INDEX(.grants[]; .id)) as $grants
        | $current[0] | select(.role == "hosting" and .subject == $subject)
        | {mailboxes:[.grants[] | select(.kind == "mailbox") | . as $g | $grants[.id] as $p
            | select($p.kind == "mailbox" and $p.name == .name and $p.generation == .generation
                and (.incarnation | type == "string") and .incarnation == $p.incarnation
                and (.actions | index("mailbox.read") != null) and ($p.actions | index("mailbox.read") != null))
            | ((.actions | index("mailbox.password.rotate") != null)
                and ($p.actions | index("mailbox.password.rotate") != null)) as $rotate
            | {id,address:.name,generation,aliases,can_rotate:$rotate,revision:(if $rotate then $revision else "" end)}]}' || return 3
)

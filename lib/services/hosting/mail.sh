#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Hosting Mail Limits                                           |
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


# Return the selected generation, including retained configuration, without
# following an unexpected selector or reading any other generation.
function lemper_hosting_mail_generation() {
    local root="$1" selected
    lemper_directory_trusted "$root/generations" || return 1
    if [[ ! -e "$root/current" && ! -L "$root/current" && ! -e "$root/managed" && ! -L "$root/managed" ]]; then return 0; fi
    [[ -L "$root/current" && "$(stat -c %u -- "$root/current")" == 0 ]] || return 1
    selected=$(readlink -- "$root/current") || return 1
    [[ "${selected%/*}" == "$root/generations" ]] && lemper_directory_trusted "$selected" && [[ -d "$selected" ]] || return 1
    local file facts mode
    for file in accounts aliases; do
        [[ -f "$selected/$file" && ! -L "$selected/$file" ]] || return 1
        facts=$(stat -c '%u:%h:%a' -- "$selected/$file") || return 1
        [[ "$facts" =~ ^0:1:[0-7]{3,4}$ ]] || return 1
        mode="${facts##*:}"
        (( (8#$mode & 0022) == 0 )) || return 1
        [[ "$file" != accounts || "$mode" == 600 ]] || return 1
    done
    printf '%s\n' "$selected"
}

function lemper_hosting_mail_counts() {
    local generation="$1" user="$2" uid="$3" owners="$4"
    LC_ALL=C awk -F '\t' -v login="$user" -v uid="$uid" '
        FILENAME == "-" {
            if ($2 == login) {
                if ($3 != uid) exit 1
                owned[$1] = 1
            }
            next
        }
        NF != 2 || seen[$1]++ {exit 1}
        $2 in owned {aliases++}
        END {print length(owned), aliases+0}
    ' - "$generation/aliases" <<< "$owners"
}

function lemper_hosting_mail_usage() {
    local user="$1" uid="$2" root="${LEMPER_HOSTING_TREE:-}/etc/lemper-mail" generation owners
    is_valid_username "$user" && [[ "$user" != root && "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    if [[ -z "${LEMPER_HOSTING_TREE:-}" ]]; then root="${LEMPER_MAIL_ROOT:-$root}"; fi
    generation=$(lemper_hosting_mail_generation "$root") || return 1
    if [[ -z "$generation" ]]; then printf '0 0\n'; return 0; fi
    lemper_load_module services/mail/store && owners=$(lemper_mail_owner_rows "$generation") || return 1
    lemper_hosting_mail_counts "$generation" "$user" "$uid" "$owners"
}

# The core operation lock covers this check and publication of the new
# immutable generation. No independently committed reservation is needed.
function lemper_hosting_mail_admit() {
    local mail_root="$1" kind="$2" action="$3" address="$4" target="$5" user="$6" uid="$7"
    local generation owners old current root assignment row max_mailboxes max_aliases mailboxes aliases
    local add_mailboxes=0 add_aliases=0
    local LEMPER_HOSTING_STATE=()
    generation=$(lemper_hosting_mail_generation "$mail_root") && [[ -n "$generation" ]] &&
        owners=$(lemper_mail_owner_rows "$generation") || return 1
    if [[ "$kind" == account ]]; then
        current=$(awk -F '\t' -v key="$address" '$1 == key {print $2, $3}' <<< "$owners") || return 1
        if [[ -n "$current" ]]; then
            [[ "$current" == "$user $uid" ]] || { error "Mailbox already has a hosting owner."; return 4; }
            return 0
        fi
        add_mailboxes=1
        if [[ "$action" == assign ]]; then
            add_aliases=$(awk -F '\t' -v key="$address" '$2 == key {n++} END {print n+0}' "$generation/aliases") || return 1
        fi
    else
        current=$(awk -F '\t' -v key="$target" '$1 == key {print $2, $3}' <<< "$owners") || return 1
        [[ -n "$current" ]] || return 0
        read -r user uid <<< "$current"
        [[ "$uid" == "$(id -u -- "$user")" ]] || { error "Hosting mailbox owner identity changed."; return 4; }
        if [[ "$action" == edit ]]; then
            old=$(awk -F '\t' -v key="$address" '$1 == key {print $2}' "$generation/aliases") || return 1
            old=$(awk -F '\t' -v key="$old" '$1 == key {print $2, $3}' <<< "$owners") || return 1
            [[ "$old" != "$current" ]] || return 0
        fi
        add_aliases=1
    fi
    root=$(lemper_hosting_root) || return 1
    assignment="$root/assignments/$user.conf"
    lemper_directory_trusted "$root/assignments" && lemper_directory_trusted "$root/plans" || return 1
    [[ -e "$assignment" || -L "$assignment" ]] || return 0
    lemper_load_module services/hosting/sites &&
        lemper_hosting_site_file "$assignment" && lemper_hosting_state_read "$user" &&
        [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] &&
        lemper_hosting_site_file "$root/plans/${LEMPER_HOSTING_STATE[1]}.conf" &&
        row=$(lemper_hosting_plan_read "${LEMPER_HOSTING_STATE[1]}" resources) || return 1
    read -r _ _ _ _ _ _ _ _ max_mailboxes max_aliases _ <<< "$row" || return 1
    (( (add_mailboxes && max_mailboxes) || (add_aliases && max_aliases) )) || return 0
    row=$(lemper_hosting_mail_counts "$generation" "$user" "$uid" "$owners") &&
        read -r mailboxes aliases <<< "$row" || return 1
    if (( add_mailboxes && max_mailboxes && mailboxes + add_mailboxes > max_mailboxes )); then
        error "Managed mailbox limit reached for $user."
        return 4
    fi
    if (( add_aliases && max_aliases && aliases + add_aliases > max_aliases )); then
        error "Managed mail alias limit reached for $user."
        return 4
    fi
}

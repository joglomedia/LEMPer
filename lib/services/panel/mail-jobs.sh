#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Mailbox Passwords                                          |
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

# Reject duplicate JSON members before jq normalizes the object.
function lemper_panel_mail_request() (
    set -o pipefail
    local verb="$1" raw
    raw=$(head -c 8193 | iconv -f UTF-8 -t UTF-8 | jq -Rers 'select(utf8bytelength <= 8192 and index("\u0000") == null)') || return 3
    printf '%s' "$raw" | jq --stream -ne --arg verb "$verb" '
        [inputs | select(length == 2)] | length == (if $verb == "catalog" then 1 else 6 end)' >/dev/null || return 3
    printf '%s' "$raw" | jq -ces --arg verb "$verb" '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        select(length == 1) | .[0] | select(type == "object" and (.subject | id))
        | select(if $verb == "catalog" then keys == ["subject"]
                 else keys == ["generation","mailbox","password","request_id","revision","subject"]
                    and (.mailbox | id) and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                    and (.request_id | test("\\A[0-9a-f]{32}\\z")) and (.revision | test("\\A[0-9a-f]{64}\\z"))
                    and (.password | type == "string" and utf8bytelength >= 12 and utf8bytelength <= 511
                         and (explode | all(.[]; . != 0 and . != 10 and . != 13))) end)' || return 3
)

# All non-credential maps keep their exact contents. The selector publishes the
# account table and Dovecot passdb together; no change to Postfix routing is needed.
function lemper_panel_mail_prepare() (
    local root="$1" previous="$2" mailbox_address="$3" stage file hash sep unsafe
    unsafe=$(find "$previous" -mindepth 1 \( ! -type f -o ! -uid 0 -o -links +1 -o -perm /022 \) -print -quit) || return 1
    [[ -z "$unsafe" && "$(stat -c %a -- "$previous/passwd")" == 640 ]] || return 1
    stage=$(mktemp -d "$root/generations/.mail-v1.XXXXXXXX") || return 1
    trap 'rm -rf --one-file-system -- "$stage"' EXIT
    cp -a --reflink=auto -- "$previous/." "$stage/" || return 1
    hash=$(lemper_mail_encode_password "$4") || return 1
    for file in accounts passwd; do
        if [[ "$file" == accounts ]]; then sep=$'\t'; else sep=:; fi
        lemper_panel_publication_root_file "$stage/$file" || return 1
        if ! printf '%s\n' "$hash" | awk -v FS="$sep" -v OFS="$sep" -v address="$mailbox_address" '
            FILENAME == "-" {hash=$0; next}
            $1 == address {if (NF != (FS == ":" ? 2 : 3) || (FS != ":" && $3 != "enabled")) exit 1; $2=hash; count++}
            {print}
            END {if (count != 1) exit 1}
        ' - "$previous/$file" >"$stage/$file"; then return 1; fi
    done
    sync -f -- "$stage" || return 1
    trap - EXIT
    printf '%s\n' "$stage"
)

function lemper_panel_mail_note() (
    local file="$1" state="$2" scratch
    scratch=$(mktemp "${file%/*}/.receipt.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson review "$review" --arg address "$address" --arg old "$old" --arg candidate "$candidate" \
        --arg state "$state" '{review:$review,address:$address,previous:$old,candidate:$candidate,state:$state}' >"$scratch" &&
        sync -- "$scratch" && mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_mail_finish() {
    local address="$1" rc=0
    # A fresh auth process rereads passwd-file even for same-second rotations.
    systemctl reload dovecot && doveadm auth cache flush "$address" >/dev/null || return 1
    doveadm kick "$address" >/dev/null || rc=$?
    [[ "$rc" == 0 || "$rc" == 68 ]]
}

function lemper_panel_mail_rotate() {
    local row review mailbox current_revision address receipt candidate old selected saved state
    review=$(printf '%s' "$request" | jq -c 'del(.password)') || return 3
    mailbox=$(jq -er .mailbox <<< "$review") || return 3
    row=$(jq -ce --argjson review "$review" '.mailboxes[] | select(.id == $review.mailbox
        and .generation == $review.generation and .can_rotate == true)' <<< "$catalog") || return 3
    address=$(jq -er .address <<< "$row") && current_revision=$(jq -er .revision <<< "$row") || return 3
    local mail_root="$tree/etc/lemper-mail" directory="$state_dir/$installation"
    lemper_directory_trusted "$directory" && install -d -m 0700 -- "$directory" || return 1
    receipt="$directory/$mailbox.json"
    selected=$(readlink -- "$mail_root/current") || return 3
    state=""
    if [[ -e "$receipt" || -L "$receipt" ]]; then
        lemper_panel_publication_private_file "$receipt" || return 1
        saved=$(jq -ces 'select(length == 1) | .[0] | select(type == "object" and
            (.state == "applied" or .state == "prepared") and (.review.request_id | type == "string"))' "$receipt") || return 1
        if jq -e --argjson review "$review" '.review.subject == $review.subject and .review.request_id == $review.request_id' \
            <<< "$saved" >/dev/null; then
            jq -e --argjson review "$review" --arg address "$address" '.review == $review and .address == $address' \
                <<< "$saved" >/dev/null || return 4
            old=$(jq -er .previous <<< "$saved") && candidate=$(jq -er .candidate <<< "$saved") &&
                state=$(jq -er .state <<< "$saved") || return 1
            [[ "${candidate%/*}" == "$mail_root/generations" && "${candidate##*/}" =~ ^\.mail-v1\.[a-zA-Z0-9]+$ ]] || return 1
        fi
    fi
    if [[ -z "$state" ]]; then
        jq -e --arg revision "$current_revision" '.revision == $revision' <<< "$review" >/dev/null || return 4
        old="$selected"
        local password
        password=$(printf '%s' "$request" | jq -er .password) || return 3
        candidate=$(lemper_panel_mail_prepare "$mail_root" "$old" "$address" "$password") || return 1
        unset password
        lemper_panel_mail_note "$receipt" prepared || return 1
        state=prepared
    fi
    if [[ "$state" == prepared ]]; then
        if [[ "$selected" == "$old" ]]; then
            jq -e --arg revision "$current_revision" '.revision == $revision' <<< "$review" >/dev/null || return 4
            lemper_directory_trusted "$candidate" && [[ -d "$candidate" ]] &&
                lemper_mail_select "$mail_root" "$candidate" && sync -- "$mail_root" || return 1
        elif [[ "$selected" != "$candidate" ]]; then
            return 4
        fi
        lemper_panel_mail_finish "$address" && lemper_panel_mail_note "$receipt" applied || return 1
    elif [[ "$state" != applied || "$selected" != "$candidate" ]]; then
        return 4
    fi
    jq -c '{mailbox,generation,request_id,state:"applied"}' <<< "$review"
}

function lemper_panel_mail_job() (
    local tree="$1" lock="$2" verb="$3" subject request catalog fd inventory_fd
    local store="$1/run/lemper-panel-inventory" state_dir="$1/var/lib/lemper-panel-mail"
    local installation="${LEMPER_PANEL_MAIL_INSTALLATION:-}" fence="$1/var/lib/lemper-panel-installation"
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true && "$verb" =~ ^(catalog|rotate)$ ]] || return 3
    set -o pipefail
    umask 077
    request=$(lemper_panel_mail_request "$verb") || return "$?"
    subject=$(printf '%s' "$request" | jq -er .subject) || return 3
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || return "$?"
    lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {inventory_fd}<"$store" || return 3
    flock -n -E 5 "$inventory_fd" || return "$?"
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_publication_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        cmp -s -- "$fence" <(printf '%s\n' "$installation") && lemper_panel_publication_installed "$tree" || return 3
    catalog=$(lemper_panel_mail_catalog "$tree" "$subject") || return "$?"
    if [[ "$verb" == catalog ]]; then printf '%s\n' "$catalog"; return; fi
    lemper_directory_trusted "$state_dir" && [[ "$(stat -c '%u:%g:%a' -- "$state_dir")" == 0:0:700 ]] || return 1
    lemper_panel_mail_rotate
)

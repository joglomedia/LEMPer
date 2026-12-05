#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Linux Accounts and Plans                                   |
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

# Called as root by the account adapter while it holds the core operation lock.
function lemper_panel_host_tree() { printf '\n'; }

function lemper_panel_host_ready() {
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]]
}

function lemper_panel_host_exists() { [[ -e "$1" || -L "$1" ]]; }

function lemper_panel_host_state() {
    local directory="$1/var/lib/lemper-panel-accounts/host" parent
    parent="${directory%/*}"
    lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "$parent")" == 0:0:700 ]] || return 1
    if ! lemper_panel_host_exists "$directory"; then
        lemper_exec mkdir -m 0700 -- "$directory" && lemper_exec sync -- "$parent" || return 1
    fi
    lemper_panel_host_state_read "$1" || return 1
}

function lemper_panel_host_state_read() {
    local directory="$1/var/lib/lemper-panel-accounts/host"
    lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "${directory%/*}")" == 0:0:700 &&
        "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 4
    printf '%s\n' "$directory"
}

function lemper_panel_host_file() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%g:%a:%h' -- "$1")" == "0:0:$2:1" ]]
}

# Publish only into a protected directory, without replacing an existing file.
function lemper_panel_host_install() (
    local file="$1" mode="$2" payload="$3" temp
    if ! lemper_panel_host_exists "$file"; then
        temp=$(lemper_exec mktemp "${file%/*}/.panel-account.XXXXXXXX") || return 1
        trap 'lemper_exec rm -f -- "$temp"' EXIT
        printf '%s\n' "$payload" > "$temp" && lemper_exec chmod "$mode" -- "$temp" &&
            lemper_exec sync -- "$temp" && lemper_exec mv -nT -- "$temp" "$file" || return 1
    fi
    lemper_panel_host_file "$file" "$mode" && cmp -s -- "$file" <(printf '%s\n' "$payload") || return 4
    lemper_exec sync -- "${file%/*}"
)

function lemper_panel_host_login() {
    is_valid_username "${1:-}" && [[ "$1" != root && "$1" != nobody && "$1" != lp-* ]]
}

function lemper_panel_host_profile_value() (
    local profile="$1/etc/lemper/lemper.conf" key="$1/etc/lemper/.config_key" field="$2" default="$3" value
    local encoding=()
    set +x
    set -o pipefail
    lemper_directory_trusted "${profile%/*}" || return 1
    if ! lemper_panel_host_exists "$profile"; then printf '%s\n' "$default"; return 0; fi
    lemper_panel_host_file "$profile" 600 || return 1
    if core_is_config_encrypted "$profile"; then
        lemper_panel_host_file "$key" 600 || return 1
        if [[ "$(head -c 8 -- "$profile")" == U2FsdGVk ]]; then encoding=(-a); fi
        value=$(openssl enc -aes-256-cbc -d "${encoding[@]}" -md sha256 -pbkdf2 -pass "file:$key" -in "$profile" |
            lemper_panel_host_read_profile /dev/stdin "$field" "$default") ||
            value=$(openssl enc -aes-256-cbc -d "${encoding[@]}" -md sha256 -pass "file:$key" -in "$profile" |
                lemper_panel_host_read_profile /dev/stdin "$field" "$default") || return 1
        printf '%s\n' "$value"
    else
        lemper_panel_host_read_profile "$profile" "$field" "$default"
    fi
)

function lemper_panel_host_read_profile() {
    safe_parse_dotenv "$1" | LEMPER_PANEL_PROFILE_DEFAULT="$3" awk -F '\t' -v field="$2" '
        BEGIN { value=ENVIRON["LEMPER_PANEL_PROFILE_DEFAULT"] }
        $1 == field { value=substr($0,index($0,"\t")+1) }
        END { print value }
    '
}

function lemper_panel_host_profile_mount() {
    local value
    value=$(lemper_panel_host_profile_value "$1" HOSTING_QUOTA_MOUNT /home) &&
        validate_config_value HOSTING_QUOTA_MOUNT "$value" strict || return 1
    printf '%s\n' "$value"
}

function lemper_panel_host_mount() {
    local tree="$1" mount expected
    lemper_directory_trusted "$tree/home" && [[ -d "$tree/home" ]] || return 1
    expected=$(lemper_panel_host_profile_mount "$tree") || return 1
    mount=$(findmnt -rn -T "$tree/home" -o TARGET) || return 1
    [[ "$mount" == "$tree$expected" ]] || return 1
    lemper_quota_mount "$mount" >/dev/null || return 1
    printf '%s\n' "$mount"
}

function lemper_panel_host_plan_limits() {
    local plan="$1" directory="$LEMPER_HOSTING_ROOT/plans" file
    lemper_hosting_name "$plan" || return 4
    file="$directory/$plan.conf"
    lemper_directory_trusted "$directory" && lemper_panel_host_file "$file" 600 || return 4
    lemper_hosting_plan_read "$plan" "${2:-available}" || return 4
}

function lemper_panel_account_plans() {
    local tree file plan row
    local limits=() entries=()
    lemper_panel_host_ready || return 1
    tree=$(lemper_panel_host_tree) || return 1
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting"
    if ! lemper_panel_host_mount "$tree" >/dev/null 2>&1; then printf '[]\n'; return 0; fi
    lemper_directory_trusted "$LEMPER_HOSTING_ROOT/plans" || return 1
    for file in "$LEMPER_HOSTING_ROOT"/plans/*.conf; do
        lemper_panel_host_exists "$file" || continue
        plan="${file##*/}"
        plan="${plan%.conf}"
        row=$(lemper_panel_host_plan_limits "$plan" 2>/dev/null) || continue
        read -r -a limits <<< "$row"
        entries+=("$(printf '{"name":"%s","disk_hard_kib":%s,"inode_hard":%s}' "$plan" "${limits[1]}" "${limits[3]}")")
    done
    local IFS=,
    printf '[%s]\n' "${entries[*]}"
}

# A request-specific private group makes an interrupted groupadd distinguishable
# from an independently created Unix group. The full request also binds passwd.
function lemper_panel_host_group() { printf 'lp-%s\n' "${1:0:29}"; }

function lemper_panel_host_uid() {
    local state="$1" mount="$2" accounts groups journal entry uid report
    local -A reserved=()
    accounts=$(getent passwd) && groups=$(getent group) || return 1
    while IFS=: read -r _ _ uid _; do
        if [[ "$uid" =~ ^[0-9]+$ ]]; then reserved[$uid]=1; fi
    done <<< "$accounts"$'\n'"$groups"
    for journal in "$state"/user-*; do
        lemper_panel_host_exists "$journal" || continue
        entry=$(lemper_panel_host_user_record "$journal") || return 1
        reserved[${entry##* }]=1
    done
    for ((uid=1000; uid<60000; uid++)); do
        [[ -z "${reserved[$uid]:-}" ]] || continue
        report=$(lemper_quota_read "$uid" "$mount") || return 1
        [[ "$report" == '0 0 0 0 0 0' ]] || continue
        printf '%s\n' "$uid"
        return 0
    done
    return 1
}

function lemper_panel_host_user_record() {
    local row
    lemper_panel_host_file "$1" 600 && row=$(cat -- "$1") || return 4
    [[ "$row" =~ ^1\ [a-f0-9]{32}\ [1-5][0-9]{3,4}$ && "${row##* }" -ge 1000 ]] || return 4
    printf '%s\n' "$row"
}

function lemper_panel_host_absent() {
    local output status=0
    output=$(getent "$@") || status=$?
    [[ "$status" == 2 && -z "$output" ]]
}

function lemper_panel_host_group_matches() {
    local name="$1" gid="$2" entry="$1:x:$2:"
    [[ "$(getent -s files group "$name")" == "$entry" &&
        "$(getent group "$name")" == "$entry" && "$(getent group "$gid")" == "$entry" ]]
}

function lemper_panel_host_sudo_free() {
    local login="$1" output
    if ! command -v sudo >/dev/null; then return 0; fi
    # sudo reports a negative policy result in plain English, sometimes with
    # success status. Errors and warnings make the policy unverifiable.
    output=$(LC_ALL=C sudo -n -l -U "$login" 2>&1) || [[ $? == 1 ]] || return 1
    [[ "$output" =~ ^User\ "$login"\ is\ not\ allowed\ to\ run\ sudo\ on\ [a-zA-Z0-9_.-]+\.$ ]] || return 4
}

function lemper_panel_host_identity() {
    local login="$1" uid="$2" request="$3" group entry accounts locked status
    group=$(lemper_panel_host_group "$request") || return 1
    entry="$login:x:$uid:$uid:lemper-panel-account-$request:/home/$login:/usr/sbin/nologin"
    [[ "$(getent -s files passwd "$login")" == "$entry" &&
        "$(getent passwd "$login")" == "$entry" && "$(getent passwd "$uid")" == "$entry" ]] || return 4
    lemper_panel_host_group_matches "$group" "$uid" && [[ "$(id -G "$login")" == "$uid" ]] || return 4
    accounts=$(getent passwd) || return 1
    awk -F: -v uid="$uid" -v login="$login" '
        $3 == uid || $4 == uid { count++; if ($1 != login || $3 != uid || $4 != uid) wrong = 1 }
        END { exit !(count == 1 && !wrong) }
    ' <<< "$accounts" || return 4
    locked=$(LC_ALL=C passwd -S -- "$login") || return 1
    read -r _ status _ <<< "$locked"
    [[ "$status" == L ]] || return 4
    lemper_panel_host_sudo_free "$login"
}

function lemper_panel_host_homedir() {
    local home="$1" directory
    for directory in "$home" "$home/webapps"; do
        lemper_directory_trusted "$directory" || return 4
        if ! lemper_panel_host_exists "$directory"; then
            lemper_exec mkdir -m 0711 -- "$directory" && lemper_exec sync -- "${directory%/*}" || return 1
        fi
        [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:711 ]] || return 4
    done
}

function lemper_panel_account_user() {
    local login="${1:-}" plan="${2:-}" request="${3:-}" tree state journal row uid home group mount marker defaults
    [[ $# == 3 && "$request" =~ ^[a-f0-9]{32}$ ]] && lemper_panel_host_login "$login" || return 4
    lemper_panel_host_ready || return 1
    tree=$(lemper_panel_host_tree) || return 1
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting"
    home="$tree/home/$login"
    marker="$tree/etc/lemper/accounts/$login.conf"
    group=$(lemper_panel_host_group "$request") || return 1
    lemper_panel_host_plan_limits "$plan" >/dev/null || return $?
    mount=$(lemper_panel_host_mount "$tree") || return 1
    lemper_directory_trusted "${marker%/*}" || return 4
    state=$(lemper_panel_host_state "$tree") || return 1
    journal="$state/user-$login"
    if ! lemper_panel_host_exists "$journal"; then
        lemper_panel_host_absent passwd "$login" && lemper_panel_host_absent group "$login" &&
            lemper_panel_host_absent group "$group" || return 4
        if lemper_panel_host_exists "$home" || lemper_panel_host_exists "$marker"; then return 4; fi
        uid=$(lemper_panel_host_uid "$state" "$mount") || return 1
        lemper_panel_host_install "$journal" 600 "1 $request $uid" || return $?
    fi
    row=$(lemper_panel_host_user_record "$journal") || return $?
    [[ "$row" == "1 $request "* ]] || return 4
    uid="${row##* }"
    if lemper_panel_host_absent passwd "$login"; then
        # Losing an established incarnation must never recreate it over data.
        if lemper_panel_host_exists "$marker" || lemper_panel_host_exists "$home"; then return 4; fi
        lemper_panel_host_absent passwd "$uid" || return 4
        defaults=$(useradd -D) || return 1
        [[ $'\n'"$defaults"$'\n' == *$'\nCREATE_MAIL_SPOOL=no\n'* ]] || return 1
        if lemper_panel_host_absent group "$group"; then
            lemper_panel_host_absent group "$uid" || return 4
            lemper_exec groupadd -g "$uid" -- "$group" >/dev/null || return 1
            lemper_exec sync -- "$tree/etc" || return 1
        fi
        lemper_panel_host_group_matches "$group" "$uid" || return 4
        lemper_exec useradd -M -N -l -g "$uid" -u "$uid" -d "/home/$login" -s /usr/sbin/nologin \
            -c "lemper-panel-account-$request" -- "$login" >/dev/null || return 1
        lemper_exec sync -- "$tree/etc" || return 1
    fi
    lemper_panel_host_identity "$login" "$uid" "$request" || return $?
    lemper_panel_host_homedir "$home" || return $?
    [[ "$(findmnt -rn -T "$home" -o TARGET)" == "$mount" ]] || return 4
    if ! lemper_panel_host_exists "${marker%/*}"; then
        lemper_exec mkdir -m 0700 -- "${marker%/*}" && lemper_exec sync -- "$tree/etc/lemper" || return 1
    fi
    lemper_panel_host_install "$marker" 600 "USERNAME=$login"$'\n'"PANEL_REQUEST_ID=$request" || return $?
    printf '%s\n' "$uid"
}

function lemper_panel_host_managed() {
    local tree="$1" login="$2" uid="$3" state row request marker="$1/etc/lemper/accounts/$2.conf"
    state=$(lemper_panel_host_state_read "$tree") || return $?
    row=$(lemper_panel_host_user_record "$state/user-$login") || return $?
    [[ "${row##* }" == "$uid" ]] || return 4
    request="${row#1 }"
    request="${request% *}"
    lemper_directory_trusted "${marker%/*}" && lemper_panel_host_file "$marker" 600 &&
        cmp -s -- "$marker" <(printf 'USERNAME=%s\nPANEL_REQUEST_ID=%s\n' "$login" "$request") || return 4
    lemper_panel_host_identity "$login" "$uid" "$request" || return $?
    printf '%s\n' "$request"
}

function lemper_panel_account_verify_user() {
    local login="${1:-}" uid="${2:-}" expected="${3:-}" tree request
    [[ $# == 3 && "$uid" =~ ^[1-5][0-9]{3,4}$ && "$uid" -ge 1000 && "$expected" =~ ^[a-f0-9]{32}$ ]] &&
        lemper_panel_host_login "$login" || return 4
    lemper_panel_host_ready || return 1
    tree=$(lemper_panel_host_tree) || return 1
    request=$(lemper_panel_host_managed "$tree" "$login" "$uid") || return $?
    [[ "$request" == "$expected" ]] || return 4
}

function lemper_panel_host_save_quota() {
    local file="$1" row="$2"
    lemper_hosting_write "$file" "$row" && lemper_exec sync -- "$file" "${file%/*}" "$LEMPER_HOSTING_ROOT"
}

# Preserve the active plan record (including its name) across a quota update.
# The core pending format stores the previous limits but omits the plan name.
function lemper_panel_host_restore_quota() {
    local file="$1" uid="$2" previous="$3" pending="$4"
    local record=()
    read -r -a record <<< "$pending"
    lemper_quota_set "$uid" "$HOSTING_QUOTA_MOUNT" "${record[@]:9:4}" >/dev/null || return 1
    if [[ "$previous" == none ]]; then
        lemper_exec rm -- "$file" && lemper_exec sync -- "${file%/*}"
    else
        lemper_panel_host_save_quota "$file" "$previous"
    fi
}

function lemper_panel_account_plan() {
    local login="${1:-}" uid="${2:-}" plan="${3:-}" tree row report uuid file prior original pending backup
    local previous=none limits=() quota=() LEMPER_HOSTING_STATE=() transaction=()
    [[ $# == 3 && "$uid" =~ ^[1-5][0-9]{3,4}$ && "$uid" -ge 1000 ]] && lemper_panel_host_login "$login" || return 4
    lemper_panel_host_ready || return 1
    tree=$(lemper_panel_host_tree) || return 1
    # shellcheck disable=SC2034 # Read by the core hosting identity helper.
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting" LEMPER_HOSTING_ACCOUNT_ROOT="$tree/etc/lemper/accounts"
    # shellcheck disable=SC2034 # Read by the shared site capacity driver.
    local LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" LEMPER_NGINX_DIR="$tree/etc/nginx"
    # shellcheck disable=SC2034 # Read by the shared application capacity driver.
    local LEMPER_HOSTING_TREE="$tree" LEMPER_HOSTING_DB_PANEL=true
    local HOSTING_QUOTA_MOUNT
    lemper_panel_host_managed "$tree" "$login" "$uid" >/dev/null || return $?
    row=$(lemper_panel_host_plan_limits "$plan") || return $?
    read -r -a limits <<< "$row"
    HOSTING_QUOTA_MOUNT=$(lemper_panel_host_mount "$tree") || return 1
    [[ "$(lemper_hosting_user "$login" "$HOSTING_QUOTA_MOUNT")" == "$uid" ]] || return 4
    uuid=$(lemper_quota_mount "$HOSTING_QUOTA_MOUNT") || return 1
    report=$(lemper_quota_read "$uid" "$HOSTING_QUOTA_MOUNT") || return 1
    read -r -a quota <<< "$report"
    [[ ${#quota[@]} == 6 ]] || return 1
    local value
    for value in "${quota[@]}"; do lemper_hosting_number "$value" || return 4; done
    file="$LEMPER_HOSTING_ROOT/assignments/$login.conf"
    backup=$(lemper_panel_host_state_read "$tree") || return $?
    backup="$backup/quota-$login"
    lemper_directory_trusted "${file%/*}" || return 4
    prior="${quota[*]:2:4}"
    original="$prior"
    if lemper_panel_host_exists "$file"; then
        lemper_panel_host_file "$file" 600 && lemper_hosting_state_read "$login" || return 4
        [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[3]}" == "$HOSTING_QUOTA_MOUNT" &&
            "${LEMPER_HOSTING_STATE[4]}" == "$uuid" ]] || return 4
        if [[ "${LEMPER_HOSTING_STATE[17]}" == pending ]]; then
            # Match the write-ahead record and live limits before resuming.
            [[ "${LEMPER_HOSTING_STATE[1]}" == "$plan" &&
                "${LEMPER_HOSTING_STATE[*]:13:4}" == "${limits[*]}" ]] || return 4
            [[ "$prior" == "${limits[*]}" || "$prior" == "${LEMPER_HOSTING_STATE[*]:9:4}" ]] || return 4
            pending="${LEMPER_HOSTING_STATE[*]}"
            lemper_panel_host_file "$backup" 600 && mapfile -t transaction < "$backup" || return 4
            [[ ${#transaction[@]} == 2 && "${transaction[0]}" == "$pending" ]] || return 4
            previous="${transaction[1]}"
        elif [[ "$prior" != "${LEMPER_HOSTING_STATE[*]:13:4}" ]]; then
            return 4
        elif [[ "${LEMPER_HOSTING_STATE[1]}" == "$plan" && "$prior" == "${limits[*]}" ]]; then
            lemper_panel_publication_quota "$tree" "$login" "$uid" >/dev/null || return 1
            return 0
        else
            previous="${LEMPER_HOSTING_STATE[*]}"
        fi
        original="${LEMPER_HOSTING_STATE[*]:5:4}"
    fi
    if [[ -z "${pending:-}" ]]; then
        lemper_hosting_plan_sites_fit "$login" "$uid" "$plan" || return "$?"
        lemper_hosting_plan_apps_fit "$login" "$uid" "$plan" || return "$?"
        lemper_hosting_plan_databases_fit "$login" "$uid" "$plan" || return "$?"
        lemper_hosting_plan_mail_fit "$login" "$uid" "$plan" || return "$?"
        ((quota[0] <= limits[1] && quota[1] <= limits[3])) || return 4
        pending="1 $plan $uid $HOSTING_QUOTA_MOUNT $uuid $original $prior ${limits[*]} pending"
        if lemper_panel_host_exists "$backup"; then lemper_panel_host_file "$backup" 600 || return 4; fi
        lemper_panel_host_save_quota "$backup" "$pending"$'\n'"$previous" &&
            lemper_panel_host_save_quota "$file" "$pending" || return 1
    elif ((quota[0] > limits[1] || quota[1] > limits[3])); then
        lemper_panel_host_restore_quota "$file" "$uid" "$previous" "$pending" || return 1
        return 4
    fi
    if [[ "$prior" != "${limits[*]}" ]]; then
        lemper_quota_set "$uid" "$HOSTING_QUOTA_MOUNT" "${limits[@]}" >/dev/null || return 1
    fi
    report=$(lemper_quota_read "$uid" "$HOSTING_QUOTA_MOUNT") || return 1
    read -r -a quota <<< "$report"
    [[ "${quota[*]:2:4}" == "${limits[*]}" ]] || return 4
    lemper_hosting_number "${quota[0]}" && lemper_hosting_number "${quota[1]}" || return 1
    if ((quota[0] > limits[1] || quota[1] > limits[3])); then
        lemper_panel_host_restore_quota "$file" "$uid" "$previous" "$pending" || return 1
        return 4
    fi
    lemper_panel_host_save_quota "$file" "${pending%pending}active" || return 1
    lemper_panel_publication_quota "$tree" "$login" "$uid" >/dev/null || return 1
    lemper_exec rm -- "$backup" && lemper_exec sync -- "${backup%/*}"
}

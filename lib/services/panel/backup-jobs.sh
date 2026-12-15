#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Site Backup Restore Jobs                                   |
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

# Reject duplicate members and non-decimal numbers before jq normalizes the
# request. The browser never supplies a snapshot, root or staging path.
function lemper_panel_backup_request() (
    set -o pipefail
    local raw
    raw=$(timeout -k 1s 2s head -c 4097 | jq -Rers 'select(utf8bytelength <= 4096 and index("\u0000") == null)') || return 3
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\[\\]\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null || return 3
    jq --stream -es '[.[] | select(length == 2)] | length == 5' <<< "$raw" >/dev/null || return 3
    jq -cesS '
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["generation","request_id","site","snapshot","subject"]
            and (.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
            and (.site | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
            and (.request_id | digest)
            and (.snapshot | snapshot)
            and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647))
    ' <<< "$raw" || return 3
)

function lemper_panel_backup_authority() {
    local tree="$1" subject="$2" claims
    claims=$(lemper_panel_apps_authorized "$tree" "$subject") || return "$?"
    lemper_hosting_root >/dev/null || return 1
    jq -e '(.login | type == "string") and (.uid | type == "number" and . > 0) and
        (.resources | type == "array")' <<< "$claims" >/dev/null || return 1
    printf '%s\n' "$claims"
}

# Refuse a staging restore that cannot fit in the account's live hard quota.
function lemper_panel_backup_quota_fit() {
    local owner="$1" uid="$2" bytes="$3" inodes="$4" mount report
    local -a values=()
    lemper_hosting_state_read "$owner" || return 1
    [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] || return 1
    mount="${LEMPER_HOSTING_STATE[3]}"
    report=$(lemper_quota_read "$uid" "$mount") || return 1
    read -r -a values <<< "$report"
    [[ ${#values[@]} == 6 && "$bytes" =~ ^(0|[1-9][0-9]{0,15})$ && "$inodes" =~ ^(0|[1-9][0-9]{0,15})$ ]] || return 1
    (( bytes <= 9007199254740991 )) || return 1
    local needed_blocks=$(( (bytes + 1023) / 1024 + inodes * 4 + 64 ))
    local needed_inodes=$(( inodes + 1 ))
    (( values[3] == 0 || values[0] + needed_blocks <= values[3] )) || return 6
    (( values[5] == 0 || values[1] + needed_inodes <= values[5] )) || return 6
    return 0
}

function lemper_panel_backup_note() (
    local file="$1" request="$2" snapshot="$3" backed_up_at="$4" verified_at="$5" state="$6" staging="$7" files="$8" bytes="$9" scratch
    [[ -d "${file%/*}" && ! -L "${file%/*}" && ! -L "$file" ]] || return 1
    scratch=$(mktemp "${file%/*}/.restore.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson request "$request" --arg snapshot "$snapshot" --argjson backed_up_at "$backed_up_at" \
        --argjson verified_at "$verified_at" --arg state "$state" --arg staging "$staging" \
        --argjson files "$files" --argjson bytes "$bytes" '
        {request:$request, snapshot:$snapshot, backed_up_at:$backed_up_at, verified_at:$verified_at,
         state:$state, staging:$staging, files:$files, bytes:$bytes}
    ' > "$scratch" && chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_backup_receipt() {
    local file="$1" request="$2" saved
    [[ -e "$file" || -L "$file" ]] || return 2
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
        [[ "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    saved=$(jq -ces '
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def timestamp: type == "number" and . > 0 and floor == . and . <= now;
        def count: type == "number" and . >= 0 and floor == . and . <= 9007199254740991;
        select(length == 1) | .[0]
        | select(type == "object"
            and keys == ["backed_up_at","bytes","files","request","snapshot","staging","state","verified_at"]
            and (.state == "pending" or .state == "applied")
            and (.request | type == "object")
            and (.snapshot | snapshot) and (.backed_up_at | timestamp) and (.verified_at | timestamp)
            and .backed_up_at <= .verified_at
            and (.staging | type == "string" and test("\\A[0-9a-f]{64}/[0-9a-f]{32}\\z"))
            and (.files | count) and (.bytes | count))
    ' "$file") || return 1
    jq -e --argjson request "$request" '.request == $request' <<< "$saved" >/dev/null || return 4
    printf '%s\n' "$saved"
}

# Compare every archived node below the verified root with the staged copy.
function lemper_panel_backup_verify_restore() (
    set -o pipefail
    local snapshot="$1" root="$2" restored="$3" manifest path type size target rel
    [[ -d "$restored" && ! -L "$restored" ]] || return 1
    manifest=$(mktemp "${restored%/*}/.restore-manifest.XXXXXXXX") || return 1
    trap 'rm -f -- "$manifest"' EXIT
    lemper_restic_run ls --json --no-cache "$snapshot" "$root" |
        jq -r --arg root "$root" 'select((.struct_type // .message_type) == "node")
            | select(.path == $root or (.path | startswith($root + "/")))
            | [.path, .type, (.size // 0)] | @tsv' > "$manifest" || return 1
    [[ -s "$manifest" ]] || return 1
    while IFS=$'\t' read -r path type size; do
        if [[ "$path" == "$root" ]]; then rel=""; else rel="${path#"$root"}"; fi
        target="$restored$rel"
        case "$type" in
            dir) [[ -d "$target" && ! -L "$target" ]] || return 1 ;;
            file) [[ -f "$target" && ! -L "$target" && "$(stat -c %s -- "$target")" == "$size" ]] || return 1 ;;
            symlink) [[ -L "$target" ]] || return 1 ;;
            *) return 1 ;;
        esac
    done < "$manifest"
)

function lemper_panel_backup_restore() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id claims grant owner uid domain site_root
    local claim point snapshot backed_up_at verified_at facts files inodes bytes
    local directory receipt saved state staging restore_root target rc

    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && snapshot=$(jq -er .snapshot <<< "$request") || return 3
    claims=$(lemper_panel_backup_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.read") != null) and
            (.actions | index("site.backup.read") != null) and
            (.actions | index("site.backup.restore") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    claim=$(lemper_panel_site_backup_binding "$tree" "$site") || return 4
    jq -e --arg subject "$subject" --arg domain "$domain" --arg root "$site_root" --argjson generation "$generation" '
        .subject == $subject and .domain == $domain and .root == $root and .generation == $generation
    ' <<< "$claim" >/dev/null || return 4

    directory="$state_dir/backup/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/restore-$request_id.json"
    rc=0
    saved=$(lemper_panel_backup_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
    else
        saved=""
    fi

    if [[ -z "$saved" ]]; then
        point=$(lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$snapshot") || return 4
        snapshot=$(jq -er .snapshot <<< "$point") && backed_up_at=$(jq -er .backed_up_at <<< "$point") &&
            verified_at=$(jq -er .verified_at <<< "$point") || return 1
        facts=$(lemper_restic_site_archive_facts "$snapshot" "$site_root") || return 4
        IFS=$'\t' read -r files inodes bytes <<< "$facts" || return 1
        rc=0
        lemper_panel_backup_quota_fit "$owner" "$uid" "$bytes" "$inodes" || rc=$?
        [[ "$rc" == 0 ]] || return "$rc"
        staging="$installation/$request_id"
        lemper_panel_backup_note "$receipt" "$request" "$snapshot" "$backed_up_at" "$verified_at" pending "$staging" "$files" "$bytes" || return 1
        saved=$(lemper_panel_backup_receipt "$receipt" "$request") || return 1
    fi

    state=$(jq -er .state <<< "$saved") && snapshot=$(jq -er .snapshot <<< "$saved") &&
        backed_up_at=$(jq -er .backed_up_at <<< "$saved") && verified_at=$(jq -er .verified_at <<< "$saved") &&
        staging=$(jq -er .staging <<< "$saved") && files=$(jq -er .files <<< "$saved") &&
        bytes=$(jq -er .bytes <<< "$saved") || return 1
    if [[ "$state" == pending ]]; then
        restore_root="$tree/var/lib/lemper-panel-restores"
        [[ -d "$restore_root" ]] || lemper_exec install -d -m 0700 -o 0 -g 0 -- "$restore_root" || return 1
        lemper_directory_trusted "$restore_root" &&
            [[ "$(stat -c '%u:%g:%a' -- "$restore_root")" == 0:0:700 ]] || return 1
        target="$restore_root/$staging"
        if [[ -e "$target" || -L "$target" ]]; then
            lemper_directory_trusted "${target%/*}" && lemper_exec rm -rf --one-file-system -- "$target" || return 1
        fi
        lemper_exec install -d -m 0700 -o 0 -g 0 -- "${target%/*}" || return 1
        lemper_restic_restore_site "$snapshot" "$site_root" "$target/tree" >/dev/null || return 4
        lemper_panel_backup_verify_restore "$snapshot" "$site_root" "$target/tree$site_root" || return 4
        lemper_panel_backup_note "$receipt" "$request" "$snapshot" "$backed_up_at" "$verified_at" applied "$staging" "$files" "$bytes" || return 1
        state=applied
    fi
    jq -nc --arg site "$site" --arg domain "$domain" --arg request_id "$request_id" --arg state "$state" \
        --arg snapshot "$snapshot" --argjson backed_up_at "$backed_up_at" --argjson verified_at "$verified_at" \
        --argjson files "$files" --argjson bytes "$bytes" --arg staging "$staging" '
        {site:$site, domain:$domain, request_id:$request_id, state:$state, snapshot:$snapshot,
         backed_up_at:$backed_up_at, verified_at:$verified_at, files:$files, bytes:$bytes, staging:$staging}
    '
}

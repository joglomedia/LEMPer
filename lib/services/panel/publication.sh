#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Inventory Publication                                      |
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

function lemper_panel_publication_private_file() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%a:%h' -- "$1")" == 0:600:1 ]]
}

function lemper_panel_publication_installed() {
    local tree="$1" marker="$1/etc/lemper/installed/panel" name file mode receipt
    local templates=(lemper-panel@.socket lemper-panel@.service lemper-panel-worker@.socket lemper-panel-worker@.service)
    # The lifecycle receipt renderer reads these dynamically scoped paths.
    local names=(lemper-panel "${templates[@]}" lemper-panel-tenant.conf lemper-panel-admin.conf)
    names+=(lemper-panel-gateway.socket lemper-panel-gateway.service)
    templates+=(lemper-panel-gateway.socket lemper-panel-gateway.service)
    names+=(lemper-panel-accounts.socket lemper-panel-accounts.service)
    templates+=(lemper-panel-accounts.socket lemper-panel-accounts.service)
    names+=(lemper-panel-apps.socket lemper-panel-apps.service)
    templates+=(lemper-panel-apps.socket lemper-panel-apps.service)
    names+=(lemper-panel-tenant-tls.socket)
    templates+=(lemper-panel-tenant-tls.socket)
    names+=(lemper-panel-mail.socket lemper-panel-mail.service)
    templates+=(lemper-panel-mail.socket lemper-panel-mail.service)
    names+=(lemper-panel-dns.socket lemper-panel-dns.service)
    templates+=(lemper-panel-dns.socket lemper-panel-dns.service)
    names+=(lemper-panel-dns-edit.socket lemper-panel-dns-edit.service)
    templates+=(lemper-panel-dns-edit.socket lemper-panel-dns-edit.service)
    names+=(lemper-panel-services.socket lemper-panel-services.service)
    templates+=(lemper-panel-services.socket lemper-panel-services.service)
    # The previous compatible panel has no cache control gateway.
    if lemper_panel_publication_private_file "$marker" && grep -Fq '  lemper-panel-cache-control.socket' "$marker"; then
        names+=(lemper-panel-cache-control.socket lemper-panel-cache-control.service)
        templates+=(lemper-panel-cache-control.socket lemper-panel-cache-control.service)
    fi
    if lemper_panel_publication_private_file "$marker" && grep -Fq '  lemper-panel-reconcile.timer' "$marker"; then
        names+=(lemper-panel-reconcile.timer lemper-panel-reconcile.service)
        templates+=(lemper-panel-reconcile.timer lemper-panel-reconcile.service)
    fi
    local -A destination=(
        [lemper-panel]="$tree/usr/local/lib/lemper-panel/lemper-panel"
        [lemper-panel-tenant.conf]="$tree/etc/nginx/conf.d/lemper-panel-tenant.conf"
        [lemper-panel-admin.conf]="$tree/etc/nginx/conf.d/lemper-panel-admin.conf"
    )
    lemper_directory_trusted "${marker%/*}" && lemper_panel_publication_private_file "$marker" || return 1
    for name in "${templates[@]}"; do destination[$name]="$tree/etc/systemd/system/$name"; done
    for name in "${names[@]}"; do
        file="${destination[$name]}"
        mode=644
        [[ "$name" != lemper-panel ]] || mode=755
        lemper_panel_root_file "$file" && [[ "$(stat -c %a -- "$file")" == "$mode" ]] || return 1
    done
    receipt=$(lemper_panel_receipt) && cmp -s -- "$marker" <(printf '%s\n' "$receipt")
}

function lemper_panel_publication_account() {
    local login="$1" uid="$2" record gid
    record=$(getent passwd "$login") || return 1
    [[ "$record" == "$login":*:"$uid":*:*:*:* && "$record" != *$'\n'* &&
        "$(getent passwd "$uid")" == "$record" ]] || return 1
    IFS=: read -r _ _ _ gid _ <<< "$record"
    [[ "$gid" =~ ^(0|[1-9][0-9]{0,9})$ && "$gid" -lt 4294967295 ]] || return 1
    printf '%s\n' "$gid"
}

function lemper_panel_publication_private_group() {
    local login="$1" gid="$2" accounts="$3" entry group number members
    [[ "$gid" != 0 ]] || return 1
    entry=$(getent group "$gid") && [[ "$entry" != *$'\n'* ]] || return 1
    IFS=: read -r group _ number members <<< "$entry"
    [[ -n "$group" && "$number" == "$gid" && ( -z "$members" || "$members" == "$login" ) ]] || return 1
    awk -F: -v user="$login" -v gid="$gid" '$2 == gid { count++; owner=$1 }
        END { exit !(count == 1 && owner == user) }' "$accounts"
}

function lemper_panel_publication_root_file() {
    local owner mode links
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r owner mode links < <(stat -c '%u %a %h' -- "$1") || return 1
    [[ "$owner:$links" == 0:1 ]] && (( (8#$mode & 0022) == 0 ))
}

function lemper_panel_publication_vhost() {
    local tree="$1" domain="$2" conf vhost target
    # Core retains the ownership record after a non-purge unregister.
    vhost="$tree/etc/nginx/sites-available/$domain"
    conf="$vhost.conf"
    lemper_directory_trusted "${vhost%/*}" || return 1
    if [[ -L "$conf" ]]; then
        [[ "$(stat -c %u -- "$conf")" == 0 ]] || return 1
        IFS= read -r -d '' target < <(readlink -z -- "$conf") || return 1
        case "${target#./}" in
            "$domain.ssl-conf"|"$domain.nonssl-conf"|"$vhost.ssl-conf"|"$vhost.nonssl-conf")
                conf="${vhost%/*}/${target##*/}" ;;
            *) return 1 ;;
        esac
    fi
    lemper_panel_publication_root_file "$conf" || return 1
    printf '%s\n' "$conf"
}

function lemper_panel_publication_site() {
    local domain="$1" login="$2" uid="$3" root="$4" tree="$5" conf resolved registered
    local state="$tree/etc/lemper/sites"
    local -A record=()
    core_is_valid_fqdn "$domain" && is_valid_username "$login" && lemper_directory_trusted "$state" &&
        lemper_panel_publication_record "$state/$domain.conf" record identity || return 1
    [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" &&
        "${record[OWNER]:-}" == "$login" ]] || return 1
    resolved=$(safe_webroot "${record[WEBROOT]:-}" "$login") || return 1
    [[ "$resolved" == "$root" && "$(stat -c %u -- "$resolved")" == "$uid" ]] || return 1
    conf=$(lemper_panel_publication_vhost "$tree" "$domain") || return 1
    registered=$(set -o pipefail; lemper_nginx_site_webroots "$conf") &&
        [[ "$registered" == "${record[WEBROOT]}" ]] || return 1
    printf '%s\n' "$conf"
}

# These are records written by LEMPer, with literal values after the first equals sign.
# Reject duplicate fields and incomplete reads before using any record as file authority.
function lemper_panel_publication_record() {
    local file="$1" key value parsed
    local -n fields="$2"
    lemper_panel_publication_private_file "$file" || return 1
    parsed=$(LC_ALL=C awk -v mode="${3:-}" '
        mode == "identity" {
            # Core dotenv allows quoted values, spacing and unrelated keys.
            sub(/\r$/, ""); sub(/^[[:space:]]*/, "")
            if ($0 !~ /^(OWNER_MARKER|DOMAIN|OWNER|WEBROOT)[[:space:]]*=/) next
            if ($0 ~ /^[A-Z_]+[[:space:]]+=/) sub(/[[:space:]]+=/, "=")
        }
        /^[[:space:]]*($|#)/ { next }
        # Site ownership and file access are independent of optional database metadata.
        mode == "without-database" && /^[[:space:]]*DATABASE[[:space:]]*=/ { next }
        !/^[A-Z_][A-Z_0-9]*=/ || /[[:cntrl:]]/ { exit 1 }
        { at = index($0, "="); key = substr($0, 1, at - 1);
          if (seen[key]++) exit 1; print key "\t" substr($0, at + 1) }
    ' "$file") && [[ -n "$parsed" ]] || return 1
    fields=()
    # shellcheck disable=SC2034,SC2004 # Assign into the caller's associative array.
    while IFS=$'\t' read -r key value; do
        if [[ "${3:-}" == identity ]]; then core_unquote_dotenv_value value; fi
        fields[$key]="$value"
    done <<< "$parsed"
}

function lemper_panel_publication_runtime() {
    local state="$1" conf="$2" login="$3" version
    local -A record=()
    lemper_panel_publication_record "$state" record without-database || return 1
    version="${record[RUNTIME]:-}"
    [[ "$version" =~ ^php@([0-9]+\.[0-9]+)$ ]] || return 1
    # The selected registered vhost must agree with the marked runtime and pool owner.
    awk -v php="php${BASH_REMATCH[1]}-fpm.$login.sock" '
        /^[[:space:]]*#/ { next }
        /(^|[[:space:];{])fastcgi_pass([[:space:]]|$)/ {
            if ($1 != "fastcgi_pass" || ($3 != "" && $3 !~ /^#/) ||
                ($2 != "unix:/run/php/" php ";" && $2 != "unix:/var/run/php/" php ";")) exit 1
            found = 1
        }
        END { if (!found) exit 1 }
    ' "$conf" || return 1
    printf '%s\n' "$version"
}

function lemper_panel_publication_quota() {
    local tree="$1" login="$2" uid="$3" device="${4:-}" plan mount uuid limits report value
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting" LEMPER_HOSTING_ACCOUNT_ROOT="$tree/etc/lemper/accounts"
    local LEMPER_HOSTING_STATE=() quota=()
    lemper_directory_trusted "$LEMPER_HOSTING_ROOT/assignments" &&
        lemper_panel_publication_private_file "$LEMPER_HOSTING_ROOT/assignments/$login.conf" &&
        lemper_hosting_state_read "$login" || return 1
    [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] || return 1
    plan="${LEMPER_HOSTING_STATE[1]}"
    mount="${LEMPER_HOSTING_STATE[3]}"
    lemper_directory_trusted "$LEMPER_HOSTING_ACCOUNT_ROOT" &&
        lemper_panel_publication_private_file "$LEMPER_HOSTING_ACCOUNT_ROOT/$login.conf" &&
        [[ "$(lemper_hosting_user "$login" "$mount")" == "$uid" ]] || return 1
    lemper_directory_trusted "$LEMPER_HOSTING_ROOT/plans" &&
        lemper_panel_publication_private_file "$LEMPER_HOSTING_ROOT/plans/$plan.conf" || return 1
    limits=$(lemper_hosting_plan_read "$plan") &&
        [[ "$limits" == "${LEMPER_HOSTING_STATE[*]:13:4}" ]] || return 1
    uuid=$(lemper_quota_mount "$mount") && [[ "$uuid" == "${LEMPER_HOSTING_STATE[4]}" ]] || return 1
    [[ -z "$device" || "$(stat -c %d -- "$mount")" == "$device" ]] || return 1
    report=$(lemper_quota_read "$uid" "$mount") || return 1
    read -r -a quota <<< "$report"
    [[ "${quota[*]:2:4}" == "$limits" ]] || return 1
    for value in "${quota[@]:0:2}"; do
        [[ "$value" =~ ^(0|[1-9][0-9]{0,15})$ && "$value" -le 9007199254740991 ]] || return 1
    done
    printf '{"disk_used_kib":%s,"disk_limit_kib":%s,"inodes_used":%s,"inodes_limit":%s}\n' \
        "${quota[0]}" "${quota[3]}" "${quota[1]}" "${quota[5]}"
}

# Recover a directory's path within its filesystem so alternate bind paths cannot
# hide that two marked roots share an inode or cover the same subtree.
function lemper_panel_publication_fsroot() {
    local path="$1" mount target fsroot
    mount=$(findmnt -n --json -o TARGET,FSROOT --target "$path") || return 1
    target=$(jq -er '.filesystems | select(length == 1) | .[0].target | strings' <<< "$mount") &&
        fsroot=$(jq -er '.filesystems[0].fsroot | strings' <<< "$mount") || return 1
    [[ "$target" == /* && "$fsroot" == /* && "$target$fsroot" != *[[:cntrl:]]* &&
        ( "$path" == "$target" || "$path" == "${target%/}/"* ) ]] || return 1
    realpath -ms -- "${fsroot%/}/${path#"$target"}"
}

function lemper_panel_publication_root_row() {
    local kind="$1" key="$2" path="$3" identity fsroot resolved
    [[ "$path" == /* && "$path" != *[[:cntrl:]]* && -d "$path" ]] || return 1
    IFS= read -r -d '' resolved < <(realpath -ez -- "$path") && [[ "$resolved" == "$path" ]] || return 1
    identity=$(stat -c '%d:%i' -- "$path") && fsroot=$(lemper_panel_publication_fsroot "$path") || return 1
    [[ "$identity" =~ ^[0-9]+:[0-9]+$ && "$fsroot" == /* && "$fsroot" != *[[:cntrl:]]* ]] || return 1
    printf '%s\t%s\t%s\t%s\t%s\n' "$kind" "$key" "$path" "$identity" "$fsroot"
}

function lemper_panel_publication_scan_sites() {
    local tree="$1" stage="$2" state="$1/etc/lemper/sites" nginx="$1/etc/nginx/sites-available"
    local file domain path roots conf
    local -A record=() marked=()
    lemper_directory_trusted "$state" && lemper_directory_trusted "$nginx" || return 1
    if [[ -d "$state" ]]; then
        find "$state" -mindepth 1 -maxdepth 1 -name '*.conf' -print0 > "$stage/site-records" || return 1
        while IFS= read -r -d '' file; do
            domain="${file##*/}"
            domain="${domain%.conf}"
            core_is_valid_fqdn "$domain" && lemper_panel_publication_record "$file" record without-database || return 1
            [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" ]] || return 1
            is_valid_username "${record[OWNER]:-}" || return 1
            path="${record[WEBROOT]:-}"
            [[ -n "$path" && "$(safe_webroot "$path" "${record[OWNER]}")" == "$path" ]] || return 1
            lemper_panel_publication_root_row site "$domain" "$path" || return 1
            marked[$domain]="$path"
        done < "$stage/site-records"
    fi
    [[ -d "$nginx" ]] || return 0
    # Also protect roots in registered vhosts which have no enrollment or marker.
    find "$nginx" -mindepth 1 -maxdepth 1 -name '*.conf' -print0 > "$stage/site-vhosts" || return 1
    while IFS= read -r -d '' file; do
        domain="${file##*/}"
        domain="${domain%.conf}"
        core_is_valid_fqdn "$domain" || return 1
        conf=$(lemper_panel_publication_vhost "$tree" "$domain") || return 1
        roots=$(lemper_nginx_site_webroots "$conf") || return 1
        while IFS= read -r path; do
            [[ -n "$path" ]] || continue
            path=$(realpath -e -- "$path") || return 1
            [[ "$path" != "${marked[$domain]:-}" ]] || continue
            lemper_panel_publication_root_row vhost "$domain" "$path" || return 1
        done <<< "$roots"
    done < "$stage/site-vhosts"
}

function lemper_panel_publication_scan_apps() {
    local tree="$1" stage="$2" directory file key domain mount path public alias
    local -A record=() mounts=()
    # Scan both directories so a fragment with missing state cannot hide a mount.
    for directory in "$tree/etc/lemper/site-apps" "$tree/etc/nginx/site-apps"; do
        lemper_directory_trusted "$directory" || return 1
        [[ -d "$directory" ]] || continue
        find "$directory" -mindepth 1 -maxdepth 2 \( -type l -o -name '*.conf' \) -print0 > "$stage/app-records" ||
            return 1
        while IFS= read -r -d '' file; do
            key="${file#"$directory/"}"
            domain="${key%%/*}"
            mount="/${key#*/}"
            mount="${mount%.conf}"
            [[ "$key" == "$domain$mount.conf" && "$mount" =~ ^/[a-z][a-z0-9_-]{0,63}$ ]] &&
                core_is_valid_fqdn "$domain" && lemper_directory_trusted "${file%/*}" || return 1
            if [[ "$directory" == "$tree/etc/lemper/site-apps" ]]; then
                lemper_panel_publication_record "$file" record || return 1
                [[ "${record[OWNER_MARKER]:-}" == lemper-app-v1 && "${record[DOMAIN]:-}" == "$domain" &&
                    "${record[MOUNT]:-}" == "$mount" ]] || return 1
                is_valid_username "${record[OWNER]:-}" && [[ "${record[OWNER]}" != root ]] || return 1
                path="${record[WEBROOT]:-}"
                [[ -n "$path" && "$(safe_webroot "$path" "${record[OWNER]}")" == "$path" ]] || return 1
                public="${record[PUBLIC_ROOT]:-}"
                [[ "$public" == "$path/public" && "$(realpath -e -- "$public")" == "$public" ]] || return 1
                mounts[$key]="$public"
                lemper_panel_publication_root_row app "$key" "$path" || return 1
            else
                public="${mounts[$key]:-}"
                [[ -n "$public" ]] && lemper_panel_publication_root_file "$file" || return 1
                alias=$(awk '$1 == "alias" { sub(/^[[:space:]]*alias[[:space:]]+/, ""); print }' "$file") || return 1
                [[ "$alias" == "\"$public/\";" && "$(lemper_nginx_site_webroots "$file")" == "$public" ]] || return 1
            fi
        done < "$stage/app-records"
    done
}

function lemper_panel_publication_root_index() (
    # Propagate a failed vhost read through lemper_nginx_site_webroots' pipeline.
    set -o pipefail
    local stage="$2" kind key path pin identity
    lemper_panel_publication_scan_sites "$@" && lemper_panel_publication_scan_apps "$@" || return 1
    # Bindings reserve their roots even when the owner or grant is absent.
    jq -r '.resources[] | select(.kind == "site" or .kind == "app" or .kind == "directory")
           | [.kind, .key, .root, (if .kind == "directory" and .ino != null
                                   then (.dev + ":" + .ino) else "-" end)]
           | join("\t")' "$stage/bindings" > "$stage/bound-roots" || return 1
    while IFS=$'\t' read -r kind key path pin; do
        lemper_panel_publication_root_row "$kind" "$key" "$path" || return 1
        if [[ "$pin" =~ ^[0-9]+:[1-9][0-9]*$ ]]; then
            identity=$(stat -c '%d:%i' -- "$path") || return 1
            # A stale independent claim still reserves its original inode.
            if [[ "$identity" != "$pin" ]]; then printf 'pin\t%s\t%s\t%s\t-\n' "$key" "$path" "$pin"; fi
        fi
    done < "$stage/bound-roots"
)

function lemper_panel_publication_overlap() {
    [[ "$1" == "$2" || "$1" == "${2%/}/"* || "$2" == "${1%/}/"* ]]
}

# A full login home can contain credentials readable by the hosting UID.
# Check filesystem coordinates too: a separate bind path can name that home.
function lemper_panel_publication_directory() {
    local tree="$1" root="$2" login="$3" uid="$4" pin="$5" record home resolved device fsroot home_fsroot
    local storage="$tree/usr/share/nginx/html/lcp/filemanager/storage"
    IFS= read -r -d '' resolved < <(realpath -ez -- "$root") || return 1
    [[ -d "$root" && "$resolved" == "$root" &&
        "$(stat -c '%u:%d:%i' -- "$root")" == "$uid:$pin" ]] || return 1
    if [[ "$root" == "$tree/usr" || "$root" == "$tree/usr/"* ]]; then
        # The pinned TinyFileManager fork stores per-login data beside its
        # application. Only its verified data subtree is eligible under /usr.
        is_valid_username "$login" && [[ "$root/" == "$storage/$login/"* ]] &&
            lemper_directory_trusted "$storage" && [[ "$(stat -c %u -- "$storage/$login")" == "$uid" ]] || return 1
    else
        lemper_webroot_path_allowed "$root" || return 1
    fi
    record=$(getent passwd "$login") || return 1
    IFS=: read -r _ _ _ _ _ home _ <<< "$record"
    [[ "$home" == /* && "$home" != "$root" && "$home" != "$root/"* ]] || return 1
    [[ -d "$home" ]] || return 0
    IFS= read -r -d '' resolved < <(realpath -ez -- "$home") || return 1
    [[ "$resolved" != "$root" && "$resolved" != "$root/"* ]] || return 1
    device=$(stat -c %d -- "$resolved") || return 1
    [[ "$device" == "${pin%:*}" ]] || return 0
    fsroot=$(lemper_panel_publication_fsroot "$root") && home_fsroot=$(lemper_panel_publication_fsroot "$resolved") ||
        return 1
    [[ "$home_fsroot" != "$fsroot" && "$home_fsroot" != "${fsroot%/}/"* ]]
}

# A bind mounted inside a different site's, app's or directory's tree can
# expose our source even when the two roots have disjoint paths and inodes.
function lemper_panel_publication_check_mounts() {
    local stage="$1" source="$2" alias="$3" fsroot="$4" mode="$5" device
    device=$(stat -c '%Hd:%Ld' -- "$source") && [[ "$device" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    jq -e --arg source "$source" --arg export "$alias" --arg fsroot "$fsroot" --arg device "$device" \
        --arg mode "$mode" --rawfile roots "$stage/roots" '
        def under($parent): . == $parent or startswith(($parent | sub("/$"; "")) + "/");
        def mounted($access): type == "string" and
            (split(",") | map(select(. == "ro" or . == "rw")) == [$access]);
        ($roots | split("\n") | map(select(length > 0) | split("\t")[2] | select(. != $source)) | unique) as $others
        | (if $mode == "" then true else
              [.filesystems[] | select(.target == $export)] | length == 1 and (.[0] |
                .fsroot == $fsroot and .["maj:min"] == $device and (."vfs-options" | mounted($mode))
                and ($mode != "rw" or (."fs-options" | mounted("rw")))) end)
          and all(.filesystems[]; .target as $target
            | ($target | startswith($source + "/") or startswith($export + "/") | not)
            and (if any($others[]; . as $other | $target | under($other)) then
                   (.["maj:min"] | type == "string" and test("^[0-9]+:[0-9]+$"))
                   and (if .["maj:min"] == $device then
                         (.fsroot | type == "string" and startswith("/")
                             and (explode | all(.[]; . >= 32 and . != 127)))
                         and ((.fsroot | under($fsroot)) or (.fsroot as $path | $fsroot | under($path)) | not)
                        else true end)
                 else true end))
    ' "${6:-$stage/mount-table}" >/dev/null
}

function lemper_panel_publication_mount_table() {
    local output="$1"
    shift
    findmnt "$@" --json --list -o TARGET,FSROOT,MAJ:MIN,VFS-OPTIONS,FS-OPTIONS > "$output" && jq -e '
        .filesystems | type == "array" and length > 0 and all(.[].target;
            type == "string" and startswith("/") and (explode | all(.[]; . >= 32 and . != 127)))
    ' "$output" >/dev/null
}

function lemper_panel_publication_workspace() {
    local tree="$1" stage="$2" id="$3" domain="$4" login="$5" uid="$6" root="$7" public_identity="$8"
    local source="${root%/public}" parent="$tree/srv/lemper-panel-write/$login" alias
    local mode workspace private extra fsroot device kind key path other other_fsroot
    local assignments="$tree/etc/lemper/hosting/assignments"
    alias="$parent/$id"
    [[ "$root" == */public && -n "$source" && "$root" != "$tree/srv/lemper-panel-files/$login/$id" ]] || return 1
    ! lemper_panel_publication_overlap "$source" "$alias" || return 1
    [[ -d "$alias" ]] && lemper_directory_trusted "$alias" && lemper_directory_trusted "$source" || return 1
    mode=$(stat -c %a -- "$source") && (( (8#$mode & 0022) == 0 )) || return 1
    [[ "$(stat -c '%u:%g:%a' -- "${parent%/*}")" == 0:0:700 ]] || return 1

    device="${public_identity%:*}"
    workspace=$(stat -c '%d:%i' -- "$source") && [[ "$workspace" =~ ^$device:[1-9][0-9]*$ ]] || return 1
    [[ "$(stat -c '%d:%i' -- "$alias")" == "$workspace" ]] || return 1
    [[ -d "$source/private" && ! -L "$source/private" && -d "$alias/private" && ! -L "$alias/private" &&
        -d "$alias/public" && ! -L "$alias/public" ]] || return 1
    [[ "$(stat -c '%u:%a' -- "$source/private")" == "$uid:700" &&
        "$(stat -c '%u:%a' -- "$alias/private")" == "$uid:700" &&
        "$(stat -c '%u' -- "$alias/public")" == "$uid" &&
        "$(stat -c '%d:%i' -- "$alias/public")" == "$public_identity" ]] || return 1
    private=$(stat -c '%d:%i' -- "$source/private") && [[ "$private" =~ ^$device:[1-9][0-9]*$ ]] || return 1
    [[ "$(stat -c '%d:%i' -- "$alias/private")" == "$private" &&
        "$workspace" != "$private" && "$workspace" != "$public_identity" &&
        "$private" != "$public_identity" ]] || return 1
    extra=$(find "$source" -mindepth 1 -maxdepth 1 ! -name public ! -name private -printf x -quit) &&
        [[ -z "$extra" ]] || return 1

    fsroot=$(lemper_panel_publication_fsroot "$source") &&
        lemper_panel_publication_check_mounts "$stage" "$source" "$alias" "$fsroot" rw || return 1
    while IFS=$'\t' read -r kind key path other other_fsroot; do
        if [[ "$kind" == site && "$key" == "$domain" && "$path" == "$root" && "$other" == "$public_identity" &&
            "$other_fsroot" == "${fsroot%/}/public" ]]; then
            continue
        fi
        if lemper_panel_publication_overlap "$source" "$path" || lemper_panel_publication_overlap "$alias" "$path" ||
            [[ "$workspace" == "$other" || "$private" == "$other" ]] ||
            { [[ "$device" == "${other%:*}" ]] && lemper_panel_publication_overlap "$fsroot" "$other_fsroot"; }; then
            return 1
        fi
    done < "$stage/roots"

    # Absence is allowed only under a trusted state path. Dangling links and
    # assignments on other devices never count as absence.
    lemper_directory_trusted "$assignments" || return 1
    if [[ -e "$assignments/$login.conf" || -L "$assignments/$login.conf" ]]; then
        lemper_panel_publication_quota "$tree" "$login" "$uid" "$device" >/dev/null || return 1
    fi
    jq -nc --arg ino "${workspace#*:}" --arg private_ino "${private#*:}" '{ino:$ino, private_ino:$private_ino}'
}

function lemper_panel_publication_export() {
    local tree="$1" stage="$2" id="$3" resource_key="$4" login="$5" uid="$6" root="$7" resource_kind="$8" pin="$9"
    local parent="$tree/srv/lemper-panel-files/$login" alias identity fsroot device
    local kind key path other other_fsroot options mode="" matched=false
    alias="$parent/$id"
    lemper_directory_trusted "$parent" && [[ -d "$alias" && ! -L "$alias" ]] || return 1
    # Only systemd may expose an alias. Otherwise the bind can bypass the
    # original webroot's private ancestors for local shell or FTP users.
    [[ "$(stat -c '%u:%g:%a' -- "${parent%/*}")" == 0:0:700 ]] || return 1
    if [[ "$resource_kind" == directory ]]; then
        mode=ro
        lemper_panel_publication_directory "$tree" "$root" "$login" "$uid" "$pin" || return 1
        ! lemper_panel_publication_overlap "$root" "$tree/srv/lemper-panel-files" &&
            ! lemper_panel_publication_overlap "$root" "$tree/srv/lemper-panel-write" || return 1
    else
        [[ "$(safe_webroot "$root" "$login")" == "$root" && "$(stat -c '%u' -- "$root")" == "$uid" ]] || return 1
    fi
    identity=$(stat -c '%d:%i' -- "$root") && [[ "$identity" =~ ^[0-9]+:[0-9]+$ ]] || return 1
    [[ "$resource_kind" != directory || "$identity" == "$pin" ]] || return 1
    [[ "$(stat -c '%d:%i' -- "$alias")" == "$identity" ]] || return 1
    if [[ "$alias" != "$root" ]]; then
        options=$(findmnt -rn -o VFS-OPTIONS --mountpoint "$alias") || return 1
        [[ ",$options," == *,ro,* && ",$options," != *,rw,* && "$options" != *$'\n'* ]] || return 1
    fi
    fsroot=$(lemper_panel_publication_fsroot "$root") || return 1
    lemper_panel_publication_check_mounts "$stage" "$root" "$alias" "$fsroot" "$mode" || return 1
    device="${identity%:*}"
    while IFS=$'\t' read -r kind key path other other_fsroot; do
        if [[ "$kind" == "$resource_kind" && "$key" == "$resource_key" && "$path" == "$root" && "$other" == "$identity" &&
            "$other_fsroot" == "$fsroot" ]]; then
            matched=true
            continue
        fi
        if lemper_panel_publication_overlap "$root" "$path" || lemper_panel_publication_overlap "$alias" "$path" ||
            [[ "$identity" == "$other" ]] ||
            { [[ "$device" == "${other%:*}" ]] && lemper_panel_publication_overlap "$fsroot" "$other_fsroot"; }; then
            return 1
        fi
    done < "$stage/roots"
    [[ "$matched" == true ]] || return 1
    printf '%s\n' "$identity"
}

function lemper_panel_publication_file_authority() {
    local tree="$1" stage="$2" enrollment="$3" id key login uid root write identity workspace kind pin
    : > "$stage/file-authority" || return 1
    lemper_panel_publication_root_index "$tree" "$stage" > "$stage/roots" || return 0
    lemper_panel_publication_mount_table "$stage/mount-table" || return 0
    jq -r --slurpfile enrollments "$enrollment" '
        INDEX(.identities[]; .subject) as $current
        | INDEX($enrollments[0].resources[]; .id) as $approved
        | .resources[] | select((.kind == "site" or .kind == "directory") and $current[.owner].gid != "")
        | . as $site | $approved[.id] as $grant
        | [$site.id, $site.kind, $site.key, $current[$site.owner].login, $site.root_uid, $site.root,
           (if $site.kind == "directory" then ($site.dev + ":" + $site.ino) else "-" end),
           ($grant != null and $grant.kind == $site.kind and $grant.key == $site.key
               and $grant.owner == $site.owner and $grant.root == $site.root
               and ($grant.actions | index("files.write") != null))] | join("\t")
    ' "$stage/observations" > "$stage/exports" || return 1
    while IFS=$'\t' read -r id kind key login uid root pin write; do
        identity=$(lemper_panel_publication_export "$tree" "$stage" "$id" "$key" "$login" "$uid" "$root" "$kind" "$pin") ||
            continue
        workspace=null
        if [[ "$kind" == site && "$write" == true ]]; then
            workspace=$(lemper_panel_publication_workspace "$tree" "$stage" "$id" "$key" "$login" "$uid" "$root" \
                "$identity") || workspace=null
        fi
        jq -nc --arg id "$id" --arg dev "${identity%:*}" --arg ino "${identity#*:}" --argjson workspace "$workspace" '
            {id:$id, dev:$dev, ino:$ino} + (if $workspace != null then {workspace:$workspace} else {} end)
        ' >> "$stage/file-authority" || return 1
    done < "$stage/exports"
}

function lemper_panel_publication_bindings() {
    jq -ec -s '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def login: type == "string" and test("\\A[a-z_][a-z0-9_-]{0,31}\\z");
        def uid: type == "number" and floor == . and . > 0 and . < 4294967295;
        def uint64: type == "string" and test("\\A(0|[1-9][0-9]{0,19})\\z")
            and (length < 20 or . <= "18446744073709551615");
        def distinct_by(f): length == (unique_by(f) | length);
        def text: type == "string" and length > 0 and (explode | all(.[]; . >= 32 and . != 127));
        def root: text and startswith("/")
          and (split("/")[1:] | all(.[]; length > 0 and . != "." and . != ".."));
        select(length == 1) | .[0]
        | select(type == "object" and .version == 1
            and (.identities | type == "array" and distinct_by(.subject) and distinct_by(.login) and distinct_by(.uid)
                 and all(.[]; (.subject | id) and (.login | login) and (.uid | uid)))
            and (.resources | type == "array" and distinct_by(.id) and distinct_by([.kind, .key])
                 and all(.[]; (.id | id) and (.owner | id) and (.kind | text) and (.key | text)
                          and (if .kind == "site" or .kind == "app" or .kind == "directory" then (.root | root) else true end)
                          and (if .kind == "app" then (.key | test("\\A[^/]+/[a-z][a-z0-9_-]{0,63}\\z"))
                               else true end))))
        | {identities: [.identities[] | {subject, login, uid}],
           resources: [.resources[] | if .kind == "site" or .kind == "app" then {id, kind, key, owner, root}
                                      elif .kind == "directory" then {id, kind, key, owner, root}
                                          + (if (.dev | uint64) and (.ino | uint64 and . != "0") then {dev, ino} else {} end)
                                      elif .kind == "mailbox" and (.incarnation | type == "string" and test("\\A[0-9a-f]{32}\\z"))
                                      then {id, kind, key, owner, incarnation}
                                      elif .kind == "stack" and .key == "localhost" then {id, kind, key, owner}
                                      else empty end]}
    ' "$1"
}

function lemper_panel_publication_observe() {
    local tree="$1" stage="$2" id login uid domain subject root gid quota conf runtime key mount
    local dev ino
    local -A logins=() uids=()
    jq -r '.identities[] | [.subject, .login, .uid] | join("\t")' "$stage/bindings" > "$stage/accounts" &&
        jq -r '.resources[] | select(.kind == "site") | [.id, .key, .owner, .root] | join("\t")' \
            "$stage/bindings" > "$stage/sites" || return 1
    : > "$stage/identities" && : > "$stage/resources" || return 1
    if ! (set -o pipefail; getent passwd | awk -F: 'NF == 7 {print $1 ":" $4}' > "$stage/host-gids"); then
        : > "$stage/host-gids" || return 1
    fi
    while IFS=$'\t' read -r subject login uid; do
        gid=$(lemper_panel_publication_account "$login" "$uid") || continue
        lemper_panel_publication_private_group "$login" "$gid" "$stage/host-gids" || gid=""
        logins[$subject]="$login"
        uids[$subject]="$uid"
        quota=$(lemper_panel_publication_quota "$tree" "$login" "$uid") || quota=null
        jq -nc --arg subject "$subject" --arg login "$login" --argjson uid "$uid" \
            --arg gid "$gid" --argjson metrics "$quota" \
            '{subject:$subject, login:$login, uid:$uid, gid:$gid, metrics:$metrics,
              quota:(if $metrics == null then "unavailable" else "available" end)}' >> "$stage/identities" || return 1
    done < "$stage/accounts"
    while IFS=$'\t' read -r id domain subject root; do
        [[ -n "${uids[$subject]:-}" ]] || continue
        uid="${uids[$subject]}"
        login="${logins[$subject]}"
        conf=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$root" "$tree") || continue
        runtime=$(lemper_panel_publication_runtime "$tree/etc/lemper/sites/$domain.conf" "$conf" "$login") || runtime=""
        jq -nc --arg id "$id" --arg key "$domain" --arg owner "$subject" --arg root "$root" --argjson uid "$uid" \
            --arg runtime "$runtime" '{id:$id, kind:"site", key:$key, owner:$owner, root:$root,
                                       root_uid:$uid, runtime:$runtime}' >> "$stage/resources" || return 1
    done < "$stage/sites"
    jq -r '.resources[] | select(.kind == "directory" and .ino != null)
        | [.id, .key, .owner, .root, .dev, .ino] | join("\t")' \
        "$stage/bindings" > "$stage/directories" || return 1
    while IFS=$'\t' read -r id key subject root dev ino; do
        uid="${uids[$subject]:-}"
        [[ -n "$uid" ]] || continue
        lemper_panel_publication_directory "$tree" "$root" "${logins[$subject]}" "$uid" "$dev:$ino" || continue
        jq -nc --arg id "$id" --arg key "$key" --arg owner "$subject" --arg root "$root" --argjson uid "$uid" \
            --arg dev "$dev" --arg ino "$ino" '{id:$id, kind:"directory", key:$key, owner:$owner,
                root:$root, root_uid:$uid, dev:$dev, ino:$ino}' >> "$stage/resources" || return 1
    done < "$stage/directories"
    jq -r '.resources[] | select(.kind == "app") | [.id, .key, .owner, .root] | join("\t")' \
        "$stage/bindings" > "$stage/apps" || return 1
    while IFS=$'\t' read -r id key subject root; do
        [[ -n "${uids[$subject]:-}" ]] || continue
        uid="${uids[$subject]}"
        login="${logins[$subject]}"
        domain="${key%%/*}"
        mount="/${key#*/}"
        lemper_panel_apps_mount "$tree" "$domain" "$mount" "$login" "$uid" "$root" >/dev/null || continue
        jq -nc --arg id "$id" --arg key "$key" --arg owner "$subject" --arg root "$root" --argjson uid "$uid" \
            '{id:$id, kind:"app", key:$key, owner:$owner, root:$root, root_uid:$uid}' >> "$stage/resources" ||
            return 1
    done < "$stage/apps"
    lemper_load_module services/panel/dns-authority && lemper_load_module services/dns/access || return 1
    lemper_panel_dns_observations "$tree" "$tree/etc/lemper/panel/enrollments.json" "$stage/identities" \
        >> "$stage/resources" || return 1
    jq -c --slurpfile live "$stage/identities" '
        INDEX($live[]; .subject) as $current
        | .resources[] | select(.kind == "stack" and $current[.owner])
    ' "$stage/bindings" >> "$stage/resources" || return 1
    lemper_load_module services/panel/mail-authority || return 1
    if ! lemper_panel_mail_observation "$tree" "$stage/bindings" > "$stage/mail"; then
        printf '%s\n' '{"resources":[],"aliases":[]}' > "$stage/mail" || return 1
    fi
    jq -n --slurpfile identities "$stage/identities" --slurpfile resources "$stage/resources" --slurpfile mail "$stage/mail" \
        '{version:1, identities:$identities, resources:($resources + $mail[0].resources), aliases:$mail[0].aliases}' \
        > "$stage/observations"
}

function lemper_panel_publication_gid() {
    local role="$1" record group gid
    record=$(getent group "lemper-panel-$role") || return 1
    [[ "$record" != *$'\n'* ]] || return 1
    IFS=: read -r group _ gid _ <<< "$record"
    [[ "$group" == "lemper-panel-$role" && "$gid" =~ ^[1-9][0-9]{0,9}$ && "$gid" -lt 4294967295 &&
        "$(getent group "$gid")" == "$record" ]] || return 1
    printf '%s\n' "$gid"
}

function lemper_panel_publication_companions() {
    local stage="$1" subject="$2" tenant_gid="$3" tree="$4" installation="$5" uid gid claim receipt
    read -r uid gid < <(jq -r --arg subject "$subject" '
        .identities[] | select(.subject == $subject) | [.uid, .gid] | @tsv
    ' "$stage/observations") || return 1
    : > "$stage/backups" || return 1
    if [[ -n "$installation" ]]; then
        lemper_panel_site_backup_claims "$stage/snapshot" "$stage/observations" > "$stage/backup-claims" || return 1
        while IFS= read -r claim; do
            receipt=$(lemper_panel_site_backup_receipt "$tree" "$claim" "$installation" 2>/dev/null) || continue
            printf '%s\n' "$receipt" >> "$stage/backups" || return 1
        done < "$stage/backup-claims"
    fi
    jq --slurpfile live "$stage/observations" --rawfile databases "$stage/databases" --slurpfile backups "$stage/backups" '
        .subject as $subject
        | ($live[0].identities[] | select(.subject == $subject)) as $account
        | INDEX($live[0].resources[]; .id) as $sites
        | INDEX($databases | split("\n")[] | select(length > 0) | split("\t"); .[0]) as $names
        | INDEX($backups[]; .id) as $receipts
        | {version, subject, login:$account.login, uid:$account.uid, quota:$account.metrics,
           sites:[.grants[] | select(.kind == "site")
                  | {id, generation, runtime:$sites[.id].runtime}
                    + (if (.actions | index("site.database.read") != null) then {database:$names[.name][1]} else {} end)
                    + (if (.actions | index("site.backup.read") != null) then {backup:($receipts[.id] | del(.id))}
                       else {} end)]}
    ' "$stage/snapshot" > "$stage/dashboard" &&
        lemper_exec install -o 0 -g "$tenant_gid" -m 0640 -- "$stage/dashboard" \
            "$stage/current/tenant/$subject.dashboard.json" || return 1
    [[ -n "$gid" ]] || return 0
    jq --argjson uid "$uid" --slurpfile files "$stage/file-authority" '
        INDEX($files[]; .id) as $checked
        | {version, subject, uid:$uid,
           sites:[.grants[] | select((.kind == "site" or .kind == "directory")
                                      and (.actions | any(. == "files.list" or . == "files.download")))
                  | $checked[.id] as $root | {id, generation, dev:$root.dev, ino:$root.ino,
                      actions:(.actions | map(select(. == "site.read" or startswith("files."))))}
                    + (if .kind == "directory" then {kind} else {} end)
                    + (if (.actions | index("files.write") != null) then {workspace:$root.workspace} else {} end)]}
    ' "$stage/snapshot" > "$stage/worker" &&
        lemper_exec install -o 0 -g "$gid" -m 0640 -- "$stage/worker" "$stage/current/workers/$uid.json"
}

# Keep roots and runtime policies in the root gateway's private authority. The
# tenant snapshot still contains only opaque grant IDs and display names.
function lemper_panel_publication_apps() {
    local stage="$1" subject="$2" claims
    claims=$(lemper_panel_apps_claims "$stage/enrollments" "$stage/bindings" "$subject") || return 1
    jq -e --slurpfile claims <(printf '%s\n' "$claims") '
        INDEX(.grants[]; .id) as $grants
        | $claims[0] | .resources |= map(select(. as $r | $grants[$r.id] as $g
            | $g.kind == $r.kind and $g.name == $r.key and $g.generation == $r.generation
              and all($r.actions[]; . as $action | $g.actions | index($action) != null)))
    ' "$stage/snapshot" > "$stage/app-authority" &&
        lemper_exec install -o 0 -g 0 -m 0600 -- "$stage/app-authority" "$stage/current/apps/$subject.json"
}

function lemper_panel_publication_tls_targets() {
    local stage="$1" subject="$2" role="$3" name="$2"
    if [[ "$role" == tenant ]]; then name="tenant.$subject"; fi
    jq --arg actor "$subject" --arg role "$role" --slurpfile live "$stage/observations" --slurpfile snapshot "$stage/snapshot" '
        INDEX($live[0].resources[]; .id) as $current
        | INDEX($live[0].identities[]; .subject) as $identities
        | INDEX(.subjects[] | select(.role == "hosting"); .id) as $accounts
        | INDEX(.resources[] | select(.kind == "site"); .id) as $sites
        | {version:1, actor:$actor, targets:[
            .tls_renewals[]? | select(.actor == $actor)
            | $sites[.site] as $site | $current[.site] as $observed
            | $accounts[$site.owner] as $owner
            | select($site != null and $owner != null and $observed.kind == "site"
                     and .generation == $site.generation and $site.owner == $observed.owner
                     and $site.key == $observed.key and $site.root == $observed.root
                     and $owner.uid == $observed.root_uid and $owner.uid == $identities[$owner.id].uid
                     and $owner.login == $identities[$owner.id].login)
            | select($role == "admin" or ($owner.id == $actor and
                any($snapshot[0].grants[]; .id == $site.id and .generation == $site.generation
                    and .kind == "site" and .name == $site.key and (.actions | index("site.read") != null))))
            | {site:.site, generation, domain:$site.key, owner:$owner.id, login:$owner.login,
               uid:$owner.uid, root:$observed.root}
          ]}
    ' "$stage/enrollments" > "$stage/tls-targets" &&
        lemper_exec install -o 0 -g 0 -m 0600 -- "$stage/tls-targets" "$stage/current/tls/$name.json"
}

function lemper_panel_publication_build() {
    local tree="$1" stage="$2" current="$3" tenant_only="${4:-}" file role subject gid tenant_gid admin_gid
    local installation="" stack_only="${5:-false}"
    local inputs="$tree/etc/lemper/panel" enrollment="$tree/etc/lemper/panel/enrollments.json"
    local bindings="$tree/etc/lemper/panel/current-bindings.json"
    lemper_panel_publication_installed "$tree" || return 1
    lemper_directory_trusted "$inputs" || return 1
    for file in "$enrollment" "$bindings"; do
        [[ -e "$file" || -L "$file" ]] || continue
        lemper_panel_publication_private_file "$file" || return 1
    done
    [[ -e "$enrollment" && -e "$bindings" ]] || return 0
    lemper_panel_publication_bindings "$bindings" > "$stage/bindings" &&
        lemper_panel_publication_observe "$tree" "$stage" || return 1

    # An empty legacy review runs the shared v1 input validation even with no verified subjects.
    printf '[]\n' > "$stage/empty" &&
        lemper_panel_review_legacy "$enrollment" "$stage/observations" "$stage/empty" > /dev/null || return 1
    lemper_panel_publication_file_authority "$tree" "$stage" "$enrollment" || return 1
    jq --slurpfile files "$stage/file-authority" '
        INDEX($files[]; .id) as $checked
        | .resources |= map($checked[.id].workspace as $workspace
                            | if $workspace != null then .workspace = $workspace else . end)
    ' "$stage/observations" > "$stage/verified-observations" || return 1
    jq --slurpfile files "$stage/file-authority" '
        INDEX($files[]; .id) as $checked
        | .resources |= map(if .kind == "site" or .kind == "directory" then
                              if $checked[.id] then .
                              else .actions -= ["files.list", "files.download", "files.write"] end
                            elif .kind == "app" then .actions -= ["files.list", "files.download"]
                            elif .kind == "mailbox" or .kind == "zone" then .
                            elif .kind == "stack" and .key == "localhost" then .
                            else empty end)
    ' "$enrollment" > "$stage/enrollments" &&
        jq -r --arg tenant "$tenant_only" --slurpfile live "$stage/observations" '
            INDEX($live[0].identities[]; .subject) as $current
            | .subjects[] | select(($current[.id] | {subject, login, uid}) == {subject:.id, login, uid})
            | select($tenant == "" or (.role == "hosting" and .id == $tenant))
            | [(.role | if . == "hosting" then "tenant" else "admin" end), .id] | @tsv
        ' "$stage/enrollments" > "$stage/subjects" || return 1
    [[ -s "$stage/subjects" ]] || return 0
    lemper_load_module services/panel/site-status && : > "$stage/databases" || return 1
    if [[ "$stack_only" != true ]] && jq -e 'any(.resources[]; .kind == "site" and (.actions | index("site.database.read") != null))' \
        "$stage/enrollments" >/dev/null; then
        lemper_panel_site_databases "$tree" > "$stage/databases" || { : > "$stage/databases" || return 1; }
    fi
    if jq -e 'any(.resources[]; .kind == "site" and (.actions | index("site.backup.read") != null))' \
        "$stage/enrollments" >/dev/null; then
        installation=$(lemper_panel_site_installation "$tree") || installation=""
    fi
    tenant_gid=$(lemper_panel_publication_gid tenant) && admin_gid=$(lemper_panel_publication_gid admin) &&
        [[ "$tenant_gid" != "$admin_gid" ]] || return 1
    lemper_exec mkdir -m 0711 -- "$stage/current" &&
        lemper_exec install -d -o 0 -g 0 -m 0700 -- "$stage/current/tls" &&
        lemper_exec install -d -o 0 -g 0 -m 0700 -- "$stage/current/apps" &&
        lemper_exec install -d -o 0 -g 0 -m 0700 -- "$stage/current/account-operators" &&
        lemper_exec install -d -o 0 -g "$tenant_gid" -m 0710 -- "$stage/current/tenant" &&
        lemper_exec install -d -o 0 -g "$admin_gid" -m 0710 -- "$stage/current/admin" &&
        lemper_exec install -d -o 0 -g 0 -m 0711 -- "$stage/current/workers" || return 1
    while IFS=$'\t' read -r role subject; do
        if [[ "$stack_only" == true && "$role" != admin ]]; then continue; fi
        file="$stage/current/$role/$subject.json"
        gid="$tenant_gid"
        [[ "$role" != admin ]] || gid="$admin_gid"
        lemper_panel_inventory "$stage/enrollments" "$stage/verified-observations" "$subject" > "$stage/snapshot" &&
            lemper_exec install -o 0 -g "$gid" -m 0640 -- "$stage/snapshot" "$file" || return 1
        if [[ "$stack_only" != true ]]; then
            lemper_panel_publication_tls_targets "$stage" "$subject" "$role" || return 1
        fi
        if [[ "$role" == tenant ]]; then
            lemper_panel_publication_companions "$stage" "$subject" "$tenant_gid" "$tree" "$installation" &&
                lemper_panel_publication_apps "$stage" "$subject" || return 1
        else
            jq --arg subject "$subject" '
                .identities[] | select(.subject == $subject) | {subject, login, uid}
            ' "$stage/observations" > "$stage/operator" &&
                lemper_exec install -o 0 -g 0 -m 0600 -- "$stage/operator" \
                    "$stage/current/account-operators/$subject.json" || return 1
            lemper_panel_publication_stack_dashboard "$tree" "$stage" "$enrollment" "$subject" "$admin_gid" ||
                return 1
        fi
    done < "$stage/subjects"
    lemper_exec mv -T -- "$stage/current" "$current"
}

# The account adapter already holds the core and inventory store locks.
# Publish the primary snapshot last so a browser can only open a complete set.
function lemper_panel_publication_tenant_locked() (
    local tree="$1" subject="$2" uid="$3" site="${4:-}" store="$1/run/lemper-panel-inventory" stage current dir
    current="$store/current"
    lemper_directory_trusted "$current/tenant" && lemper_directory_trusted "$current/apps" &&
        lemper_directory_trusted "$current/workers" && lemper_directory_trusted "$current/tls" &&
        [[ -d "$current/tenant" && -d "$current/workers" ]] || return 1
    lemper_panel_publication_worker_owner "$current/workers/$uid.json" "$subject" "$uid" || return 4
    stage=$(lemper_exec mktemp -d "$store/.account-stage.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf --one-file-system -- "$stage"' EXIT
    lemper_panel_publication_build "$tree" "$stage" "$stage/next" "$subject" || return 1
    [[ -f "$stage/next/tenant/$subject.json" ]] || return 1
    if [[ -n "$site" ]]; then
        jq -e --arg site "$site" 'any(.grants[]; .id == $site and (.actions | index("site.read")) != null)' \
            "$stage/next/tenant/$subject.json" >/dev/null || return 1
    fi
    for dir in "$current/apps" "$current/tls"; do
        if [[ ! -d "$dir" ]]; then
            lemper_exec install -d -o 0 -g 0 -m 0700 -- "$dir" || return 1
        fi
    done
    # A reader can hold the old primary open while it reads a companion.
    # Withdraw it first so its final inode check fails throughout replacement.
    lemper_exec rm -f -- "$current/tenant/$subject.json" || return 1
    if [[ -f "$stage/next/workers/$uid.json" ]]; then
        lemper_exec mv -Tf -- "$stage/next/workers/$uid.json" "$current/workers/$uid.json" || return 1
    else
        lemper_exec rm -f -- "$current/workers/$uid.json" || return 1
    fi
    lemper_exec mv -Tf -- "$stage/next/tls/tenant.$subject.json" "$current/tls/tenant.$subject.json" &&
        lemper_exec mv -Tf -- "$stage/next/apps/$subject.json" "$current/apps/$subject.json" &&
        lemper_exec mv -Tf -- "$stage/next/tenant/$subject.dashboard.json" "$current/tenant/$subject.dashboard.json" &&
        lemper_exec mv -Tf -- "$stage/next/tenant/$subject.json" "$current/tenant/$subject.json"
)

# Do not overwrite or remove an existing manifest for a different subject.
function lemper_panel_publication_worker_owner() {
    local manifest="$1" subject="$2" uid="$3"
    [[ -e "$manifest" || -L "$manifest" ]] || return 0
    lemper_panel_publication_root_file "$manifest" && [[ "$(stat -c %s -- "$manifest")" -le 2097152 ]] &&
        jq -es --arg subject "$subject" --argjson uid "$uid" '
            length == 1 and (.[0] | .subject == $subject and .uid == $uid)
        ' "$manifest" >/dev/null
}

# The worker checks its manifest before committing a file operation.
function lemper_panel_publication_withdraw_locked() {
    local tree="$1" subject="$2" uid="$3" current="$1/run/lemper-panel-inventory/current"
    lemper_directory_trusted "$current/workers" && lemper_directory_trusted "$current/tenant" &&
        lemper_directory_trusted "$current/apps" && lemper_directory_trusted "$current/tls" || return 1
    local manifest="$current/workers/$uid.json"
    lemper_panel_publication_worker_owner "$manifest" "$subject" "$uid" || return 4
    lemper_exec rm -f -- "$manifest" "$current/tenant/$subject.json" "$current/tenant/$subject.dashboard.json" \
        "$current/apps/$subject.json" "$current/tls/tenant.$subject.json"
}

# A timer must never withdraw or republish primary grants. Skip busy ticks and
# replace each dashboard only when both the identity and grants still match.
function lemper_panel_reconcile_stack() (
    local tree="$1" store="$1/run/lemper-panel-inventory" lock="$1/run/lemper/operation.lock"
    local reconcile_lock="$1/run/lemper/reconcile.lock"
    local current="$store/current" stage="" fd="" inventory_fd="" reconcile_fd="" primary subject dashboard rc
    local DRYRUN=false
    umask 077
    [[ -d "$current/admin" ]] || return 0
    lemper_lock_path "$reconcile_lock" && exec {reconcile_fd}>>"$reconcile_lock" || return 1
    flock -n -E 5 "$reconcile_fd" || { [[ $? == 5 ]] && return 0; return 1; }
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    flock -n -E 5 "$fd" || { [[ $? == 5 ]] && return 0; return 1; }
    # Release the operation and inventory locks before the subshell closes reconcile_fd
    # so callers waiting on reconcile_lock can acquire operation.lock immediately.
    trap 'if [[ -n "$stage" ]]; then lemper_exec rm -rf --one-file-system -- "$stage"; fi
        if [[ -n "$inventory_fd" ]]; then flock -u "$inventory_fd" 2>/dev/null || true; fi
        flock -u "$fd" 2>/dev/null || true' EXIT
    lemper_directory_trusted "$store" && exec {inventory_fd}<"$store" || return 1
    flock -n -E 5 "$inventory_fd" || { [[ $? == 5 ]] && return 0; return 1; }
    lemper_directory_trusted "$current/admin" && lemper_directory_trusted "$current/account-operators" || return 1
    stage=$(lemper_exec mktemp -d "$store/.stack.XXXXXXXX") || return 1
    lemper_panel_publication_build "$tree" "$stage" "$stage/next" '' true || return 1
    rc=0
    for primary in "$current"/admin/*.json; do
        [[ -f "$primary" && "$primary" != *.dashboard.json ]] || continue
        subject="${primary##*/}"
        dashboard="${subject%.json}.dashboard.json"
        if ! cmp -s -- "$primary" "$stage/next/admin/$subject" ||
            ! cmp -s -- "$current/account-operators/$subject" "$stage/next/account-operators/$subject" ||
            [[ ! -f "$stage/next/admin/$dashboard" ]]; then
            lemper_exec rm -f -- "$current/admin/$dashboard" || return 1
            if jq -e 'any(.grants[]; .kind=="stack" and .name=="localhost" and (.actions | index("health.read")))' \
                "$primary" >/dev/null; then rc=1; fi
            continue
        fi
        lemper_exec mv -Tf -- "$stage/next/admin/$dashboard" "$current/admin/$dashboard" || return 1
    done
    return "$rc"
)

function lemper_panel_publish_inventory() (
    [[ $# == 1 && "$EUID" == 0 ]] || return 1
    local tree="$1" store="$1/run/lemper-panel-inventory" stage fd current
    # shellcheck disable=SC2034 # Used by the core execution and lock helpers.
    local DRYRUN=false LEMPER_OPERATION_LOCK="$1/run/lemper/operation.lock"
    umask 077
    lemper_directory_trusted "$store" || return 1
    if [[ ! -d "$store" ]]; then lemper_exec install -d -m 0711 -- "$store" || return 1; fi
    # Lifecycle holds the core lock while taking this store lock. Core acquisition below is nonblocking.
    exec {fd}<"$store" && flock "$fd" || return 1
    current="$store/current"
    if [[ -e "$current" || -L "$current" ]]; then
        lemper_directory_trusted "$current" &&
            lemper_exec chmod 0000 -- "$current" && lemper_exec rm -rf --one-file-system -- "$current" || return 1
    fi
    stage=$(lemper_exec mktemp -d "$store/.stage.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf --one-file-system -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    lemper_with_lock lemper_panel_publication_build "$tree" "$stage" "$current"
)

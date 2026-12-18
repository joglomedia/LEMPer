#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Application Deployment                                     |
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

function lemper_panel_deploy_installation() {
    local fence="$1/var/lib/lemper-panel-installation" token
    lemper_directory_trusted "${fence%/*}" && lemper_panel_publication_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        IFS= read -r token < "$fence" && [[ "$token" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$token"
}

# The site parent names both sides of the rename and must remain outside tenant control.
function lemper_panel_deploy_target() (
    local tree="$1" subject="$2" site="$3" target public="$1/var/www/lemper-panel-projects/$3/public"
    export LC_ALL=C TZ=UTC0
    [[ "$site" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 3
    target=$(lemper_panel_apps_deploy_site "$tree" "$subject" "$site") || return "$?"
    lemper_directory_trusted "${public%/*}" && [[ -d "$public" && ! -L "$public" ]] || return 4
    jq -ecS --arg subject "$subject" --arg site "$site" --arg public "$public" \
        --arg uid "$(stat -c %u -- "$public")" '
        select(.subject == $subject and .site == $site and .root == $public and (.uid | type == "number" and . > 0) and
            (.uid | tostring) == $uid and (.fingerprint | test("\\A[0-9a-f]{64}\\z")))
    ' <<< "$target" || return 4
)

function lemper_panel_deploy_empty_id() {
    local public="$1" entries
    [[ -d "$public" && ! -L "$public" ]] &&
        entries=$(find "$public" -mindepth 1 -maxdepth 1 -printf x -quit) && [[ -z "$entries" ]] || return 1
    LC_ALL=C TZ=UTC0 stat -c '%d:%i:%w:%u:%g:%a:%z' -- "$public"
}

# This identity survives the publication rename and tenant writes to the deployed directory.
function lemper_panel_deploy_project_id() {
    [[ -d "$1" && ! -L "$1" ]] && LC_ALL=C TZ=UTC0 stat -c '%d:%i:%w:%u' -- "$1"
}

function lemper_panel_deploy_private_stage() {
    lemper_directory_trusted "$1" && [[ -d "$1" && "$(stat -c '%u:%g:%a' -- "$1")" == 0:0:700 ]]
}

# Publish by renaming to the exact destination. The kernel rejects a nonempty
# directory or a cross-mount move. Stock Ubuntu 26.04 supplies GNU mv with --no-copy.
function lemper_panel_deploy_rename_dir() {
    local source="$1" destination="$2"
    if type -P rename.ul >/dev/null; then
        lemper_exec rename.ul -- "$source" "$destination" "$source"
    else
        lemper_exec mv --no-copy -T -- "$source" "$destination"
    fi
}

# Only called inside a private stage. Hash paths, types, ownership, modes and file bytes.
function lemper_panel_deploy_tree_digest() (
    set -o pipefail
    local unsafe
    unset TAR_OPTIONS
    cd -P -- "$1" || return 1
    unsafe=$(find . \( \( ! -type d ! -type f \) -o \( -type f -links +1 \) \) -printf x -quit) || return 1
    [[ -z "$unsafe" ]] || return 1
    LC_ALL=C tar --sort=name --numeric-owner --mtime=@0 --format=gnu -cf - . | sha256sum | cut -d ' ' -f 1
)

function lemper_panel_deploy_check_php() (
    local target="$1" php nobody_uid
    php=$(jq -er '.runtime | capture("^php@(?<v>8\\.[2-5])$").v' <<< "$target") &&
        nobody_uid=$(id -u nobody) && [[ "$nobody_uid" != 0 && "$nobody_uid" != "$(jq -er '.uid' <<< "$target")" ]] || return 1
    cd / || return 1
    # sudo closes inherited descriptors. The probe sees the FPM ini and system extensions
    # for this version, with no project, tenant code or caller-controlled PHP environment.
    lemper_site_release_check_extensions snappymail "$php" sudo -n -u nobody -- /usr/bin/env -i \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin PHPRC="/etc/php/$php/fpm/php.ini" PHP_INI_SCAN_DIR="/etc/php/$php/fpm/conf.d" </dev/null >/dev/null
)

# Fetch only the current stable SnappyMail distribution selected by core release metadata.
# Extraction runs inside an unpublished, root-only tree. No tenant process handles its bytes.
function lemper_panel_deploy_build() {
    local work="$1" target="$2" project="$1/next/project" repository spec version url digest kind prefix actual uid gid login path
    local -a fetch=(curl --disable -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 20)
    lemper_load_module services/site/releases && lemper_load_module services/site/release_archive &&
        lemper_load_module services/site/applications && lemper_panel_deploy_check_php "$target" || return 1
    repository=$(lemper_site_release_repository snappymail) &&
        lemper_exec "${fetch[@]}" --max-filesize 2097152 -H 'Accept: application/vnd.github+json' \
            -o "$work/upstream.json" "https://api.github.com/repos/$repository/releases/latest" &&
        spec=$(lemper_site_release_spec snappymail "$work/upstream.json") &&
        IFS='|' read -r version url digest kind prefix <<< "$spec" || return 1
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$digest" =~ ^[0-9a-f]{64}$ && "$kind:$prefix" == tar:- ]] &&
        lemper_exec "${fetch[@]}" --max-filesize 2147483648 -o "$work/package" "$url" &&
        actual=$(sha256sum < "$work/package") && [[ "${actual%% *}" == "$digest" ]] || return 1
    lemper_exec install -d -m 0700 -o root -g root -- "$work/next" &&
        lemper_exec chmod 00700 -- "$work/next" && lemper_exec mkdir -m 0700 -- "$project" &&
        TMPDIR="$work" lemper_site_release_unpack "$kind" "$work/package" "$project" "$prefix" &&
        lemper_site_application_check_files snappymail "$project" &&
        [[ -s "$project/snappymail/v/$version/include.php" ]] || return 1

    printf 'snappymail|%s|%s\n' "$version" "$digest" > "$project/.lemper-release" &&
        printf 'published-sha256\n' > "$project/.lemper-integrity" &&
        lemper_exec chmod 0600 -- "$project/.lemper-release" "$project/.lemper-integrity" || return 1
    for path in "$project/data" "$project"/.env "$project"/.env.*; do
        [[ ! -e "$path" ]] || lemper_exec chmod -R go-rwx -- "$path" || return 1
    done
    login=$(jq -er '.login' <<< "$target") && uid=$(jq -er '.uid' <<< "$target") &&
        [[ "$(id -u -- "$login")" == "$uid" ]] && gid=$(id -g -- "$login") &&
        lemper_exec chmod 0755 -- "$project" && lemper_exec chown -R -- "+$uid:+$gid" "$project" || return 1
    jq -nc --arg version "$version" --arg sha256 "$digest" '{application:"snappymail",$version,$sha256}'
}

# The core operation lock is held by the CLI; take the same publication lock as the apps gateway.
function lemper_panel_stage_snappymail() (
    set -o pipefail
    umask 077
    local tree="$1" subject="$2" site="$3" inventory="$1/run/lemper-panel-inventory" inventory_fd token
    local target public parent stage work destination project digest nonce release verified published=false
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 1
    lemper_directory_trusted "$inventory" && [[ -d "$inventory" ]] && exec {inventory_fd}<"$inventory" &&
        flock -n "$inventory_fd" || return 1
    target=$(lemper_panel_deploy_target "$tree" "$subject" "$site") && public=$(jq -er '.root' <<< "$target") &&
        token=$(lemper_panel_deploy_installation "$tree") && destination=$(lemper_panel_deploy_empty_id "$public") || return 1
    parent="${public%/*}"
    stage="$parent/.stage"
    [[ ! -e "$tree/var/lib/lemper-panel-apps/$site.deploy.pending" ]] || return 1
    if [[ -e "$stage" || -L "$stage" ]]; then
        lemper_panel_deploy_private_stage "$stage" && lemper_panel_publication_private_file "$stage/release.json" &&
            jq -e --arg public "$public" '.target.root == $public and .application == "snappymail"' \
                "$stage/release.json" >/dev/null || return 1
    fi
    work=$(lemper_exec mktemp -d -- "$parent/.stage-build.XXXXXXXX") || return 1
    trap 'lemper_panel_deploy_clean_build "$work" "$stage" "$published"' EXIT
    release=$(lemper_panel_deploy_build "$work" "$target") &&
        project=$(lemper_panel_deploy_project_id "$work/next/project") &&
        digest=$(lemper_panel_deploy_tree_digest "$work/next/project") && nonce=$(openssl rand -hex 16) &&
        jq -ncS --argjson release "$release" --argjson target "$target" --arg installation "$token" \
            --arg destination "$destination" --arg project "$project" --arg digest "$digest" --arg nonce "$nonce" \
            '$release + {$installation,$target,$destination,$project,$digest,$nonce}' > "$work/next/release.json" &&
        lemper_exec chown -- root:root "$work/next/release.json" && lemper_exec chmod 0600 -- "$work/next/release.json" &&
        sync -f -- "$work" || return 1
    verified=$(lemper_panel_deploy_target "$tree" "$subject" "$site") && [[ "$verified" == "$target" ]] &&
        [[ "$(lemper_panel_deploy_empty_id "$public")" == "$destination" ]] || return 1
    if [[ -d "$stage" ]]; then
        lemper_panel_deploy_rename_dir "$stage" "$work/previous" || return 1
    fi
    lemper_panel_deploy_rename_dir "$work/next" "$stage" && sync -- "$parent" || return 1
    published=true
    jq -c '{application,version}' <<< "$release"
)

function lemper_panel_deploy_clean_build() {
    local work="$1" stage="$2" published="$3"
    if [[ -d "$work/previous" && "$published" == false ]]; then
        if [[ -e "$stage" || -L "$stage" ]] ||
            ! lemper_panel_deploy_rename_dir "$work/previous" "$stage"; then
            error "Previous private release retained under $work. Restore it before restaging."
            return 1
        fi
        sync -- "${stage%/*}" || return 1
    fi
    lemper_exec rm -rf --one-file-system -- "$work"
}

# Compare the protected receipt to live authority and the two reviewed directory incarnations.
function lemper_panel_deploy_release() {
    local target="$1" installation="$2" public stage project destination receipt revision
    public=$(jq -er '.root' <<< "$target") || return 1
    stage="${public%/*}/.stage"
    lemper_panel_deploy_private_stage "$stage" && lemper_panel_publication_private_file "$stage/release.json" &&
        [[ "$(stat -c %s -- "$stage/release.json")" -le 8192 ]] &&
        project=$(lemper_panel_deploy_project_id "$stage/project") &&
        destination=$(lemper_panel_deploy_empty_id "$public") || return 4
    receipt=$(jq -cesS --argjson target "$target" --arg installation "$installation" \
        --arg project "$project" --arg destination "$destination" '
        def hash: type == "string" and test("\\A[0-9a-f]{64}\\z");
        select(length == 1) | .[0] | select(.application == "snappymail" and .target == $target
            and .installation == $installation and .project == $project and .destination == $destination
            and (.version | test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z")) and (.sha256 | hash) and (.digest | hash)
            and (.nonce | test("\\A[0-9a-f]{32}\\z")))' "$stage/release.json") || return 4
    revision=$(lemper_panel_apps_digest "$receipt") || return 1
    jq -c --arg revision "$revision" '. + {$revision}' <<< "$receipt"
}

function lemper_panel_deploy_preview() {
    local tree="$1" subject="$2" site="$3" target token release
    target=$(lemper_panel_deploy_target "$tree" "$subject" "$site") || return "$?"
    [[ ! -e "$tree/var/lib/lemper-panel-apps/$site.deploy.pending" ]] || return 4
    token=$(lemper_panel_deploy_installation "$tree") && release=$(lemper_panel_deploy_release "$target" "$token") || return 4
    jq -c '{application,version,revision}' <<< "$release"
}

# Publish the replay record as a unit before reserving the site. A prepared record
# without a reservation has made no changes and must still pass a full fresh review.
function lemper_panel_deploy_prepare_job() (
    local directory="$1" destination="$2" input="$3" receipt="$4" work
    work=$(lemper_exec mktemp -d -- "$directory/.deploy.XXXXXXXX") || return 1
    trap 'if [[ -d "$work" ]]; then rm -r -- "$work"; fi' EXIT
    jq -nc --argjson request "$input" --argjson release "$receipt" '{$request,$release}' > "$work/deploy.json" &&
        printf 'prepared\n' > "$work/phase" && lemper_exec chmod 0600 -- "$work/deploy.json" "$work/phase" &&
        sync -f -- "$work" &&
        lemper_exec mv -T -- "$work" "$destination" && sync -- "$directory"
)

function lemper_panel_deploy_finish() {
    local phase="$1"
    if [[ "$(< "$job/phase")" != "$phase" ]]; then lemper_panel_app_note "$job/phase" "$phase" || return 1; fi
    if [[ "$phase" != recovery_required && -f "$pending" && "$(< "$pending")" == "$request_id" ]]; then
        lemper_exec rm -- "$pending" && sync -- "$state_dir" || return 1
    fi
    [[ "$phase" != conflict ]] || return 4
    jq -c --arg state "$phase" '{site:.target.site,application,version,$state}' <<< "$release"
}

# Called with both locks held. Replay relies only on the private journal, live authority and
# the directory inode. Tenant-writable PHP files and release markers are never replay evidence.
function lemper_panel_deploy_job() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site request_id job pending target public stage release phase snapshot candidate verified current digest new=false
    IFS=$'\t' read -r site request_id < <(jq -r '[.site,.request_id]|@tsv' <<< "$request") || return 3
    job="$state_dir/$request_id"
    pending="$state_dir/$site.deploy.pending"
    target=$(lemper_panel_deploy_target "$tree" "$subject" "$site") || return "$?"
    jq -e --argjson request "$request" '.generation == $request.generation' <<< "$target" >/dev/null || return 4
    public=$(jq -er '.root' <<< "$target") || return 1
    stage="${public%/*}/.stage"

    if [[ -d "$job" ]]; then
        lemper_panel_publication_private_file "$job/deploy.json" || return 4
        release=$(jq -ecS --argjson request "$request" --arg installation "$installation" --argjson target "$target" '
            select(.request == $request) | .release | select(.installation == $installation and .target == $target)
        ' "$job/deploy.json") || return 4
        phase=$(< "$job/phase") || return 1
    else
        [[ ! -e "$pending" ]] || return 5
        release=$(lemper_panel_deploy_release "$target" "$installation") || return "$?"
        jq -e --argjson request "$request" '.revision == $request.revision' <<< "$release" >/dev/null || return 4
        new=true
        phase=prepared
    fi
    candidate=$(jq -er '.project' <<< "$release") || return 1
    current=$(lemper_panel_deploy_project_id "$public") || return 4
    case "$phase" in
        conflict) lemper_panel_deploy_finish conflict; return "$?" ;;
        deployed)
            [[ "$current" == "$candidate" ]] || return 4
            lemper_panel_deploy_finish deployed; return "$?" ;;
        applying|recovery_required)
            [[ -f "$pending" && "$(< "$pending")" == "$request_id" ]] || return 4
            if lemper_panel_deploy_private_stage "$stage" &&
                [[ "$current" == "$candidate" && ! -L "$stage/project" && ! -e "$stage/project" ]]; then
                sync -- "$stage" "${public%/*}" || return 1
                lemper_panel_deploy_finish deployed; return "$?"
            fi
            if ! lemper_panel_deploy_private_stage "$stage" ||
                [[ "$(lemper_panel_deploy_project_id "$stage/project")" != "$candidate" ]]; then
                lemper_panel_deploy_finish recovery_required; return "$?"
            fi ;;
        prepared)
            if [[ -e "$pending" && "$(< "$pending")" != "$request_id" ]]; then return 5; fi ;;
        *) return 1 ;;
    esac

    # Only the protected project is hashed. It never shares a tenant-accessible ancestor
    # or file descriptor before publication. Compare the review after that potentially long read.
    if ! snapshot=$(lemper_panel_deploy_release "$target" "$installation") ||
        ! jq -e --argjson expected "$release" '. == $expected' <<< "$snapshot" >/dev/null ||
        ! digest=$(lemper_panel_deploy_tree_digest "$stage/project") ||
        [[ "$digest" != "$(jq -er '.digest' <<< "$release")" ]]; then
        if [[ "$new" == true ]]; then return 4; fi
        lemper_panel_deploy_finish conflict; return "$?"
    fi
    if [[ ! -e "$pending" && ! -L "$pending" ]]; then
        local owner domain
        # shellcheck disable=SC2034 # Read by shared hosting capacity drivers.
        local LEMPER_HOSTING_TREE="$tree" LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting"
        # shellcheck disable=SC2034 # App capacity uses the same site roots as the core CLI.
        local LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" LEMPER_NGINX_DIR="$tree/etc/nginx"
        IFS=$'\t' read -r owner domain < <(jq -r '[.login,.domain] | @tsv' <<< "$target") || return 4
        lemper_load_module services/hosting/plans && lemper_load_module services/hosting/sites &&
            lemper_load_module services/hosting/apps &&
            lemper_hosting_app_admit "$owner" "$domain" / panel || return "$?"
    fi
    if [[ "$new" == true ]]; then
        lemper_panel_deploy_prepare_job "$state_dir" "$job" "$request" "$release" || return 1
    fi
    lemper_panel_app_note "$pending" "$request_id" && lemper_panel_app_note "$job/phase" applying || return 1
    if ! verified=$(lemper_panel_deploy_target "$tree" "$subject" "$site") || [[ "$verified" != "$target" ]] ||
        ! snapshot=$(lemper_panel_deploy_release "$verified" "$installation") ||
        ! jq -e --argjson expected "$release" '. == $expected' <<< "$snapshot" >/dev/null; then
        lemper_panel_deploy_finish conflict; return "$?"
    fi

    if ! lemper_panel_deploy_rename_dir "$stage/project" "$public"; then
        if [[ "$(lemper_panel_deploy_project_id "$stage/project")" == "$candidate" ]]; then
            lemper_panel_deploy_finish conflict
        else
            lemper_panel_deploy_finish recovery_required
        fi
        return "$?"
    fi
    sync -- "$stage" "${public%/*}" || return 1
    [[ "$(lemper_panel_deploy_project_id "$public")" == "$candidate" ]] || {
        lemper_panel_deploy_finish recovery_required; return "$?"
    }
    lemper_panel_deploy_finish deployed
}

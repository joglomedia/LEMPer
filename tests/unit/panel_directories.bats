#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_publication_helper.bash
. "$BATS_TEST_DIRNAME/panel_publication_helper.bash"

directory_exports() {
    media="${1:-$tree/customer media}"
    media_export="$tree/srv/lemper-panel-files/daemon/dir-media"
    site_export="${media_export%/*}/site-alice"
    snapshot="$current/tenant/person-alice.json"
    worker="$current/workers/$alice_uid.json"
    media_mount_mode=ro
    mapped=true
    mkdir -p "$media" "$media_export" "$site_export"
    chown daemon "$media"
    chmod 0700 "$tree/srv/lemper-panel-files"
    rm "$tree/etc/lemper/sites/unlisted.example.conf" "$tree/etc/nginx/sites-available/unlisted.example.conf"
    local dev ino
    dev=$(stat -c %d -- "$media")
    ino=$(stat -c %i -- "$media")
    # shellcheck disable=SC2016 # Pass the literal jq expressions and their arguments separately.
    edit_json "$bindings" --arg root "$media" --arg dev "$dev" --arg ino "$ino" '
        .resources += [{id:"dir-media",kind:"directory",key:"Customer media",owner:"person-alice",$root,$dev,$ino}]'
    # shellcheck disable=SC2016
    edit_json "$enrollment" --arg root "$media" '
        .resources += [{id:"dir-media",kind:"directory",key:"Customer media",owner:"person-alice",$root,
                        generation:7,actions:["files.list","files.download"]}]'
}

# Model the operator's mount namespace without mount privileges. The installed
# HTTPS test provisions real read-only binds and uses the per-UID systemd worker.
stat() {
    local path="${*: -1}"
    if [[ "$path" == "${site_export:-}" ]]; then path="$webroot"; fi
    if [[ "$path" == "${media_export:-}" && "${mapped:-false}" == true ]]; then path="$media"; fi
    command stat "${@:1:$#-1}" "$path"
}

findmnt() {
    case "$*" in
        "-rn -o VFS-OPTIONS --mountpoint ${media_export:-}") printf '%s,relatime\n' "$media_mount_mode" ;;
        "-rn -o VFS-OPTIONS --mountpoint ${site_export:-}") printf 'ro,relatime\n' ;;
        '--json --list -o TARGET,FSROOT,MAJ:MIN,VFS-OPTIONS,FS-OPTIONS')
            command findmnt "$@" | jq --arg target "$media_export" --arg fsroot "$(lemper_panel_publication_fsroot "$media")" \
                --arg device "$(stat -c '%Hd:%Ld' "$media")" --arg mode "$media_mount_mode" --argjson extra "${nested_mount:-null}" '
                .filesystems += [{$target,$fsroot,"maj:min":$device,"vfs-options":$mode}, ($extra // empty)]' ;;
        *) command findmnt "$@" ;;
    esac
}

directory_denied() {
    lemper_panel_publish_inventory "$tree"
    jq -e 'all(.grants[]; .id != "dir-media")' "$snapshot"
    jq -e 'all(.sites[]; .id != "dir-media")' "$worker"
}

@test "directory publication joins an independent pin and read-only export and revokes only the removed grant" {
    directory_exports
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[] | select(.id == "dir-media") | . == {id:"dir-media",kind:"directory",name:"Customer media",
           generation:7,actions:["files.list","files.download"]}' "$snapshot"
    jq -e --arg dev "$(stat -c %d -- "$media")" --arg ino "$(stat -c %i -- "$media")" '
        .sites[] | select(.id == "dir-media") | . == {id:"dir-media",kind:"directory",generation:7,
            actions:["files.list","files.download"],$dev,$ino}' "$worker"
    jq -e 'all(.sites[]; .id != "dir-media")' "$current/tenant/person-alice.dashboard.json"
    jq -e 'all(.grants[]; .id != "dir-media")' "$current/tenant/person-bob.json"
    [[ "$(stat -c '%u:%g:%a' "$worker")" == "0:$(id -g daemon):640" ]]
    edit_json "$enrollment" '(.resources[] | select(.id == "dir-media")) |= (.generation += 1 | .actions = ["files.list"])'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[] | select(.id == "dir-media") | .generation == 8 and .actions == ["files.list"]' "$worker"
    edit_json "$bindings" '.resources |= map(select(.id != "dir-media"))'
    directory_denied
    jq -e '.sites | length == 1 and .[0].id == "site-alice"' "$worker"
}

@test "directory publication rejects stale or missing pins, unverified exports and foreign owners" {
    directory_exports
    media_mount_mode=rw
    directory_denied
    media_mount_mode=ro
    mapped=false
    directory_denied
    mapped=true
    mv "$media" "$media.old"
    mkdir "$media" && chown daemon "$media"
    directory_denied
    rmdir "$media" && mv "$media.old" "$media"
    chown bin "$media"
    directory_denied
    chown daemon "$media"
    edit_json "$bindings" '(.resources[] | select(.id == "dir-media")) |= del(.dev,.ino)'
    directory_denied
    jq -e 'any(.sites[]; .id == "site-alice")' "$worker"
    edit_json "$enrollment" '(.resources[] | select(.id == "dir-media")).actions += ["files.write"]'
    run lemper_panel_publish_inventory "$tree"
    [[ "$status" != 0 && ! -e "$current" ]]
}

@test "unenrolled site app and directory bindings reserve equal ancestor and child roots" {
    directory_exports
    local kind root
    mkdir "$media/nested"
    for kind in site app directory; do
        case "$kind" in
            site) root="$media/nested" ;;
            app) root="$media" ;;
            directory) root="$tree" ;;
        esac
        # shellcheck disable=SC2016 # The expression uses jq arguments.
        edit_json "$bindings" --arg root "$root" --arg kind "$kind" '
            .resources += [{id:"unlisted", $kind,
                key:(if $kind == "app" then "other.test/store" else "other.test" end),owner:"person-bob",$root}]'
        directory_denied
        edit_json "$bindings" '.resources |= map(select(.id != "unlisted"))'
    done
    # A stale second binding to this inode remains ambiguous even if its path
    # now resolves to a different, non-overlapping directory.
    mkdir "$tree/other"
    # shellcheck disable=SC2016 # The path is a jq argument.
    edit_json "$bindings" --arg path "$tree/other" '
        .resources += [(.resources[] | select(.id == "dir-media")) + {id:"stale",key:"Other",root:$path}]'
    directory_denied
    edit_json "$bindings" '.resources |= map(select(.id != "stale"))'
    # A registered app can exist without any corresponding binding.
    record_app "$media/nested" daemon
    directory_denied
    jq -e 'any(.sites[]; .id == "site-alice")' "$worker"
}

@test "a directory bind inside an unrelated registered webroot withholds both file grants" {
    directory_exports
    local fsroot
    fsroot=$(lemper_panel_publication_fsroot "$media")
    nested_mount=$(jq -nc --arg target "$webroot/mounted" --arg fsroot "$fsroot" --arg device "$(stat -c '%Hd:%Ld' "$media")" '
        {$target,$fsroot,"maj:min":$device}')
    directory_denied
    jq -e '.sites == []' "$worker"
    jq -e '.grants | length == 1 and .[0].actions == ["site.read"]' "$snapshot"
}

@test "a reviewed custom root cannot expose the login home including through an alternate path" {
    directory_exports
    local fixture_home="$media" pin
    pin=$(stat -c '%d:%i' "$media")
    # shellcheck disable=SC2329 # The directory verifier looks up the current login.
    getent() { printf 'daemon:x:%s:1::%s:/bin/false\n' "$alice_uid" "$fixture_home"; }
    run lemper_panel_publication_directory "$tree" "$media" daemon "$alice_uid" "$pin"
    [[ "$status" != 0 ]]
    fixture_home="$media/nested"
    mkdir "$fixture_home"
    run lemper_panel_publication_directory "$tree" "$media" daemon "$alice_uid" "$pin"
    [[ "$status" != 0 ]]
    fixture_home="$tree/other name"
    ln -s "$media" "$fixture_home"
    run lemper_panel_publication_directory "$tree" "$media" daemon "$alice_uid" "$pin"
    [[ "$status" != 0 ]]
    rm "$fixture_home" && mkdir "$fixture_home"
    lemper_panel_publication_directory "$tree" "$media" daemon "$alice_uid" "$pin"
}

@test "only the protected legacy storage tree for this Unix login can be published under usr" {
    local app="$tree/usr/share/nginx/html/lcp/filemanager" path pin
    directory_exports "$app/storage/daemon"
    lemper_panel_publish_inventory "$tree"
    jq -e 'any(.sites[]; .id == "dir-media" and .kind == "directory")' "$worker"
    chmod 0775 "$app/storage"
    directory_denied
    chmod 0755 "$app/storage"
    getent() { command getent "$@"; }
    mkdir "$media/customer documents"
    chown daemon "$media/customer documents"
    pin=$(stat -c '%d:%i' -- "$media/customer documents")
    lemper_panel_publication_directory "$tree" "$media/customer documents" daemon "$alice_uid" "$pin"
    chown bin "$media"
    run lemper_panel_publication_directory "$tree" "$media/customer documents" daemon "$alice_uid" "$pin"
    [[ "$status" != 0 ]]
    for path in "$app" "$app/storage" "$app/config" "$app/.git" "$app/storage/bin" "$tree/usr/bin"; do
        mkdir -p "$path" && chown daemon "$path"
        pin=$(stat -c '%d:%i' -- "$path")
        run lemper_panel_publication_directory "$tree" "$path" daemon "$alice_uid" "$pin"
        [[ "$status" != 0 ]]
        chown root "$path"
    done
}

#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_publication_helper.bash
. "$BATS_TEST_DIRNAME/panel_publication_helper.bash"

use_direct_export() {
    local export="$tree/srv/lemper-panel-files/daemon/site-alice"
    rm -- "$tree/etc/lemper/sites/unlisted.example.conf" "$tree/etc/nginx/sites-available/unlisted.example.conf"
    mkdir -p "${export%/*}"
    chmod 0700 "$tree/srv/lemper-panel-files"
    mv -T -- "$webroot" "$export"
    webroot="$export"
    record_site alice.example daemon "$webroot"
    # shellcheck disable=SC2016 # The expression expands jq's path argument.
    edit_json "$enrollment" --arg path "$webroot" '.resources[0].root = $path'
    # shellcheck disable=SC2016 # The expression expands jq's path argument.
    edit_json "$bindings" --arg path "$webroot" '.resources[0].root = $path'
}

use_workspace_export() {
    workspace_source="$tree/workspaces/alice site"
    write_export="$tree/srv/lemper-panel-write/daemon/site-alice"
    read_export="$tree/srv/lemper-panel-files/daemon/site-alice"
    rm -- "$tree/etc/lemper/sites/unlisted.example.conf" "$tree/etc/nginx/sites-available/unlisted.example.conf"
    mkdir -p "$workspace_source/private" "$write_export"/{public,private} "$read_export"
    chmod 0700 "$tree/srv/lemper-panel-write" "$tree/srv/lemper-panel-files" "$workspace_source/private"
    chown daemon "$workspace_source/private"
    mv -T -- "$webroot" "$workspace_source/public"
    webroot="$workspace_source/public"
    record_site alice.example daemon "$webroot"
    # shellcheck disable=SC2016 # Both expressions expand jq's path argument.
    edit_json "$enrollment" --arg path "$webroot" '.resources[0] |= (.root = $path | .actions += ["files.write"])'
    # shellcheck disable=SC2016
    edit_json "$bindings" --arg path "$webroot" '.resources[0].root = $path'
    workspace_fsroot=$(lemper_panel_publication_fsroot "$workspace_source")
    workspace_device=$(command stat -c '%Hd:%Ld' -- "$workspace_source")
    write_options=rw
    read_options=ro
    mounted_fsroot="$workspace_fsroot"
    write_bound=true
    extra_mount=''
    extra_fsroot=''
    stat() {
        local path="${*: -1}"
        case "$path" in
            "$read_export") path="$webroot" ;;
            "$write_export"|"$write_export/"*)
                if [[ "$write_bound" == true ]]; then path="$workspace_source${path#"$write_export"}"; fi ;;
        esac
        command stat "${@:1:$#-1}" "$path"
    }
    findmnt() {
        if [[ "$*" == "-rn -o VFS-OPTIONS --mountpoint $read_export" ]]; then
            printf '%s,relatime\n' "$read_options"
        elif [[ "$*" == '--json --list -o TARGET,FSROOT,MAJ:MIN,VFS-OPTIONS,FS-OPTIONS' ]]; then
            command findmnt "$@" | jq --arg write "$write_export" --arg read "$read_export" \
                --arg vfs "$write_options" --arg fsroot "$mounted_fsroot" --arg device "$workspace_device" \
                --arg public "$workspace_fsroot/public" --arg extra "$extra_mount" --arg extra_root "$extra_fsroot" '
                .filesystems += [
                    {target:$write, fsroot:$fsroot, "maj:min":$device, "vfs-options":$vfs, "fs-options":"rw"},
                    {target:$read, fsroot:$public, "maj:min":$device, "vfs-options":"ro", "fs-options":"rw"}
                ] + (if $extra == "" then [] else [{target:$extra, fsroot:$extra_root, "maj:min":$device}] end)
            '
        else
            command findmnt "$@"
        fi
    }
}

expect_read_only_workspace() {
    jq -e '.grants[0].actions == ["site.read","files.list","files.download"]' "$current/tenant/person-alice.json"
    jq -e '.sites[0].actions == ["site.read","files.list","files.download"] and (.sites[0] | has("workspace") | not)' \
        "$current/workers/$alice_uid.json"
}

bind_local_stack() {
    edit_json "$bindings" '.resources += [{id:"stack-host", kind:"stack", key:"localhost", owner:"person-ops"}]'
}

site_status_fixture() {
    lemper_load_module services/panel/site-status
    dashboard="$current/tenant/person-alice.dashboard.json"
    state="$tree/etc/lemper/sites/alice.example.conf"
    fence="$tree/var/lib/lemper-panel-installation"
    receipts="$tree/var/lib/lemper-panel-site-backups"
    receipt="$receipts/site-alice.json"
    mkdir -p "${receipts%/*}"
    mkdir -m 0700 "$receipts"
    printf '%064d\n' 17 > "$fence"
    chmod 0644 "$fence"
}

locked_site_binding() {
    # shellcheck disable=SC2034 # Read by the lock helper.
    local LEMPER_OPERATION_LOCK="$lock"
    lemper_with_lock lemper_panel_site_backup_binding "$tree" "$1"
}

record_site_backup() {
    local site="$1" binding
    binding=$(locked_site_binding "$site") || return 1
    (umask 077; jq -n --argjson binding "$binding" \
        '{version:1,$binding,backed_up_at:1700000000,verified_at:1700000010}' > "$receipts/$site.json")
}

record_restorable_site_backup() {
    local site="$1" binding snapshot
    binding=$(locked_site_binding "$site") || return 1
    snapshot=$(printf '%064d' 5)
    (umask 077; jq -n --argjson binding "$binding" --arg snapshot "$snapshot" \
        '{version:2,$binding,$snapshot,backed_up_at:1700000000,verified_at:1700000010}' > "$receipts/$site.json")
}

record_multi_site_backup() {
    local site="$1" binding newest older
    binding=$(locked_site_binding "$site") || return 1
    newest=$(printf '%064d' 7)
    older=$(printf '%064d' 6)
    (umask 077; jq -n --argjson binding "$binding" --arg newest "$newest" --arg older "$older" '
        {version:3,$binding,snapshot:$newest,backed_up_at:1700000100,verified_at:1700000110,
         recovery_points:[{snapshot:$newest,backed_up_at:1700000100,verified_at:1700000110},
                          {snapshot:$older,backed_up_at:1700000000,verified_at:1700000010}]}' \
        > "$receipts/$site.json")
}

@test "optional site status fields follow independent grants and preserve the file worker manifest" {
    use_direct_export
    site_status_fixture
    sed -i 's/^DATABASE=.*/DATABASE=app_a1/' "$state"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | keys == ["generation","id","runtime"]' "$dashboard"
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]

    edit_json "$enrollment" '.resources[0].actions += ["site.database.read","site.app.deploy"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .database == "app_a1" and (has("backup") | not)' "$dashboard"
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
    edit_json "$enrollment" '.resources[0].actions += ["site.backup.read"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .database == "app_a1" and has("backup") and .backup == null' "$dashboard"
    record_site_backup site-alice
    jq -e --arg root "$webroot" --argjson uid "$alice_uid" --arg dev "$(stat -c %d "$webroot")" \
        --arg ino "$(stat -c %i "$webroot")" --arg installation "$(cat "$fence")" '
        .binding == {site:"site-alice",domain:"alice.example",subject:"person-alice",login:"daemon",
                     $uid,generation:5,$root,$dev,$ino,$installation}' "$receipt"
    edit_json "$enrollment" '.resources[0].actions -= ["site.database.read"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .backup == {backed_up_at:1700000000,verified_at:1700000010} and (has("database") | not)' "$dashboard"
    jq -e '.sites[0].actions == ["site.read","files.list","files.download"]' "$current/workers/$alice_uid.json"
    jq -e '.grants[0] | keys == ["actions","generation","id","kind","name"]' "$current/tenant/person-alice.json"
    jq -e '.sites == []' "$current/tenant/person-bob.dashboard.json"
}

@test "database projection rejects conflicting and untrusted core metadata without withdrawing file access" {
    use_direct_export
    site_status_fixture
    local legacy="$tree/etc/lemper/vhost.d" other="$tree/etc/lemper/sites/unlisted.example.conf"
    edit_json "$enrollment" '.resources[0].actions += ["site.database.read"]'
    mkdir -m 0700 "$legacy"
    (umask 077; printf '[alice.example]\nAPP_DB_NAME="app_a1"\nAPP_DB_PASS=synthetic\n' > "$legacy/alice.example.conf")
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | has("database") and .database == null' "$dashboard"
    sed -i 's/^DATABASE=.*/DATABASE=app_a1/' "$state"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && "$output" == $'alice.example\tapp_a1' ]]

    cp "$state" "$other"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && -z "$output" ]]
    rm -- "$other"
    cp "$legacy/alice.example.conf" "$legacy/legacy.example.conf"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && -z "$output" ]]
    printf 'APP_DB_\000NAME=app_a1\n' > "$legacy/legacy.example.conf"
    run lemper_panel_site_databases "$tree"
    [[ "$status" != 0 && -z "$output" ]]
    rm -- "$legacy/legacy.example.conf"
    sed -i 's/app_a1/app_other/' "$legacy/alice.example.conf"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && -z "$output" ]]
    chmod 0660 "$legacy/alice.example.conf"
    run lemper_panel_site_databases "$tree"
    [ "$status" -ne 0 ]
    rm -- "$legacy/alice.example.conf"
    printf 'DATABASE=app_a1\n' >> "$state"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | has("database") and .database == null' "$dashboard"
    jq -e '.sites[0].actions == ["site.read","files.list","files.download"]' "$current/workers/$alice_uid.json"
    sed -i '/^DATABASE=/d' "$state"
    printf 'DATABASE=app_%060d\n' 1 >> "$state"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && "$output" == "$(printf 'alice.example\tapp_%060d' 1)" ]]
    sed -i '/^DATABASE=/s/$/1/' "$state"
    run lemper_panel_site_databases "$tree"
    [[ "$status" == 0 && -z "$output" ]]
    sed -i 's/^DATABASE=.*/DATABASE=invalid-name/' "$state"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .id == "site-alice" and has("database") and .database == null' "$dashboard"
    jq -e '.sites[0].actions == ["site.read","files.list","files.download"]' "$current/workers/$alice_uid.json"
}

@test "two customers sharing backup times require separate site bindings and receive only their own metadata" {
    site_status_fixture
    local bob_root="$tree/webroots/bob" bob_dashboard="$current/tenant/person-bob.dashboard.json"
    mkdir "$bob_root"
    record_site bob.example bin "$bob_root"
    sed -i 's/^DATABASE=.*/DATABASE=app_alice/' "$state"
    sed -i 's/^DATABASE=.*/DATABASE=app_bob/' "$tree/etc/lemper/sites/bob.example.conf"
    # shellcheck disable=SC2016 # jq receives the fixture root as a parameter.
    edit_json "$enrollment" --arg root "$bob_root" '
        .resources[0].actions += ["site.database.read","site.backup.read"]
        | .resources += [{id:"site-bob",kind:"site",key:"bob.example",owner:"person-bob",$root,
                          generation:7,actions:["site.read","site.backup.read"]}]'
    # shellcheck disable=SC2016
    edit_json "$bindings" --arg root "$bob_root" \
        '.resources += [{id:"site-bob",kind:"site",key:"bob.example",owner:"person-bob",$root}]'
    record_site_backup site-alice
    cp "$receipt" "$receipts/site-bob.json"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites | length == 1 and (.[0] | .id == "site-bob" and has("backup") and .backup == null
                                           and (has("database") | not))' "$bob_dashboard"
    record_site_backup site-bob
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites | length == 1 and (.[0] | .id == "site-alice" and .database == "app_alice"
        and .backup == {backed_up_at:1700000000,verified_at:1700000010})' "$dashboard"
    jq -e '.sites | length == 1 and (.[0] | .id == "site-bob" and (has("database") | not)
        and .backup == {backed_up_at:1700000000,verified_at:1700000010})' "$bob_dashboard"
}

@test "backup evidence cannot follow a replaced site root, grant generation, installation or account" {
    site_status_fixture
    edit_json "$enrollment" '.resources[0].actions += ["site.backup.read"]'
    record_site_backup site-alice
    mv -- "$webroot" "$webroot.saved"
    mkdir "$webroot" && chown daemon "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | has("backup") and .backup == null' "$dashboard"
    rmdir "$webroot" && mv -- "$webroot.saved" "$webroot"
    printf '%064d\n' 18 > "$fence"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0].backup == null' "$dashboard"
    printf '%064d\n' 17 > "$fence"
    edit_json "$enrollment" '.resources[0].generation += 1'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .generation == 6 and .backup == null' "$dashboard"
    edit_json "$enrollment" '.resources[0] |= (.owner = "person-bob" | .generation = 5)'
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
    edit_json "$bindings" '.resources[0].owner = "person-bob"'
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
    record_site alice.example bin "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites == []' "$dashboard"
    jq -e '.sites[0] | .id == "site-alice" and has("backup") and .backup == null' "$current/tenant/person-bob.dashboard.json"
    (
        # shellcheck disable=SC2329 # Simulate a partial read by the registered vhost parser.
        lemper_nginx_site_webroots() { printf '%s\n' "$webroot"; return 1; }
        run locked_site_binding site-alice
        [ "$status" -ne 0 ]
    )
    chmod 0660 "$bindings"
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
    chmod 0600 "$bindings"
    rm -- "$marker"
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
}

@test "only a private single-document receipt with the exact live binding and ordered historical seconds is accepted" {
    site_status_fixture
    edit_json "$enrollment" '.resources[0].actions += ["site.backup.read"]'
    record_site_backup site-alice
    local claim installation change
    claim=$(jq -c '.binding | del(.dev,.ino,.installation)' "$receipt")
    installation=$(cat "$fence")
    cp -- "$receipt" "$receipt.original"
    for change in '.version = 2' '.binding.site = "other-site"' '.binding.extra = ""' '.fail = ""' \
        '.backed_up_at = 0' '.backed_up_at = 1.5' '.verified_at = "1700000010"' \
        '.verified_at = .backed_up_at - 1' '.verified_at = (now + 86400)'; do
        jq "$change" "$receipt.original" > "$receipt"
        run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
        [[ "$status" != 0 && -z "$output" ]]
    done
    sed 's/"version":/"version": 2, "version":/' "$receipt.original" > "$receipt"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    cat "$receipt.original" "$receipt.original" > "$receipt"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    cp -- "$receipt.original" "$receipt"
    chmod 0640 "$receipt"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    chmod 0600 "$receipt" && chmod 0750 "$receipts"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    chmod 0700 "$receipts"
    rm -- "$receipt" && ln -s "$receipt.original" "$receipt"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    rm -- "$receipt" && ln "$receipt.original" "$receipt"
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -ne 0 ]
    chmod 0664 "$fence"
    run locked_site_binding site-alice
    [ "$status" -ne 0 ]
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | .id == "site-alice" and has("backup") and .backup == null' "$dashboard"
}

@test "a version 2 receipt publishes restorable evidence and only an exact snapshot restore point" {
    site_status_fixture
    edit_json "$enrollment" '.resources[0].actions += ["site.backup.read","site.backup.restore"]'
    record_restorable_site_backup site-alice
    local claim installation snapshot
    claim=$(jq -c '.binding | del(.dev,.ino,.installation)' "$receipt")
    installation=$(cat "$fence")
    snapshot=$(printf '%064d' 5)
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -eq 0 ]
    jq -e --arg snapshot "$snapshot" '. == {id:"site-alice",backed_up_at:1700000000,
        verified_at:1700000010,restorable:true,
        recovery_points:[{snapshot:$snapshot,backed_up_at:1700000000,verified_at:1700000010}]}' <<< "$output"
    run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$snapshot"
    [ "$status" -eq 0 ]
    jq -e --arg snapshot "$snapshot" '. == {snapshot:$snapshot,backed_up_at:1700000000,
        verified_at:1700000010}' <<< "$output"
    for change in 'del(.snapshot)' '.snapshot = "not-a-snapshot"' '.snapshot = (.snapshot | ascii_upcase)' \
        '.extra = ""' '.version = 1' '.backed_up_at = 0'; do
        jq "$change" "$receipt" > "$receipt.changed"
        mv -- "$receipt.changed" "$receipt"
        run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$snapshot"
        [ "$status" -ne 0 ]
        rm -f -- "$receipt"
        record_restorable_site_backup site-alice
    done
    lemper_panel_publish_inventory "$tree"
    jq -e --arg snapshot "$snapshot" '.sites[0].backup == {backed_up_at:1700000000,verified_at:1700000010,
        restorable:true,recovery_points:[{snapshot:$snapshot,backed_up_at:1700000000,verified_at:1700000010}]}' \
        "$dashboard"

    rm -f -- "$receipt"
    record_site_backup site-alice
    run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$snapshot"
    [ "$status" -ne 0 ]
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0].backup == {backed_up_at:1700000000,verified_at:1700000010}' "$dashboard"
}

@test "a version 3 receipt publishes bounded recovery points and selects one exact snapshot" {
    site_status_fixture
    edit_json "$enrollment" '.resources[0].actions += ["site.backup.read","site.backup.restore"]'
    record_multi_site_backup site-alice
    local claim installation newest older
    claim=$(jq -c '.binding | del(.dev,.ino,.installation)' "$receipt")
    installation=$(cat "$fence")
    newest=$(printf '%064d' 7)
    older=$(printf '%064d' 6)
    run lemper_panel_site_backup_receipt "$tree" "$claim" "$installation"
    [ "$status" -eq 0 ]
    jq -e --arg newest "$newest" --arg older "$older" '. == {id:"site-alice",backed_up_at:1700000100,
        verified_at:1700000110,restorable:true,recovery_points:[
          {snapshot:$newest,backed_up_at:1700000100,verified_at:1700000110},
          {snapshot:$older,backed_up_at:1700000000,verified_at:1700000010}]}' <<< "$output"
    run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$older"
    [ "$status" -eq 0 ]
    jq -e --arg older "$older" '. == {snapshot:$older,backed_up_at:1700000000,verified_at:1700000010}' <<< "$output"
    run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$(printf '%064d' 9)"
    [ "$status" -ne 0 ]
    lemper_panel_publish_inventory "$tree"
    jq -e --arg newest "$newest" --arg older "$older" '.sites[0].backup == {backed_up_at:1700000100,
        verified_at:1700000110,restorable:true,recovery_points:[
          {snapshot:$newest,backed_up_at:1700000100,verified_at:1700000110},
          {snapshot:$older,backed_up_at:1700000000,verified_at:1700000010}]}' "$dashboard"

    cp -- "$receipt" "$receipt.original"
    for change in '.recovery_points[1].backed_up_at = 1700000200' \
        '.recovery_points[1].snapshot = .recovery_points[0].snapshot' \
        '.backed_up_at = 1700000000' \
        '. as $doc | .recovery_points = [$doc.recovery_points[0]] + [range(0;8) | $doc.recovery_points[0]]' \
        '.recovery_points[1].extra = ""' \
        '.recovery_points[1].verified_at = .recovery_points[1].backed_up_at - 1'; do
        jq "$change" "$receipt.original" > "$receipt"
        run lemper_panel_site_backup_restore_point "$tree" "$claim" "$installation" "$older"
        [ "$status" -ne 0 ]
    done
}

lemper_php_inventory() {
    printf '8.4\nbad*.service\n'
}

lemper_component_present() {
    [[ "$1" == restic || "$1" == panel ]]
}

dpkg-query() { return 1; }

@test "CrowdSec unit presence does not imply completed package configuration" {
    lemper_component_ids() { echo crowdsec; }
    dpkg-query() { [[ "${*: -1}" == crowdsec ]] && echo "$fixture_status"; }
    printf 'crowdsec\tstopped\tcrowdsec\n' > "$tree/observed"
    fixture_status=half-configured
    run lemper_panel_stack_catalog "$tree" "$tree/observed"
    [[ "$status" == 0 && "$output" == $'crowdsec\tunknown\tunmarked' ]]
    fixture_status=installed
    run lemper_panel_stack_catalog "$tree" "$tree/observed"
    [[ "$status" == 0 && "$output" == $'crowdsec\tinstalled\tunmarked' ]]
}

systemctl() {
    case "$1:${*: -1}" in
        'list-unit-files:php*-fpm.service') printf 'php8.3-fpm.service disabled\nphp8.4-fpm.service enabled\n' ;;
        'list-units:php*-fpm.service') printf 'php8.5-fpm.service loaded active running PHP FPM\n' ;;
        show:nginx.service|show:php8.4-fpm.service|show:php8.5-fpm.service)
            printf 'ActiveState=active\nLoadState=loaded\n' ;;
        show:mariadb.service|show:php8.3-fpm.service|show:memcached@*.service)
            printf 'LoadState=loaded\nActiveState=inactive\n' ;;
        show:redis-server.service) printf 'LoadState=loaded\nActiveState=failed\n' ;;
        show:lemper-panel@admin.socket) printf 'LoadState=masked\nActiveState=inactive\n' ;;
        show:dovecot.service) return 1 ;;
        show:postfix.service) printf 'ActiveState=inactive\n'; return 1 ;;
        show:*.service|show:*.timer|show:*.socket) printf 'LoadState=not-found\nActiveState=inactive\n'; return 4 ;;
        *) return 2 ;;
    esac
}

@test "publisher exposes only live site metadata by subject and service role" {
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -eq 0 ]
    run jq -e '.version == 1 and .subject == "person-alice" and .role == "hosting" and .quota == "unavailable"
               and .grants == [{id:"site-alice", kind:"site", name:"alice.example", generation:5, actions:["site.read"]}]' \
        "$current/tenant/person-alice.json"
    [ "$status" -eq 0 ]
    jq -e '.subject == "person-bob" and .grants == []' "$current/tenant/person-bob.json"
    jq -e '.role == "operator" and .quota == "inapplicable" and .grants == []' "$current/admin/person-ops.json"
    [ "$(stat -c '%u:%g:%a' "$current/tenant/person-alice.json")" = 0:24001:640 ]
    [ "$(stat -c '%u:%g:%a' "$current/admin/person-ops.json")" = 0:24002:640 ]
    setpriv --reuid 24001 --regid 24001 --clear-groups test -r "$current/tenant/person-alice.json"
    run setpriv --reuid 24001 --regid 24001 --clear-groups cat "$current/admin/person-ops.json"
    [ "$status" -ne 0 ]
    run setpriv --reuid 24002 --regid 24002 --clear-groups cat "$current/tenant/person-alice.json"
    [ "$status" -ne 0 ]
}

@test "TLS renewal authorization binds a named operator to a current verified hosting site" {
    local tls="$current/tls/person-ops.json"
    bind_local_stack
    lemper_panel_publish_inventory "$tree"
    jq -e '.targets == []' "$tls"
    edit_json "$enrollment" '.tls_renewals = [
        {actor:"person-ops",site:"site-alice",generation:5},
        {actor:"person-bob",site:"site-alice",generation:5}]'
    lemper_panel_publish_inventory "$tree"
    jq -e --arg root "$webroot" --argjson uid "$alice_uid" '
        . == {version:1, actor:"person-ops", targets:[
            {site:"site-alice",generation:5,domain:"alice.example",owner:"person-alice",login:"daemon",uid:$uid,root:$root}
        ]}' "$tls"
    [ ! -e "$current/tls/person-bob.json" ]
    [ "$(stat -c '%u:%g:%a' "$current/tls")" = 0:0:700 ]
    [ "$(stat -c '%u:%g:%a' "$tls")" = 0:0:600 ]
    run setpriv --reuid 24002 --regid 24002 --clear-groups test -r "$tls"
    [ "$status" -ne 0 ]
    edit_json "$enrollment" '(.resources[] | select(.id=="site-alice")).generation += 1'
    lemper_panel_publish_inventory "$tree"
    jq -e '.targets == []' "$tls"
    edit_json "$enrollment" '.tls_renewals[0].generation = 6'
    edit_json "$bindings" '.resources |= map(select(.id!="site-alice"))'
    lemper_panel_publish_inventory "$tree"
    jq -e '.targets == []' "$tls"
    edit_json "$enrollment" '.tls_renewals += [.tls_renewals[0]]'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "only the verified operator with a current localhost health grant receives a stack dashboard" {
    local dashboard="$current/admin/person-ops.dashboard.json" primary="$current/admin/person-ops.json"
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$dashboard" ]
    bind_local_stack
    edit_json "$bindings" '.resources[-1].key = "remote"'
    edit_json "$enrollment" '.resources[1].key = "remote"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$primary"
    [ ! -e "$dashboard" ]
    edit_json "$enrollment" '.resources[1].key = "localhost"'
    edit_json "$bindings" '.resources[-1] |= (.key = "localhost" | .id = "recreated-stack")'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$primary"
    [ ! -e "$dashboard" ]
    edit_json "$bindings" '.resources[-1] |= (.id = "stack-host" | .owner = "person-alice")'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$dashboard" ]
    edit_json "$enrollment" '.resources[1].owner = "person-alice"'
    lemper_panel_publish_inventory "$tree"
    jq -e 'all(.grants[]; .kind != "stack")' "$current/tenant/person-alice.json"
    [ ! -e "$dashboard" ]
    edit_json "$enrollment" '.resources[1] |= (.owner = "person-ops" | .generation = 42)'
    edit_json "$bindings" '.resources[-1].owner = "person-ops"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == [{id:"stack-host", kind:"stack", name:"localhost", generation:42, actions:["health.read"]}]' \
        "$primary"
    jq -e '.version == 1 and .subject == "person-ops" and .stack == "stack-host" and .generation == 42' "$dashboard"
    [ "$(stat -c '%u:%g:%a' "$dashboard")" = 0:24002:640 ]
    run setpriv --reuid 24001 --regid 24001 --clear-groups cat "$dashboard"
    [ "$status" -ne 0 ]
    edit_json "$enrollment" '.resources[1].actions = []'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$primary"
    [ ! -e "$dashboard" ]
    edit_json "$enrollment" '.resources[1].actions = ["health.read"]'
    edit_json "$bindings" '(.identities[] | select(.subject == "person-ops")).uid += 1'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$primary" ]
    [ ! -e "$dashboard" ]
}

@test "stack reconciliation skips busy jobs, updates external changes and rejects changed grants" {
    local dashboard="$current/admin/person-ops.dashboard.json" primary="$current/admin/person-ops.json"
    local state=stopped fd original
    bind_local_stack
    lemper_panel_stack_components() { printf 'knot\t%s\tdns\n' "$state"; }
    lemper_panel_publish_inventory "$tree"
    original=$(stat -c %i "$primary" "$current/tenant/person-alice.json")
    state=active
    exec {fd}>>"$lock"
    flock "$fd"
    lemper_panel_reconcile_stack "$tree"
    jq -e '.components[0].state == "stopped"' "$dashboard"
    exec {fd}>&-
    lemper_panel_reconcile_stack "$tree"
    jq -e '.components == [{name:"knot",state:"active"}]' "$dashboard"
    [ "$(stat -c '%u:%g:%a' "$dashboard")" = 0:24002:640 ]
    # A concurrent CLI operation waits for a background reconcile tick instead of failing busy.
    local started="$tree/reconcile-started" pid
    lemper_panel_stack_components() {
        : >"$started"
        sleep 0.4
        printf 'knot\tstopped\tdns\n'
    }
    lemper_panel_reconcile_stack "$tree" &
    pid=$!
    while [[ ! -f "$started" ]]; do sleep 0.05; done
    run env LEMPER_OPERATION_LOCK="$lock" bash -c '
        . "$1/lib/core/security.sh"
        . "$1/lib/core/execution.sh"
        error() { printf "%s\n" "$*" >&2; }
        lemper_with_lock printf "%s\n" ACQUIRED_AFTER_RECONCILE
    ' _ "$base"
    wait "$pid"
    [ "$status" -eq 0 ]
    [ "$output" = ACQUIRED_AFTER_RECONCILE ]
    jq -e '.components == [{name:"knot",state:"stopped"}]' "$dashboard"
    # A concurrent gateway adapter (lemper_acquire_operation_lock) also waits for reconcile.lock
    # and returns status 5 immediately when a real operation holds operation.lock.
    rm -f -- "$started"
    lemper_panel_reconcile_stack "$tree" &
    pid=$!
    while [[ ! -f "$started" ]]; do sleep 0.05; done
    run bash -c '
        . "$1/lib/core/security.sh"
        . "$1/lib/core/execution.sh"
        exec {fd}>>"$2"
        lemper_acquire_operation_lock "$2" "$fd"
    ' _ "$base" "$lock"
    wait "$pid"
    [ "$status" -eq 0 ]
    # When reconcile.lock exists but another operation holds operation.lock, stderr must not be silenced.
    exec {fd}>>"$lock"
    flock "$fd"
    run env LEMPER_OPERATION_LOCK="$lock" bash -c '
        . "$1/lib/core/security.sh"
        . "$1/lib/core/execution.sh"
        error() { printf "%s\n" "$*" >&2; }
        lemper_with_lock printf "%s\n" SHOULD_NOT_RUN
    ' _ "$base"
    [ "$status" -ne 0 ]
    [[ "$output" == *'Another LEMPer operation is running.'* ]]
    run bash -c '
        . "$1/lib/core/security.sh"
        . "$1/lib/core/execution.sh"
        exec {fd}>>"$2"
        lemper_acquire_operation_lock "$2" "$fd"
    ' _ "$base" "$lock"
    exec {fd}>&-
    [ "$status" -eq 5 ]
    edit_json "$enrollment" '.resources[1].generation += 1'
    run lemper_panel_reconcile_stack "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$dashboard" ]
    [ "$(stat -c %i "$primary" "$current/tenant/person-alice.json")" = "$original" ]
}

@test "stack dashboard reports local status and ownership gaps with identifier-only rows" {
    local dashboard="$current/admin/person-ops.dashboard.json" accounts="$tree/etc/lemper/accounts"
    bind_local_stack
    (
        umask 077
        mkdir "$accounts"
        touch "$tree/etc/memcached_memcache.conf" "$tree/etc/lemper/installed/php-8.4"
        printf 'PASSWORD=private-fixture-value\n' > "$accounts/daemon.conf"
        touch "$accounts/nobody.conf" "$accounts/missinguser.conf" "$accounts/Bad+Username.conf"
    )
    cp "$tree/etc/nginx/sites-available/alice.example.conf" "$tree/etc/nginx/sites-available/unmanaged.example"
    cp "$tree/etc/lemper/sites/alice.example.conf" "$tree/etc/lemper/sites/invalid.example.conf"
    cp "$tree/etc/lemper/sites/alice.example.conf" "$tree/etc/lemper/sites/Bad+Domain.conf"
    edit_json "$enrollment" '.resources += [{id:"stale-site", kind:"site", key:"stale.example",
        owner:"person-alice", root:"/private/claimed/root", generation:1, actions:["site.read"]}]'
    lemper_panel_publish_inventory "$tree"
    jq -e --argjson registry "$(lemper_component_ids | jq -Rsc 'split("\n") | map(select(length > 0)) | sort')" '
        ([.catalog[].name] == $registry) and
        (.catalog | INDEX(.name) |
         .php == {name:"php",installation:"installed",ownership:"managed",units:["php8.3-fpm","php8.4-fpm","php8.5-fpm"]} and
         .bun == {name:"bun",installation:"absent",ownership:"unmarked",units:[]} and
         .restic == {name:"restic",installation:"installed",ownership:"unmarked",units:["restic"]}) and
        (keys == ["accounts","catalog","components","generation","observed_at","sites","stack","subject","version"]) and
        (.observed_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) and
        .accounts == [{login:"daemon", state:"verified"}, {login:"missinguser", state:"unverified"},
                      {login:"nobody", state:"unenrolled"}] and
        .sites == [{domain:"alice.example", owner:"daemon", state:"verified"},
                   {domain:"invalid.example", owner:"", state:"unverified"},
                   {domain:"stale.example", owner:"", state:"unverified"},
                   {domain:"unlisted.example", owner:"bin", state:"unenrolled"},
                   {domain:"unmanaged.example", owner:"", state:"unverified"}] and
        (.components | all(.[]; keys == ["name","state"])) and
        (.components | INDEX(.name) | map_values(.state)) ==
          {"dovecot":"unknown","knot":"absent","lemper-panel@admin.socket":"unknown",
           "lemper-panel@tenant.socket":"absent","mariadb":"stopped","memcached@memcache":"stopped","nginx":"active",
           "php8.3-fpm":"stopped","php8.4-fpm":"active","php8.5-fpm":"active","postfix":"unknown",
           "redis-server":"failed","restic":"installed"}
    ' "$dashboard"
    edit_json "$bindings" '.resources[0].owner = "person-bob" | .identities[0].uid += 1000'
    cp "$tree/etc/nginx/sites-available/unlisted.example.conf" "$tree/etc/nginx/sites-available/UNLISTED.example.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '(.sites[] | select(.domain == "alice.example")) == {domain:"alice.example", owner:"", state:"unverified"}
        and ([.sites[] | select((.domain | ascii_downcase) == "unlisted.example")] ==
             [{domain:"unlisted.example", owner:"", state:"unverified"}])
        and (.accounts[] | select(.login == "daemon")).state == "unverified"' "$dashboard"
}

@test "an incomplete stack scan withholds the dashboard and publishes tenant metadata" {
    local dashboard="$current/admin/person-ops.dashboard.json" fail_scan=false
    bind_local_stack
    mkdir "$tree/etc/lemper/accounts"
    find() {
        if [[ "$fail_scan" == true && "$1" == "$tree/etc/lemper/accounts" ]]; then return 1; fi
        command find "$@"
    }
    lemper_panel_publish_inventory "$tree"
    [ -f "$dashboard" ]
    fail_scan=true
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$dashboard" ]
    jq -e '.grants[0].id == "stack-host"' "$current/admin/person-ops.json"
    jq -e '.grants[0].actions == ["site.read"]' "$current/tenant/person-alice.json"
    jq -e '.sites[0].id == "site-alice"' "$current/tenant/person-alice.dashboard.json"
}

@test "security inventory is published only for a complete localhost health and security grant" {
    local dashboard="$current/admin/person-ops.dashboard.json"
    bind_local_stack
    lemper_panel_stack_security_firewall() { printf 'nftables\tactive\tarmed\n'; }
    lemper_panel_stack_security_deadline() { printf '2026-11-29T05:08:07Z\n'; }
    lemper_panel_stack_security_listeners() { printf 'tcp\t0.0.0.0\t22\ntcp\t::\t443\n'; }
    lemper_panel_publish_inventory "$tree"
    jq -e 'has("security") | not' "$dashboard"
    edit_json "$enrollment" '(.resources[] | select(.kind == "stack")).actions += ["security.read"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.security == {firewall_backend:"nftables", firewall_managed:"active", firewall_pending:"armed",
        firewall_deadline:"2026-11-29T05:08:07Z", listener_state:"complete",
        listeners:[{protocol:"tcp", address:"0.0.0.0", port:22}, {protocol:"tcp", address:"::", port:443}]}' "$dashboard"

    lemper_panel_stack_security_listeners() { return 1; }
    lemper_panel_publish_inventory "$tree"
    jq -e '.security.listener_state == "unavailable" and .security.listeners == []' "$dashboard"

    edit_json "$enrollment" '(.resources[] | select(.kind == "stack")).actions = ["security.read"]'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

@test "security listener evidence excludes loopback, scoped and malformed sockets" {
    local input output
    input=$(printf '%s\n' \
        'tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' \
        'tcp LISTEN 0 128 [::]:443 [::]:*' \
        'tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' \
        'tcp LISTEN 0 128 *:80 *:*' \
        'udp UNCONN 0 0 192.0.2.10:53 0.0.0.0:*' \
        'tcp LISTEN 0 128 127.0.0.1:8080 0.0.0.0:*' \
        'tcp LISTEN 0 128 [::1]:631 [::]:*' \
        'tcp LISTEN 0 128 ::ffff:127.0.0.1:80 [::]:*' \
        'tcp LISTEN 0 128 [fe80::1%eth0]:22 [::]:*' \
        'udp UNCONN 0 0 andromeda:53 0.0.0.0:*' \
        'tcp LISTEN 0 128 0.0.0.0:0 0.0.0.0:*' \
        'tcp LISTEN 0 128 0.0.0.0:65536 0.0.0.0:*')
    output=$(printf '%s\n' "$input" | lemper_panel_stack_security_parse_listeners)
    [ "$output" = "$(printf 'tcp\t*\t80\ntcp\t0.0.0.0\t22\ntcp\t::\t443\nudp\t192.0.2.10\t53')" ]
}

@test "publisher stages path-free tenant dashboard and file grants with exact inode strings and permissions" {
    use_direct_export
    local vhost="$tree/etc/nginx/sites-available/alice.example.conf" worker="$current/workers/$alice_uid.json"
    local dashboard="$current/tenant/person-alice.dashboard.json" alice_gid
    alice_gid=$(id -g daemon)
    sed -i '/^}/i\    fastcgi_pass unix:/run/php/php8.4-fpm.daemon.sock;' "$vhost"
    stat() {
        if [[ "$*" == "-c %d:%i -- $webroot" ]]; then
            printf '%s\n' '9007199254740993:18446744073709551614'
        else
            command stat "$@"
        fi
    }
    lemper_panel_publish_inventory "$tree"
    jq -e --argjson uid "$alice_uid" '. == {version:1, subject:"person-alice", login:"daemon", uid:$uid, quota:null,
                                            sites:[{id:"site-alice", generation:5, runtime:"php@8.4"}]}' "$dashboard"
    jq -e --argjson uid "$alice_uid" --slurpfile inventory "$current/tenant/person-alice.json" '
        . == {version:1, subject:"person-alice", uid:$uid,
              sites:[{id:"site-alice", generation:5, dev:"9007199254740993", ino:"18446744073709551614",
                      actions:$inventory[0].grants[0].actions}]}
        and .sites[0].actions == ["site.read", "files.list", "files.download"]
    ' "$worker"
    [ "$(stat -c '%u:%g:%a' "${worker%/*}")" = 0:0:711 ]
    [ "$(stat -c '%u:%g:%a' "$worker")" = "0:$alice_gid:640" ]
    [ "$(stat -c '%u:%g:%a' "$dashboard")" = 0:24001:640 ]
    [ ! -e "$current/admin/person-ops.dashboard.json" ]
    sed -i 's/php8\.4-fpm/php8.5-fpm/' "$vhost"
    edit_json "$enrollment" '.resources[0].actions = ["files.download"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0].runtime == ""' "$dashboard"
    jq -e '.sites[0].actions == ["files.download"]' "$worker"
}

@test "publisher withholds file authority on overlapping unenrolled roots or unknown application state" {
    use_direct_export
    local snapshot="$current/tenant/person-alice.json" worker="$current/workers/$alice_uid.json"
    record_site unlisted.example bin "$webroot/nested"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"
    rm -- "$tree/etc/lemper/sites/unlisted.example.conf" "$tree/etc/nginx/sites-available/unlisted.example.conf"

    record_app "$tree/other-app" bin
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites | length == 1' "$worker"
    record_app "$webroot/nested" bin
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"

    record_app "$tree/other-app" bin
    chmod 0000 "$tree/etc/lemper/site-apps/other.example/demo.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"

    rm -- "$tree/etc/lemper/site-apps/other.example/demo.conf"
    mkdir -p "$tree/etc/nginx/site-apps/other.example"
    printf 'alias "%s/";\n' "$webroot/nested" > "$tree/etc/nginx/site-apps/other.example/demo.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"
}

@test "publisher requires a protected alias with the authoritative device and inode" {
    local alias="$tree/srv/lemper-panel-files/daemon/site-alice" worker="$current/workers/$alice_uid.json" read_only=true mapped=true
    rm -- "$tree/etc/lemper/sites/unlisted.example.conf" "$tree/etc/nginx/sites-available/unlisted.example.conf"
    mkdir -p "$alias"
    chmod 0700 "$tree/srv/lemper-panel-files"
    stat() {
        if [[ "$*" == "-c %d:%i -- $alias" && "$mapped" == true ]]; then
            command stat -c '%d:%i' -- "$webroot"
        else
            command stat "$@"
        fi
    }
    # shellcheck disable=SC2329 # Invoked by the sourced publisher.
    findmnt() {
        if [[ "$*" == "-rn -o VFS-OPTIONS --mountpoint $alias" ]]; then
            if [[ "$read_only" == true ]]; then printf 'ro,relatime\n'; else printf 'rw,relatime\n'; fi
        else
            command findmnt "$@"
        fi
    }
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites | length == 1' "$worker"
    read_only=false
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites == []' "$worker"
    read_only=true
    mapped=false
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites == []' "$worker"
    mapped=true
    chmod 0775 "${alias%/*}"
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites == []' "$worker"
}

@test "publisher withholds file authority for nested or unreadable mounts" {
    use_direct_export
    local worker="$current/workers/$alice_uid.json" snapshot="$current/tenant/person-alice.json" child_mount
    child_mount="$webroot-other/nested"
    # shellcheck disable=SC2329 # Invoked by the sourced publisher.
    findmnt() {
        if [[ "$*" == '--json --list -o TARGET,FSROOT,MAJ:MIN,VFS-OPTIONS,FS-OPTIONS' ]]; then
            [[ -n "$child_mount" ]] || return 1
            jq -nc --arg child "$child_mount" '{filesystems:[{target:"/"},{target:$child}]}'
        else
            command findmnt "$@"
        fi
    }
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites | length == 1' "$worker"
    child_mount="$webroot/nested"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"
    child_mount=''
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"
}

@test "shared hosting groups and public export parents cannot expose private site grants" {
    use_direct_export
    local snapshot="$current/tenant/person-alice.json" worker="$current/workers/$alice_uid.json"
    chmod 0711 "$tree/srv/lemper-panel-files"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    chmod 0700 "$tree/srv/lemper-panel-files"
    local shared_primary_group=true
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    [ ! -e "$worker" ]
}

@test "writable opt-in pins the workspace and private sibling and revokes with the enrollment" {
    use_workspace_export
    local snapshot="$current/tenant/person-alice.json" worker="$current/workers/$alice_uid.json"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read","files.list","files.download","files.write"]' "$snapshot"
    jq -e --arg ino "$(stat -c %i -- "$workspace_source")" --arg private "$(stat -c %i -- "$workspace_source/private")" \
        --arg public "$(stat -c %i -- "$webroot")" --arg dev "$(stat -c %d -- "$webroot")" --slurpfile inventory "$snapshot" '
        .sites == [{id:"site-alice",generation:5,dev:$dev,ino:$public,actions:$inventory[0].grants[0].actions,
                    workspace:{ino:$ino,private_ino:$private}}]
    ' "$worker"

    edit_json "$enrollment" '.resources[0] |= (.actions -= ["files.write"] | .generation += 1)'
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    jq -e '.sites[0].generation == 6' "$worker"

    edit_json "$enrollment" '.resources[0].actions += ["files.write"]'
    edit_json "$bindings" '.resources[0].id = "replacement-site"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$snapshot"
    jq -e '.sites == []' "$worker"
}

@test "write publication requires both bound exports and a stable private workspace" {
    use_workspace_export
    local snapshot="$current/tenant/person-alice.json" worker="$current/workers/$alice_uid.json"
    read_options=rw
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["site.read"]' "$snapshot"
    jq -e '.sites == []' "$worker"

    read_options=ro
    write_options=ro
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    write_options=rw
    mounted_fsroot="$workspace_fsroot-other"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    mounted_fsroot="$workspace_fsroot"
    write_bound=false
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    write_bound=true

    chmod 0775 "$workspace_source"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    chmod 0755 "$workspace_source"
    chmod 0750 "$workspace_source/private"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
}

@test "write publication rejects nested mounts and private exposure through registered roots" {
    use_workspace_export
    extra_fsroot="$workspace_fsroot/private"
    extra_mount="$write_export/private"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    extra_mount="$workspace_source/private"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace

    local other="$tree/webroots/other"
    mkdir -p "$other/exposure"
    record_site other.example bin "$other"
    extra_mount="$other/exposure"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    extra_mount=''
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | has("workspace")' "$current/workers/$alice_uid.json"
    record_app "$workspace_source/private/application" daemon
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
}

@test "only unassigned accounts or verified quotas on the workspace device may opt in" {
    use_workspace_export
    local hosting="$tree/etc/lemper/hosting" account="$tree/etc/lemper/accounts/daemon.conf"
    local assignment="$hosting/assignments/daemon.conf" worker="$current/workers/$alice_uid.json"
    local quota_uuid=582bf17f-2e23-4f87-af1c-46f9e4136467 quota_report='101 17 100 200 10 20'
    (
        umask 077
        mkdir -p "${account%/*}" "$hosting/assignments" "$hosting/plans"
        : > "$account"
        printf '100 200 10 20\n' > "$hosting/plans/starter.conf"
        printf '1 starter %s %s %s 0 0 0 0 0 0 0 0 100 200 10 20 active\n' \
            "$alice_uid" "$tree" "$quota_uuid" > "$assignment"
    )
    # shellcheck disable=SC2329 # The sourced publisher calls these quota stubs.
    lemper_hosting_user() { [[ "$1" == daemon ]] && printf '%s\n' "$alice_uid"; }
    # shellcheck disable=SC2329
    lemper_quota_mount() { printf '%s\n' "$quota_uuid"; }
    # shellcheck disable=SC2329
    lemper_quota_read() { printf '%s\n' "$quota_report"; }
    lemper_panel_publish_inventory "$tree"
    jq -e '.sites[0] | has("workspace")' "$worker"
    sed -i 's/active$/pending/' "$assignment"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    sed -i -e 's/pending$/active/' -e "s|$tree|/dev|" "$assignment"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    printf 'invalid\n' > "$assignment"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
    rm -- "$assignment"
    ln -s -- "$assignment.missing" "$assignment"
    lemper_panel_publish_inventory "$tree"
    expect_read_only_workspace
}

@test "publisher uses live quota usage and hard limits only for the matching active managed plan" {
    local hosting="$tree/etc/lemper/hosting" account="$tree/etc/lemper/accounts/daemon.conf"
    local assignment="$hosting/assignments/daemon.conf" dashboard="$current/tenant/person-alice.dashboard.json"
    local quota_uuid=582bf17f-2e23-4f87-af1c-46f9e4136467 quota_report='101 17 100 200 10 20'
    (
        umask 077
        mkdir -p "${account%/*}" "$hosting/assignments" "$hosting/plans"
        : > "$account"
        printf '100 200 10 20\n' > "$hosting/plans/starter.conf"
        printf '1 starter %s /home %s 0 0 0 0 0 0 0 0 100 200 10 20 active\n' "$alice_uid" "$quota_uuid" > "$assignment"
    )
    lemper_hosting_user() { [[ "$1:$2" == daemon:/home ]] && printf '%s\n' "$alice_uid"; }
    lemper_quota_mount() { [[ "$1" == /home ]] && printf '%s\n' "$quota_uuid"; }
    lemper_quota_read() { [[ "$1:$2" == "$alice_uid:/home" ]] && printf '%s\n' "$quota_report"; }
    lemper_panel_publish_inventory "$tree"
    jq -e '.quota == {disk_used_kib:101, disk_limit_kib:200, inodes_used:17, inodes_limit:20}' "$dashboard"
    jq -e '.quota == "available"' "$current/tenant/person-alice.json"
    quota_report='101 17 100 240 10 30'
    lemper_panel_publish_inventory "$tree"
    jq -e '.quota == null' "$dashboard"
    quota_report='101 17 100 200 10 20'
    sed -i 's/active$/pending/' "$assignment"
    lemper_panel_publish_inventory "$tree"
    jq -e '.quota == null' "$dashboard"
}

@test "missing bindings and a reused Linux name and UID cannot authorize an old enrollment" {
    mv -- "$bindings" "$bindings.saved"
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current" ]
    mv -- "$bindings.saved" "$bindings"
    lemper_panel_publish_inventory "$tree"
    [ -f "$current/tenant/person-alice.json" ]
    edit_json "$bindings" '.identities[0].subject = "recreated-alice"'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
    edit_json "$bindings" '.identities[0].subject = "person-alice" | .identities[0].uid += 1000'
    edit_json "$enrollment" '.subjects[0].uid += 1000'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
}

@test "site reassignment requires current lifecycle ID, named owner, root and UID" {
    lemper_panel_publish_inventory "$tree"
    edit_json "$enrollment" '.resources[0].actions = []'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"

    edit_json "$enrollment" '.resources[0] |= (.owner = "person-bob" | .generation = 6 | .actions = ["site.read"])'
    record_site alice.example bin "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
    edit_json "$bindings" '.resources[0].owner = "person-bob"'
    chown -- daemon "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
    chown -- bin "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    jq -e '.grants[0].id == "site-alice" and .grants[0].generation == 6' "$current/tenant/person-bob.json"

    edit_json "$bindings" '.resources[0].id = "new-site"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
}

@test "marked metadata must match a registered site with the attested canonical root" {
    lemper_panel_publish_inventory "$tree"
    site="$tree/etc/lemper/sites/alice.example.conf"
    vhost="$tree/etc/nginx/sites-available/alice.example.conf"
    mv -- "$vhost" "$vhost.unregistered"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    mv -- "$vhost.unregistered" "$vhost"
    chmod 0660 "$site"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    chmod 0600 "$site"
    mv -- "$webroot" "$webroot.other"
    ln -s -- "$webroot.other" "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    edit_json "$bindings" '.resources[0].key = "../../not-a-site"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
}

@test "registered vhosts can select only their own trusted TLS variants" {
    local vhost="$tree/etc/nginx/sites-available/alice.example"
    mv -- "$vhost.conf" "$vhost.ssl-conf"
    cp -- "$vhost.ssl-conf" "$vhost.nonssl-conf"
    ln -s -- alice.example.ssl-conf "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].id == "site-alice"' "$current/tenant/person-alice.json"

    ln -sfn -- "$vhost.nonssl-conf" "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].id == "site-alice"' "$current/tenant/person-alice.json"

    chmod 0664 "$vhost.nonssl-conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    rm -- "$vhost.nonssl-conf"
    ln -s -- alice.example.ssl-conf "$vhost.nonssl-conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"

    cp -- "$vhost.ssl-conf" "${vhost%/*}/other.example.ssl-conf"
    ln -sfn -- other.example.ssl-conf "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
}

@test "role changes and subject removal leave no stale snapshots" {
    lemper_panel_publish_inventory "$tree"
    edit_json "$enrollment" '.subjects[0].role = "operator" | .subjects |= map(select(.id != "person-bob"))'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
    [ ! -e "$current/tenant/person-bob.json" ]
    jq -e '.role == "operator" and .grants == []' "$current/admin/person-alice.json"
}

@test "publisher cannot re-create snapshots after panel removal with retained inputs" {
    lemper_panel_publish_inventory "$tree"
    [ -f "$current/tenant/person-alice.json" ]
    rm -- "$marker"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    [ -f "$enrollment" ]
    [ -f "$bindings" ]
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "publisher rejects linked receipts and receipts that differ from installed artifacts" {
    lemper_panel_publish_inventory "$tree"
    mv -- "$marker" "$marker.saved"
    ln -s -- "$marker.saved" "$marker"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    mv -Tf -- "$marker.saved" "$marker"
    lemper_panel_publish_inventory "$tree"
    printf 'A different configuration\n' > "$tree/etc/nginx/conf.d/lemper-panel-admin.conf"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "unsafe or malformed private input invalidates the entire snapshot set" {
    lemper_panel_publish_inventory "$tree"
    chmod 0640 "$enrollment"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    chmod 0600 "$enrollment"
    lemper_panel_publish_inventory "$tree"
    mv -- "$bindings" "$bindings.saved"
    ln -s -- "$bindings.saved" "$bindings"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    mv -Tf -- "$bindings.saved" "$bindings"
    lemper_panel_publish_inventory "$tree"
    printf '\n{}\n' >> "$bindings"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "core lock contention and partial rendering failure invalidate old snapshots" {
    lemper_panel_publish_inventory "$tree"
    exec {locked}>"$lock"
    flock "$locked"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    flock -u "$locked"
    exec {locked}>&-
    lemper_panel_publish_inventory "$tree"
    lemper_panel_inventory() {
        [[ "$3" != person-bob ]] && lemper_panel_project inventory "$@"
    }
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    run find "${current%/*}" -mindepth 1
    [ -z "$output" ]
}

@test "interrupted tenant replacement withdraws its primary before any companion moves and can be retried" {
    use_direct_export
    site_status_fixture
    lemper_panel_publish_inventory "$tree"
    local primary="$current/tenant/person-alice.json" sibling="$current/tenant/person-bob.json"
    local original other stop_before_primary=true directory_lock
    original=$(stat -c %i "$primary")
    other=$(stat -c %i "$sibling")
    edit_json "$enrollment" '.resources[0] |= (.generation += 1 | .actions += ["site.database.read"])'
    exec {directory_lock}<"${current%/*}"
    flock "$directory_lock"
    # shellcheck disable=SC2034 # The account adapter owns both locks here.
    local LEMPER_OPERATION_LOCK="$lock"
    run lemper_with_lock lemper_panel_publication_tenant_locked "$tree" person-alice "$alice_uid" missing-site
    [ "$status" -ne 0 ]
    [ "$(stat -c %i "$primary")" = "$original" ]

    lemper_exec() {
        if [[ "$1" == mv && "${*: -1}" == "$current/"* ]]; then
            [[ ! -e "$primary" ]] || touch "$tree/overlap"
            if [[ "${*: -1}" == "$primary" && "$stop_before_primary" == true ]]; then return 1; fi
        fi
        "$@"
    }
    run lemper_with_lock lemper_panel_publication_tenant_locked "$tree" person-alice "$alice_uid" site-alice
    [ "$status" -ne 0 ]
    [ ! -e "$tree/overlap" ]
    [ ! -e "$primary" ]
    jq -e '.sites[0] | .generation == 6 and has("database")' "${primary%.json}.dashboard.json"
    [ "$(stat -c %i "$sibling")" = "$other" ]
    stop_before_primary=false
    lemper_with_lock lemper_panel_publication_tenant_locked "$tree" person-alice "$alice_uid" site-alice
    [ ! -e "$tree/overlap" ]
    jq -e '.grants[0] | .generation == 6 and (.actions | index("site.database.read") != null)' "$primary"
    exec {directory_lock}>&-
}

@test "publisher pins live mailbox assignments and excludes invalid mail metadata independently" {
    local mail="$tree/etc/lemper-mail" address=hello@alice.example
    local pin=0123456789abcdef0123456789abcdef alias=team@other.example
    local gen="$mail/generations/.mail-v1.legacyID" snapshot="$current/tenant/person-alice.json"
    mkdir -p "$gen"
    touch "$mail/managed"
    ln -s "$gen" "$mail/current"
    printf '%s\t%s\tenabled\n' "$address" synthetic >"$gen/accounts"
    printf '%s\t%s\n' "$address" "$pin" >"$gen/mailbox-ids"
    chmod 0600 "$gen/accounts" "$gen/mailbox-ids"
    printf '%s\t%s\n' "$alias" "$address" >"$gen/aliases"
    edit_json "$bindings" --arg pin "$pin" '(.resources[] | select(.kind == "mailbox")).incarnation = $pin'
    edit_json "$enrollment" '(.resources[] | select(.kind == "mailbox")).actions += ["mailbox.password.rotate"]'
    lemper_panel_publish_inventory "$tree"
    jq -e --arg pin "$pin" --arg alias "$alias" 'any(.grants[]; .kind == "mailbox" and
        .incarnation == $pin and .aliases == [$alias] and (.actions | index("mailbox.password.rotate")) != null)' "$snapshot"
    jq -e 'all(.grants[]; .kind != "mailbox")' "$current/tenant/person-bob.json"
    # An invalid current sidecar withdraws this grant while leaving site access usable.
    : >"$gen/mailbox-ids"
    lemper_panel_publish_inventory "$tree"
    jq -e 'any(.grants[]; .kind == "site") and all(.grants[]; .kind != "mailbox")' "$snapshot"
}

@test "publisher joins a pinned zone subscription to independent CLI access and the current hosting identity" {
    local who=person-zone dir="$tree/etc/lemper/dns-access" pin=0123456789abcdef0123456789abcdef
    local snapshot="$current/tenant/$who.json"
    # Use a synthetic ordinary hosting UID. The fixture Linux accounts above
    # have reserved system UIDs, which the DNS enrollment rejects.
    getent() {
        case "$*" in
            'passwd dnsalice'|'passwd 12001') printf 'dnsalice:x:12001:12001::/home/dnsalice:/bin/sh\n' ;;
            *) command getent "$@" ;;
        esac
    }
    lemper_panel_publication_gid() {
        if [[ "$1" == tenant ]]; then echo 24001; else echo 24002; fi
    }
    edit_json "$enrollment" --arg who "$who" --arg pin "$pin" '
        .subjects += [{id:$who,role:"hosting",login:"dnsalice",uid:12001}]
        | .resources += [{id:"zone-a",kind:"zone",key:"alice.example",owner:$who,
                          generation:2,actions:["zone.read"],incarnation:$pin}]'
    edit_json "$bindings" --arg who "$who" '.identities += [{subject:$who,login:"dnsalice",uid:12001}]'
    mkdir -m 0700 "$dir"
    (umask 077; jq -n --arg who "$who" --arg pin "$pin" '
        {version:1,domain:"alice.example",subject:$who,login:"dnsalice",uid:12001,resource:"zone-a",
         incarnation:$pin,provider:"external",ipv4:"192.0.2.10",mail_host:"",servers:["192.0.2.11"],
         knot_incarnation:""}' >"$dir/alice.example.json")
    lemper_panel_publish_inventory "$tree"
    jq -e --arg pin "$pin" '.grants == [{id:"zone-a",kind:"zone",name:"alice.example",generation:2,
                                          actions:["zone.read"],incarnation:$pin}]' "$snapshot"
    jq -e 'all(.grants[]; .kind != "zone")' "$current/tenant/person-alice.json"
    edit_json "$enrollment" '(.resources[] | select(.kind == "zone")).actions += ["zone.edit"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].actions == ["zone.read"]' "$snapshot"
    local zone="$tree/etc/knot/lemper/zones/alice.example"
    mkdir -p "$zone"
    touch "$tree/etc/knot/lemper/enabled"
    echo dnsalice >"$zone/owner"
    printf '3%.0s' {1..32} >"$zone/incarnation"
    edit_json "$dir/alice.example.json" '.provider="knot" | .ipv4="" | .servers=[] | .knot_incarnation=("3"*32)'
    lemper_panel_publish_inventory "$tree"
    jq -e --arg pin "$pin" '.grants[0] | .incarnation==$pin and .actions==["zone.read","zone.edit"]' "$snapshot"
    edit_json "$dir/alice.example.json" '.incarnation = ("2" * 32)'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$snapshot"
    edit_json "$enrollment" '(.resources[] | select(.kind == "zone")).incarnation = ("2" * 32)'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].incarnation == ("2" * 32)' "$snapshot"
    edit_json "$enrollment" 'del(.resources[] | select(.kind == "zone") | .incarnation)'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$snapshot"
}

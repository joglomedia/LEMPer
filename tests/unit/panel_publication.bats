#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Linux'
    base="${BATS_TEST_DIRNAME}/../.."
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/validation.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/config.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/registry.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    lemper_load_module services/panel/inventory
    lemper_load_module services/panel/lifecycle
    lemper_load_module services/hosting/plans
    lemper_load_module services/hosting/quota
    lemper_load_module runtime/site/state
    # shellcheck source=/dev/null
    . "$base/lib/services/nginx/site.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/publication.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-authority.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/stack-dashboard.sh"
    tree=$(mktemp -d /tmp/lemper-panel-test.XXXXXXXX)
    chmod 0711 "$tree"
    inputs="$tree/etc/lemper/panel"
    lock="$tree/run/lemper/operation.lock"
    current="$tree/run/lemper-panel-inventory/current"
    marker="$tree/etc/lemper/installed/panel"
    enrollment="$inputs/enrollments.json"
    bindings="$inputs/current-bindings.json"
    webroot="$tree/webroots/alice site"
    mkdir -p "$inputs" "${lock%/*}" "$tree/etc/nginx/sites-available" "$webroot/nested"
    chmod 0700 "$inputs" "${lock%/*}"
    install_panel_fixture
    alice_uid=$(id -u daemon)
    bob_uid=$(id -u bin)
    operator_uid=$(id -u nobody)
    record_site alice.example daemon "$webroot"
    record_site unlisted.example bin "$webroot/nested"
    (
        umask 077
        jq -n --arg root "$webroot" --argjson alice "$alice_uid" --argjson bob "$bob_uid" --argjson ops "$operator_uid" '
            {version:1, subjects:[{id:"person-alice", role:"hosting", login:"daemon", uid:$alice},
                                 {id:"person-bob", role:"hosting", login:"bin", uid:$bob},
                                 {id:"person-ops", role:"operator", login:"nobody", uid:$ops}],
             resources:[{id:"site-alice", kind:"site", key:"alice.example", owner:"person-alice", root:$root,
                         generation:5, actions:["site.read", "files.list", "files.download"]},
                        {id:"stack-host", kind:"stack", key:"localhost", owner:"person-ops",
                         generation:1, actions:["health.read"]},
                        {id:"mail-alice", kind:"mailbox", key:"hello@alice.example", owner:"person-alice",
                         generation:1, actions:["mailbox.read"]}]}
        ' > "$enrollment"
        jq '{version, identities:[.subjects[] | {subject:.id, login, uid, quota:"available"}],
             resources:[.resources[] | select(.kind != "stack") | del(.generation, .actions)]}' "$enrollment" > "$bindings"
    )
}

teardown() {
    if [[ -n "${tree:-}" ]]; then rm -rf -- "$tree"; fi
}

error() { printf '%s\n' "$1" >&2; }

install_panel_fixture() {
    local file digest
    mkdir -p "${marker%/*}"
    for file in usr/local/lib/lemper-panel/lemper-panel \
        etc/systemd/system/lemper-panel@.socket etc/systemd/system/lemper-panel@.service \
        etc/systemd/system/lemper-panel-worker@.socket etc/systemd/system/lemper-panel-worker@.service \
        etc/nginx/conf.d/lemper-panel-tenant.conf etc/nginx/conf.d/lemper-panel-admin.conf \
        etc/systemd/system/lemper-panel-gateway.socket etc/systemd/system/lemper-panel-gateway.service \
        etc/systemd/system/lemper-panel-accounts.socket etc/systemd/system/lemper-panel-accounts.service \
        etc/systemd/system/lemper-panel-apps.socket etc/systemd/system/lemper-panel-apps.service \
        etc/systemd/system/lemper-panel-tenant-tls.socket \
        etc/systemd/system/lemper-panel-mail.socket etc/systemd/system/lemper-panel-mail.service \
        etc/systemd/system/lemper-panel-dns.socket etc/systemd/system/lemper-panel-dns.service \
        etc/systemd/system/lemper-panel-dns-edit.socket etc/systemd/system/lemper-panel-dns-edit.service; do
        mkdir -p "$tree/${file%/*}"
        printf 'Fixture for %s\n' "$file" > "$tree/$file"
        chmod 0644 "$tree/$file"
        digest=$(sha256sum -- "$tree/$file")
        printf '%s  %s\n' "${digest%% *}" "${file##*/}"
    done > "$marker"
    chmod 0755 "$tree/usr/local/lib/lemper-panel/lemper-panel"
    chmod 0600 "$marker"
}

getent() {
    case "$1:${2:-}" in
        group:lemper-panel-tenant|group:24001) printf 'lemper-panel-tenant:x:24001:\n' ;;
        group:lemper-panel-admin|group:24002) printf 'lemper-panel-admin:x:24002:\n' ;;
        group:*) command getent "$@" ;;
        passwd:*)
            # All Linux identity checks must run inside the real operation lock.
            if flock -n "$lock" true; then return 1; fi
            command getent "$@" || return 1
            if [[ $# == 1 && ${shared_primary_group:-false} == true ]]; then
                printf 'shared:x:41000:%s::/nonexistent:/usr/sbin/nologin\n' "$(id -g daemon)"
            fi ;;
        *) return 2 ;;
    esac
}

record_site() {
    local domain="$1" owner="$2" root="$3"
    chown -- "$owner" "$root"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$domain" "$owner" "$root" php@8.4 false
    printf 'server {\n    root "%s";\n}\n' "$root" > "$tree/etc/nginx/sites-available/$domain.conf"
}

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

record_app() {
    local project="$1" owner="$2" state="$tree/etc/lemper/site-apps/other.example"
    mkdir -p "$project/public" "$state"
    chown -- "$owner" "$project"
    (
        umask 077
        printf 'OWNER_MARKER=lemper-app-v1\nDOMAIN=other.example\nMOUNT=/demo\nTYPE=laravel\nOWNER=%s\nWEBROOT=%s\nPUBLIC_ROOT=%s/public\nRUNTIME=php@8.4\n' \
            "$owner" "$project" "$project" > "$state/demo.conf"
    )
}

edit_json() {
    local file="$1"
    shift
    (umask 077; jq "$@" "$file" > "$file.next") && mv -T -- "$file.next" "$file"
}

bind_local_stack() {
    edit_json "$bindings" '.resources += [{id:"stack-host", kind:"stack", key:"localhost", owner:"person-ops"}]'
}

lemper_php_inventory() {
    [[ "$1" == fpm ]] && printf '8.4\nbad*.service\n'
}

lemper_component_present() {
    [[ "$1" == restic || "$1" == panel ]]
}

dpkg-query() { return 1; }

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

@test "stack dashboard reports local status and ownership gaps with identifier-only rows" {
    local dashboard="$current/admin/person-ops.dashboard.json" accounts="$tree/etc/lemper/accounts"
    bind_local_stack
    (
        umask 077
        mkdir "$accounts"
        touch "$tree/etc/memcached_memcache.conf"
        printf 'PASSWORD=private-fixture-value\n' > "$accounts/daemon.conf"
        touch "$accounts/nobody.conf" "$accounts/missinguser.conf" "$accounts/Bad+Username.conf"
    )
    cp "$tree/etc/nginx/sites-available/alice.example.conf" "$tree/etc/nginx/sites-available/unmanaged.example"
    cp "$tree/etc/lemper/sites/alice.example.conf" "$tree/etc/lemper/sites/invalid.example.conf"
    cp "$tree/etc/lemper/sites/alice.example.conf" "$tree/etc/lemper/sites/Bad+Domain.conf"
    edit_json "$enrollment" '.resources += [{id:"stale-site", kind:"site", key:"stale.example",
        owner:"person-alice", root:"/private/claimed/root", generation:1, actions:["site.read"]}]'
    lemper_panel_publish_inventory "$tree"
    jq -e '
        (keys == ["accounts","components","generation","observed_at","sites","stack","subject","version"]) and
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

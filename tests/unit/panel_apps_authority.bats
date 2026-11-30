#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'requires root in disposable Linux'
    base="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/validation.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/config.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/nginx/site.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/publication.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-authority.sh"
    # Overrides used by the sourced publisher and authority.
    # shellcheck disable=SC2329
    lemper_panel_publication_installed() { [[ "$1" == "$tree" ]]; }
    # shellcheck disable=SC2329
    lemper_panel_publication_gid() {
        case "$1" in tenant) printf '24001\n' ;; admin) printf '24002\n' ;; *) return 1 ;; esac
    }
    # shellcheck disable=SC2329
    lemper_panel_apps_pool_facts() { fixture_pool "$@"; }
    lemper_load_module services/panel/inventory
    lemper_load_module runtime/site/state
    lemper_load_module services/nginx/apps
    tree="$BATS_TEST_TMPDIR/tree"
    nginx="$tree/etc/nginx"
    current="$tree/run/lemper-panel-inventory/current"
    lock="$tree/run/lemper/operation.lock"
    enrollment="$tree/etc/lemper/panel/enrollments.json"
    bindings="$tree/etc/lemper/panel/current-bindings.json"
    site="$tree/webroots/parent"
    project="$tree/webroots/shop"
    public="$project/public"
    domain=parent.example
    marked="$tree/etc/lemper/site-apps/$domain/shop.conf"
    fragment="$nginx/site-apps/$domain/shop.conf"
    vhost="$nginx/sites-available/$domain.conf"
    enabled="$nginx/sites-enabled/$domain.conf"
    app_uid=$(id -u daemon)
    parent_uid=$(id -u bin)
    mkdir -p "${lock%/*}" "${enrollment%/*}" "$nginx/"{sites-available,sites-enabled,includes} \
        "${marked%/*}" "${fragment%/*}" "$site" "$public"
    chown bin "$site"
    touch "$public/index.php"
    chown daemon "$project" "$public" "$public/index.php"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$domain" bin "$site" php@8.2 false
    printf 'http {\n    include /etc/nginx/sites-enabled/*;\n}\n' > "$nginx/nginx.conf"
    printf '# LEMPer site type: default\nserver {\n    listen 80;\n    server_name %s;\n    root "%s";\n    include /etc/nginx/site-apps/%s/*.conf;\n    location ~ \\.php$ {\n        fastcgi_pass unix:/run/php/php8.2-fpm.bin.sock;\n    }\n}\n' \
        "$domain" "$site" "$domain" > "$vhost"
    ln -s "../sites-available/$domain.conf" "$enabled"
    cp "$base/etc/nginx/includes/"{fastcgi,rules_restriction}.conf "$nginx/includes/"
    create_mount php@8.3
    jq -n --arg site "$site" --arg public "$public" --argjson tenant "$app_uid" --argjson parent "$parent_uid" '
        {version:1, subjects:[
            {id:"owner-app", role:"hosting", login:"daemon", uid:$tenant},
            {id:"owner-site", role:"hosting", login:"bin", uid:$parent}],
         resources:[
            {id:"site-parent", kind:"site", key:"parent.example", owner:"owner-site", root:$site,
             generation:1, actions:["site.read"]},
            {id:"app-shop", kind:"app", key:"parent.example/shop", owner:"owner-app", root:$public,
             generation:2, actions:["app.read","app.runtime.switch","files.list","files.download"],
             runtimes:["php@8.3","php@8.4","php@8.5"]}]}
    ' > "$enrollment"
    jq '{version, identities:[.subjects[] | {subject:.id, login, uid}],
         resources:[.resources[] | {id, kind, key, owner, root}]}' "$enrollment" > "$bindings"
    chmod 0600 "$enrollment" "$bindings"
}

create_mount() {
    local runtime="$1"
    lemper_nginx_app_render /shop "$public" "/run/php/php${runtime#php@}-fpm.daemon.sock" > "$fragment"
    printf 'OWNER_MARKER=lemper-app-v1\nDOMAIN=%s\nMOUNT=/shop\nTYPE=laravel\nOWNER=daemon\nWEBROOT=%s\nPUBLIC_ROOT=%s\nRUNTIME=%s\n' \
        "$domain" "$project" "$public" "$runtime" > "$marked"
    chmod 0600 "$marked"
}

fixture_pool() {
    [[ "$1" == "$tree" && "$2" == daemon && "$3" == "$app_uid" ]] || return 1
    case "$4" in php@8.3|php@8.4) ;; *) return 1 ;; esac
    jq -nc --arg socket "/run/php/php${4#php@}-fpm.daemon.sock" --arg fingerprint "${pool_fingerprint:-first}" \
        '{socket:$socket, pool_fingerprint:$fingerprint}'
}

under_lock() {
    # shellcheck disable=SC2034 # Read by lemper_with_lock.
    local LEMPER_OPERATION_LOCK="$lock" callback="$1"
    shift
    lemper_with_lock "$callback" "$tree" "$@"
}

# Keep fixture edits protected and atomic, just as the publisher expects.
update_json() {
    local file="$1"
    shift
    jq "$@" "$file" > "$file.next" && chmod 0600 "$file.next" && mv -T "$file.next" "$file"
}

@test "publication exposes an independent Laravel mount while site and worker grants stay scoped" {
    update_json "$enrollment" '.resources[0].actions += ["site.database.read","site.backup.read"]'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == [{id:"app-shop", kind:"app", name:"parent.example/shop",
        generation:2, actions:["app.read","app.runtime.switch"]}]' "$current/tenant/owner-app.json"
    jq -e '.sites == []' "$current/workers/$app_uid.json"
    [ "$(stat -c '%u:%g:%a' "$current/apps/owner-app.json")" = 0:0:600 ]
    run setpriv --reuid 24001 --regid 24001 --clear-groups test -r "$current/apps/owner-app.json"
    [ "$status" -ne 0 ]

    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e --arg public "$public" '.resources | length == 1 and
        .[0] == {id:"app-shop", kind:"app", name:"parent.example", app_type:"laravel", document_root:$public,
                 mount:"/shop", runtime:"php@8.3", generation:2, revision:.[0].revision, choices:["php@8.4"]}
        and (.[0].revision | test("^[0-9a-f]{64}$"))' <<< "$output"

    run under_lock lemper_panel_apps_catalog owner-site
    [ "$status" -eq 0 ]
    jq -e --arg site "$site" '.resources == [{id:"site-parent", kind:"site", name:"parent.example",
        app_type:"default", document_root:$site, mount:"/", runtime:"php@8.2", generation:1, revision:"", choices:[]}]' <<< "$output"
    run under_lock lemper_panel_apps_target owner-site app-shop
    [ "$status" -eq 3 ]
}

@test "a root-verified app without switch policy is read-only and TLS-only mounting withholds alternatives" {
    update_json "$enrollment" 'del(.resources[1].runtimes)'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources | length == 1 and .[0].revision == "" and .[0].choices == []' <<< "$output"
    run under_lock lemper_panel_apps_target owner-app app-shop
    [ "$status" -eq 3 ]

    update_json "$enrollment" '.resources[1] |= (.runtimes = ["php@8.4"] | .actions -= ["app.runtime.switch"])'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources | length == 1 and .[0].revision == "" and .[0].choices == []' <<< "$output"

    update_json "$enrollment" '.resources[1].actions += ["app.runtime.switch"]'
    sed -i 's/listen 80;/listen 443 ssl;/' "$vhost"
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources | length == 1 and .[0].revision == "" and .[0].choices == []' <<< "$output"
}

@test "catalog and switch require current public and private grants, owner, and enabled host evidence" {
    lemper_panel_publish_inventory "$tree"
    update_json "$enrollment" '.resources[1].generation += 1'
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources == []' <<< "$output"
    run under_lock lemper_panel_apps_target owner-app app-shop
    [ "$status" -eq 3 ]
    lemper_panel_publish_inventory "$tree"

    mv -T "$enabled" "$enabled.disabled"
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources == []' <<< "$output"
    mv -T "$enabled.disabled" "$enabled"

    chown bin "$public"
    run under_lock lemper_panel_apps_target owner-app app-shop
    [ "$status" -eq 4 ]
    chown daemon "$public"

    update_json "$bindings" '.resources[1].owner = "owner-site"'
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 0 ]
    jq -e '.resources == []' <<< "$output"
    update_json "$bindings" '.resources[1].owner = "owner-app"'
    rm "$current/tenant/owner-app.json"
    run under_lock lemper_panel_apps_catalog owner-app
    [ "$status" -eq 3 ]
}

@test "switch revision changes when registration, pool evidence, or grant generation changes" {
    local before after
    lemper_panel_publish_inventory "$tree"
    before=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')
    [ "$before" = "$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')" ]
    pool_fingerprint=changed
    after=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')
    [ "$before" != "$after" ]

    before="$after"
    create_mount php@8.4
    after=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')
    [ "$before" != "$after" ]

    before="$after"
    update_json "$enrollment" '.resources[1].generation += 1'
    lemper_panel_publish_inventory "$tree"
    after=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')
    [ "$before" != "$after" ]
}

@test "recovery can prove the active route during a metadata mismatch but ordinary switch cannot" {
    local original facts
    lemper_panel_publish_inventory "$tree"
    original=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.host_fingerprint')
    sed -i 's/RUNTIME=php@8.3/RUNTIME=php@8.4/' "$marked"
    facts=$(under_lock lemper_panel_apps_route "$domain" /shop daemon "$app_uid" "$public")
    jq -e --arg original "$original" '.host_fingerprint == $original and .http' <<< "$facts"
    run under_lock lemper_panel_apps_target owner-app app-shop
    [ "$status" -eq 4 ]
    chmod 0666 "$fragment"
    run under_lock lemper_panel_apps_route "$domain" /shop daemon "$app_uid" "$public"
    [ "$status" -ne 0 ]
}

@test "publication refuses duplicate runtime policy, foreign runtimes, and a switch grant without read" {
    local resource="${enrollment%/*}/original.json"
    cp "$enrollment" "$resource"
    update_json "$enrollment" '.resources[1].runtimes += ["php@8.3"]'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    cp "$resource" "$enrollment"
    update_json "$enrollment" '.resources[1].runtimes = ["php@8.7"]'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    cp "$resource" "$enrollment"
    update_json "$enrollment" '.resources[1].actions -= ["app.read"]'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

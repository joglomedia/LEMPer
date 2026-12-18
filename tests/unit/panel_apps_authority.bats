#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_publication_identity.bash
. "$BATS_TEST_DIRNAME/panel_publication_identity.bash"

getent() { panel_fixture_getent "$@"; }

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
    lemper_load_module services/panel/lifecycle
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

@test "completed runtime switch receipts require a responsive mount and never rewrite its route" {
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-jobs.sh"
    # shellcheck disable=SC2329 # Substitute only the service reload and HTTP probe.
    lemper_panel_app_reload() { printf 'reload\n' >> "$tree/reloads"; }
    # shellcheck disable=SC2329
    lemper_panel_app_probe() {
        [[ "$1" == "$domain" && "$2" == /shop && ! -f "$tree/offline" ]] &&
            { [[ ! -f "$tree/reject-candidate" ]] || ! grep -qx 'RUNTIME=php@8.4' "$marked"; }
    }
    local installation request_id revision input before after phase expected request_index=0
    installation=$(printf '%064d' 1)
    install -d -m 0700 "$tree/var/lib/lemper-panel-apps"
    printf '%s\n' "$installation" > "$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    export LEMPER_PANEL_APPS_INSTALLATION="$installation"
    lemper_panel_publish_inventory "$tree"

    for phase in rolled_back applied; do
        request_index=$((request_index + 1))
        request_id=$(printf '%032d' "$request_index")
        revision=$(under_lock lemper_panel_apps_target owner-app app-shop | jq -er '.revision')
        input=$(jq -nc --arg request_id "$request_id" --arg revision "$revision" \
            '{subject:"owner-app",app:"app-shop",generation:2,runtime:"php@8.4",$request_id,$revision}')
        expected=php@8.4
        if [[ "$phase" == rolled_back ]]; then
            touch "$tree/reject-candidate"
            expected=php@8.3
        fi
        run lemper_panel_app_job "$tree" "$lock" switch <<< "$input"
        [ "$status" -eq 0 ]
        jq -e --arg runtime "$expected" --arg state "$phase" '. == {app:"app-shop",$runtime,$state}' <<< "$output"
        before=$(stat -c '%i:%y:%z' "$marked" "$fragment" "$tree/reloads")
        touch "$tree/offline"
        run lemper_panel_app_job "$tree" "$lock" switch <<< "$input"
        [ "$status" -eq 1 ]
        [ -z "$output" ]
        [ "$(< "$tree/var/lib/lemper-panel-apps/$request_id/phase")" = "$phase" ]
        rm -f -- "$tree/offline" "$tree/reject-candidate"
        run lemper_panel_app_job "$tree" "$lock" switch <<< "$input"
        [ "$status" -eq 0 ]
        jq -e --arg runtime "$expected" --arg state "$phase" '. == {app:"app-shop",$runtime,$state}' <<< "$output"
        after=$(stat -c '%i:%y:%z' "$marked" "$fragment" "$tree/reloads")
        [ "$before" = "$after" ]
    done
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

deploy_site_fixture() {
    # shellcheck source=/dev/null
    . "$base/lib/core/registry.sh"
    lemper_load_module services/nginx/vhost
    deploy_id='site-mail'
    deploy_domain=mail.example
    deploy_root="$tree/var/www/lemper-panel-projects/$deploy_id/public"
    deploy_conf="$nginx/sites-available/$deploy_domain.conf"
    deploy_pool="$tree/etc/php/8.3/fpm/pool.d/daemon.conf"
    mkdir -p "$deploy_root" "$nginx/conf.d" "${deploy_pool%/*}"
    printf '[daemon]\nphp_admin_value[open_basedir] = /home/daemon:/var/lib/php/lemper/daemon:%s\n' \
        "$deploy_root" > "$deploy_pool"
    chown daemon "$deploy_root"
    cp -r "$base/etc/nginx/includes/." "$nginx/includes/"
    cp "$base/etc/nginx/fastcgi_params" "$nginx/"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$deploy_domain" daemon "$deploy_root" php@8.3 false
    LEMPER_NGINX_DIR="$nginx" lemper_nginx_render_site snappymail "$deploy_domain" "$deploy_root" daemon 8.3 > "$deploy_conf"
    ln -s "../sites-available/$deploy_domain.conf" "$nginx/sites-enabled/$deploy_domain.conf"
    sed -i '/sites-enabled/i\    include /etc/nginx/conf.d/*.conf;' "$nginx/nginx.conf"
    # shellcheck disable=SC2016 # jq expands its named arguments.
    update_json "$enrollment" --arg id "$deploy_id" --arg domain "$deploy_domain" --arg root "$deploy_root" \
        '.resources += [{id:$id, key:$domain, root:$root, owner:"owner-app", kind:"site", generation:4,
                         actions:["site.read","site.app.deploy"]}]'
    # shellcheck disable=SC2016
    update_json "$bindings" --slurpfile en "$enrollment" \
        '.resources += [$en[0].resources[-1] | {id, kind, key, owner, root}]'
    lemper_panel_publish_inventory "$tree"
}

@test "deployment authority survives public replacement and expires with pool, grant or vhost changes" {
    deploy_site_fixture
    local original revised
    original=$(under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id")
    jq -e --arg root "$deploy_root" --argjson uid "$app_uid" '
        . == {subject:"owner-app",site:"site-mail",generation:4,domain:"mail.example",login:"daemon",
              $uid,$root,runtime:"php@8.3",fingerprint:.fingerprint} and (.fingerprint|test("^[0-9a-f]{64}$"))' <<< "$original"
    mv -T -- "$deploy_root" "$deploy_root.old"
    mkdir "$deploy_root"
    touch "$deploy_root/index.php"
    chown daemon "$deploy_root"
    [[ "$(TZ=Asia/Jakarta under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id")" == "$original" ]]
    pool_fingerprint=restarted
    revised=$(under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id")
    [[ "$revised" != "$original" ]]
    unset pool_fingerprint
    sed -i 's/^    listen 80;/    listen 127.0.0.1:80;/' "$deploy_conf"
    sed -i '/^    server_name /a\    include /etc/nginx/includes/modsec.conf;' "$deploy_conf"
    revised=$(under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id")
    [[ "$original" != "$revised" ]]
    update_json "$enrollment" '.resources[-1].generation += 1'
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 3 ]]
    lemper_panel_publish_inventory "$tree"
    revised=$(under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id")
    jq -e '.generation == 5' <<< "$revised"
    update_json "$bindings" '.resources[-1].owner = "owner-site"'
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 3 ]]
}

@test "SnappyMail deployment checks the private-data rules, exact PHP handler and included FastCGI policy" {
    deploy_site_fixture
    local original="$deploy_conf.original" edit
    cp "$deploy_conf" "$original"
    for edit in 's/^# LEMPer site type: snappymail$/# LEMPer site type: default/' \
        '/location \^~ \/data\//d' '/location ~ \^\/snappymail/d' '/location ~ \\\.php/d' \
        's|location = /index.php|location ~ \\.php$|' 's|php8.3-fpm.daemon|php8.3-fpm.bin|' \
        '/server_name /s/;/ other.example;/'; do
        sed "$edit" "$original" > "$deploy_conf"
        run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
        [[ "$status" == 4 ]]
    done
    cp "$original" "$deploy_conf"
    sed -i "s|:$deploy_root||" "$deploy_pool"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    sed -i "/open_basedir/s|$|:$deploy_root|" "$deploy_pool"
    sed -i '/^fastcgi_param SCRIPT_FILENAME /d' "$nginx/fastcgi_params"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
}

@test "deployment rejects overlapping active routes, bound apps and tenant-controlled ancestors or roots" {
    deploy_site_fixture
    local extra="$nginx/conf.d/peer.conf"
    printf 'server { listen 80; server_name peer.example; location /files { alias "%s/"; } }\n' \
        "$deploy_root" > "$extra"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    printf 'server { listen 80; server_name MAIL.EXAMPLE; root "%s"; }\n' "$site" > "$extra"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    rm "$extra"
    mkdir "$deploy_root/second"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record peer.example daemon "$deploy_root/second" php@8.3 false
    chown daemon "$deploy_root/second"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    rm "$tree/etc/lemper/sites/peer.example.conf"
    update_json "$bindings" '.resources[1].key = "mail.example/shop"'
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    update_json "$bindings" '.resources[1].key = "parent.example/shop"'
    chmod 0777 "${deploy_root%/*}"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    chmod 0755 "${deploy_root%/*}"
    chown bin "$deploy_root"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
}

@test "catalog previews only the granted site and preserves site listings when staging is unavailable" {
    deploy_site_fixture
    local preview_calls="$tree/preview-calls"
    # shellcheck disable=SC2329 # Invoked by the catalog.
    lemper_panel_deploy_preview() {
        printf '%s\n' "$*" >> "$preview_calls"
        [[ "$1:$2:$3" == "$tree:owner-app:$deploy_id" && -z "${missing_stage:-}" ]] || return 4
        jq -nc --arg revision "$(printf '%064d' 42)" '{application:"snappymail",version:"1.2.3",$revision}'
    }
    run under_lock lemper_panel_apps_catalog owner-site
    [[ "$status" == 0 && ! -e "$preview_calls" ]]
    run under_lock lemper_panel_apps_catalog owner-app
    [[ "$status" == 0 ]]
    jq -e 'any(.resources[]; .kind=="site" and .deployment.version=="1.2.3")' <<< "$output"
    missing_stage=true run under_lock lemper_panel_apps_catalog owner-app
    [[ "$status" == 0 ]]
    jq -e 'any(.resources[]; .id=="site-mail" and (has("deployment")|not))' <<< "$output"
    update_json "$enrollment" '.resources[-1].actions = ["site.read"]'
    lemper_panel_publish_inventory "$tree"
    rm "$preview_calls"
    run under_lock lemper_panel_apps_catalog owner-app
    [[ "$status" == 0 && ! -e "$preview_calls" ]]
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 3 ]]
}

@test "a host-only bind into a peer or over a project ancestor withdraws deployment" {
    deploy_site_fixture
    local device source mount_target mount_root mount_mode=ro
    device=$(stat -c '%Hd:%Ld' -- "$deploy_root")
    source=$(lemper_panel_publication_fsroot "$deploy_root")
    mount_target="$site/shared"
    mount_root="$source"
    # The already running gateway still sees its original mount table.
    findmnt() {
        if [[ "$1" == --task && "$2" == 1 ]]; then
            command findmnt "${@:3}" | jq --arg target "$mount_target" --arg fsroot "$mount_root" --arg dev "$device" \
                --arg mode "$mount_mode" '.filesystems += [{$target,$fsroot,"maj:min":$dev,"vfs-options":$mode,"fs-options":"rw"}]'
        else
            command findmnt "$@"
        fi
    }
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    mount_target="$tree/unregistered"
    mount_root="${source%/*}/.stage/project"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    mount_target="${deploy_root%/*}"
    mount_root="/other-project"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    # systemd may remount the same backing directory at its original path.
    mount_root="${source%/*}"
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 4 ]]
    mount_mode=rw
    run under_lock lemper_panel_apps_deploy_site owner-app "$deploy_id"
    [[ "$status" == 0 ]]
}

@test "database deletion survives authority filtering only on a current site grant" {
    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.read","site.database.delete"] else . end'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_authorized owner-site
    [ "$status" -eq 0 ]
    jq -e '.resources[0] | .id == "site-parent" and (.actions | index("site.database.delete") != null)' <<< "$output"

    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.database.delete"] else . end'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

@test "database login deletion survives authority filtering only on a current site grant" {
    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.read","site.database.login.delete"] else . end'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_authorized owner-site
    [ "$status" -eq 0 ]
    jq -e '.resources[0] | .id == "site-parent" and (.actions | index("site.database.login.delete") != null)' <<< "$output"

    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.database.login.delete"] else . end'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

@test "database export survives authority filtering only on a current site grant" {
    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.read","site.database.export"] else . end'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_authorized owner-site
    [ "$status" -eq 0 ]
    jq -e '.resources[0] | .id == "site-parent" and (.actions | index("site.database.export") != null)' <<< "$output"

    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.database.export"] else . end'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

@test "database download survives authority filtering only on a current site grant" {
    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.read","site.database.download"] else . end'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_authorized owner-site
    [ "$status" -eq 0 ]
    jq -e '.resources[0] | .id == "site-parent" and (.actions | index("site.database.download") != null)' <<< "$output"

    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.database.download"] else . end'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

@test "database restore survives authority filtering only on a current site grant" {
    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.read","site.database.restore"] else . end'
    lemper_panel_publish_inventory "$tree"
    run under_lock lemper_panel_apps_authorized owner-site
    [ "$status" -eq 0 ]
    jq -e '.resources[0] | .id == "site-parent" and (.actions | index("site.database.restore") != null)' <<< "$output"

    update_json "$enrollment" '.resources[] |= if .id == "site-parent" then .actions = ["site.database.restore"] else . end'
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
}

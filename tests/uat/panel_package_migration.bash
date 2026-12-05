#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The package runner supplies the disposable host and browser fixtures.

migration_app=/usr/share/nginx/html/lcp/filemanager
migration_site=/var/www/migration-site
migration_dir='/srv/customer media'

panel_migration_refresh() (
    local core=/opt/lemper/current
    # shellcheck source=/dev/null
    . "$core/lib/core/loader.sh"
    lemper_load_module services/tools/legacy-filemanager
    lemper_with_lock lemper_legacy_filemanager_install ''
)

panel_migration_legacy_http() {
    local path="$1"
    curl "${curl_args[@]}" --resolve "$site_host:8083:127.0.0.1" --netrc-file "$work/legacy.netrc" \
        --cacert "/etc/letsencrypt/live/$site_host/fullchain.pem" -o "$work/legacy-response" \
        --write-out '%{http_code}' "https://$site_host:8083$path"
}

panel_migration_setup() {
    local login dir kind dev ino subject resource label host=migration.panel-uat.test
    local legacy_directory="$migration_dir"
    local conf="$migration_app/config" enroll="$panel_inputs/enrollments.json" bindings="$panel_inputs/current-bindings.json"
    # Start with the old administrator server layout so retirement exercises an installed upgrade.
    sed -i '\|^[[:space:]]*include /etc/nginx/lemper-admin.d/|d' /etc/nginx/conf.d/lemper-legacy-uat.conf
    panel_migration_refresh
    if [[ "$ID" == ubuntu ]]; then
        legacy_directory=storage/migratemedia
        migration_dir="$migration_app/$legacy_directory"
        install -d -o root -g root -m 0755 "$migration_app/storage"
    fi
    install -d -m 0755 /usr/share/nginx/html/lcp/dbadmin
    printf 'Sibling administration tool\n' >"$work/adminer-sentinel"
    install -m 0644 "$work/adminer-sentinel" /usr/share/nginx/html/lcp/dbadmin/check.txt
    printf 'Legacy file route\n' >"$work/filemanager-sentinel"
    install -m 0644 "$work/filemanager-sentinel" "$migration_app/check.txt"
    for kind in site directory; do
        case "$kind" in
            site) login=migrateweb; dir="$migration_site"; label="$host" ;;
            directory) login=migratemedia; dir="$migration_dir"; label='Customer media' ;;
        esac
        subject="migrate-$kind"
        resource="legacy-$kind"
        useradd --create-home --shell /bin/bash "$login"
        install -d -o "$login" -g "$login" -m 0755 "$dir"
        printf 'File owned by %s\n' "$login" >"$work/$login.data"
        install -o "$login" -g "$login" -m 0644 "$work/$login.data" "$dir/customer.txt"
        openssl rand -hex 24 | tr -d '\n' >"$work/$subject.password"
        if [[ "$kind" == site ]]; then
            panel_file_site_record "$host" "$login" "$dir" php@8.4
            panel_file_vhost "$host" "$login" "$dir" 8.4
            ln -s "/etc/nginx/sites-available/$host.conf" "/etc/nginx/sites-enabled/$host.conf"
        fi
        panel_file_export "$login" "$resource" "$dir"
        read -r dev ino < <(stat -c '%d %i' -- "$dir")
        jq --arg id "$subject" --arg login "$login" --argjson uid "$(id -u "$login")" --arg resource "$resource" \
            --arg kind "$kind" --arg key "$label" --arg dir "$dir" '
            .subjects += [{id:$id,role:"hosting",login:$login,uid:$uid,legacy_login:$login}] |
            .resources += [{id:$resource,kind:$kind,key:$key,root:$dir,owner:$id,generation:1,
                actions:((if $kind=="site" then ["site.read"] else [] end) + ["files.list","files.download"])}]
        ' "$enroll" >"$enroll.next"
        mv -T -- "$enroll.next" "$enroll"
        jq --arg id "$subject" --arg login "$login" --argjson uid "$(id -u "$login")" --arg resource "$resource" \
            --arg kind "$kind" --arg key "$label" --arg dir "$dir" --arg dev "$dev" --arg ino "$ino" '
            .identities += [{subject:$id,login:$login,uid:$uid}] |
            .resources += [({id:$resource,kind:$kind,key:$key,root:$dir,owner:$id} +
                (if $kind=="directory" then {dev:$dev,ino:$ino} else {} end))]
        ' "$bindings" >"$bindings.next"
        mv -T -- "$bindings.next" "$bindings"
        systemctl enable --now "lemper-panel-worker@$login.socket"
    done
    # Opaque synthetic password verifiers have no usable logins in this fixture.
    printf "<?php\nreturn ['migrateweb' => 'fixture-opaque-1', 'migratemedia' => 'fixture-opaque-2'];\n" >"$conf/auth.php"
    printf "<?php\nreturn ['migrateweb' => '%s', 'migratemedia' => '%s'];\n" "$migration_site" "$legacy_directory" >"$conf/directories.php"
    sha256sum "$conf/auth.php" "$conf/directories.php" "$migration_site/customer.txt" "$migration_dir/customer.txt" >"$work/migrated.sha256"
    nginx -t
    systemctl reload nginx
    "$panel_publisher"
    lemperctl panel migration review >"$work/migration-review"
    [[ $(panel_migration_legacy_http /lcp/filemanager/check.txt) == 200 ]]
    cmp "$work/filemanager-sentinel" "$work/legacy-response"
    if lemperctl panel migration retire; then return 1; fi
}

panel_migration_browse() {
    local kind="$1" login="$2" generation="$3" subject="migrate-$1" path
    panel_admin_expect_status 200 "$tenant_host" "$subject" "/sites?site=legacy-$kind"
    path=$(panel_file_link '/files?' 'Browse files')
    [[ -n "$path" ]]
    panel_admin_expect_status 200 "$tenant_host" "$subject" "$path"
    path=$(panel_file_link '/download?' customer.txt)
    [[ "$path" == *"generation=$generation"* ]]
    panel_admin_expect_status 200 "$tenant_host" "$subject" "$path"
    cmp "$work/$login.data" "$work/account.html"
}

panel_migration_account() {
    local kind="$1" login="$2" other="$3" subject="migrate-$1"
    panel_account_issue_credentials tenant "$subject" "$subject" migration invite
    if lemperctl panel migration confirm "$subject" "legacy-$kind"; then return 1; fi
    panel_account_redeem accept "$tenant_host" "$subject-invite" "$subject" "$subject" "$subject"
    panel_account_login accept "$tenant_host" "$subject" "$subject" "$subject"
    panel_migration_browse "$kind" "$login" 1
    panel_file_deny "$tenant_host" "$subject" "/download?site=legacy-$other&generation=1&path=customer.txt"
    lemperctl panel migration confirm "$subject" "legacy-$kind"
}

panel_migration_site() {
    panel_migration_account site migrateweb directory
    if lemperctl panel migration retire; then return 1; fi
    [[ $(panel_migration_legacy_http /lcp/filemanager/check.txt) == 200 ]]
}

panel_migration_directory() {
    local enroll="$panel_inputs/enrollments.json"
    panel_migration_account directory migratemedia site
    jq '(.resources[] | select(.id=="legacy-site")).generation=2' "$enroll" >"$enroll.next"
    mv -T -- "$enroll.next" "$enroll"
    "$panel_publisher"
    if lemperctl panel migration retire; then return 1; fi
    panel_file_deny "$tenant_host" migrate-site '/download?site=legacy-site&generation=1&path=customer.txt'
    lemperctl panel migration review >"$work/migration-review"
    panel_migration_browse site migrateweb 2
    lemperctl panel migration confirm migrate-site legacy-site
    lemperctl panel migration retire
    lemperctl panel migration retire
    panel_migration_refresh
    panel_migration_preserved
    panel_migration_browse directory migratemedia 1
}

panel_migration_preserved() {
    local path code _attempt
    for path in /lcp/filemanager /lcp/filemanager/ /lcp/filemanager/check.txt /lcp/filemanager/index.php; do
        for _attempt in {1..20}; do
            code=$(panel_migration_legacy_http "$path")
            [[ "$code" == 404 || "$code" == 410 || "$code" == 403 ]] && break
            sleep 0.25
        done
        [[ "$code" == 404 || "$code" == 410 || "$code" == 403 ]]
    done
    [[ $(panel_migration_legacy_http /lcp/dbadmin/check.txt) == 200 ]]
    cmp -- "$work/adminer-sentinel" "$work/legacy-response"
    [[ $(panel_migration_legacy_http /lcp/) == 200 ]]
    cmp -- "$work/legacy-page" "$work/legacy-response"
    sha256sum --strict --check "$work/migrated.sha256"
    [[ $(stat -c %U -- "$migration_site/customer.txt") == migrateweb &&
        $(stat -c %U -- "$migration_dir/customer.txt") == migratemedia ]]
    site_survives
}

panel_migration_cleanup() {
    local site_export="$exports/migrateweb/legacy-site" dir_export="$exports/migratemedia/legacy-directory"
    umount -- "$site_export" "$dir_export"
    rmdir -- "$site_export" "$dir_export" "${site_export%/*}" "${dir_export%/*}"
    sha256sum --strict --check "$work/migrated.sha256"
}

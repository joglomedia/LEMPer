#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] ||
        skip 'requires root and Bash 5 in disposable Linux'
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
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-jobs.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/db-jobs.sh"
    lemper_load_module services/panel/inventory
    lemper_load_module runtime/site/state
    lemper_load_module services/nginx/apps
    lemper_load_module services/hosting/plans
    lemper_load_module services/hosting/database
    # shellcheck disable=SC2329 # Invoked by the sourced publication module.
    lemper_panel_publication_installed() { [[ "$1" == "$tree" ]]; }
    # shellcheck disable=SC2329 # Invoked by the sourced publication module.
    lemper_panel_publication_gid() { fixture_gid "$@"; }
    # shellcheck disable=SC2329 # Invoked by the sourced authority module.
    lemper_panel_apps_pool_facts() { fixture_pool "$@"; }
    # shellcheck disable=SC2329 # Invoked by the sourced job module.
    lemper_panel_app_probe() { fixture_probe "$@"; }
    # shellcheck disable=SC2329 # Invoked by the sourced job module.
    lemper_panel_app_reload() { fixture_reload "$@"; }
    # shellcheck disable=SC2329 # Invoked by the sourced hosting database module.
    lemper_panel_host_profile_value() { printf '\n'; }

    tree="$BATS_TEST_TMPDIR/tree"
    nginx="$tree/etc/nginx"
    state="$tree/var/lib/lemper-panel-apps"
    fence="$tree/var/lib/lemper-panel-installation"
    lock="$tree/run/lemper/operation.lock"
    enrollment="$tree/etc/lemper/panel/enrollments.json"
    bindings="$tree/etc/lemper/panel/current-bindings.json"
    domain=parent.example
    site="$tree/webroots/parent"
    project="$tree/webroots/shop"
    public="$project/public"
    metadata="$tree/etc/lemper/site-apps/$domain/shop.conf"
    fragment="$nginx/site-apps/$domain/shop.conf"
    sibling="${fragment%/*}/other.conf"
    vhost="$nginx/sites-available/$domain.conf"
    active="$BATS_TEST_TMPDIR/active"
    reloads="$BATS_TEST_TMPDIR/reloads"
    probes="$BATS_TEST_TMPDIR/probes"
    app_uid=$(id -u daemon)
    request_id=0123456789abcdef0123456789abcdef
    export LEMPER_PANEL_APPS_INSTALLATION=1111111111111111111111111111111111111111111111111111111111111111
    install -d -m 0700 "$state"
    install -d -m 0755 "${lock%/*}" "${enrollment%/*}" "$nginx/"{sites-available,sites-enabled,includes} \
        "${metadata%/*}" "${fragment%/*}" "$site" "$public"
    chown bin "$site"
    touch "$public/index.php"
    chown daemon "$project" "$public" "$public/index.php"
    printf '%s\n' "$LEMPER_PANEL_APPS_INSTALLATION" > "$fence"
    chmod 0644 "$fence"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$domain" bin "$site" php@8.2 false
    printf 'http {\n    include /etc/nginx/sites-enabled/*;\n}\n' > "$nginx/nginx.conf"
    printf '%s\n' 'server {' '    listen 80;' "    server_name $domain;" "    root \"$site\";" \
        "    include /etc/nginx/site-apps/$domain/*.conf;" '    location ~ \.php$ {' \
        '        fastcgi_pass unix:/run/php/php8.2-fpm.bin.sock;' '    }' '}' > "$vhost"
    ln -s "../sites-available/$domain.conf" "$nginx/sites-enabled/$domain.conf"
    cp "$base/etc/nginx/includes/"{fastcgi,rules_restriction}.conf "$nginx/includes/"
    write_mounted_runtime php@8.3
    lemper_nginx_app_render /other "$site" /run/php/php8.2-fpm.bin.sock > "$sibling"
    chmod 0644 "$sibling"
    printf 'php@8.3\n' > "$active"
    touch "$reloads" "$probes"
    jq -n --arg domain "$domain" --arg root "$public" --argjson uid "$app_uid" '
        {version:1, subjects:[{id:"owner-app", role:"hosting", login:"daemon", uid:$uid}],
         resources:[{id:"app-shop", kind:"app", key:($domain + "/shop"), owner:"owner-app", root:$root,
                     generation:2, actions:["app.read","app.runtime.switch"], runtimes:["php@8.3","php@8.4"]}]}
    ' > "$enrollment"
    jq '{version, identities:[.subjects[] | {subject:.id, login, uid}],
         resources:[.resources[] | {id, kind, key, owner, root}]}' "$enrollment" > "$bindings"
    chmod 0600 "$enrollment" "$bindings"
    lemper_panel_publish_inventory "$tree"
    revision=$(set -o pipefail; catalog | jq -er '.resources[0].revision | select(test("^[a-f0-9]{64}$"))')
    [[ "$revision" =~ ^[a-f0-9]{64}$ ]]
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '
        {subject:"owner-app", app:"app-shop", generation:2, $revision, runtime:"php@8.4", $request_id}
    ')
    baseline=$(sha256sum -- "$fragment" "$metadata" "$vhost" "$sibling")
}

write_mounted_runtime() {
    local runtime="$1"
    lemper_nginx_app_render /shop "$public" "/run/php/php${runtime#php@}-fpm.daemon.sock" > "$fragment.next"
    printf '%s\n' 'OWNER_MARKER=lemper-app-v1' "DOMAIN=$domain" 'MOUNT=/shop' 'TYPE=laravel' 'OWNER=daemon' \
        "WEBROOT=$project" "PUBLIC_ROOT=$public" "RUNTIME=$runtime" > "$metadata.next"
    chmod 0644 "$fragment.next"
    chmod 0600 "$metadata.next"
    mv -T "$fragment.next" "$fragment"
    mv -T "$metadata.next" "$metadata"
}

fixture_gid() {
    case "$1" in
        tenant) printf '24001\n' ;;
        admin) printf '24002\n' ;;
        *) return 1 ;;
    esac
}

fixture_pool() {
    [[ "$1:$2:$3" == "$tree:daemon:$app_uid" && "$4" != "${missing_pool:-}" ]] || return 1
    case "$4" in php@8.2|php@8.3|php@8.4) ;; *) return 1 ;; esac
    jq -nc --arg socket "/run/php/php${4#php@}-fpm.daemon.sock" \
        --arg pool_fingerprint "${pool_fingerprint:-fixture}" '{$socket,$pool_fingerprint}'
}

fixture_probe() {
    [[ "$1:$2" == "$domain:/shop" ]] || return 1
    local serving
    read -r serving < "$active" || return 1
    printf '%s\n' "$serving" >> "$probes"
    [[ "$serving" != "${unhealthy_runtime:-}" ]]
}

fixture_reload() {
    local version
    version=$(sed -n 's/^    fastcgi_pass unix:\/run\/php\/php\(8\.[2-5]\)-fpm\.daemon\.sock;$/\1/p' "$fragment")
    [[ -n "$version" ]] || return 1
    printf 'php@%s\n' "$version" >> "$reloads"
    [[ "php@$version" != "${fail_reload:-}" ]] || return 1
    printf 'php@%s\n' "$version" > "$active"
    if [[ "php@$version" == "${interrupt_reload:-}" ]]; then
        kill -KILL "$BASHPID"
    fi
}

logger() { :; }

error() { printf '%s\n' "$*" >&2; }

success() { :; }

catalog() { lemper_panel_app_job "$tree" "$lock" catalog <<< '{"subject":"owner-app"}'; }

switch_app() { lemper_panel_app_job "$tree" "$lock" switch <<< "${1:-$submission}"; }

result_is() {
    [ "$status" -eq 0 ]
    jq -e --arg runtime "$1" --arg state "$2" '. == {app:"app-shop", $runtime, $state}' <<< "$output"
}

expect_baseline() {
    [ "$(sha256sum -- "$fragment" "$metadata" "$vhost" "$sibling")" = "$baseline" ]
    [ "$(cat "$active")" = php@8.3 ]
}

enable_database_site() {
    local uid uuid
    db_domain=db.example
    db_root="$tree/webroots/db"
    hosting_root="$tree/etc/lemper/hosting"
    states="$tree/etc/lemper/sites"
    legacy="$tree/etc/lemper/vhost.d"
    install -d -m 0755 "$db_root" "$legacy"
    printf '<p>db fixture</p>\n' > "$db_root/index.html"
    chown -R daemon:daemon "$db_root"
    install -d -m 0700 "$hosting_root"/{plans,assignments,database-claims}
    LEMPER_SITE_STATE_DIR="$states" lemper_site_record "$db_domain" daemon "$db_root" static false
    db_vhost="$nginx/sites-available/$db_domain.conf"
    printf '%s\n' 'server {' '    listen 80;' "    server_name $db_domain;" "    root \"$db_root\";" '}' > "$db_vhost"
    ln -s "../sites-available/$db_domain.conf" "$nginx/sites-enabled/$db_domain.conf"
    jq --arg domain "$db_domain" --arg root "$db_root" '
        .resources += [{id:"site-db", kind:"site", key:$domain, owner:"owner-app", root:$root,
                        generation:4, actions:["site.read","site.database.create","site.database.rotate","site.database.delete","site.database.login.delete","site.database.export","site.database.download","site.database.restore"]}]
    ' "$enrollment" > "$enrollment.new"
    jq --arg domain "$db_domain" --arg root "$db_root" '
        .resources += [{id:"site-db", kind:"site", key:$domain, owner:"owner-app", root:$root}]
    ' "$bindings" > "$bindings.new"
    chmod 0600 "$enrollment.new" "$bindings.new"
    mv -T "$enrollment.new" "$enrollment"
    mv -T "$bindings.new" "$bindings"
    uid=$(id -u daemon)
    uuid=00000000-0000-0000-0000-000000000000
    printf '1024 2048 0 4096 databases=1 db_users=1\n' > "$hosting_root/plans/starter.conf"
    printf '1 starter %s %s %s 0 0 0 0 0 0 0 0 1024 0 0 4096 active\n' \
        "$uid" "$tree/home" "$uuid" > "$hosting_root/assignments/daemon.conf"
    chmod 0600 "$hosting_root/plans/starter.conf" "$hosting_root/assignments/daemon.conf"
    export LEMPER_HOSTING_ROOT="$hosting_root" LEMPER_HOSTING_TREE="$tree"
    export LEMPER_SITE_STATE_DIR="$states" LEMPER_NGINX_DIR="$nginx"
    lemper_panel_publish_inventory "$tree"
}

install_database_sql_stub() {
    db_live="$BATS_TEST_TMPDIR/sql-live"
    db_sql_calls="$BATS_TEST_TMPDIR/sql-calls"
    db_granted="$BATS_TEST_TMPDIR/sql-granted"
    printf 'database\tmysql\n' > "$db_live"
    : > "$db_granted"
    : > "$db_sql_calls"
    db_database=$1
    db_login=$2
    db_probe="$BATS_TEST_TMPDIR/sql-probe"
    : > "$db_probe"
    db_export_calls="$BATS_TEST_TMPDIR/export-calls"
    db_fail_export_file="$BATS_TEST_TMPDIR/export-fail"
    db_import_input="$BATS_TEST_TMPDIR/import-input"
    db_import_calls="$BATS_TEST_TMPDIR/import-calls"
    db_fail_import_file="$BATS_TEST_TMPDIR/import-fail"
    db_size_rows=$'app_db\t4096\n'
    db_size_fail=false
    : > "$db_export_calls"
    : > "$db_import_input"
    : > "$db_import_calls"
    export db_import_input db_import_calls db_fail_import_file
    install -d -m 0755 "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/mariadb" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" --database="* ]]; then
    cat >> "$db_import_input"
    printf 'import\n' >> "$db_import_calls"
    [[ ! -e "$db_fail_import_file" ]] || exit 1
fi
exit 0
EOF
    cat > "$BATS_TEST_TMPDIR/bin/mariadb-dump" <<EOF
#!/usr/bin/env bash
[[ ! -e "$db_fail_export_file" ]] || exit 1
printf 'CREATE DATABASE /*!32312 IF NOT EXISTS*/ \`%s\`;\n' "$db_database"
printf 'USE \`%s\`;\n' "$db_database"
printf 'CREATE TABLE export_fixture (id int);\n'
printf 'dump\n' >> "$db_export_calls"
EOF
    chmod 0755 "$BATS_TEST_TMPDIR/bin/mariadb" "$BATS_TEST_TMPDIR/bin/mariadb-dump"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    # shellcheck disable=SC2329 # Called by the sourced hosting database module.
    lemper_hosting_database_sql() {
        local statement
        if [[ "${1:-}" == -e ]]; then
            statement="${2:-}"
            case "$statement" in
                *'JOIN information_schema.SCHEMATA'*)
                    if [[ "${db_grant_live:-true}" == true && -s "$db_granted" ]] &&
                        grep -Fxq "database	$(cat "$db_granted")" "$db_live"; then
                        printf '1\n'
                    else
                        printf '0\n'
                    fi ;;
                *'SHOW GRANTS'*)
                    printf 'GRANT USAGE ON *.* TO `%s`@`localhost` IDENTIFIED BY PASSWORD '\''*HASH'\''\n' "$db_login"
                    if [[ -s "$db_granted" ]]; then
                        printf 'GRANT ALL PRIVILEGES ON `%s`.* TO `%s`@`localhost`\n' \
                            "$(cat "$db_granted")" "$db_login"
                    fi ;;
                *'SUM(t.DATA_LENGTH'*)
                    [[ "${db_size_fail:-false}" != true ]] || return 1
                    printf '%s' "${db_size_rows:-}" ;;
                *information_schema.TABLES*)
                    if [[ -s "$db_import_input" ]]; then printf '1\n'; else printf '0\n'; fi ;;
                *information_schema.SCHEMATA*) cat "$db_live" ;;
                *'FROM mysql.db'*) printf '0\n' ;;
                *'CREATE DATABASE'*)
                    schema=$(sed -n 's/.*CREATE DATABASE[^`]*`\([^`]*\)`.*/\1/p' <<< "$statement")
                    [[ -n "$schema" ]] || schema="$db_database"
                    printf 'database\t%s\n' "$schema" >> "$db_live"
                    printf 'CREATE DATABASE\n' >> "$db_sql_calls" ;;
                *'CREATE USER'*)
                    printf 'login\t%s\n' "$db_login" >> "$db_live"
                    printf 'CREATE USER\n' >> "$db_sql_calls" ;;
                *'DROP DATABASE'*)
                    [[ "${db_fail_drop:-false}" != true ]] || return 1
                    schema=$(sed -n 's/.*DROP DATABASE[^`]*`\([^`]*\)`.*/\1/p' <<< "$statement")
                    [[ -n "$schema" ]] || schema="$db_database"
                    grep -Fxv "database	$schema" "$db_live" > "$db_live.next"
                    mv -T "$db_live.next" "$db_live"
                    printf 'DROP DATABASE\n' >> "$db_sql_calls" ;;
                *'GRANT ALL PRIVILEGES'*)
                    printf '%s\n' "$db_database" > "$db_granted"
                    printf 'GRANT\n' >> "$db_sql_calls" ;;
                *'DROP USER'*)
                    [[ "${db_fail_login_drop:-false}" != true ]] || return 1
                    grep -Fxv "login	$db_login" "$db_live" > "$db_live.next"
                    mv -T "$db_live.next" "$db_live"
                    : > "$db_granted"
                    printf 'DROP USER\n' >> "$db_sql_calls" ;;
                *) printf 'statement\n' >> "$db_sql_calls" ;;
            esac
            return 0
        fi
        statement=$(cat) || return 1
        case "$statement" in
            *'CREATE USER'*)
                [[ "${db_fail_user:-false}" != true ]] || return 1
                printf 'login\t%s\n' "$db_login" >> "$db_live"
                printf 'CREATE USER\n' >> "$db_sql_calls" ;;
            *'ALTER USER'*)
                [[ "${db_fail_alter:-false}" != true ]] || return 1
                printf 'ALTER USER\n' >> "$db_sql_calls" ;;
            *) printf 'statement\n' >> "$db_sql_calls" ;;
        esac
    }
    # shellcheck disable=SC2329 # Called by the sourced hosting database module.
    lemper_hosting_database_login_probe() {
        printf '%s\n' "$2" > "$db_probe"
        [[ "${db_fail_probe:-false}" != true ]]
    }
}

database_request() {
    jq -nc --arg site "${1:-site-db}" --arg database "${2:-app_db}" --arg login "${3:-app.user}" \
        --arg request_id "$request_id" --argjson generation "${4:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $database, $login}'
}

db_catalog() { lemper_panel_app_job "$tree" "$lock" database-catalog <<< '{"subject":"owner-app"}'; }

db_create() { lemper_panel_app_job "$tree" "$lock" database-create <<< "${1:-$(database_request)}"; }

database_rotate_request() {
    jq -nc --arg site "${1:-site-db}" --arg login "${2:-app.user}" \
        --arg request_id "$request_id" --argjson generation "${3:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $login}'
}

db_rotate() { lemper_panel_app_job "$tree" "$lock" database-rotate <<< "${1:-$(database_rotate_request)}"; }

database_delete_request() {
    jq -nc --arg site "${1:-site-db}" --arg database "${2:-app_db}" \
        --arg request_id "$request_id" --argjson generation "${3:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $database}'
}

db_delete() { lemper_panel_app_job "$tree" "$lock" database-delete <<< "${1:-$(database_delete_request)}"; }

database_login_delete_request() {
    jq -nc --arg site "${1:-site-db}" --arg login "${2:-app.user}" \
        --arg request_id "$request_id" --argjson generation "${3:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $login}'
}

db_login_delete() {
    lemper_panel_app_job "$tree" "$lock" database-login-delete <<< "${1:-$(database_login_delete_request)}"
}

database_export_request() {
    jq -nc --arg site "${1:-site-db}" --arg database "${2:-app_db}" \
        --arg request_id "$request_id" --argjson generation "${3:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $database}'
}

db_export() { lemper_panel_app_job "$tree" "$lock" database-export <<< "${1:-$(database_export_request)}"; }

db_download() { lemper_panel_app_job "$tree" "$lock" database-download <<< "${1:-$(database_export_request)}"; }

database_restore_request() {
    jq -nc --arg site "${1:-site-db}" --arg database "${2:-app_db}" \
        --arg request_id "${3:-fedcba9876543210fedcba9876543210}" \
        --arg source_request_id "${4:-$request_id}" --argjson generation "${5:-4}" \
        '{subject:"owner-app", $site, generation:$generation, $request_id, $source_request_id, $database}'
}

db_restore() { lemper_panel_app_job "$tree" "$lock" database-restore <<< "${1:-$(database_restore_request)}"; }

@test "app adapter catalogs live authority and switches only the reviewed Laravel mount" {
    local others
    others=$(sha256sum "$vhost" "$sibling")
    run catalog
    [ "$status" -eq 0 ]
    jq -e --arg root "$public" --arg revision "$revision" '.resources == [
        {id:"app-shop",kind:"app",name:"parent.example",app_type:"laravel",document_root:$root,
         mount:"/shop",runtime:"php@8.3",generation:2,$revision,choices:["php@8.4"]}]' <<< "$output"
    run switch_app
    result_is php@8.4 applied
    [ "$(sha256sum "$vhost" "$sibling")" = "$others" ]
    grep -Fxq 'RUNTIME=php@8.4' "$metadata"
    grep -Fq 'fastcgi_pass unix:/run/php/php8.4-fpm.daemon.sock;' "$fragment"
    [ "$(cat "$active")" = php@8.4 ]
    [ "$(stat -c '%u:%g:%a' "$state")" = 0:0:700 ]
    [ "$(cat "$reloads")" = php@8.4 ]
    run catalog
    [ "$status" -eq 0 ]
    jq -e --arg previous "$revision" '.resources[0]
        | .runtime == "php@8.4" and .choices == ["php@8.3"] and .revision != $previous' <<< "$output"

    run switch_app
    [ "$status" -eq 0 ]
    jq -e '.app == "app-shop" and .runtime == "php@8.4" and (.state == "applied" or .state == "unchanged")' \
        <<< "$output"
    [ "$(cat "$reloads")" = php@8.4 ]
}

@test "app adapter rejects malformed submissions, stale review, changed installation and a busy lock" {
    local filter changed fd
    for filter in '.path="/tmp/outside"' '.generation="2"' '.generation=0' '.generation=2.5' \
        '.app="../shop"' '.revision="invalid"' '.runtime="php@8.7"' '.request_id="short"'; do
        changed=$(jq -c "$filter" <<< "$submission")
        run switch_app "$changed"
        [ "$status" -eq 3 ]
    done
    run switch_app "${submission%\}},\"app\":\"app-shop\"}"
    [ "$status" -eq 3 ]
    run switch_app "$submission $submission"
    [ "$status" -eq 3 ]

    changed=$(jq -c '.revision |= gsub("."; "0")' <<< "$submission")
    run switch_app "$changed"
    [ "$status" -eq 4 ]

    changed=$(jq -c '.generation += 1' <<< "$submission")
    run switch_app "$changed"
    [ "$status" -eq 4 ]

    changed=$(jq -c '.runtime = "php@8.2"' <<< "$submission")
    run switch_app "$changed"
    [[ "$status" == 3 || "$status" == 4 ]]

    missing_pool=php@8.4
    run switch_app
    [ "$status" -eq 4 ]
    unset missing_pool

    exec {fd}>>"$lock"
    flock -n "$fd"
    run switch_app
    [ "$status" -eq 5 ]
    exec {fd}>&-

    exec {fd}<"$tree/run/lemper-panel-inventory"
    flock -n "$fd"
    run switch_app
    [ "$status" -eq 5 ]
    exec {fd}>&-

    printf '%064d\n' 2 > "$fence"
    run switch_app
    [ "$status" -eq 3 ]
    expect_baseline
    [ ! -s "$reloads" ]
    [ ! -s "$probes" ]
}

@test "app adapter denies a live binding change even while the old snapshot remains published" {
    jq '.resources[0].root += "/moved"' "$bindings" > "$bindings.new"
    chmod 0600 "$bindings.new"
    mv -T "$bindings.new" "$bindings"
    run switch_app
    [ "$status" -eq 3 ]
    expect_baseline
    [ ! -s "$reloads" ]
}

@test "app adapter rejects a serving vhost that redirects all loopback HTTP to HTTPS" {
    # shellcheck disable=SC2016 # Nginx expands the literal redirect variables.
    printf '%s\n' 'server {' '    listen 80;' "    server_name $domain;" \
        '    return 301 https://$server_name$request_uri;' '}' >> "$vhost"
    sed -i '0,/listen 80;/s//listen 443 ssl;/' "$vhost"
    run catalog
    [ "$status" -eq 0 ]
    jq -e '.resources[0].id == "app-shop" and .resources[0].choices == [] and .resources[0].revision == ""' \
        <<< "$output"
    run switch_app
    [ "$status" -eq 4 ]
    [ ! -s "$reloads" ]
    [ ! -s "$probes" ]
}

@test "app adapter refuses an unhealthy baseline and rolls back a failed candidate HTTP probe" {
    unhealthy_runtime=php@8.3
    run switch_app
    [ "$status" -eq 4 ]
    [ ! -s "$reloads" ]
    expect_baseline

    unhealthy_runtime=php@8.4
    run switch_app
    result_is php@8.3 rolled_back
    expect_baseline
    [ "$(cat "$reloads")" = $'php@8.4\nphp@8.3' ]
    [ "$(tail -n 2 "$probes")" = $'php@8.4\nphp@8.3' ]
}

@test "app adapter records rollback that cannot be confirmed and can reconcile a retry" {
    unhealthy_runtime=php@8.4
    fail_reload=php@8.3
    run switch_app
    result_is unknown recovery_required
    [ "$(cat "$active")" = php@8.4 ]
    unset fail_reload

    run switch_app
    result_is php@8.3 rolled_back
    expect_baseline
}

@test "a failed candidate reload restores the serving pool" {
    fail_reload=php@8.4
    run switch_app
    result_is php@8.3 rolled_back
    expect_baseline
    [ "$(cat "$reloads")" = $'php@8.4\nphp@8.3' ]
}

@test "an interrupted preparation cannot reserve or roll back a subsequently changed route" {
    # shellcheck disable=SC2329 # The sourced adapter invokes mv through lemper_exec.
    mv() {
        [[ "${!#}" != "$state/app-shop.pending" ]] || return 1
        command mv "$@"
    }
    run switch_app
    [ "$status" -eq 1 ]
    [ "$(cat "$state/$request_id/phase")" = prepared ]
    unset -f mv
    write_mounted_runtime php@8.4
    printf 'php@8.4\n' > "$active"
    run switch_app
    [ "$status" -eq 4 ]
    [ ! -e "$state/app-shop.pending" ]
    [ ! -s "$reloads" ]
    [ "$(cat "$active")" = php@8.4 ]
}

@test "app adapter reconciles an interrupted switch after Nginx picked up the candidate" {
    interrupt_reload=php@8.4
    run switch_app
    [ "$status" -eq 137 ]
    [ "$(cat "$active")" = php@8.4 ]
    unset interrupt_reload

    run switch_app
    result_is php@8.3 rolled_back
    expect_baseline
    [ "$(cat "$reloads")" = $'php@8.4\nphp@8.3' ]
}

@test "app adapter leaves independently changed CLI routes intact during recovery" {
    local independent
    unhealthy_runtime=php@8.4
    fail_reload=php@8.3
    run switch_app
    result_is unknown recovery_required
    unset fail_reload

    write_mounted_runtime php@8.2
    printf 'php@8.2\n' > "$active"
    independent=$(sha256sum -- "$fragment" "$metadata" "$vhost" "$sibling")
    : > "$reloads"
    run switch_app
    result_is unknown recovery_required
    [ "$(sha256sum -- "$fragment" "$metadata" "$vhost" "$sibling")" = "$independent" ]
    [ "$(cat "$active")" = php@8.2 ]
    [ ! -s "$reloads" ]
}

@test "app adapter denies retries when the live grant was revoked during recovery" {
    unhealthy_runtime=php@8.4
    fail_reload=php@8.3
    run switch_app
    result_is unknown recovery_required
    unset fail_reload

    jq '.resources[0] |= (.actions -= ["app.runtime.switch"] | del(.runtimes))' "$enrollment" > "$enrollment.new"
    chmod 0600 "$enrollment.new"
    mv -T "$enrollment.new" "$enrollment"
    : > "$reloads"
    run switch_app
    [ "$status" -eq 3 ]
    [ ! -s "$reloads" ]
    [ "$(cat "$active")" = php@8.4 ]
}

@test "database adapter rejects malformed, duplicate and oversized requests" {
    run lemper_panel_app_job "$tree" "$lock" database-catalog <<< '{"subject":"owner-app","subject":"other"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-catalog <<< '{"Subject":"owner-app"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-create <<< "$(database_request | jq -c '.generation="4"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-create <<< "$(database_request | jq -c '.database="App_db"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-create <<< "$(database_request) $(database_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-create <<< "$(database_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-rotate <<< "$(database_rotate_request | jq -c '.generation="4"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-rotate <<< "$(database_rotate_request | jq -c '.login="root"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-rotate <<< "$(database_rotate_request) $(database_rotate_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-rotate <<< "$(database_rotate_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-delete <<< '{"subject":"owner-app","site":"site-db","generation":4,"request_id":"0123456789abcdef0123456789abcdef","database":"App_db"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-delete <<< "$(database_delete_request) $(database_delete_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-delete <<< "$(database_delete_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-login-delete <<< '{"subject":"owner-app","site":"site-db","generation":4,"request_id":"0123456789abcdef0123456789abcdef","login":"root"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-login-delete <<< "$(database_login_delete_request | jq -c '.generation="4"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-login-delete <<< "$(database_login_delete_request) $(database_login_delete_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-login-delete <<< "$(database_login_delete_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-export <<< '{"subject":"owner-app","site":"site-db","generation":4,"request_id":"0123456789abcdef0123456789abcdef","database":"App_db"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-export <<< "$(database_export_request) $(database_export_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-export <<< "$(database_export_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-download <<< '{"subject":"owner-app","site":"site-db","generation":4,"request_id":"0123456789abcdef0123456789abcdef","database":"App_db"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-download <<< "$(database_export_request) $(database_export_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-download <<< "$(database_export_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-restore <<< '{"subject":"owner-app","site":"site-db","generation":4,"request_id":"0123456789abcdef0123456789abcdef","source_request_id":"11111111111111111111111111111111","database":"App_db"}'
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-restore <<< "$(database_restore_request | jq -c '.source_request_id="short"')"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-restore <<< "$(database_restore_request) $(database_restore_request)"
    [ "$status" -eq 3 ]
    run lemper_panel_app_job "$tree" "$lock" database-restore <<< "$(database_restore_request)$(printf '%4096s' '')"
    [ "$status" -eq 3 ]
}

@test "database catalog exposes only the current site grant and account claims" {
    enable_database_site
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.sites == [{id:"site-db",name:"db.example",generation:4}] and
        .rotate_sites == [{id:"site-db",name:"db.example",generation:4}] and
        .delete_sites == [{id:"site-db",name:"db.example",generation:4}] and
        .login_delete_sites == [{id:"site-db",name:"db.example",generation:4}] and
        .export_sites == [{id:"site-db",name:"db.example",generation:4}] and
        .restore_sites == [{id:"site-db",name:"db.example",generation:4}] and .resources == []' <<< "$output"

    printf 'database foreign foreign_user 4242 active\n' > "$hosting_root/database-claims/database.foreign.conf"
    chmod 0600 "$hosting_root/database-claims/database.foreign.conf"
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources == []' <<< "$output"

    run lemper_panel_app_job "$tree" "$lock" database-catalog <<< '{"subject":"other-app"}'
    [ "$status" -eq 3 ]
    run db_create "$(database_request site-db app_db app.user 3)"
    [ "$status" -eq 3 ]
    run db_create "$(database_request site-other app_db app.user 4)"
    [ "$status" -eq 3 ]
    run db_rotate "$(database_rotate_request site-other app.user 4)"
    [ "$status" -eq 3 ]
    run db_delete "$(database_delete_request site-other app_db 4)"
    [ "$status" -eq 3 ]
    run db_login_delete "$(database_login_delete_request site-other app.user 4)"
    [ "$status" -eq 3 ]
}

@test "database creation reserves plan slots and replays the recorded password" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    jq -e '.database == "app_db" and .login == "app.user" and .state == "applied" and
        .request_id == $request_id and (.password | test("^[A-Za-z0-9]{32}$"))' \
        --arg request_id "$request_id" <<< "$output"
    password=$(jq -r .password <<< "$output")
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/$request_id.json"
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' "$receipt")" = 0:0:600 ]
    jq -e --arg request_id "$request_id" --arg password "$password" '
        .state == "applied" and .password == $password and .request.request_id == $request_id
    ' "$receipt"
    [ "$(cat "$hosting_root/database-claims/database.app_db.conf")" = "database app_db daemon $app_uid active" ]
    [ "$(cat "$hosting_root/database-claims/login.app.user.conf")" = "login app.user daemon $app_uid active" ]
    [ "$(grep -c '^CREATE DATABASE$' "$db_sql_calls")" -eq 1 ]
    [ "$(grep -c '^CREATE USER$' "$db_sql_calls")" -eq 1 ]

    run db_create
    [ "$status" -eq 0 ]
    [ "$(jq -r .password <<< "$output")" = "$password" ]
    [ "$(grep -c '^CREATE DATABASE$' "$db_sql_calls")" -eq 1 ]
    [ "$(grep -c '^CREATE USER$' "$db_sql_calls")" -eq 1 ]

    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources == [{kind:"database",name:"app_db",state:"active",managed:true,bytes:4096},
        {kind:"login",name:"app.user",state:"active",managed:true}]' <<< "$output"
    [[ "$output" != *"$password"* ]]
}

@test "database login rotation reuses a receipt and changes one claimed login" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"

    run db_rotate
    [ "$status" -eq 0 ]
    jq -e '.login == "app.user" and .state == "applied" and
        .request_id == $request_id and (.password | test("^[A-Za-z0-9]{32}$"))' \
        --arg request_id "$request_id" <<< "$output"
    password=$(jq -r .password <<< "$output")
    [ "$(cat "$db_probe")" = "$password" ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/rotate-$request_id.json"
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' "$receipt")" = 0:0:600 ]
    jq -e --arg request_id "$request_id" --arg password "$password" '
        .state == "applied" and .password == $password and .request.request_id == $request_id
    ' "$receipt"
    [ "$(grep -c '^ALTER USER$' "$db_sql_calls")" -eq 1 ]
    [ "$(grep -c '^CREATE USER$' "$db_sql_calls")" -eq 0 ]

    run db_rotate
    [ "$status" -eq 0 ]
    [ "$(jq -r .password <<< "$output")" = "$password" ]
    [ "$(grep -c '^ALTER USER$' "$db_sql_calls")" -eq 1 ]

    run db_catalog
    [ "$status" -eq 0 ]
    [[ "$output" != *"$password"* ]]
}

@test "database login rotation fails closed and retries a pending receipt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"

    db_fail_probe=true
    run db_rotate
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/rotate-$request_id.json"
    jq -e '.state == "pending" and (.password | test("^[A-Za-z0-9]{32}$"))' "$receipt"
    password=$(jq -r .password "$receipt")
    [ "$(grep -c '^ALTER USER$' "$db_sql_calls")" -eq 1 ]

    db_fail_probe=false
    run db_rotate
    [ "$status" -eq 0 ]
    [ "$(jq -r .password <<< "$output")" = "$password" ]
    jq -e '.state == "applied"' "$receipt"
    [ "$(grep -c '^ALTER USER$' "$db_sql_calls")" -eq 2 ]

    bad_id=11111111111111111111111111111111
    run db_rotate "$(database_rotate_request site-db foreign.user 4 | jq -c --arg id "$bad_id" '.request_id=$id')"
    [ "$status" -eq 4 ]
    run db_rotate "$(database_rotate_request site-db app.user 3 | jq -c --arg id "$bad_id" '.request_id=$id')"
    [ "$status" -eq 3 ]

    grep -v '^login	app.user$' "$db_live" > "$db_live.next"
    mv -T "$db_live.next" "$db_live"
    run db_rotate "$(database_rotate_request site-db app.user 4 | jq -c --arg id "$bad_id" '.request_id=$id')"
    [ "$status" -eq 4 ]
}

@test "database creation reuses a pending receipt after an interrupted attempt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    db_fail_user=true
    run db_create
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/$request_id.json"
    jq -e '.state == "pending" and (.password | test("^[A-Za-z0-9]{32}$"))' "$receipt"
    password=$(jq -r .password "$receipt")
    [ "$(cat "$hosting_root/database-claims/database.app_db.conf")" = "database app_db daemon $app_uid pending" ]
    [ "$(cat "$hosting_root/database-claims/login.app.user.conf")" = "login app.user daemon $app_uid pending" ]
    [ ! -s "$db_sql_calls" ]

    db_fail_user=false
    run db_create
    [ "$status" -eq 0 ]
    [ "$(jq -r .password <<< "$output")" = "$password" ]
    [ "$(grep -c '^CREATE DATABASE$' "$db_sql_calls")" -eq 1 ]
    [ "$(grep -c '^CREATE USER$' "$db_sql_calls")" -eq 1 ]
    jq -e '.state == "applied"' "$receipt"
}

@test "database creation refuses exhausted capacity and existing SQL objects" {
    enable_database_site
    install_database_sql_stub app_db app.user
    printf 'database\tused_db\nlogin\tused_login\n' >> "$db_live"
    printf 'database used_db daemon %s active\n' "$app_uid" > "$hosting_root/database-claims/database.used_db.conf"
    printf 'login used_login daemon %s active\n' "$app_uid" > "$hosting_root/database-claims/login.used_login.conf"
    chmod 0600 "$hosting_root/database-claims/database.used_db.conf" \
        "$hosting_root/database-claims/login.used_login.conf"
    run db_create
    [ "$status" -eq 6 ]
    [ ! -e "$state/database/$LEMPER_PANEL_APPS_INSTALLATION/$request_id.json" ]

    rm -f "$hosting_root/database-claims/database.used_db.conf" \
        "$hosting_root/database-claims/login.used_login.conf"
    printf 'database\tmysql\ndatabase\tapp_db\n' > "$db_live"
    run db_create
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/$request_id.json"
    jq -e '.state == "pending"' "$receipt"
    [ ! -s "$db_sql_calls" ]
    [ "$(cat "$hosting_root/database-claims/database.app_db.conf" 2>/dev/null || true)" != "database app_db daemon $app_uid active" ]
}

@test "database deletion drops one managed schema and replays its receipt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"

    run db_delete
    [ "$status" -eq 0 ]
    jq -e '.database == "app_db" and .state == "applied" and
        .request_id == $request_id' --arg request_id "$request_id" <<< "$output"
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/delete-$request_id.json"
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' "$receipt")" = 0:0:600 ]
    jq -e --arg request_id "$request_id" '
        .state == "applied" and .request.request_id == $request_id
    ' "$receipt"
    [ ! -e "$hosting_root/database-claims/database.app_db.conf" ]
    ! grep -Fxq "database	app_db" "$db_live"
    [ "$(grep -c '^DROP DATABASE$' "$db_sql_calls")" -eq 1 ]

    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources == [{kind:"login",name:"app.user",state:"active",managed:true}]' <<< "$output"

    run db_delete
    [ "$status" -eq 0 ]
    jq -e '.database == "app_db" and .state == "applied"' <<< "$output"
    [ "$(grep -c '^DROP DATABASE$' "$db_sql_calls")" -eq 1 ]
    jq -e '.state == "applied"' "$receipt"
}

@test "database deletion refuses a site-bound schema and resumes a pending drop" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_delete
    [ "$status" -eq 4 ]
    [ ! -e "$state/database/$LEMPER_PANEL_APPS_INSTALLATION/delete-$request_id.json" ]

    run db_create
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"
    cp "$states/db.example.conf" "$BATS_TEST_TMPDIR/site-state"
    sed -i 's/^DATABASE=$/DATABASE=app_db/' "$states/db.example.conf"
    printf 'APP_DB_NAME=app_db\nAPP_DB_USER=app.user\n' > "$legacy/db.example.conf"
    chmod 0600 "$legacy/db.example.conf"
    run db_delete
    [ "$status" -eq 4 ]
    [ ! -s "$db_sql_calls" ]
    [ -f "$hosting_root/database-claims/database.app_db.conf" ]
    mv -T "$BATS_TEST_TMPDIR/site-state" "$states/db.example.conf"
    rm -f "$legacy/db.example.conf"

    db_fail_drop=true
    run db_delete
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/delete-$request_id.json"
    jq -e '.state == "pending"' "$receipt"
    [ -f "$hosting_root/database-claims/database.app_db.conf" ]
    grep -Fxq "database	app_db" "$db_live"

    db_fail_drop=false
    run db_delete
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' "$receipt"
    [ ! -e "$hosting_root/database-claims/database.app_db.conf" ]
    [ "$(grep -c '^DROP DATABASE$' "$db_sql_calls")" -eq 1 ]

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.delete"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_delete
    [ "$status" -eq 3 ]
}

@test "database login deletion refuses a live grant and replays its receipt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"

    run db_login_delete
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/login-delete-$request_id.json"
    jq -e '.state == "pending"' "$receipt"
    [ -f "$hosting_root/database-claims/login.app.user.conf" ]
    [ ! -s "$db_sql_calls" ]

    run db_delete
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"
    run db_login_delete
    [ "$status" -eq 0 ]
    jq -e '.login == "app.user" and .state == "applied" and
        .request_id == $request_id' --arg request_id "$request_id" <<< "$output"
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' "$receipt")" = 0:0:600 ]
    jq -e --arg request_id "$request_id" '
        .state == "applied" and .request.request_id == $request_id
    ' "$receipt"
    [ ! -e "$hosting_root/database-claims/login.app.user.conf" ]
    ! grep -Fxq "login	app.user" "$db_live"
    [ "$(grep -c '^DROP USER$' "$db_sql_calls")" -eq 1 ]

    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources == []' <<< "$output"

    run db_login_delete
    [ "$status" -eq 0 ]
    jq -e '.login == "app.user" and .state == "applied"' <<< "$output"
    [ "$(grep -c '^DROP USER$' "$db_sql_calls")" -eq 1 ]

    printf 'login\tapp.user\n' >> "$db_live"
    printf 'login app.user daemon %s active\n' "$app_uid" > "$hosting_root/database-claims/login.app.user.conf"
    chmod 0600 "$hosting_root/database-claims/login.app.user.conf"
    # shellcheck disable=SC2329 # Replaces the fixture driver for this refusal path.
    lemper_hosting_database_sql() {
        if [[ "$1" == -e && "$2" == *'JOIN information_schema.SCHEMATA'* ]]; then printf '0\n'; return 0; fi
        if [[ "$1" == -e && "$2" == *'information_schema.SCHEMATA'* ]]; then cat "$db_live"; return 0; fi
        if [[ "$1" == -e && "$2" == *'SHOW GRANTS'* ]]; then
            printf 'GRANT SELECT ON *.* TO `app.user`@`localhost`\n'
            return 0
        fi
        return 1
    }
    run db_login_delete "$(database_login_delete_request site-db app.user 4 | jq -c --arg id "11111111111111111111111111111111" '.request_id=$id')"
    [ "$status" -eq 4 ]
}

@test "database login deletion refuses a site-bound login and resumes a pending drop" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    cp "$states/db.example.conf" "$BATS_TEST_TMPDIR/site-state"
    sed -i 's/^DATABASE=$/DATABASE=app_db/' "$states/db.example.conf"
    printf 'APP_DB_NAME=app_db\nAPP_DB_USER=app.user\n' > "$legacy/db.example.conf"
    chmod 0600 "$legacy/db.example.conf"
    run db_login_delete
    [ "$status" -eq 4 ]
    [ ! -e "$state/database/$LEMPER_PANEL_APPS_INSTALLATION/login-delete-$request_id.json" ]
    [ -f "$hosting_root/database-claims/login.app.user.conf" ]
    rm -f "$legacy/db.example.conf"
    mv -T "$BATS_TEST_TMPDIR/site-state" "$states/db.example.conf"

    run db_delete
    [ "$status" -eq 0 ]
    : > "$db_sql_calls"
    db_fail_login_drop=true
    run db_login_delete
    [ "$status" -eq 4 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/login-delete-$request_id.json"
    jq -e '.state == "pending"' "$receipt"
    [ -f "$hosting_root/database-claims/login.app.user.conf" ]
    grep -Fxq "login	app.user" "$db_live"

    db_fail_login_drop=false
    run db_login_delete
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' "$receipt"
    [ ! -e "$hosting_root/database-claims/login.app.user.conf" ]
    ! grep -Fxq "login	app.user" "$db_live"
    [ "$(grep -c '^DROP USER$' "$db_sql_calls")" -eq 1 ]

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.login.delete"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_login_delete
    [ "$status" -eq 3 ]
}

@test "database export stages a private archive and replays its receipt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    run db_export
    [ "$status" -eq 0 ]
    jq -e '.database == "app_db" and .state == "applied" and
        (.staging | test("\\A[0-9a-f]{64}/[0-9a-f]{32}/database[.]sql[.]gz\\z")) and
        (.sha256 | test("\\A[0-9a-f]{64}\\z")) and .bytes > 0 and .download == true' <<< "$output"
    staging=$(jq -er .staging <<< "$output")
    digest=$(jq -er .sha256 <<< "$output")
    bytes=$(jq -er .bytes <<< "$output")
    target="$tree/var/lib/lemper-panel-exports/$staging"
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/export-$request_id.json"
    [ -f "$target" ]
    [ "$(stat -c '%u:%g:%a' -- "$tree/var/lib/lemper-panel-exports")" = 0:0:700 ]
    [ "$(stat -c '%u:%g:%a' -- "${target%/*}")" = 0:0:700 ]
    [ "$(stat -c '%u:%g:%a:%s' -- "$target")" = "0:0:600:$bytes" ]
    [ "$(sha256sum -- "$target" | cut -d' ' -f1)" = "$digest" ]
    gzip -dc -- "$target" | grep -Fxq 'CREATE TABLE export_fixture (id int);'
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' -- "$receipt")" = 0:0:600 ]
    jq -e --arg request_id "$request_id" '
        .state == "applied" and .request.request_id == $request_id and .bytes > 0
    ' "$receipt"
    [ "$(grep -c '^dump$' "$db_export_calls")" -eq 1 ]

    run db_export
    [ "$status" -eq 0 ]
    jq -e --arg sha256 "$digest" --argjson bytes "$bytes" '
        .state == "applied" and .sha256 == $sha256 and .bytes == $bytes and .download == true
    ' <<< "$output"
    [ "$(grep -c '^dump$' "$db_export_calls")" -eq 1 ]

    printf 'tampered\n' > "$target"
    run db_export
    [ "$status" -eq 0 ]
    jq -e --arg sha256 "$digest" --argjson bytes "$bytes" '
        .state == "applied" and .sha256 == $sha256 and .bytes == $bytes and .download == true
    ' <<< "$output"
    [ "$(grep -c '^dump$' "$db_export_calls")" -eq 2 ]
}

@test "database download returns only an applied verified archive and obeys its grant" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    run db_download
    [ "$status" -eq 4 ]

    run db_export
    [ "$status" -eq 0 ]
    staging=$(jq -er .staging <<< "$output")
    digest=$(jq -er .sha256 <<< "$output")
    bytes=$(jq -er .bytes <<< "$output")
    target="$tree/var/lib/lemper-panel-exports/$staging"

    run db_download
    [ "$status" -eq 0 ]
    jq -e --arg staging "$staging" --arg sha256 "$digest" --argjson bytes "$bytes" '
        .database == "app_db" and .state == "applied" and .staging == $staging and
        .sha256 == $sha256 and .bytes == $bytes
    ' <<< "$output"

    printf 'tampered\n' > "$target"
    run db_download
    [ "$status" -eq 4 ]
    run db_export
    [ "$status" -eq 0 ]
    run db_download
    [ "$status" -eq 0 ]

    rm -f "$hosting_root/database-claims/database.app_db.conf"
    run db_download
    [ "$status" -eq 0 ]
    jq -e --arg staging "$staging" '.staging == $staging' <<< "$output"

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.download"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_download
    [ "$status" -eq 3 ]
}

@test "database restore creates an isolated managed schema and replays its receipt" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    run db_export
    [ "$status" -eq 0 ]
    staging=$(jq -er .staging <<< "$output")

    run db_restore
    [ "$status" -eq 6 ]
    [ ! -e "$state/database/$LEMPER_PANEL_APPS_INSTALLATION/restore-fedcba9876543210fedcba9876543210.json" ]

    run db_delete
    [ "$status" -eq 0 ]
    run db_restore
    [ "$status" -eq 0 ]
    jq -e --arg source "$request_id" '
        .database == "app_db" and .source_request_id == $source and
        .request_id == "fedcba9876543210fedcba9876543210" and
        .target == ("lemper_restore_" + .request_id) and
        .state == "applied" and .tables == 1 and .bytes > 0
    ' <<< "$output"
    target=$(jq -er .target <<< "$output")
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/restore-fedcba9876543210fedcba9876543210.json"
    [ -f "$receipt" ]
    [ "$(stat -c '%u:%g:%a' -- "$receipt")" = 0:0:600 ]
    jq -e --arg target "$target" '
        .state == "applied" and .target == $target and .tables == 1
    ' "$receipt"
    [ "$(cat "$hosting_root/database-claims/database.$target.conf")" = "database $target daemon $app_uid active" ]
    [ ! -e "$hosting_root/database-claims/login.$target.conf" ]
    grep -Fxq "database	$target" "$db_live"
    grep -Fxq "USE \`$target\`;" "$db_import_input"
    ! grep -Fq 'USE `app_db`;' "$db_import_input"
    grep -Fxq 'CREATE TABLE export_fixture (id int);' "$db_import_input"
    [ "$(grep -c '^import$' "$db_import_calls")" -eq 1 ]

    run db_restore
    [ "$status" -eq 0 ]
    jq -e --arg target "$target" '.target == $target and .tables == 1' <<< "$output"
    [ "$(grep -c '^import$' "$db_import_calls")" -eq 1 ]

    printf 'tampered\n' > "$tree/var/lib/lemper-panel-exports/$staging"
    run db_restore
    [ "$status" -eq 4 ]
}

@test "database catalog lists only verified applied exports for current grants" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    run db_export
    [ "$status" -eq 0 ]
    first=$(jq -er .request_id <<< "$output")
    staging=$(jq -er .staging <<< "$output")
    second_request=$(database_export_request | jq -c '.request_id = "22222222222222222222222222222222"')
    run db_export "$second_request"
    [ "$status" -eq 0 ]
    second=$(jq -er .request_id <<< "$output")

    run db_catalog
    [ "$status" -eq 0 ]
    jq -e --arg first "$first" --arg second "$second" '
        (.recovery_points | length) == 2 and
        ([.recovery_points[].request_id] | sort) == ([$first,$second] | sort) and
        all(.recovery_points[];
            .site == "site-db" and .site_name == "db.example" and .database == "app_db" and
            .download and .restore and .bytes > 0 and (.sha256 | length) == 64)
    ' <<< "$output"

    printf 'tampered\n' > "$tree/var/lib/lemper-panel-exports/$staging"
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e --arg second "$second" '
        (.recovery_points | length) == 1 and .recovery_points[0].request_id == $second
    ' <<< "$output"

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.restore"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '
        (.recovery_points | length) == 1 and .recovery_points[0].download and
        (.recovery_points[0].restore | not)
    ' <<< "$output"

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.download"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.recovery_points == []' <<< "$output"
}

@test "database catalog reports live managed database bytes without failing closed" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources[] | select(.kind == "database" and .name == "app_db") | .bytes == 4096' <<< "$output"

    db_size_fail=true
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources[] | select(.kind == "database" and .name == "app_db") | has("bytes") | not' <<< "$output"

    db_size_fail=false
    db_size_rows=$'app_db\tinvalid\n'
    run db_catalog
    [ "$status" -eq 0 ]
    jq -e '.resources[] | select(.kind == "database" and .name == "app_db") | has("bytes") | not' <<< "$output"
}

@test "database restore stays pending on failure and refuses a missing export" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]
    run db_export
    [ "$status" -eq 0 ]
    run db_delete
    [ "$status" -eq 0 ]

    touch "$db_fail_import_file"
    run db_restore
    [ "$status" -eq 1 ]
    target="lemper_restore_fedcba9876543210fedcba9876543210"
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/restore-fedcba9876543210fedcba9876543210.json"
    jq -e --arg target "$target" '.state == "pending" and .target == $target and .tables == 0' "$receipt"
    [ "$(cat "$hosting_root/database-claims/database.$target.conf")" = "database $target daemon $app_uid active" ]
    rm -f "$db_fail_import_file"

    run db_restore
    [ "$status" -eq 0 ]
    jq -e --arg target "$target" '.state == "applied" and .target == $target and .tables == 1' <<< "$output"
    jq -e '.state == "applied" and .tables == 1' "$receipt"
    [ "$(grep -c '^import$' "$db_import_calls")" -eq 2 ]

    run db_restore "$(database_restore_request site-db app_db 11111111111111111111111111111111 22222222222222222222222222222222)"
    [ "$status" -eq 4 ]
    [ "$(grep -c '^import$' "$db_import_calls")" -eq 2 ]

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.restore"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_restore
    [ "$status" -eq 3 ]
}

@test "database export stays pending on failure and refuses unmanaged or ungranted requests" {
    enable_database_site
    install_database_sql_stub app_db app.user
    run db_create
    [ "$status" -eq 0 ]

    touch "$db_fail_export_file"
    run db_export
    [ "$status" -eq 1 ]
    receipt="$state/database/$LEMPER_PANEL_APPS_INSTALLATION/export-$request_id.json"
    jq -e '.state == "pending" and .sha256 == "" and .bytes == 0' "$receipt"
    staging=$(jq -er .staging "$receipt")
    [ ! -e "$tree/var/lib/lemper-panel-exports/$staging" ]
    rm -f "$db_fail_export_file"

    run db_export
    [ "$status" -eq 0 ]
    jq -e '.state == "applied" and .bytes > 0' <<< "$output"
    [ "$(grep -c '^dump$' "$db_export_calls")" -eq 1 ]

    run db_export "$(database_export_request site-db other_db 4 | jq -c '.request_id="11111111111111111111111111111111"')"
    [ "$status" -eq 4 ]
    [ "$(grep -c '^dump$' "$db_export_calls")" -eq 1 ]

    jq '.resources[] |= if .id == "site-db" then .actions -= ["site.database.export"] else . end' \
        "$enrollment" > "$enrollment.next"
    chmod 0600 "$enrollment.next"
    mv -T "$enrollment.next" "$enrollment"
    lemper_panel_publish_inventory "$tree"
    run db_export
    [ "$status" -eq 3 ]
}

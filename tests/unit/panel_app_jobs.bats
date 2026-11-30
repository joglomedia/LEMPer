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
    lemper_load_module services/panel/inventory
    lemper_load_module runtime/site/state
    lemper_load_module services/nginx/apps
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

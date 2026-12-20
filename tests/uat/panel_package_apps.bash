#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The package entry point and account helpers supply the fixtures.

apps_gateway_unit=lemper-panel-apps
apps_gateway_socket=/run/lemper-panel-apps/tenant.sock
apps_host=apps.panel-uat.test
apps_site=uat-apps-parent
apps_app=uat-apps-mounted
apps_parent_root="/home/$second_fixture_user/panel-apps-parent/public"
apps_project="/home/$fixture_user/panel-apps-pilot"
apps_sibling="/home/$second_fixture_user/panel-apps-sibling"
apps_state="/etc/lemper/site-apps/$apps_host/pilot.conf"
apps_fragment="/etc/nginx/site-apps/$apps_host/pilot.conf"
apps_enrollments="$panel_inputs/enrollments.json"
apps_bindings="$panel_inputs/current-bindings.json"
apps_work="$work/apps"

panel_apps_first_activation() {
    local pid directory options
    systemctl start "$apps_gateway_unit.service"
    pid=$(systemctl show -p MainPID --value "$apps_gateway_unit.service")
    [[ "$pid" =~ ^[1-9][0-9]*$ ]]
    for directory in /etc/nginx/site-apps /etc/lemper/site-apps /etc/lemper/hosting; do
        [[ -d "$directory" ]]
        options=$(findmnt --task "$pid" -no VFS-OPTIONS --target "$directory")
        [[ ",$options," == *,rw,* ]]
    done
}

panel_apps_expect() {
    local expected="$1" host="$2" browser="$3" path="$4" result
    shift 4
    if ! result=$(panel_browser_request "$host" "$browser" "$path" "$apps_work/page" "$@" 2>/dev/null); then
        printf 'Apps request failed for %s%s.\n' "$host" "$path" >&2
        return 1
    fi
    if [[ "$result" != "$expected" ]]; then
        printf 'Expected HTTP %s at %s%s, received %s.\n' "$expected" "$host" "$path" "$result" >&2
        return 1
    fi
}

panel_apps_gateway_catalog() {
    local login="$1" subject="$2"
    runuser -u "$login" -- curl "${curl_args[@]}" --http1.1 --fail --unix-socket "$apps_gateway_socket" \
        --header 'Content-Type: application/json' --data "{\"subject\":\"$subject\"}" http://gateway/v1/catalog
}

panel_apps_boundaries() {
    local login
    install -d -m 0700 "$apps_work"
    systemctl is-enabled --quiet "$apps_gateway_unit.socket"
    systemctl is-active --quiet "$apps_gateway_unit.socket"
    [[ -S "$apps_gateway_socket" && ! -L "$apps_gateway_socket" ]]
    [[ $(stat -c '%u:%g:%a' -- "${apps_gateway_socket%/*}") == 0:0:711 ]]
    [[ $(stat -c '%u:%g:%a' -- "$apps_gateway_socket") == "0:$(id -g lemper-panel-tenant):660" ]]
    for login in lemper-panel-admin "$fixture_user"; do
        if runuser -u "$login" -- test -w "$apps_gateway_socket"; then return 1; fi
    done
    # Root can open this socket at the filesystem boundary but is not a tenant peer.
    if panel_apps_gateway_catalog root "$tenant_subject" >/dev/null 2>&1; then return 1; fi
    panel_apps_expect 303 "$tenant_host" apps-anonymous /apps
    panel_apps_expect 401 "$tenant_host" apps-anonymous /apps/runtime \
        --header "Origin: https://$tenant_host" --data 'runtime=php@8.4'
    panel_apps_expect 404 "$admin_host" admin-session /apps
    panel_apps_expect 404 "$admin_host" admin-session /apps/runtime \
        --header "Origin: https://$admin_host" --data 'runtime=php@8.4'
    panel_account_transplant_cookies admin tenant "$tenant_host"
    panel_apps_expect 303 "$tenant_host" admin-on-tenant /apps
    panel_apps_gateway_catalog lemper-panel-tenant "$tenant_subject" >"$apps_work/catalog.json"
    jq -e '.resources | type == "array"' "$apps_work/catalog.json" >/dev/null
    panel_apps_expect 200 "$tenant_host" tenant-session /apps
}

panel_apps_runtime_packages() {
    apt-get install -y -qq --no-install-recommends gnupg rsync wget
    # Use the supported signed repository path from the installed CLI release.
    bash -ec '
        . /opt/lemper/current/lib/core/loader.sh
        lemper_load_module services/php/repository
        lemper_php_prepare_repository
    '
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends php8.3-cli php8.3-fpm php8.4-cli php8.4-fpm
    systemctl is-active --quiet php8.3-fpm.service
    systemctl is-active --quiet php8.4-fpm.service
}

panel_apps_front_controller() {
    local root="$1" owner="$2" label="$3"
    install -m 0644 -o "$owner" -g "$owner" /dev/stdin "$root/.fixture-label" <<<"$label"
    install -m 0644 -o "$owner" -g "$owner" /dev/stdin "$root/index.php" <<'PHP'
<?php
$php = PHP_MAJOR_VERSION . '.' . PHP_MINOR_VERSION;
$label = trim(file_get_contents(__DIR__ . '/.fixture-label'));
$failure = dirname(__DIR__) . '/reject-php' . str_replace('.', '', $php);
if ($label === 'pilot' && $_SERVER['REQUEST_METHOD'] === 'GET'
    && $_SERVER['REQUEST_URI'] === '/pilot/' && is_file($failure)) {
    file_put_contents(dirname(__DIR__) . '/health-events', "$php returned 503\n", FILE_APPEND | LOCK_EX);
    http_response_code(503);
}
header('Content-Type: application/json');
echo json_encode(['app' => $label, 'php' => $php, 'uid' => posix_geteuid(),
    'uri' => $_SERVER['REQUEST_URI'], 'script' => $_SERVER['SCRIPT_NAME']]);
PHP
}

panel_apps_wait_route() {
    local path="$1" app="$2" version="$3" owner="$4" uid _attempt script=/index.php
    uid=$(id -u "$owner")
    [[ "$app" == parent ]] || script="/$app/index.php"
    for _attempt in {1..30}; do
        if curl "${curl_args[@]}" --max-time 2 --fail --header "Host: $apps_host" \
            --output "$apps_work/route.json" "http://127.0.0.1$path" 2>/dev/null &&
            jq -e --arg app "$app" --arg php "$version" --argjson uid "$uid" --arg uri "$path" \
                --arg script "$script" '. == {$app,$php,$uid,$uri,$script}' "$apps_work/route.json" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.2
    done
    printf 'Expected app %s on PHP %s at %s.\n' "$app" "$version" "$path" >&2
    return 1
}

panel_apps_fixtures() {
    local templates=/opt/lemper/current/etc/nginx parent="/etc/nginx/sites-available/$apps_host.conf"
    cp -a -- "$templates/includes" "$templates/vhost" /etc/nginx/
    install -m 0644 "$templates/fastcgi_params" "$templates/fastcgi_https_map" /etc/nginx/
    cat >"$apps_work/nginx.conf" <<'NGINX'
log_format lp_cache '$remote_addr $request $status';
include /etc/nginx/fastcgi_https_map;
include /etc/nginx/includes/static_cache_map.conf;
NGINX
    install -m 0644 "$apps_work/nginx.conf" /etc/nginx/conf.d/panel-uat-apps.conf

    lemperctl site create "$apps_host" --type laravel --runtime php@8.3 \
        --runtime-user "$second_fixture_user" --webroot "${apps_parent_root%/public}"
    lemperctl site create pilot-pool83.panel-uat.test --type default --runtime php@8.3 \
        --runtime-user "$fixture_user" --webroot "/home/$fixture_user/panel-pool83"
    lemperctl site create other-pool84.panel-uat.test --type default --runtime php@8.4 \
        --runtime-user "$second_fixture_user" --webroot "/home/$second_fixture_user/panel-pool84"
    install -d -m 0755 -o "$fixture_user" -g "$fixture_user" "$apps_project" "$apps_project/public"
    install -d -m 0755 -o "$second_fixture_user" -g "$second_fixture_user" "$apps_sibling" "$apps_sibling/public"
    panel_apps_front_controller "$apps_parent_root" "$second_fixture_user" parent
    panel_apps_front_controller "$apps_project/public" "$fixture_user" pilot
    panel_apps_front_controller "$apps_sibling/public" "$second_fixture_user" sibling
    lemperctl site app add "$apps_host" --mount /pilot --type laravel --runtime php@8.3 \
        --runtime-user "$fixture_user" --webroot "$apps_project"
    lemperctl site app add "$apps_host" --mount /sibling --type laravel --runtime php@8.3 \
        --runtime-user "$second_fixture_user" --webroot "$apps_sibling"
    sha256sum "$parent" "/etc/lemper/sites/$apps_host.conf" \
        "${apps_fragment%/*}/sibling.conf" "${apps_state%/*}/sibling.conf" >"$apps_work/related.sha256"
    stat -c '%u:%g:%a' -- "$apps_project" "$apps_project/public" "$apps_project/public/index.php" \
        >"$apps_work/permissions"
    panel_apps_wait_route / parent 8.3 "$second_fixture_user"
    panel_apps_wait_route /pilot/panel-probe pilot 8.3 "$fixture_user"
    panel_apps_wait_route /sibling/ sibling 8.3 "$second_fixture_user"
}

panel_apps_publish() {
    cp -- "$apps_enrollments" "$apps_work/original-enrollments.json"
    cp -- "$apps_bindings" "$apps_work/original-bindings.json"
    jq -n --arg site "$apps_site" --arg app "$apps_app" --arg host "$apps_host" --arg parent "$apps_parent_root" \
        --arg root "$apps_project/public" --arg owner "$tenant_subject" --arg other "$second_subject" '
        [{id:$site, kind:"site", key:$host, owner:$other, root:$parent, generation:1, actions:["site.read"]},
         {id:$app, kind:"app", key:($host + "/pilot"), owner:$owner, root:$root, generation:1,
          actions:["app.read","app.runtime.switch"], runtimes:["php@8.2","php@8.3","php@8.4"]}]' >"$apps_work/grants.json"
    jq --slurpfile grants "$apps_work/grants.json" '.resources += $grants[0]' "$apps_work/original-enrollments.json" \
        >"$apps_work/enrollments.json"
    jq --slurpfile grants "$apps_work/grants.json" '
        .resources += ($grants[0] | map({id,kind,key,owner,root}))' "$apps_work/original-bindings.json" \
        >"$apps_work/bindings.json"
    install -m 0600 "$apps_work/enrollments.json" "$apps_enrollments"
    install -m 0600 "$apps_work/bindings.json" "$apps_bindings"
    "$panel_publisher"

    stat -c '%u:%g:%a' -- "$apps_project" "$apps_project/public" "$apps_project/public/index.php" \
        >"$apps_work/published-permissions"
    cmp "$apps_work/permissions" "$apps_work/published-permissions"
    [[ ! -e "$exports/$fixture_user/$apps_app" && ! -L "$exports/$fixture_user/$apps_app" ]]
    [[ $(stat -c '%u:%g:%a' -- "$panel_publication/apps/$tenant_subject.json") == 0:0:600 ]]
    jq -e --arg app "$apps_app" 'all(.sites[]; .id != $app)' \
        "$panel_publication/workers/$(id -u "$fixture_user").json" >/dev/null
}

panel_apps_xpath() {
    xmllint --nonet --html --xpath "$1" "$apps_work/page.html" 2>/dev/null
}

panel_apps_visibility() {
    local row="//h2[@id='app-$apps_app']/.." form="//form[@data-app-id='$apps_app']"
    panel_apps_expect 200 "$tenant_host" tenant-session /apps
    [[ $(panel_apps_xpath "string($row/h2/bdi[1])") == "$apps_host" ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[1])") == Laravel ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[2])") == "$apps_project/public" ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[3])") == /pilot ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[4])") == php@8.3 ]]
    [[ $(panel_apps_xpath "count($form | //h2[@id='app-$apps_site'])") == 0 ]]
    if grep -Fq -- "$apps_sibling" "$apps_work/page.html"; then return 1; fi

    panel_apps_expect 200 "$tenant_host" second-session /apps
    row="//h2[@id='app-$apps_site']/.."
    [[ $(panel_apps_xpath "string($row/dl/dd[2])") == "$apps_parent_root" ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[3])") == / ]]
    [[ $(panel_apps_xpath "string($row/dl/dd[4])") == php@8.3 ]]
    [[ $(panel_apps_xpath "count($row/form | //h2[@id='app-$apps_app'])") == 0 ]]
    if grep -Fq -e "$apps_project" -e "$apps_sibling" -- "$apps_work/page.html"; then return 1; fi
    [[ -S "/run/php/php8.4-fpm.$second_fixture_user.sock" && ! -e "/run/php/php8.4-fpm.$fixture_user.sock" ]]
    lemperctl site create pilot-pool84.panel-uat.test --type default --runtime php@8.4 \
        --runtime-user "$fixture_user" --webroot "/home/$fixture_user/panel-pool84"
    [[ -S "/run/php/php8.4-fpm.$fixture_user.sock" ]]
    jq --arg app "$apps_app" '(.resources[] | select(.id == $app) | .runtimes) = ["php@8.3"]' \
        "$apps_work/enrollments.json" >"$apps_work/current-only.json"
    install -m 0600 "$apps_work/current-only.json" "$apps_enrollments"
    "$panel_publisher"
    panel_apps_expect 200 "$tenant_host" tenant-session /apps
    [[ $(panel_apps_xpath "count(//h2[@id='app-$apps_app'])") == 1 ]]
    [[ $(panel_apps_xpath "count($form)") == 0 ]]
    install -m 0600 "$apps_work/enrollments.json" "$apps_enrollments"
    "$panel_publisher"
}

panel_apps_review() {
    local label="$1" browser="$2" choice="$3" field form="//form[@data-app-id='$apps_app']"
    panel_apps_expect 200 "$tenant_host" "$browser" /apps
    [[ $(panel_apps_xpath "count(${form}[@action='/apps/runtime'][@method='post'])") == 1 ]]
    [[ $(panel_apps_xpath "count($form//*[@name])") == 6 ]]
    [[ $(panel_apps_xpath "count($form//select[@name='runtime']/option[@value!=''])") == 1 ]]
    [[ $(panel_apps_xpath "string($form//select[@name='runtime']/option[@value!='']/@value)") == "$choice" ]]
    install -d -m 0700 "$apps_work/$label"
    for field in csrf app generation revision request_id; do
        [[ $(panel_apps_xpath "count($form/input[@name='$field'][@type='hidden'])") == 1 ]]
        panel_apps_xpath "string($form/input[@name='$field']/@value)" | tr -d '\n' >"$apps_work/$label/$field"
        [[ -s "$apps_work/$label/$field" ]]
    done
    [[ $(cat "$apps_work/$label/app") == "$apps_app" ]]
    [[ $(cat "$apps_work/$label/generation") == 1 ]]
    [[ $(cat "$apps_work/$label/revision") =~ ^[0-9a-f]{64}$ ]]
    [[ $(cat "$apps_work/$label/request_id") =~ ^[0-9a-f]{32}$ ]]
}

panel_apps_post() {
    local expected="$1" browser="$2" label="$3" runtime="$4" origin="$5" csrf="$6" field
    shift 6
    local -a data=(--header "Origin: $origin" --data-urlencode "csrf@$apps_work/$label/$csrf"
        --data-urlencode "runtime=$runtime")
    for field in app generation revision request_id; do
        data+=(--data-urlencode "$field@$apps_work/$label/$field")
    done
    panel_apps_expect "$expected" "$tenant_host" "$browser" /apps/runtime --max-time 55 "${data[@]}" "$@"
}

panel_apps_result() {
    local state="$1" runtime="$2"
    [[ $(panel_apps_xpath "string(//*[@id='app-result']/@data-state)") == "$state" &&
        $(panel_apps_xpath "string(//*[@id='app-result']//strong)") == "$runtime" ]]
}

panel_apps_gateway_deny_other_subject() {
    local form="$apps_work/switch" status
    status=$(jq -n --arg subject "$second_subject" --rawfile app "$form/app" \
        --rawfile generation "$form/generation" --rawfile revision "$form/revision" \
        --rawfile request_id "$form/request_id" '
        {$subject,$app,generation:($generation | tonumber),$revision,runtime:"php@8.4",$request_id}' |
        runuser -u lemper-panel-tenant -- curl "${curl_args[@]}" --http1.1 --unix-socket "$apps_gateway_socket" \
            --header 'Content-Type: application/json' --data-binary @- --output /dev/null \
            --write-out '%{http_code}' http://gateway/v1/switch)
    [[ "$status" == 403 ]]
}

panel_apps_switch() {
    local origin="https://$tenant_host" installed field
    panel_apps_review switch tenant-session php@8.4
    panel_apps_review stale tenant-session php@8.4
    if cmp -s "$apps_work/switch/request_id" "$apps_work/stale/request_id"; then return 1; fi
    cmp "$apps_work/switch/revision" "$apps_work/stale/revision"
    printf 'invalid-csrf' >"$apps_work/switch/invalid"

    panel_apps_post 403 tenant-session switch php@8.4 "https://$admin_host" csrf
    panel_apps_post 403 tenant-session switch php@8.4 "$origin" invalid
    panel_apps_post 400 tenant-session switch php@8.4 "$origin" csrf --data-urlencode 'runtime=php@8.3'
    panel_apps_post 400 tenant-session switch php@8.4 "$origin" csrf --data-urlencode "subject=$second_subject"
    panel_apps_post 403 second-session switch php@8.4 "$origin" csrf
    panel_apps_gateway_deny_other_subject
    panel_apps_wait_route /pilot/ pilot 8.3 "$fixture_user"

    panel_apps_post 200 tenant-session switch php@8.4 "$origin" csrf
    panel_apps_result applied php@8.4
    panel_apps_wait_route /pilot/ pilot 8.4 "$fixture_user"
    grep -Fqx 'RUNTIME=php@8.4' "$apps_state"
    sha256sum "$apps_state" "$apps_fragment" >"$apps_work/switched.sha256"
    installed=$(stat -c '%i:%y:%z' -- "$apps_state" "$apps_fragment")
    panel_apps_post 200 tenant-session switch php@8.4 "$origin" csrf
    panel_apps_result applied php@8.4 || panel_apps_result unchanged php@8.4

    install -m 0644 /dev/null "$apps_project/reject-php84"
    panel_apps_post 503 tenant-session switch php@8.4 "$origin" csrf
    [[ $(panel_apps_xpath "string(//*[@id='app-result']/@data-state)") == pending ]]
    grep -qx '8.4 returned 503' "$apps_project/health-events"
    for field in app generation revision request_id; do
        [[ $(panel_apps_xpath "string(//*[@id='app-result']//input[@name='$field']/@value)") == \
            "$(<"$apps_work/switch/$field")" ]]
    done
    [[ $(panel_apps_xpath "string(//*[@id='app-result']//input[@name='runtime']/@value)") == php@8.4 ]]
    panel_apps_xpath "string(//*[@id='app-result']//input[@name='csrf']/@value)" | tr -d '\n' >"$apps_work/switch/retry"
    panel_apps_post 403 tenant-session switch php@8.3 "$origin" retry
    rm -- "$apps_project/reject-php84" "$apps_project/health-events"
    panel_apps_post 200 tenant-session switch php@8.4 "$origin" retry
    panel_apps_result applied php@8.4

    panel_apps_post 409 tenant-session stale php@8.4 "$origin" csrf
    sha256sum --strict --check "$apps_work/switched.sha256"
    [[ $(stat -c '%i:%y:%z' -- "$apps_state" "$apps_fragment") == "$installed" ]]
    panel_apps_verify_neighbors
}

panel_apps_verify_neighbors() {
    sha256sum --strict --check "$apps_work/related.sha256"
    panel_apps_wait_route / parent 8.3 "$second_fixture_user"
    panel_apps_wait_route /sibling/ sibling 8.3 "$second_fixture_user"
}

panel_apps_rollback() {
    panel_apps_review rollback tenant-session php@8.3
    install -m 0644 /dev/null "$apps_project/reject-php83"
    panel_apps_wait_route /pilot/ pilot 8.4 "$fixture_user"
    [[ ! -e "$apps_project/health-events" ]]
    panel_apps_post 200 tenant-session rollback php@8.3 "https://$tenant_host" csrf
    panel_apps_result rolled_back php@8.4
    grep -qx '8.3 returned 503' "$apps_project/health-events"
    panel_apps_wait_route /pilot/ pilot 8.4 "$fixture_user"
    sha256sum --strict --check "$apps_work/switched.sha256"
    panel_apps_verify_neighbors
    rm -- "$apps_project/reject-php83"
}

panel_apps_withdraw() {
    local origin="https://$tenant_host"
    panel_apps_review withdrawn tenant-session php@8.3
    sha256sum "$panel_publication/tenant/$tenant_subject.json" "$panel_publication/apps/$tenant_subject.json" \
        >"$apps_work/published.sha256"
    # Keep the published grant in place so the live recheck has to reject each change.
    jq --arg app "$apps_app" '(.resources[] | select(.id == $app) | .actions) = ["app.read"]' \
        "$apps_work/enrollments.json" >"$apps_work/revoked.json"
    install -m 0600 "$apps_work/revoked.json" "$apps_enrollments"
    panel_apps_post 403 tenant-session withdrawn php@8.3 "$origin" csrf
    install -m 0600 "$apps_work/enrollments.json" "$apps_enrollments"
    jq --arg app "$apps_app" '.resources |= map(select(.id != $app))' "$apps_work/bindings.json" \
        >"$apps_work/unbound.json"
    install -m 0600 "$apps_work/unbound.json" "$apps_bindings"
    panel_apps_post 403 tenant-session withdrawn php@8.3 "$origin" csrf
    panel_apps_expect 200 "$tenant_host" tenant-session /apps
    [[ $(panel_apps_xpath "count(//h2[@id='app-$apps_app'])") == 0 ]]
    sha256sum --strict --check "$apps_work/published.sha256" "$apps_work/switched.sha256"
    panel_apps_wait_route /pilot/ pilot 8.4 "$fixture_user"
    install -m 0600 "$apps_work/original-enrollments.json" "$apps_enrollments"
    install -m 0600 "$apps_work/original-bindings.json" "$apps_bindings"
    "$panel_publisher"
}

panel_apps_preserved() {
    sha256sum --strict --check "$apps_work/switched.sha256"
    panel_apps_wait_route /pilot/ pilot 8.4 "$fixture_user"
    panel_apps_verify_neighbors
}

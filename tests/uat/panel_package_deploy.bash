#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # Called by panel_package.sh after the tenant accounts and apps gateway are ready.

deploy_site=uat-snappymail
deploy_host=webmail.panel-uat.test
deploy_parent="/var/www/lemper-panel-projects/$deploy_site"
deploy_root="$deploy_parent/public"
deploy_work="$work/deploy"
# Published SHA-256 of the standalone the-djmaze/snappymail v3.2.0 release.
deploy_version=3.2.0
deploy_sha256=c6fd25ca7cab62a69a87537b1fcefb400ce2c47eeee43c7a4518adb2b62958e1
deploy_asset="snappymail-$deploy_version.tar.gz"
deploy_url="https://github.com/the-djmaze/snappymail/releases/download/v$deploy_version/$deploy_asset"

panel_deploy_fixtures() {
    local php=8.2 templates=/opt/lemper/current/etc/nginx pool
    # The first-activation check precedes the file fixtures' nested app and export mounts.
    # Refresh the active gateway's systemd mount namespace before it reviews these sites.
    systemctl try-restart "$apps_gateway_unit.service"
    [[ "$ID" != ubuntu ]] || php=8.3
    apt-get install -y -qq --no-install-recommends rsync wget "php$php-cli" "php$php-fpm" "php$php-curl" \
        "php$php-xml" "php$php-intl" "php$php-mbstring"
    install -d -m 0700 "$deploy_work"
    cp -a -- "$templates/includes" "$templates/vhost" /etc/nginx/
    install -m 0644 "$templates/fastcgi_params" "$templates/fastcgi_https_map" /etc/nginx/
    # The mounted-app UAT uses the same http-context includes and log format.
    cat > /etc/nginx/conf.d/panel-uat-apps.conf <<'NGINX'
log_format lp_cache '$remote_addr $request $status';
include /etc/nginx/fastcgi_https_map;
include /etc/nginx/includes/static_cache_map.conf;
NGINX
    [[ -d /var/www/lemper-panel-projects && ! -e "$deploy_parent" ]]
    install -d -m 0711 -o root -g root "$deploy_parent"
    lemperctl site create "$deploy_host" --type snappymail --runtime "php@$php" --runtime-user "$fixture_user" \
        --webroot "$deploy_root"
    # Remove only the placeholder and empty ACME directories created for this new site.
    rm -- "$deploy_root/index.html"
    rmdir -- "$deploy_root/.well-known/acme-challenge" "$deploy_root/.well-known"
    [[ -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
    # Authorize this exact webroot for the site's FPM pool. Its default paths live under the tenant home.
    pool="/etc/php/$php/fpm/pool.d/$fixture_user.conf"
    sed -i "/^php_admin_value\[open_basedir\] = /s|$|:$deploy_root|" "$pool"
    grep -Fq ":$deploy_root" "$pool"
    "php-fpm$php" -t
    systemctl restart "php$php-fpm"
    nginx -t
    systemctl reload nginx

    cp -- "$apps_enrollments" "$deploy_work/before-enrollments.json"
    cp -- "$apps_bindings" "$deploy_work/before-bindings.json"
    jq -n --arg id "$deploy_site" --arg key "$deploy_host" --arg owner "$tenant_subject" --arg root "$deploy_root" \
        '{$id,kind:"site",$key,$owner,$root,generation:1,actions:["site.read","site.app.deploy"]}' >"$deploy_work/site.json"
    jq --slurpfile site "$deploy_work/site.json" '.resources += $site' "$apps_enrollments" >"$deploy_work/enrolled.json"
    jq --slurpfile site "$deploy_work/site.json" '.resources += ($site | map(del(.generation,.actions)))' \
        "$apps_bindings" >"$deploy_work/bound.json"
    install -m 0600 "$deploy_work/enrolled.json" "$apps_enrollments"
    install -m 0600 "$deploy_work/bound.json" "$apps_bindings"
    "$panel_publisher"
    sha256sum "/etc/nginx/sites-available/$deploy_host.conf" "/etc/lemper/sites/$deploy_host.conf" \
        "/etc/nginx/sites-available/$second_site_host.conf" "/etc/lemper/sites/$second_site_host.conf" \
        "$second_site_root/second.txt" >"$deploy_work/sites.sha256"
    panel_deploy_no_form tenant-session
}

panel_deploy_no_form() {
    panel_apps_expect 200 "$tenant_host" "$1" /apps --max-time 30
    [[ $(panel_apps_xpath "count(//form[@action='/apps/deploy'][input[@name='site' and @value='$deploy_site']])") == 0 ]]
}

# Replay only the two upstream reads inside the installed operator CLI. Both the metadata parser and the
# checksum, archive validation and staging code run unmodified against the standalone upstream distribution.
panel_deploy_stage() (
    export deploy_work deploy_url deploy_asset
    # shellcheck disable=SC2329 # The installed Bash CLI invokes this exported fixture function.
    curl() {
        local url="${!#}" destination='' source
        while (( $# > 1 )); do
            if [[ "$1" == -o ]]; then destination="$2"; shift; fi
            shift
        done
        [[ -n "$destination" ]] || return 1
        case "$url" in
            https://api.github.com/repos/the-djmaze/snappymail/releases/latest) source="$deploy_work/upstream.json" ;;
            "$deploy_url") source="$deploy_work/$deploy_asset" ;;
            *) return 1 ;;
        esac
        cp -- "$source" "$destination"
    }
    export -f curl
    lemperctl panel stage-snappymail "$tenant_subject" "$deploy_site"
)

panel_deploy_staging() {
    local receipt="$deploy_parent/.stage/release.json" login
    # Local runs can carry the same pinned public tarball in the read-only artifacts mount.
    if [[ -f "/artifacts/$deploy_asset" ]]; then
        cp -- "/artifacts/$deploy_asset" "$deploy_work/$deploy_asset"
    else
        curl --disable -fsSL --proto '=https' --proto-redir '=https' --retry 3 \
            --connect-timeout 15 --max-time 120 -o "$deploy_work/$deploy_asset" "$deploy_url"
    fi
    printf '%s  %s\n' "$deploy_sha256" "$deploy_work/$deploy_asset" | sha256sum --strict --check
    jq -n --arg tag "v$deploy_version" --arg name "$deploy_asset" --arg url "$deploy_url" --arg hash "$deploy_sha256" \
        '{tag_name:$tag,draft:false,prerelease:false,assets:[{$name,state:"uploaded",browser_download_url:$url,
          digest:("sha256:" + $hash)}]}' >"$deploy_work/verified.json"
    jq '.assets[0].digest = ("sha256:" + ("0" * 64))' "$deploy_work/verified.json" >"$deploy_work/upstream.json"
    if panel_deploy_stage; then return 1; fi
    [[ ! -e "$receipt" && -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
    cp -- "$deploy_work/verified.json" "$deploy_work/upstream.json"
    panel_deploy_stage
    [[ $(stat -c '%u:%g:%a' "$deploy_parent/.stage" "$receipt") == $'0:0:700\n0:0:600' ]]
    jq -e --arg version "$deploy_version" --arg digest "$deploy_sha256" \
        '.application == "snappymail" and .version == $version and .sha256 == $digest' "$receipt" >/dev/null
    for login in "$fixture_user" "$second_fixture_user" lemper-panel-tenant www-data; do
        if runuser -u "$login" -- test -x "$deploy_parent/.stage" ||
            runuser -u "$login" -- test -r "$deploy_parent/.stage/project/index.php" ||
            runuser -u "$login" -- test -w "$deploy_parent"; then return 1; fi
    done
}

panel_deploy_review() {
    local form="//form[@action='/apps/deploy'][@method='post'][input[@name='site' and @value='$deploy_site']]" field
    panel_apps_expect 200 "$tenant_host" tenant-session /apps --max-time 30
    [[ $(panel_apps_xpath "count($form)") == 1 ]]
    install -d -m 0700 "$deploy_work/$1"
    for field in csrf site generation application revision request_id; do
        panel_apps_xpath "string($form/input[@name='$field']/@value)" | tr -d '\n' >"$deploy_work/$1/$field"
        [[ -s "$deploy_work/$1/$field" ]]
    done
    [[ $(<"$deploy_work/$1/site") == "$deploy_site" && $(<"$deploy_work/$1/generation") == 1 &&
        $(<"$deploy_work/$1/application") == snappymail && $(<"$deploy_work/$1/revision") =~ ^[0-9a-f]{64}$ &&
        $(<"$deploy_work/$1/request_id") =~ ^[0-9a-f]{32}$ ]]
    panel_apps_gateway_catalog lemper-panel-tenant "$tenant_subject" |
        jq -e --arg id "$deploy_site" --arg version "$deploy_version" --rawfile revision "$deploy_work/$1/revision" \
            '.resources[] | select(.id == $id) | .deployment == {application:"snappymail",$version,$revision}' >/dev/null
}

panel_deploy_post() {
    local expected="$1" browser="$2" label="$3" revision="${4:-revision}" csrf="${5:-csrf}" field
    local -a data=(--header "Origin: https://$tenant_host" --data-urlencode "revision@$deploy_work/$label/$revision"
        --data-urlencode "csrf@$deploy_work/$label/$csrf")
    for field in site generation application request_id; do
        data+=(--data-urlencode "$field@$deploy_work/$label/$field")
    done
    panel_apps_expect "$expected" "$tenant_host" "$browser" /apps/deploy --max-time 58 "${data[@]}"
}

panel_deploy_capacity() (
    hosting=/etc/lemper/hosting
    assignment="$hosting/assignments/$fixture_user.conf"
    plan="$hosting/plans/app-capacity-uat.conf"
    for path in "$assignment" "$plan"; do [[ ! -e "$path" && ! -L "$path" ]]; done
    trap 'rm -f -- "$assignment" "$plan"' EXIT
    uid=$(id -u "$fixture_user")
    install -d -m 0700 "$hosting/plans" "$hosting/assignments"
    lemperctl hosting plan put app-capacity-uat --disk-soft=0 --disk-hard=10M \
        --files-soft=0 --files-hard=1000 --max-apps=1
    # Seed the plan binding before the quota filesystem fixture is available.
    # The guarded site's existing mount uses its parent owner's one slot.
    printf '1 app-capacity-uat %s /home 11111111-1111-1111-1111-111111111111 0 0 0 0 0 0 0 0 0 10240 0 1000 active\n' \
        "$uid" > "$assignment"
    chmod 0600 "$assignment"
    [[ $(lemperctl hosting app-usage "$fixture_user" | tail -n 1) == '1 0' ]]
    [[ $(lemperctl hosting app-usage "$second_fixture_user" | tail -n 1) == '0 0' ]]
    panel_deploy_review capacity
    panel_deploy_post 422 tenant-session capacity
    grep -Fq 'managed app limit is reached' "$apps_work/page.html"
    request_id=$(<"$deploy_work/capacity/request_id")
    [[ ! -e "/var/lib/lemper-panel-apps/$request_id" && ! -e "/var/lib/lemper-panel-apps/$deploy_site.deploy.pending" ]]
    [[ -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
)

panel_deploy_alias_denial() (
    local peer_mount options pid
    panel_deploy_review alias
    pid=$(systemctl show -p MainPID --value "$apps_gateway_unit.service")
    [[ "$pid" =~ ^[1-9][0-9]*$ ]]
    sha256sum "$deploy_parent/.stage/release.json" "$deploy_parent/.stage/project/index.php" >"$deploy_work/before-bind.sha256"
    # The operator adds a second site's read-only view of the empty target after review.
    peer_mount=$(mktemp -d -- "$second_site_root/deploy-alias.XXXXXXXX")
    trap 'if mountpoint -q -- "$peer_mount"; then umount -- "$peer_mount" || exit 1; fi; rmdir -- "$peer_mount" || exit 1' EXIT
    mount --bind "$deploy_root" "$peer_mount"
    mount -o remount,bind,ro "$peer_mount"
    options=$(findmnt -rn -o VFS-OPTIONS --mountpoint "$peer_mount")
    [[ "$peer_mount" -ef "$deploy_root" && ",$options," == *,ro,* ]]
    panel_deploy_post 409 tenant-session alias
    panel_deploy_no_form tenant-session
    [[ $(systemctl show -p MainPID --value "$apps_gateway_unit.service") == "$pid" &&
        -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
    sha256sum --strict --check "$deploy_work/before-bind.sha256"
)

panel_deploy_denials() {
    local status entry stage="$deploy_parent/.stage"
    panel_deploy_review reviewed
    panel_deploy_no_form second-session
    [[ $(panel_apps_xpath "count(//h2[@id='app-$deploy_site'])") == 0 ]]
    panel_deploy_post 403 second-session reviewed
    # A valid tenant gateway peer must still have the named subject's live grant.
    status=$(jq -n --arg subject "$second_subject" --arg site "$deploy_site" \
        --rawfile revision "$deploy_work/reviewed/revision" --rawfile request_id "$deploy_work/reviewed/request_id" \
        '{$subject,$site,generation:1,application:"snappymail",$revision,$request_id}' |
        runuser -u lemper-panel-tenant -- curl "${curl_args[@]}" --http1.1 --unix-socket "$apps_gateway_socket" \
            --header 'Content-Type: application/json' --data-binary @- --output /dev/null \
            --write-out '%{http_code}' http://gateway/v1/deploy)
    [[ "$status" == 403 ]]
    printf 'invalid-csrf' >"$deploy_work/reviewed/invalid"
    panel_deploy_post 403 tenant-session reviewed revision invalid
    printf '%064d' 0 >"$deploy_work/reviewed/wrong"
    panel_deploy_post 409 tenant-session reviewed wrong
    [[ -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
    sha256sum "$stage/release.json" "$stage/project/index.php" >"$deploy_work/stage.sha256"
    panel_deploy_review changed-bytes
    cp -- "$stage/project/index.php" "$deploy_work/original-index"
    printf '\n' >>"$stage/project/index.php"
    panel_deploy_post 409 tenant-session changed-bytes
    [[ -z $(find "$deploy_root" -mindepth 1 -print -quit) ]]
    cat -- "$deploy_work/original-index" >"$stage/project/index.php"
    sha256sum --strict --check "$deploy_work/stage.sha256"
    jq --arg site "$deploy_site" '(.resources[] | select(.id == $site) | .actions) = ["site.read"]' \
        "$deploy_work/enrolled.json" >"$deploy_work/revoked.json"
    install -m 0600 "$deploy_work/revoked.json" "$apps_enrollments"
    # Keep the published inventory in place so the submit must detect the newly revoked live grant.
    panel_deploy_post 403 tenant-session reviewed
    install -m 0600 "$deploy_work/enrolled.json" "$apps_enrollments"
    printf 'existing tenant content\n' >"$deploy_work/preserve"
    for entry in existing.txt .hidden; do
        install -o "$fixture_user" -g "$fixture_user" -m 0600 "$deploy_work/preserve" "$deploy_root/$entry"
        panel_deploy_post 409 tenant-session reviewed
        panel_deploy_no_form tenant-session
        if panel_deploy_stage; then return 1; fi
        [[ $(find "$deploy_root" -mindepth 1 -printf '%P\n') == "$entry" ]]
        cmp -- "$deploy_work/preserve" "$deploy_root/$entry"
        sha256sum --strict --check "$deploy_work/stage.sha256"
        rm -- "$deploy_root/$entry"
    done
    panel_deploy_stage
    panel_deploy_post 409 tenant-session reviewed
}

panel_deploy_served() {
    local css="/snappymail/v/$deploy_version/static/css/app.min.css" path status
    local -a get=(curl "${curl_args[@]}" --resolve "$deploy_host:80:127.0.0.1" --output "$deploy_work/served")
    "${get[@]}" --fail "http://$deploy_host/"
    [[ $(xmllint --nonet --html --xpath "count(//body[@id='rl-app'])" "$deploy_work/served" 2>/dev/null) == 1 ]]
    "${get[@]}" --fail "http://$deploy_host$css"
    cmp -- "$deploy_root$css" "$deploy_work/served"
    for path in /data/VERSION "/snappymail/v/$deploy_version/include.php" /_include.php /.lemper-release /.stage/release.json; do
        status=$("${get[@]}" --write-out '%{http_code}' "http://$deploy_host$path")
        [[ "$status" == 404 ]] || { printf 'Unexpected HTTP %s from %s.\n' "$status" "$path" >&2; return 1; }
    done
    sha256sum --strict --check "$deploy_work/sites.sha256"
    curl "${curl_args[@]}" --fail --resolve "$second_site_host:80:127.0.0.1" \
        --output "$deploy_work/sibling" "http://$second_site_host/second.txt"
    cmp -- "$work/second-payload" "$deploy_work/sibling"
    site_survives
}

panel_deploy_publish() {
    local installed path receipt
    panel_deploy_review submit
    if cmp -s "$deploy_work/submit/revision" "$deploy_work/reviewed/revision"; then return 1; fi
    panel_deploy_post 200 tenant-session submit
    [[ $(panel_apps_xpath "string(//*[@id='app-result']/@data-state)") == deployed &&
        $(panel_apps_xpath "string(//*[@id='app-result']//strong)") == "$deploy_version" ]]
    [[ $(lemperctl hosting app-usage "$fixture_user" | tail -n 1) == '2 0' ]]
    receipt=$(<"$deploy_root/.lemper-release")
    [[ "$receipt" == "snappymail|$deploy_version|$deploy_sha256" && $(<"$deploy_root/.lemper-integrity") == published-sha256 ]]
    [[ $(stat -c '%U:%a' "$deploy_root/data" "$deploy_root/.lemper-release") == "$fixture_user:700"$'\n'"$fixture_user:600" ]]
    for path in index.php _include.php "snappymail/v/$deploy_version/static/css/app.min.css"; do
        tar -xOzf "$deploy_work/$deploy_asset" "$path" | cmp - "$deploy_root/$path"
    done
    panel_deploy_served
    installed=$(stat -c '%d:%i:%z' "$deploy_root" "$deploy_root/index.php")
    panel_deploy_post 200 tenant-session submit
    [[ $(panel_apps_xpath "string(//*[@id='app-result']/@data-state)") == deployed ]]
    [[ $(stat -c '%d:%i:%z' "$deploy_root" "$deploy_root/index.php") == "$installed" ]]
    panel_deploy_no_form tenant-session
    install -m 0600 "$deploy_work/revoked.json" "$apps_enrollments"
    panel_deploy_post 403 tenant-session submit
    panel_deploy_served
    install -m 0600 "$deploy_work/before-enrollments.json" "$apps_enrollments"
    install -m 0600 "$deploy_work/before-bindings.json" "$apps_bindings"
    "$panel_publisher"
}

#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The package entry point and account helpers supply the fixtures.

second_subject=uat-second
second_fixture_user=paneluatsecond
second_worker_unit="lemper-panel-worker@$second_fixture_user"
second_worker_socket="/run/lemper-panel-workers/$second_fixture_user.sock"
first_site_host=first.panel-uat.test
first_site_root=/var/www/panel-uat-first
second_site_host=second.panel-uat.test
second_site_root="/home/$second_fixture_user/webapps/$second_site_host"
guarded_site_host=guarded.panel-uat.test
guarded_site_root=/var/www/panel-uat-guarded
exports=/srv/lemper-panel-files
payload_name='annual report.txt'

panel_file_site_record() {
    local domain="$1" owner="$2" root="$3" runtime="$4"
    printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=%s\nOWNER=%s\nWEBROOT=%s\nRUNTIME=%s\nDATABASE=\n' \
        "$domain" "$owner" "$root" "$runtime" >"$work/site-record"
    install -o root -g root -m 0600 "$work/site-record" "/etc/lemper/sites/$domain.conf"
}

panel_file_export() {
    local login="$1" id="$2" root="$3" target="$exports/$1/$2"
    install -d -o root -g root -m 0700 "$exports"
    install -d -o root -g root -m 0711 "$exports/$login"
    install -d -o root -g root -m 0755 "$target"
    mount --bind "$root" "$target"
    mount -o remount,bind,ro "$target"
}

panel_file_vhost() {
    local domain="$1" owner="$2" root="$3" version="$4"
    cat >"/etc/nginx/sites-available/$domain.conf" <<NGINX
server {
    listen 80;
    server_name $domain;
    root $root;
    location = /index.php {
        fastcgi_pass unix:/run/php/php$version-fpm.$owner.sock;
    }
}
NGINX
}

panel_file_fixtures() {
    local app_root="$guarded_site_root/nested" app_storage="/home/$second_fixture_user/nested-app"
    local fragment="/etc/nginx/site-apps/$guarded_site_host/nested.conf" host
    useradd --create-home --shell /bin/bash "$second_fixture_user"
    [[ $(id -u "$fixture_user") != "$(id -u "$second_fixture_user")" ]]
    chmod 0755 "/home/$second_fixture_user"
    install -d -o "$fixture_user" -m 0755 "$first_site_root" "$first_site_root/docs" "$guarded_site_root" "$app_root"
    install -d -o "$second_fixture_user" -m 0755 "$second_site_root" "$app_storage" "$app_storage/public"
    printf 'first site file\n' >"$work/first-payload"
    printf 'second site file\n' >"$work/second-payload"
    install -o "$fixture_user" -m 0644 "$work/first-payload" "$first_site_root/docs/$payload_name"
    install -o "$fixture_user" -m 0644 "$work/first-payload" "$first_site_root/index.html"
    install -o "$second_fixture_user" -m 0644 "$work/second-payload" "$second_site_root/second.txt"
    install -o "$second_fixture_user" -m 0644 "$work/second-payload" "$app_storage/public/nested-only.txt"
    mount --bind "$app_storage" "$app_root"

    install -d -o root -g root -m 0700 /etc/lemper/sites "/etc/lemper/site-apps/$guarded_site_host"
    panel_file_site_record "$first_site_host" "$fixture_user" "$first_site_root" php@8.4
    panel_file_site_record "$second_site_host" "$second_fixture_user" "$second_site_root" php@8.3
    panel_file_site_record "$guarded_site_host" "$fixture_user" "$guarded_site_root" ''
    printf 'OWNER_MARKER=lemper-app-v1\nDOMAIN=%s\nMOUNT=/nested\nTYPE=laravel\nOWNER=%s\nWEBROOT=%s\nPUBLIC_ROOT=%s/public\nRUNTIME=php@8.3\n' \
        "$guarded_site_host" "$second_fixture_user" "$app_root" "$app_root" \
        >"/etc/lemper/site-apps/$guarded_site_host/nested.conf"
    install -d -m 0755 "${fragment%/*}"
    cat >"$fragment" <<NGINX
location = /nested/index.php {
    root "$app_root/public";
    return 404;
}
location ^~ /nested/ {
    alias "$app_root/public/";
}
NGINX
    printf 'server {\n    listen 80;\n    server_name %s;\n    root %s;\n    include %s;\n}\n' \
        "$guarded_site_host" "$guarded_site_root" "$fragment" >"/etc/nginx/sites-available/$guarded_site_host.conf"
    panel_file_vhost "$first_site_host" "$fixture_user" "$first_site_root" 8.4
    panel_file_vhost "$second_site_host" "$second_fixture_user" "$second_site_root" 8.3
    for host in "$first_site_host" "$second_site_host" "$guarded_site_host"; do
        ln -s "/etc/nginx/sites-available/$host.conf" "/etc/nginx/sites-enabled/$host.conf"
    done
    nginx -t
    systemctl reload nginx

    panel_file_export "$fixture_user" first-site "$first_site_root"
    panel_file_export "$fixture_user" guarded-site "$guarded_site_root"
    panel_file_export "$second_fixture_user" second-site "$second_site_root"
    [[ -f "$app_root/public/nested-only.txt" && ! -e "$exports/$fixture_user/guarded-site/nested/public/nested-only.txt" ]]
    systemctl enable --now "$second_worker_unit.socket"
    [[ -S "$second_worker_socket" ]]
}

panel_file_resources() {
    jq -n --arg first "$tenant_subject" --arg second "$second_subject" \
        --arg first_host "$first_site_host" --arg first_root "$first_site_root" \
        --arg second_host "$second_site_host" --arg second_root "$second_site_root" \
        --arg guarded_host "$guarded_site_host" --arg guarded_root "$guarded_site_root" '
        def site($id; $host; $root; $owner; $generation):
            {id:$id, kind:"site", key:$host, root:$root, owner:$owner, generation:$generation,
             actions:["site.read","files.list","files.download"]};
        [site("first-site"; $first_host; $first_root; $first; 3),
         site("guarded-site"; $guarded_host; $guarded_root; $first; 4),
         site("second-site"; $second_host; $second_root; $second; 7)]
    '
}

panel_file_grant() {
    local subject="$1" login="$2" id="$3" generation="$4" root="$5" uid file dev ino actions
    uid=$(id -u "$login")
    file="$panel_publication/workers/$uid.json"
    read -r dev ino < <(stat -c '%d %i' -- "$root")
    actions=$(jq -ce --arg id "$id" '.grants[] | select(.id == $id) | .actions' \
        "$panel_publication/tenant/$subject.json")
    [[ $(stat -c '%u:%g:%a' -- "$file") == "0:$(id -g "$login"):640" ]]
    jq -e --arg subject "$subject" --argjson uid "$uid" --arg id "$id" \
        --argjson generation "$generation" --arg dev "$dev" --arg ino "$ino" --argjson actions "$actions" '
        keys == ["sites","subject","uid","version"] and .version == 1 and .subject == $subject and .uid == $uid
        and ([.sites[] | select(.id == $id)] == [{id:$id, generation:$generation, dev:$dev, ino:$ino, actions:$actions}])
        and ($actions | index("files.list") != null and index("files.download") != null)
    ' "$file" >/dev/null
}

panel_file_accounts() {
    local first_uid second_uid
    first_uid=$(id -u "$fixture_user")
    second_uid=$(id -u "$second_fixture_user")
    [[ $(stat -c '%u:%g:%a' -- "$panel_publication/workers") == 0:0:711 ]]
    jq -e --arg subject "$tenant_subject" --arg login "$fixture_user" --argjson uid "$first_uid" '
        . == {version:1, subject:$subject, login:$login, uid:$uid, quota:null, sites:[
            {id:"first-site", generation:3, runtime:"php@8.4"},
            {id:"guarded-site", generation:4, runtime:""}]}
    ' "$panel_publication/tenant/$tenant_subject.dashboard.json" >/dev/null
    jq -e --arg subject "$second_subject" --arg login "$second_fixture_user" --argjson uid "$second_uid" '
        . == {version:1, subject:$subject, login:$login, uid:$uid, quota:null, sites:[
            {id:"second-site", generation:7, runtime:"php@8.3"}]}
    ' "$panel_publication/tenant/$second_subject.dashboard.json" >/dev/null
    jq -e '.version == 1 and .quota == "unavailable" and
        ([.grants[] | select(.id == "guarded-site") | .actions] == [["site.read"]])' \
        "$panel_publication/tenant/$tenant_subject.json" >/dev/null
    panel_file_grant "$tenant_subject" "$fixture_user" first-site 3 "$first_site_root"
    panel_file_grant "$second_subject" "$second_fixture_user" second-site 7 "$second_site_root"
    jq -e '[.sites[].id] == ["first-site"]' "$panel_publication/workers/$first_uid.json" >/dev/null
    jq -e '[.sites[].id] == ["second-site"]' "$panel_publication/workers/$second_uid.json" >/dev/null
    [[ ! -e "$panel_publication/workers/$(id -u "$admin_fixture_user").json" ]]
    panel_account_issue_credentials tenant "$second_subject" second-initial invite
    panel_account_redeem accept "$tenant_host" second-invite "$second_subject" second-initial second-initial
    panel_account_login accept "$tenant_host" second-session "$second_subject" second-initial
    panel_account_home "$tenant_host" second-session "$second_subject"
}

panel_file_header() {
    awk -v name="$1" 'tolower($1) == name ":" {sub(/^[^:]*:[ \t]*/, ""); sub(/\r$/, ""); print}' "$work/account.headers"
}

panel_file_deny() {
    local host="$1" browser="$2" path="$3"
    panel_account_request "$host" "$browser" "$path"
    case "$account_status" in
        400|401|403|404|409|410) return 0 ;;
        *) printf 'Expected denial for %s%s, received HTTP %s.\n' "$host" "$path" "$account_status" >&2; return 1 ;;
    esac
}

panel_file_link() {
    xmllint --nonet --html --xpath "string((//a[starts-with(@href,'$1') and not(@tabindex='-1') and
        (contains(normalize-space(.),'$2') or contains(@aria-label,'$2'))])[1]/@href)" "$work/account.html" 2>/dev/null
}

panel_file_routes() {
    local dashboard_link site_link folder_link download_link path
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    dashboard_link=$(panel_file_link '/sites' 'hosting dashboard')
    [[ "$dashboard_link" == /sites ]]
    panel_account_request "$tenant_host" tenant-session "$dashboard_link"
    panel_account_expect_http get "$dashboard_link"
    grep -Fq -- "$first_site_host" "$work/account.html"
    if grep -Fq -- "$second_site_host" "$work/account.html"; then return 1; fi
    [[ $(xmllint --nonet --html --xpath '
        boolean(//html[@lang="en"] and //link[@rel="stylesheet"][@href="/assets/panel.css"] and
        //img[@src="/assets/lemper-logo.svg"][@alt="LEMPer"] and
        //main[@id][@tabindex="-1"] and //a[@href=concat("#", //main/@id)]/text())
        ' "$work/account.html" 2>/dev/null) == true ]]
    site_link=$(panel_file_link '/sites?site=first-site' "$first_site_host")
    [[ -n "$site_link" ]]
    panel_account_request "$tenant_host" tenant-session "$site_link"
    panel_account_expect_http get "$site_link"
    [[ $(xmllint --nonet --html --xpath 'normalize-space(//dt[normalize-space(.)="Runtime"]/following-sibling::dd[1])' \
        "$work/account.html" 2>/dev/null) == php@8.4 ]]
    [[ $(xmllint --nonet --html --xpath 'normalize-space(//section[@aria-labelledby="quota"]/p)' \
        "$work/account.html" 2>/dev/null) == Unavailable ]]
    if grep -Fq -- "$first_site_root" "$work/account.html"; then return 1; fi
    path=$(panel_file_link '/files?' 'Browse files')
    [[ -n "$path" ]]
    panel_account_request "$tenant_host" tenant-session "$site_link" --head
    panel_account_expect_http get "$site_link"

    panel_account_request "$tenant_host" tenant-session "$path" --head
    panel_account_expect_http get "$path"
    panel_account_request "$tenant_host" tenant-session "$path"
    panel_account_expect_http get "$path"
    folder_link=$(panel_file_link '/files?' docs)
    [[ -n "$folder_link" ]]
    panel_account_request "$tenant_host" tenant-session "$folder_link"
    panel_account_expect_http get "$folder_link"
    download_link=$(panel_file_link '/download?' "$payload_name")
    [[ -n "$download_link" ]]
    panel_account_request "$tenant_host" tenant-session "$download_link"
    panel_account_expect_http get "$download_link"
    cmp -- "$work/first-payload" "$work/account.html"
    [[ $(panel_file_header content-disposition) == attachment*"$payload_name"* ]]
    [[ $(panel_file_header content-length) == "$(stat -c %s -- "$work/first-payload")" ]]
    panel_account_request "$tenant_host" tenant-session "$download_link" --head
    panel_account_expect_http get "$download_link"
    [[ $(panel_file_header content-length) == "$(stat -c %s -- "$work/first-payload")" ]]
    printf '%s\n' "$download_link" >"$work/first-download-route"

    path='/download?site=second-site&generation=7&path=second.txt'
    panel_account_request "$tenant_host" second-session "$path"
    panel_account_expect_http get "$path"
    cmp -- "$work/second-payload" "$work/account.html"
    panel_file_deny "$tenant_host" tenant-session "$path"
    panel_file_deny "$tenant_host" second-session "$download_link"
    panel_file_deny "$tenant_host" tenant-session '/files?site=guarded-site&generation=4&path='
    panel_file_deny "$tenant_host" tenant-session '/download?site=guarded-site&generation=4&path=nested/public/nested-only.txt'
    panel_file_deny "$admin_host" admin-session /sites
    panel_file_deny "$admin_host" admin-session '/files?site=first-site&generation=3&path='
    panel_file_deny "$admin_host" admin-session "$download_link"
}

panel_file_namespace() {
    local login="$1" unit="$2" pid
    shift 2
    check_process "$unit.service" "$login"
    pid=$(systemctl show -p MainPID --value "$unit.service")
    # Procfs exposes the worker's mount view to its own UID. Inspect it with
    # the same Unix permissions, without a privileged namespace entry.
    runuser -u "$login" -- env WORKER_ROOT="/proc/$pid/root" /bin/bash -ec "$@"
}

panel_file_sandbox() {
    local list='/list?site=first-site&generation=3&path='
    local url="http://localhost$list&subject=$tenant_subject"
    if runuser -u "$second_fixture_user" -- test -r "$exports/$fixture_user/first-site/index.html"; then return 1; fi
    # shellcheck disable=SC2016 # Expand positional arguments inside the namespace shell.
    panel_file_namespace "$fixture_user" "$worker_unit" '
        cd -- "$WORKER_ROOT"
        [[ -r "./run/lemper-panel-files/first-site/docs/$1" ]]
        [[ ! -w ./run/lemper-panel-files/first-site ]]
        [[ ! -e ./run/lemper-panel-files/second-site ]]
        [[ ! -e ./run/lemper-panel-files/guarded-site/nested/public/nested-only.txt ]]
        [[ ! -e ".$2" && ! -e ".$3" && ! -e ".$4" && ! -e ".$5" ]]
    ' probe "$payload_name" "$first_site_root/index.html" "/home/$fixture_user/probe" \
        "$exports/$fixture_user/first-site/docs/$payload_name" "$second_site_root/second.txt"
    # shellcheck disable=SC2016 # Expand positional arguments inside the namespace shell.
    panel_file_namespace "$second_fixture_user" "$second_worker_unit" '
        cd -- "$WORKER_ROOT"
        [[ -r ./run/lemper-panel-files/second-site/second.txt ]]
        [[ ! -w ./run/lemper-panel-files/second-site ]]
        [[ ! -e ./run/lemper-panel-files/first-site && ! -e ./run/lemper-panel-files/guarded-site ]]
        [[ ! -e ".$1" && ! -e ".$2" ]]
    ' probe "$second_site_root/second.txt" "$exports/$second_fixture_user/second-site/second.txt"

    runuser -u lemper-panel-tenant -- curl "${curl_args[@]}" --fail --unix-socket "$worker_socket" "$url" \
        >"$work/worker-list.json"
    jq -e '.truncated == false and any(.entries[]; .name == "docs" and .dir == true) and
        any(.entries[]; .name == "index.html" and .dir == false and .size > 0)' "$work/worker-list.json" >/dev/null
    case "$(socket_get "$worker_socket" "$list&subject=$tenant_subject")" in
        401|403|404) ;;
        *) return 1 ;;
    esac
}

panel_file_reassign() {
    local enrollment="$panel_inputs/enrollments.json" bindings="$panel_inputs/current-bindings.json" old_download
    local new_download='/download?site=first-site&generation=5&path=docs%2Fannual%20report.txt'
    read -r old_download <"$work/first-download-route"
    chown -R -- "$second_fixture_user" "$first_site_root"
    panel_file_site_record "$first_site_host" "$second_fixture_user" "$first_site_root" php@8.4
    panel_file_vhost "$first_site_host" "$second_fixture_user" "$first_site_root" 8.4
    jq --arg subject "$second_subject" '.resources[] |=
        (if .id == "first-site" then .owner = $subject | .generation = 5 else . end)' \
        "$enrollment" >"$enrollment.next"
    jq --arg subject "$second_subject" '.resources[] |=
        (if .id == "first-site" then .owner = $subject else . end)' "$bindings" >"$bindings.next"
    mv -T -- "$enrollment.next" "$enrollment"
    mv -T -- "$bindings.next" "$bindings"
    panel_file_export "$second_fixture_user" first-site "$first_site_root"
    "$panel_publisher"

    # Check the same session with the former export in place and both workers still running.
    panel_file_deny "$tenant_host" tenant-session "$old_download"
    panel_file_deny "$tenant_host" tenant-session '/files?site=first-site&generation=3&path='
    [[ $(runuser -u lemper-panel-tenant -- curl "${curl_args[@]}" --unix-socket "$worker_socket" \
        --output /dev/null --write-out '%{http_code}' \
        "http://localhost$old_download&subject=$tenant_subject") == 404 ]]
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    jq -e '[.grants[].id] == ["guarded-site"]' "$panel_publication/tenant/$tenant_subject.json" >/dev/null
    panel_file_grant "$second_subject" "$second_fixture_user" first-site 5 "$first_site_root"

    systemctl restart "$second_worker_unit.service"
    panel_file_deny "$tenant_host" second-session "$old_download"
    panel_file_deny "$tenant_host" tenant-session "$new_download"
    panel_account_request "$tenant_host" second-session "$new_download"
    panel_account_expect_http get "$new_download"
    cmp -- "$work/first-payload" "$work/account.html"
}

panel_file_cleanup() {
    umount -- "$exports/$second_fixture_user/first-site" "$exports/$second_fixture_user/second-site" \
        "$exports/$fixture_user/first-site" "$exports/$fixture_user/guarded-site" "$guarded_site_root/nested"
    rmdir -- "$exports/$second_fixture_user/first-site" "$exports/$second_fixture_user/second-site" \
        "$exports/$fixture_user/first-site" "$exports/$fixture_user/guarded-site" \
        "$exports/$fixture_user" "$exports/$second_fixture_user" "$exports"
}

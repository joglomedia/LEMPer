#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The guarded package runner supplies the named accounts, TLS origins and site fixtures.

services_socket=/run/lemper-panel-services/admin.sock
services_state=/var/lib/lemper-panel-services
services_work="$work/services"
services_marker=/etc/lemper/installed/nginx
services_vhosts=/etc/nginx/conf.d/lemper-panel-services-uat.conf
services_include=/etc/nginx/snippets/lemper-panel-services-uat.inc
services_browser=services-admin
services_path=/services/nginx
services_form="//form[@action='$services_path/reload' and @method='post']"

panel_services_private() {
    local status=0
    grep -aFq -f "$services_work/private-patterns" -- "$@" || status=$?
    if [[ "$status" != 1 ]]; then
        printf 'Service controls exposed fixture data or the secrecy check could not read its input.\n' >&2
        return 1
    fi
}

panel_services_request() {
    local expected="$1" host="$2" browser="$3" path="$4"
    shift 4
    panel_admin_expect_status "$expected" "$host" "$browser" "$path" --max-time 65 "$@"
    panel_services_private "$work/account.html"
}

panel_services_config() {
    # A shared nested include lets us change both responses without changing the
    # vhost file, either site's content on disk, or the pre-existing HTTPS site.
    printf '# private-services-uat-config\nlocation = /probe { return 200 "services-%s-%s"; }\n' \
        "\$host" "$1" >"$services_include"
}

panel_services_probe() {
    local revision="$1" host _attempt body
    for host in "$first_site_host" "$second_site_host"; do
        for _attempt in {1..40}; do
            if body=$(curl "${curl_args[@]}" --fail --resolve "$host:18084:127.0.0.1" \
                "http://$host:18084/probe") && [[ "$body" == "services-$host-$revision" ]]; then break; fi
            sleep 0.25
        done
        if [[ "$body" != "services-$host-$revision" ]]; then
            printf 'The Nginx listener for %s did not serve fixture revision %s.\n' "$host" "$revision" >&2
            return 1
        fi
    done
}

panel_services_fixtures() {
    local host credential
    install -d -m 0700 "$services_work"
    printf '%s\n' '/etc/nginx/' '/etc/letsencrypt/' "$services_marker" 'private-services-uat-config' \
        'services_uat_invalid_directive' 'nginx: [emerg]' >"$services_work/private-patterns"
    # Only synthetic credentials from this disposable panel can be present.
    for credential in "$work/admin-initial.password" "$work/admin-initial.totp"; do
        cat "$credential" >>"$services_work/private-patterns"
        printf '\n' >>"$services_work/private-patterns"
    done
    [[ ! -e "$services_marker" && ! -L "$services_marker" && ! -e "$services_vhosts" && ! -e "$services_include" ]]
    # Use the installed provisioner's marker writer with the public default configuration.
    LEMPER_ENV_FILE=/opt/lemper/current/.env.dist bash -ec '
        . /opt/lemper/current/scripts/utils.sh
        mark_lemper_provisioned nginx
        lemper_provisioned nginx
    '
    [[ -f "$services_marker" && ! -L "$services_marker" && $(stat -c %u "$services_marker") == 0 ]]
    panel_services_config old
    {
        printf 'server { listen 127.0.0.1:18084 default_server; server_name _; return 404; }\n'
        for host in "$first_site_host" "$second_site_host"; do
            printf 'server { listen 127.0.0.1:18084; server_name %s; include %s; }\n' "$host" "$services_include"
        done
    } >"$services_vhosts"
    nginx -t >/dev/null 2>&1
    systemctl reload nginx
    panel_services_probe old
}

panel_services_boundaries() {
    panel_services_fixtures
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_admin_expect_xpath "not(//nav//a[@href='$services_path/'])" 'health-only stack navigation'
    panel_services_request 403 "$admin_host" admin-session "$services_path"
    panel_admin_expect_xpath "not($services_form)" 'health-only operator cannot submit a reload'
    panel_services_request 303 "$admin_host" services-anonymous "$services_path"
    [[ $(panel_file_header location) == /login ]]
    panel_services_request 404 "$tenant_host" tenant-session "$services_path"
    panel_services_request 404 "$tenant_host" tenant-session "$services_path/reload" \
        --header "Origin: https://$tenant_host" --data ''
    panel_account_transplant_cookies tenant admin "$admin_host"
    panel_services_request 303 "$admin_host" tenant-on-admin "$services_path"
    [[ $(panel_file_header location) == /login ]]
}

panel_services_grant() {
    local access="$1" enrollment="$panel_inputs/enrollments.json"
    jq -e --arg subject "$admin_subject" --arg permission "$access" '
        [.resources[] | select(.owner == $subject and .kind == "stack" and .key == "localhost")] as $stacks
        | select($stacks | length == 1)
        | (.resources[] | select(.id == $stacks[0].id)) |=
            (.generation += 1 | .actions = (["health.read"] +
                (if $permission == "reload" then ["service.nginx.reload"] else [] end)))
    ' "$enrollment" >"$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    admin_stack_generation=$(jq -er --arg stack "$admin_stack" '.resources[] | select(.id == $stack) | .generation' "$enrollment")
}

panel_services_gateway() {
    local login="$1"
    shift
    runuser -u "$login" -- curl "${curl_args[@]}" --max-time 45 --http1.1 --unix-socket "$services_socket" \
        --header 'Content-Type: application/json' --data "{\"subject\":\"$admin_subject\"}" \
        "$@" http://gateway/v1/nginx/review
}

panel_services_form() {
    local field dir="$services_work/$1"
    panel_services_request 200 "$admin_host" "$services_browser" "$services_path"
    panel_admin_expect_xpath '//*[@id="nginx-review" and @data-validation="valid" and @data-health="active"]' \
        'valid configuration and active Nginx'
    panel_admin_expect_xpath "$services_form//input[@name='totp' and @required]" 'required current TOTP'
    install -d -m 0700 "$dir"
    for field in csrf generation revision request_id; do
        xmllint --nonet --html --xpath "string($services_form//input[@name='$field']/@value)" \
            "$work/account.html" 2>/dev/null | tr -d '\n' >"$dir/$field"
    done
    [[ -s "$dir/csrf" && $(<"$dir/generation") == "$admin_stack_generation" &&
        $(<"$dir/revision") =~ ^[a-f0-9]{64}$ && $(<"$dir/request_id") =~ ^[a-f0-9]{64}$ ]]
}

panel_services_preview() {
    local login domain status
    panel_services_grant reload
    "$panel_publisher"
    jq -e --arg stack "$admin_stack" --argjson gen "$admin_stack_generation" '
        any(.grants[]; .id == $stack and .kind == "stack" and .name == "localhost" and .generation == $gen
            and (.actions | sort) == ["health.read","service.nginx.reload"])
    ' "$panel_publication/admin/$admin_subject.json" >/dev/null
    panel_otp_fresh "$work" admin-initial
    panel_account_login accept "$admin_host" "$services_browser" "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
    panel_admin_expect_status 200 "$admin_host" "$services_browser" /stack
    panel_admin_expect_xpath "//nav//a[@href='$services_path/']" 'granted administrator navigation'
    panel_admin_expect_status 200 "$admin_host" "$services_browser" "$services_path/"
    panel_admin_expect_xpath "//main//a[@href='$services_path']" 'granted nginx console reload link'

    [[ -S "$services_socket" && ! -L "$services_socket" &&
        $(stat -c '%U:%G:%a' "$services_socket") == root:lemper-panel-admin:660 ]]
    systemctl is-enabled --quiet lemper-panel-services.socket
    systemctl is-active --quiet lemper-panel-services.socket
    panel_services_gateway lemper-panel-admin --fail >"$services_work/review.json"
    panel_services_private "$services_work/review.json"
    jq -e --argjson gen "$admin_stack_generation" --arg first "$first_site_host" --arg second "$second_site_host" \
        --arg unmanaged "$site_host" '
        keys == ["generation","health","revision","service","sites","validation"]
        and .generation == $gen and .health == "active" and .validation == "valid" and .service == "nginx"
        and (.revision | test("^[0-9a-f]{64}$")) and (.sites == (.sites | unique))
        and (.sites | index($first) != null and index($second) != null and index($unmanaged) == null)
    ' "$services_work/review.json" >/dev/null
    # root can connect despite the socket mode. The kernel peer check must still
    # close the connection before HTTP, just as for the two unprivileged peers.
    for login in root lemper-panel-tenant "$fixture_user"; do
        if status=$(panel_services_gateway "$login" --output /dev/null --write-out '%{http_code}' 2>/dev/null); then
            printf 'Unexpected services gateway access for %s.\n' "$login" >&2
            return 1
        fi
        [[ "$status" == 000 ]]
    done
    panel_services_form initial
    [[ $(<"$services_work/initial/revision") == "$(jq -er .revision "$services_work/review.json")" ]]
    for domain in "$first_site_host" "$second_site_host"; do
        panel_admin_expect_xpath "//*[@id='nginx-review']//*[normalize-space(.)='$domain']" "affected site $domain"
    done
    panel_admin_expect_xpath "//*[@id='nginx-review']//p[contains(.,'other listeners') and contains(.,'virtual hosts')]" \
        'instance-wide reload scope'
}

panel_services_post() {
    local expected="$1" dir="$services_work/$2" origin="${3:-$admin_host}" csrf="${4:-$services_work/$2/csrf}"
    local otp="${5:-$work/admin-initial.otp}"
    panel_services_request "$expected" "$admin_host" "$services_browser" "$services_path/reload" \
        --header "Origin: https://$origin" --data-urlencode "csrf@$csrf" --data-urlencode "totp@$otp" \
        --data-urlencode "generation@$dir/generation" --data-urlencode "revision@$dir/revision" \
        --data-urlencode "request_id@$dir/request_id"
}

panel_services_authorization() {
    local step counter candidate codes=()
    panel_services_config pending
    panel_services_form guarded
    panel_otp_fresh "$work" admin-initial
    panel_services_post 403 guarded "$tenant_host"
    printf 'invalid-csrf' >"$services_work/wrong-csrf"
    panel_services_post 403 guarded "$admin_host" "$services_work/wrong-csrf"

    # Pick a well-formed wrong code outside all accepted TOTP windows.
    counter=$((EPOCHSECONDS / 30))
    for ((step = counter - 1; step <= counter + 2; step++)); do
        codes+=("$(panel_totp_at "$work/admin-initial.totp" "$step")")
    done
    for candidate in 000000 000001 000002 000003 000004; do
        if [[ " ${codes[*]} " != *" $candidate "* ]]; then break; fi
    done
    printf '%s' "$candidate" >"$services_work/wrong-otp"
    panel_services_post 403 guarded "$admin_host" "$services_work/guarded/csrf" "$services_work/wrong-otp"
    # Hold the installed core lock while both genuine entry points try to run.
    (
        flock -xn 9
        if lemperctl stack reload nginx >"$services_work/locked-cli" 2>&1; then return 1; fi
        grep -Fq 'Another LEMPer operation is running.' "$services_work/locked-cli"
        panel_services_post 503 guarded
        panel_admin_expect_xpath '//*[@role="alert" and contains(.,"operation is running")]' 'busy service control'
    ) 9>>/run/lemper/operation.lock
    panel_services_probe old
}

panel_services_stale() {
    local reload_before
    reload_before=$(systemctl show -p ExecReload --value nginx.service)
    panel_services_form before-invalid
    printf 'services_uat_invalid_directive;\n' >"$services_include"
    if nginx -t >/dev/null 2>&1; then return 1; fi
    panel_services_request 200 "$admin_host" "$services_browser" "$services_path"
    panel_admin_expect_xpath "//*[@id='nginx-review' and @data-validation='invalid' and @data-health='active']
        and not($services_form)" 'invalid configuration with no reload form'
    panel_services_gateway lemper-panel-admin --fail >"$services_work/invalid.json"
    panel_services_private "$services_work/invalid.json"
    jq -e '.validation == "invalid" and .health == "active" and .revision == ""' "$services_work/invalid.json" >/dev/null
    panel_otp_fresh "$work" admin-initial
    panel_services_post 409 before-invalid
    panel_services_probe old

    panel_services_config pending
    panel_services_form before-edit
    panel_services_config replacement
    nginx -t >/dev/null 2>&1
    panel_otp_fresh "$work" admin-initial
    panel_services_post 409 before-edit
    panel_services_probe old
    [[ $(systemctl show -p ExecReload --value nginx.service) == "$reload_before" ]]
}

panel_services_reload() {
    local reload_before reload_after
    panel_services_form apply
    [[ $(<"$services_work/apply/revision") != "$(<"$services_work/before-edit/revision")" ]]
    reload_before=$(systemctl show -p ExecReload --value nginx.service)
    panel_otp_fresh "$work" admin-initial
    panel_services_post 200 apply
    panel_admin_expect_xpath "//*[@id='nginx-result' and @data-state='reloaded' and @data-health='active']" 'reload outcome'
    panel_services_probe replacement
    reload_after=$(systemctl show -p ExecReload --value nginx.service)
    [[ "$reload_after" != "$reload_before" ]]
    # A fresh TOTP admits an actual replay of the operation at the gateway.
    panel_otp_fresh "$work" admin-initial
    panel_services_post 200 apply
    panel_admin_expect_xpath "//*[@id='nginx-result' and @data-state='reloaded' and @data-health='active']" 'replay outcome'
    [[ $(systemctl show -p ExecReload --value nginx.service) == "$reload_after" ]]
    panel_services_probe replacement
}

panel_services_withdraw() {
    local reload_before
    panel_services_config withdrawn
    panel_services_form unmanaged
    reload_before=$(systemctl show -p ExecReload --value nginx.service)
    mv -T -- "$services_marker" "$services_work/marker"
    panel_services_request 403 "$admin_host" "$services_browser" "$services_path"
    panel_otp_fresh "$work" admin-initial
    panel_services_post 403 unmanaged
    mv -T -- "$services_work/marker" "$services_marker"
    panel_services_form revoked
    panel_otp_fresh "$work" admin-initial
    # Pause periodic stack reconciliation during the intentional unpublished-grant check
    # so the timer does not withdraw the dashboard before the gateway rechecks enrollment.
    systemctl stop lemper-panel-reconcile.timer lemper-panel-reconcile.service
    panel_services_grant health
    # No republication: the gateway must recheck current enrollment on submit.
    panel_services_post 403 revoked
    "$panel_publisher"
    systemctl start lemper-panel-reconcile.timer
    panel_admin_expect_snapshot
    panel_services_request 403 "$admin_host" "$services_browser" "$services_path"
    panel_otp_fresh "$work" admin-initial
    panel_services_post 403 revoked
    panel_admin_expect_status 200 "$admin_host" "$services_browser" /stack
    panel_admin_expect_xpath "not(//nav//a[@href='$services_path/'])" 'withdrawn service control'
    panel_admin_expect_status 200 "$admin_host" "$services_browser" "$services_path/"
    panel_admin_expect_xpath "not(//main//a[@href='$services_path'])" 'withdrawn nginx console reload link'
    [[ $(systemctl show -p ExecReload --value nginx.service) == "$reload_before" ]]
    panel_services_probe replacement
}

panel_services_acknowledge() {
    local installation dir receipt applied interrupted reload_before
    installation=$(< /var/lib/lemper-panel-installation)
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]]
    dir="$services_state/$installation"
    applied=$(<"$services_work/apply/request_id")
    receipt="$dir/$applied.json"
    [[ $(stat -c '%U:%G:%a' "$services_state") == root:root:700 && $(stat -c '%U:%G:%a' "$dir") == root:root:700 ]]
    [[ -f "$receipt" && ! -L "$receipt" && $(stat -c '%U:%G:%a:%h' "$receipt") == root:root:600:1 ]]
    [[ -z $(find "$services_state" ! -type d ! -path "$receipt" -print -quit) ]]
    panel_services_private "$receipt"
    jq -e --arg subject "$admin_subject" --arg stack "$admin_stack" --arg login "$admin_fixture_user" \
        --argjson uid "$(id -u "$admin_fixture_user")" --rawfile generation "$services_work/apply/generation" \
        --arg request_id "$applied" --rawfile revision "$services_work/apply/revision" '
        . == {$subject,$stack,$login,$uid,generation:($generation|tonumber),$request_id,$revision,outcome:"reloaded"}
    ' "$receipt" >/dev/null

    # Model a power loss after the adapter durably recorded a separate,
    # unconfirmed admission. Keep the real successful receipt as a wrong-ID control.
    interrupted=$(openssl rand -hex 32)
    [[ ! -e "$dir/$interrupted.json" && ! -e "$dir/pending" ]]
    jq --arg id "$interrupted" '.request_id = $id | .outcome = "unconfirmed"' "$receipt" >"$dir/$interrupted.json"
    printf '%s\n' "$interrupted" >"$dir/pending"
    sha256sum -- "$receipt" "$dir/$interrupted.json" >"$services_work/audit.sha256"
    reload_before=$(systemctl show -p ExecReload --value nginx.service)
    if lemperctl panel acknowledge-nginx "$applied" >"$services_work/wrong-id-cli" 2>&1; then return 1; fi
    [[ $(<"$dir/pending") == "$interrupted" ]]
    lemperctl panel acknowledge-nginx "$interrupted"
    [[ ! -e "$dir/pending" && ! -L "$dir/pending" ]]
    sha256sum --strict --check --status "$services_work/audit.sha256"
    [[ $(systemctl show -p ExecReload --value nginx.service) == "$reload_before" ]]
    panel_services_probe cli
}

panel_services_recover() {
    local unit
    local sockets=(lemper-panel@admin.socket lemper-panel@tenant.socket lemper-panel-services.socket)
    local units=("${sockets[@]}" lemper-panel@admin.service lemper-panel@tenant.service lemper-panel-services.service)
    systemctl stop "${units[@]}"
    for unit in "${units[@]}"; do [[ $(systemctl show -p ActiveState --value "$unit") == inactive ]]; done
    [[ ! -S "$services_socket" && ! -S "$admin_socket" && ! -S "$tenant_socket" ]]
    wait_https "$admin_host" "$services_path" '0:502'

    printf 'services_uat_invalid_directive;\n' >"$services_include"
    if nginx -t >/dev/null 2>&1; then return 1; fi
    if lemperctl stack reload nginx >"$services_work/invalid-cli" 2>&1; then return 1; fi
    panel_services_probe replacement
    panel_services_config cli
    nginx -t >/dev/null 2>&1
    lemperctl stack reload nginx
    panel_services_probe cli
    panel_services_acknowledge
    for unit in "${units[@]}"; do [[ $(systemctl show -p ActiveState --value "$unit") == inactive ]]; done
    rm -- "$services_vhosts" "$services_include"
    nginx -t >/dev/null 2>&1
    lemperctl stack reload nginx
    rm -- "$services_marker"
    site_survives
    systemctl start "${sockets[@]}"
    wait_https "$admin_host" /healthz '0:200'
    wait_https "$tenant_host" /healthz '0:200'
    # Step-up cases span several real 30-second windows. Restore a fresh named
    # admin login for the later TLS UAT, which has its own ten-minute MFA limit.
    panel_onboarding_admin_login admin-session

    journalctl --no-pager -b -u 'lemper-panel-services.*' -u 'lemper-panel@*' >"$services_work/journal"
    panel_services_private "$services_work/journal"
}

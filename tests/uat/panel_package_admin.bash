#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The package entry point, account and file helpers supply the fixtures.

admin_stack=uat-localhost
admin_stack_generation=3
unenrolled_login=paneluatsolo
unenrolled_site_host=unenrolled.panel-uat.test
unenrolled_site_root=/var/www/panel-uat-unenrolled
admin_dashboard="$panel_publication/admin/$admin_subject.dashboard.json"

panel_admin_expect_status() {
    local expected="$1" host="$2" browser="$3" path="$4"
    shift 4
    panel_account_request "$host" "$browser" "$path" "$@"
    if [[ "$account_status" != "$expected" ]]; then
        printf 'Expected HTTP %s for %s%s, received %s.\n' "$expected" "$host" "$path" "$account_status" >&2
        return 1
    fi
}

panel_admin_expect_snapshot() {
    jq -e --arg subject "$admin_subject" --arg stack "$admin_stack" \
        --argjson generation "$admin_stack_generation" '
        . == {version:1, subject:$subject, role:"operator", quota:"inapplicable",
              grants:[{id:$stack, kind:"stack", name:"localhost", generation:$generation, actions:["health.read"]}]}
    ' "$panel_publication/admin/$admin_subject.json" >/dev/null
    [[ -f "$admin_dashboard" && ! -L "$admin_dashboard" &&
        $(stat -c '%u:%g:%a:%h' -- "$admin_dashboard") == "0:$(id -g lemper-panel-admin):640:1" ]]
    jq -e --arg subject "$admin_subject" --arg stack "$admin_stack" \
        --argjson generation "$admin_stack_generation" '
        keys == ["accounts","catalog","components","generation","observed_at","sites","stack","subject","version"]
        and .version == 1 and .subject == $subject and .stack == $stack and .generation == $generation
        and (.observed_at | test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z"))
        and (.components | type == "array" and all(.[]; keys == ["name","state"]
            and (.name | test("\\A[a-z][a-z0-9_.@-]{0,63}\\z"))
            and (.state | IN("active","stopped","failed","absent","unknown","installed"))))
        and (.catalog | type == "array" and length > 0 and all(.[]; keys == ["installation","name","ownership","units"]
            and (.name | test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
            and (.installation | IN("installed","absent","unknown"))
            and (.ownership | IN("managed","unmarked"))
            and (.units | type == "array")))
        and (.accounts | type == "array" and all(.[]; keys == ["login","state"]
            and (.login | test("\\A[a-z_][a-z0-9_-]{0,31}\\z"))
            and (.state | IN("verified","unenrolled","unverified"))))
        and (.sites | type == "array" and all(.[]; keys == ["domain","owner","state"]
            and (.domain | test("\\A[a-z0-9.-]+\\z"))
            and (.owner | test("\\A([a-z_][a-z0-9_-]{0,31})?\\z"))
            and (.state | IN("verified","unenrolled","unverified"))
            and (.state != "unverified" or .owner == "")))
    ' "$admin_dashboard" >/dev/null
}

panel_admin_expect_xpath() {
    local query="$1" description="$2"
    if [[ $(xmllint --nonet --html --xpath "boolean($query)" "$work/account.html" 2>/dev/null) != true ]]; then
        printf 'Missing dashboard content for %s.\n' "$description" >&2
        return 1
    fi
}

panel_admin_expect_row() {
    local name="$1" state="$2" row
    row="//main//tbody/tr[th[@scope='row' and normalize-space(.)='$name'] and td[last()][normalize-space(.)='$state']]"
    if [[ $# == 3 ]]; then
        row="${row}[td[1][normalize-space(.)='$3']]"
    fi
    panel_admin_expect_xpath "$row" "$name ($state)"
}

panel_admin_expect_service() {
    local name="$1" state="$2" instance
    instance="//table[contains(@class,'stack-catalog-table')]//td/div"
    panel_admin_expect_xpath "${instance}[bdi[normalize-space(.)='$name'] and span[normalize-space(.)='$state']]" \
        "$name ($state)"
}

panel_admin_expect_observed_at() {
    local observed="$1"
    panel_admin_expect_xpath "//main//time[@datetime='$observed' and normalize-space(.)!='']" 'publication time'
}

panel_admin_enrollment() {
    local bindings="$panel_inputs/current-bindings.json" observed
    panel_admin_expect_status 403 "$admin_host" admin-session /stack
    [[ ! -e "$admin_dashboard" && ! -L "$admin_dashboard" ]]
    jq -e '.grants == []' "$panel_publication/admin/$admin_subject.json" >/dev/null

    # Attest the current resource independently from enrollment and use the same MFA session.
    jq --arg stack "$admin_stack" --arg admin "$admin_subject" '
        .resources += [{id:$stack, kind:"stack", key:"localhost", owner:$admin}]
    ' "$bindings" >"$bindings.next"
    mv -T -- "$bindings.next" "$bindings"
    "$panel_publisher"
    panel_admin_expect_snapshot
    jq -e '.accounts == []' "$admin_dashboard" >/dev/null
    observed=$(jq -er '.observed_at' "$admin_dashboard")
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_admin_expect_observed_at "$observed"
    panel_admin_expect_xpath '//section[@aria-labelledby="accounts"]/p[normalize-space(.)="No managed accounts were reported."]' \
        'empty accounts'
}

panel_admin_observation_fixtures() {
    local login
    useradd --create-home --shell /bin/bash "$unenrolled_login"
    install -d -o root -g root -m 0700 /etc/lemper/accounts
    for login in "$fixture_user" "$second_fixture_user" "$unenrolled_login"; do
        {
            printf 'USERNAME=%s\nPASSWORD=' "$login"
            openssl rand -hex 24
        } >"/etc/lemper/accounts/$login.conf"
    done
    install -d -o "$fixture_user" -m 0755 "$unenrolled_site_root"
    panel_file_site_record "$unenrolled_site_host" "$fixture_user" "$unenrolled_site_root" ''
    panel_file_vhost "$unenrolled_site_host" "$fixture_user" "$unenrolled_site_root" 8.4
    ln -s "/etc/nginx/sites-available/$unenrolled_site_host.conf" "/etc/nginx/sites-enabled/$unenrolled_site_host.conf"
}

panel_admin_legacy_fixtures() {
    local templates=/opt/lemper/current/etc/nginx cert="/etc/letsencrypt/live/$site_host" password verifier
    install -d -m 0755 /etc/nginx/includes /etc/nginx/ssl /usr/share/nginx/html/lcp
    install -m 0644 "$templates"/includes/{compression_gzip,fastcgi,php_handler,php_handlers}.conf \
        "$templates"/includes/{rules_restriction,rules_security,security_headers,ssl}.conf \
        /etc/nginx/includes/
    openssl genpkey -genparam -algorithm DH -pkeyopt group:ffdhe2048 -out /etc/nginx/ssl/dhparam-2048.pem

    # Mount only the shipped HTTPS administration server. The distro Nginx
    # versions used by this UAT predate the standalone http2 directive.
    awk '
        /^## LEMPer Web-based Administration$/ { admin=1; next }
        /^## HTTP to HTTPS redirection\.$/ { admin=0 }
        admin
    ' "$templates/sites-available/default-ssl" | sed \
        -e '/^[[:space:]]*http2 on;$/d' -e '/listen \[::\]:8083 ssl;/d' \
        -e 's/listen 8083 ssl;/listen 127.0.0.1:8083 ssl;/' -e 's/lp_cache buffer=/combined buffer=/' \
        -e "s/localhost.localdomain/$site_host/" -e "s|HOSTNAME_CERT_PATH|$cert|g" \
        >/etc/nginx/conf.d/lemper-legacy-uat.conf

    password=$(openssl rand -hex 24)
    verifier=$(printf '%s\n' "$password" | openssl passwd -6 -stdin)
    printf 'machine %s login legacy-fixture password %s\n' "$site_host" "$password" >"$work/legacy.netrc"
    printf 'legacy-fixture:%s\n' "$verifier" >"$work/legacy-verifier"
    install -o root -g www-data -m 0640 "$work/legacy-verifier" /etc/nginx/lemper-admin.htpasswd
    printf 'Legacy administration fixture\n' >"$work/legacy-page"
    install -m 0644 "$work/legacy-page" /usr/share/nginx/html/lcp/index.html
}

panel_admin_health() {
    local before stopped active publish_status=0
    panel_admin_observation_fixtures
    panel_admin_legacy_fixtures
    nginx -t

    systemctl stop nginx
    if [[ $(systemctl show -p ActiveState --value nginx) != inactive ]]; then
        publish_status=1
    else
        "$panel_publisher" || publish_status=$?
    fi
    systemctl start nginx
    [[ "$publish_status" == 0 ]]
    systemctl is-active --quiet nginx
    panel_admin_expect_snapshot
    jq -e 'any(.components[]; .name == "nginx" and .state == "stopped")' "$admin_dashboard" >/dev/null
    stopped=$(jq -er '.observed_at' "$admin_dashboard")
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    # /stack probes live systemd unit states while displaying the published inventory timestamp.
    panel_admin_expect_service nginx Active
    panel_admin_expect_observed_at "$stopped"

    # A restart does not refresh the snapshot. Give the next publication a distinct UTC second.
    sleep 1
    before=$(date -u +%FT%TZ)
    "$panel_publisher"
    panel_admin_expect_snapshot
    active=$(jq -er '.observed_at' "$admin_dashboard")
    [[ "$active" > "$stopped" && ! "$active" < "$before" && ! "$active" > "$(date -u +%FT%TZ)" ]]
    jq -e --arg first "$fixture_user" --arg second "$second_fixture_user" --arg solo "$unenrolled_login" \
        --arg first_site "$first_site_host" --arg second_site "$second_site_host" \
        --arg solo_site "$unenrolled_site_host" --arg gap_site "$site_host" '
        (.components | INDEX(.name)) as $components | (.accounts | INDEX(.login)) as $accounts
        | (.sites | INDEX(.domain)) as $sites
        | $components.nginx.state == "active"
        and (["knot","postfix","dovecot"] | all(.[]; $components[.].state == "absent"))
        and $accounts[$first].state == "verified" and $accounts[$second].state == "verified"
        and $accounts[$solo].state == "unenrolled"
        and $sites[$first_site] == {domain:$first_site, owner:$first, state:"verified"}
        and $sites[$second_site] == {domain:$second_site, owner:$second, state:"verified"}
        and $sites[$solo_site] == {domain:$solo_site, owner:$first, state:"unenrolled"}
        and $sites[$gap_site] == {domain:$gap_site, owner:"", state:"unverified"}
    ' "$admin_dashboard" >/dev/null

    panel_account_home "$admin_host" admin-session "$admin_subject"
    panel_admin_expect_xpath '//main//a[@href="/stack" and normalize-space(.)!=""]' 'account navigation'
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_admin_expect_observed_at "$active"
    panel_admin_expect_service nginx Active
    panel_admin_expect_xpath "//table[contains(@class,'stack-catalog-table')]//tr[th[normalize-space(.)='bun']]" \
        'registered optional component'
    local component
    for component in knot postfix dovecot; do panel_admin_expect_service "$component" Absent; done
    panel_admin_expect_row "$fixture_user" Verified
    panel_admin_expect_row "$second_fixture_user" Verified
    panel_admin_expect_row "$unenrolled_login" 'No panel enrollment'
    panel_admin_expect_row "$first_site_host" Verified "$fixture_user"
    panel_admin_expect_row "$second_site_host" Verified "$second_fixture_user"
    panel_admin_expect_row "$unenrolled_site_host" 'No panel enrollment' "$fixture_user"
    panel_admin_expect_row "$site_host" Unverified Unavailable
    if grep -Fq -e "$site_root" -e "$first_site_root" -e "$second_site_root" -e "$unenrolled_site_root" \
        -e "/home/$fixture_user" -e "$exports" -e /etc/lemper/accounts -- "$work/account.html"; then
        printf 'The stack dashboard exposed a private host path.\n' >&2
        return 1
    fi
    sed -n 's/^PASSWORD=//p' /etc/lemper/accounts/"$fixture_user".conf \
        /etc/lemper/accounts/"$second_fixture_user".conf /etc/lemper/accounts/"$unenrolled_login".conf \
        >"$work/admin-record-passwords"
    if grep -Fqf "$work/admin-record-passwords" -- "$work/account.html"; then
        printf 'The stack dashboard exposed fixture account credentials.\n' >&2
        return 1
    fi
    panel_admin_expect_status 200 "$admin_host" admin-session /stack --head
}

panel_admin_companion_recovery() {
    local candidate="$work/stale-admin-dashboard.json"
    jq '.generation += 1' "$admin_dashboard" >"$candidate"
    install -o root -g lemper-panel-admin -m 0640 "$candidate" "$admin_dashboard.next"
    mv -T -- "$admin_dashboard.next" "$admin_dashboard"
    panel_admin_expect_status 503 "$admin_host" admin-session /stack
    panel_admin_expect_xpath '//main//*[@role="alert"] and not(//main//table or //main//time)' 'stale dashboard response'

    "$panel_publisher"
    panel_admin_expect_snapshot
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_admin_expect_service nginx Active
}

panel_admin_isolation() {
    local browser host path
    local legacy_target="$site_host:443:127.0.0.1:8083"
    panel_account_transplant_cookies tenant tenant "$site_host"
    for path in /lcp/ /lcp/index.html; do
        panel_admin_expect_status 401 "$site_host" tenant-on-tenant "$path" --connect-to "$legacy_target"
        [[ $(panel_file_header www-authenticate) == 'Basic realm="LEMPer administration"' ]]
        if grep -Fqf "$work/legacy-page" "$work/account.html"; then return 1; fi
    done
    panel_admin_expect_status 200 "$site_host" legacy-admin /lcp/ --connect-to "$legacy_target" --netrc-file "$work/legacy.netrc"
    cmp -s -- "$work/legacy-page" "$work/account.html"

    panel_admin_expect_status 400 "$admin_host" admin-session '/stack?host=localhost'
    panel_admin_expect_status 405 "$admin_host" admin-session /stack --data ''
    [[ $(panel_file_header allow) == 'GET, HEAD' ]]
    panel_admin_expect_status 303 "$admin_host" anonymous-stack /stack
    [[ $(panel_file_header location) == /login ]]
    panel_admin_expect_status 404 "$tenant_host" tenant-session /stack
    panel_account_transplant_cookies admin tenant "$tenant_host"
    panel_admin_expect_status 404 "$tenant_host" admin-on-tenant /stack
    panel_account_transplant_cookies tenant admin "$admin_host"
    panel_admin_expect_status 303 "$admin_host" tenant-on-admin /stack
    [[ $(panel_file_header location) == /login ]]
    for browser in admin-session tenant-session; do
        case "$browser" in
            admin-session) host="$admin_host" ;;
            tenant-session) host="$tenant_host" ;;
        esac
        for path in /lcp /lcp/ /lcp/index.php; do
            panel_admin_expect_status 404 "$host" "$browser" "$path"
        done
    done
    runuser -u lemper-panel-admin -- test -r "$admin_dashboard"
    if runuser -u "$fixture_user" -- test -r "$admin_dashboard" ||
        runuser -u lemper-panel-tenant -- test -r "$admin_dashboard"; then
        printf 'The tenant can read the operator companion.\n' >&2
        return 1
    fi
}

panel_admin_revoke() {
    local enrollment="$panel_inputs/enrollments.json"
    jq --arg stack "$admin_stack" --argjson generation "$((admin_stack_generation + 1))" '
        .resources[] |= if .id == $stack
            then .actions -= ["health.read"] | .generation = $generation else . end
    ' "$enrollment" >"$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    "$panel_publisher"
    [[ ! -e "$admin_dashboard" && ! -L "$admin_dashboard" ]]
    jq -e --arg subject "$admin_subject" '
        . == {version:1, subject:$subject, role:"operator", quota:"inapplicable", grants:[]}
    ' "$panel_publication/admin/$admin_subject.json" >/dev/null
    panel_admin_expect_status 403 "$admin_host" admin-session /stack
    panel_admin_expect_xpath 'not(//main//table or //main//time)' 'revoked dashboard response'
    panel_admin_expect_status 403 "$admin_host" admin-session /stack --head
    panel_account_home "$admin_host" admin-session "$admin_subject"
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_admin_expect_status 200 "$tenant_host" tenant-session /sites
    grep -qF -- "$guarded_site_host" "$work/account.html"
}

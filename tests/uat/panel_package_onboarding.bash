#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The signed package entry point supplies installation and browser fixtures.
# shellcheck source=tests/uat/mail_helpers.bash
. /source/tests/uat/mail_helpers.bash

accounts_gateway_socket=/run/lemper-panel-accounts/admin.sock
panel_onboarding_state=/var/lib/lemper-panel-accounts
panel_onboarding_managers="$panel_inputs/account-managers.json"
panel_onboarding_subject=uat-new-customer
panel_onboarding_login=paneluatnew
panel_onboarding_domain=onboard.panel-uat.test
panel_onboarding_public="/home/$panel_onboarding_login/webapps/$panel_onboarding_domain/public"
panel_onboarding_pending=uat-pending-customer
panel_onboarding_mailhost=mail.panel-uat.test
panel_onboarding_mailbox="customer@$panel_onboarding_domain"
panel_onboarding_maildir="/var/vmail/$panel_onboarding_domain/customer/Maildir"
panel_onboarding_fields=(csrf request_id operation subject login domain plan revision)
panel_onboarding_existing_homes=("$fixture_user" "$second_fixture_user" "$unenrolled_login")

panel_onboarding_request() {
    local expected="$1" host="$2" browser="$3" path="$4" status
    shift 4
    status=$(panel_browser_request "$host" "$browser" "$path" "$work/onboarding" --max-time 90 "$@")
    if [[ "$status" != "$expected" ]]; then
        printf 'Unexpected HTTP %s for %s%s (expected %s).\n' "$status" "$host" "$path" "$expected" >&2
        return 1
    fi
}

panel_onboarding_html() {
    xmllint --nonet --html --xpath "$1" "$work/onboarding.html" 2>/dev/null
}

panel_onboarding_private_response() {
    grep -iqE '^cache-control:[[:space:]]*no-store[[:space:]]*$' "$work/onboarding.headers"
}

panel_onboarding_boundaries() {
    [[ -S "$accounts_gateway_socket" ]]
    [[ $(stat -c '%U:%G:%a' -- "$accounts_gateway_socket") == root:lemper-panel-admin:660 ]]
    systemctl is-enabled --quiet lemper-panel-accounts.socket
    systemctl is-active --quiet lemper-panel-accounts.socket
    runuser -u lemper-panel-admin -- test -w "$accounts_gateway_socket"
    if runuser -u lemper-panel-tenant -- test -w "$accounts_gateway_socket" ||
        runuser -u "$fixture_user" -- test -w "$accounts_gateway_socket"; then
        printf 'The accounts socket is writable outside the admin service account.\n' >&2
        return 1
    fi
    [[ ! -e "$panel_onboarding_managers" ]]
    panel_onboarding_request 403 "$admin_host" admin-session /accounts
    panel_onboarding_private_response
    [[ $(panel_onboarding_html 'boolean(//form[@action="/accounts/apply"])') == false ]]
    panel_onboarding_request 303 "$admin_host" onboarding-anonymous /accounts
    panel_onboarding_request 404 "$tenant_host" tenant-session /accounts
    panel_onboarding_request 404 "$tenant_host" tenant-session /accounts/apply --data ''
    panel_account_transplant_cookies tenant admin "$admin_host"
    panel_onboarding_request 303 "$admin_host" tenant-on-admin /accounts
}

panel_onboarding_quota_fixture() {
    local login
    # The earlier write checks have released this dedicated loop device. Use a
    # new filesystem and retain the existing users' exact home inodes and files.
    if findmnt -rn --source "$panel_write_quota_device" >/dev/null || mountpoint -q "$panel_write_workspace"; then
        printf 'The earlier write quota fixture is still mounted.\n' >&2
        return 1
    fi
    # Keep the bind outside $work, which the EXIT trap recursively removes.
    panel_onboarding_original_home=$(mktemp -d /run/lemper-panel-uat-home.XXXXXXXX)
    mount --bind /home "$panel_onboarding_original_home"
    mkfs.ext4 -q -F -O quota -- "$panel_write_quota_device"
    mount -t ext4 -o usrquota -- "$panel_write_quota_device" /home
    for login in "${panel_onboarding_existing_homes[@]}"; do
        install -d -m 0755 "/home/$login"
        mount --bind "$panel_onboarding_original_home/$login" "/home/$login"
        [[ "$panel_onboarding_original_home/$login" -ef "/home/$login" ]]
    done
    lemperctl hosting check
    # The gateway was activated before this test mounted a new /home. Start its
    # next request in a fresh systemd mount namespace, as on a mounted host.
    systemctl stop lemper-panel-accounts.service
    lemperctl hosting plan put uat-starter --disk-soft=0 --disk-hard=1M --files-soft=0 --files-hard=128 --max-sites=1
    lemperctl hosting plan put uat-larger --disk-soft=0 --disk-hard=16M --files-soft=0 --files-hard=512 --max-sites=1
    site_survives
    cmp -- "$work/second-payload" "$second_site_root/second.txt"
}

panel_onboarding_read_form() {
    local label="$1" selector="$2" field value values="$work/onboarding-$1"
    install -d -m 0700 "$values"
    [[ $(panel_onboarding_html "count($selector)") == 1 ]]
    for field in "${panel_onboarding_fields[@]}"; do
        value=$(panel_onboarding_html "string($selector//input[@name='$field']/@value)")
        printf '%s' "$value" >"$values/$field"
    done
    [[ -s "$values/csrf" && $(<"$values/request_id") =~ ^[0-9a-f]{32}$ ]]
}

panel_onboarding_form() {
    local label="$1" operation="$2" subject="$3" browser="${4:-admin-session}"
    local selector="//form[@action='/accounts/apply' and @data-account-operation='$operation']"
    if [[ "$operation" != onboard ]]; then selector+="[@data-account-subject='$subject']"; fi
    panel_onboarding_request 200 "$admin_host" "$browser" /accounts
    panel_onboarding_private_response
    panel_onboarding_read_form "$label" "$selector"
    [[ $(<"$work/onboarding-$label/operation") == "$operation" ]]
    if [[ "$operation" != onboard ]]; then
        [[ $(<"$work/onboarding-$label/subject") == "$subject" && -s "$work/onboarding-$label/revision" ]]
    fi
    if [[ "$operation" == offboard ]]; then
        local confirm="$selector//input[@name='operation'][@type='checkbox'][@required][not(@checked)]"
        [[ $(panel_onboarding_html "boolean($confirm)") == true ]]
    fi
}

panel_onboarding_enter() {
    local label="$1" subject="$2" login="$3" domain="$4" plan="$5" values="$work/onboarding-$1"
    printf '%s' "$subject" >"$values/subject"
    printf '%s' "$login" >"$values/login"
    printf '%s' "$domain" >"$values/domain"
    printf '%s' "$plan" >"$values/plan"
}

panel_onboarding_apply() {
    local expected="$1" label="$2" browser="${3:-admin-session}" origin="${4:-$admin_host}" field
    local data=() values="$work/onboarding-$2"
    for field in "${panel_onboarding_fields[@]}"; do
        if [[ -s "$values/$field" ]]; then
            data+=(--data-urlencode "$field@$values/$field")
        else
            # Browsers submit blank inputs as name=. curl drops the name for an empty @file.
            [[ -f "$values/$field" ]] || return 1
            data+=(--data "$field=")
        fi
    done
    panel_onboarding_request "$expected" "$admin_host" "$browser" /accounts/apply \
        --header "Origin: https://$origin" "${data[@]}" || return 1
    panel_onboarding_private_response
}

panel_onboarding_plan_review() {
    local label="$1" plan="$2" descriptor field values="$work/onboarding-$1"
    local selector="//form[@action='/plans/review' and @data-account-subject='$panel_onboarding_subject']"
    local apply="//form[@action='/plans/apply'][.//input[@name='action' and @value='assign']]"
    panel_onboarding_request 200 "$admin_host" admin-session /accounts || return 1
    descriptor=$(panel_onboarding_html "string($selector//input[@name='csrf']/@value)") || return 1
    [[ -n "$descriptor" ]] || return 1
    panel_onboarding_request 200 "$admin_host" admin-session /plans/review --header "Origin: https://$admin_host" \
        --data-urlencode "csrf=$descriptor" --data-urlencode "subject=$panel_onboarding_subject" --data-urlencode "plan=$plan" ||
        return 1
    panel_onboarding_private_response || return 1
    if [[ "$label" == downgrade ]]; then
        [[ $(panel_onboarding_html "count($apply)") == 0 ]] || return 1
        panel_onboarding_html 'string(//p[contains(., "Current usage exceeds")])' | grep -Fq 'proposed hard limits'
        return "$?"
    fi
    [[ $(panel_onboarding_html "count($apply)") == 1 ]] || return 1
    install -d -m 0700 "$values" || return 1
    for field in csrf action name subject revision request_id disk_soft disk_hard inode_soft inode_hard \
        max_sites max_apps max_databases max_db_users max_mailboxes max_aliases; do
        panel_onboarding_html "string($apply//input[@name='$field']/@value)" | tr -d '\n' >"$values/$field" || return 1
    done
    [[ -s "$values/csrf" && $(<"$values/request_id") =~ ^[0-9a-f]{32}$ ]]
}

panel_onboarding_assign_reviewed() {
    local expected="$1" label="$2" values="$work/onboarding-$2" field data=()
    for field in csrf action name subject revision request_id disk_soft disk_hard inode_soft inode_hard \
        max_sites max_apps max_databases max_db_users max_mailboxes max_aliases; do
        [[ -s "$values/$field" ]] || return 1
        data+=(--data-urlencode "$field@$values/$field")
    done
    panel_onboarding_request "$expected" "$admin_host" admin-session /plans/apply \
        --header "Origin: https://$admin_host" "${data[@]}" && panel_onboarding_private_response
}

panel_onboarding_result() {
    [[ $(panel_onboarding_html 'string(//*[@id="account-result"]/@data-state)') == "$1" ]]
    if [[ -n ${2:-} ]]; then
        [[ $(panel_onboarding_html 'string(//*[@id="account-result"]/@data-stage)') == "$2" ]]
    fi
}

panel_onboarding_no_invitation() {
    [[ $(panel_onboarding_html 'boolean(//*[@id="account-invitation"])') == false ]]
}

panel_onboarding_invitation() {
    local label="$1" token="$work/$1.token"
    panel_onboarding_html 'normalize-space(//code[@id="account-invitation"])' | tr -d '\n' >"$token"
    [[ $(wc -c <"$token") == 43 && $(<"$token") =~ ^[A-Za-z0-9_-]{43}$ ]]
    openssl rand -hex 24 | tr -d '\n' >"$work/$label.password"
}

panel_onboarding_admin_login() {
    local browser="$1"
    if [[ "$browser" == admin-session ]]; then
        panel_account_post accept "$admin_host" "$browser" /logout
    fi
    panel_otp_fresh "$work" admin-initial
    panel_account_login accept "$admin_host" "$browser" "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
}

panel_onboarding_authorization() {
    local grant_copy="$work/onboarding-managers.json"
    jq -cn --arg operator "$admin_subject" '{version:1,operators:[$operator]}' >"$grant_copy"
    install -o root -g root -m 0600 "$grant_copy" "$panel_onboarding_managers"
    panel_onboarding_admin_login onboarding-stale
    panel_onboarding_form aged onboard '' onboarding-stale
    panel_onboarding_enter aged "$panel_onboarding_subject" "$panel_onboarding_login" \
        "$panel_onboarding_domain" uat-starter
    # Age the new disposable session without changing the host clock or expiring it.
    runuser -u lemper-panel-admin -- sqlite3 -cmd '.timeout 5000' /var/lib/lemper-panel-admin/access.db \
        "UPDATE sessions SET expires = expires - 601 WHERE subject = '$admin_subject'
            AND expires = (SELECT max(expires) FROM sessions WHERE subject = '$admin_subject');"
    panel_account_home "$admin_host" onboarding-stale "$admin_subject"
    panel_onboarding_apply 403 aged onboarding-stale
    panel_onboarding_no_invitation
    panel_onboarding_admin_login admin-session
    panel_onboarding_form guarded onboard ''
    panel_onboarding_enter guarded "$panel_onboarding_subject" "$panel_onboarding_login" \
        "$panel_onboarding_domain" uat-starter
    panel_onboarding_apply 403 guarded admin-session "$tenant_host"
    cp -a -- "$work/onboarding-guarded" "$work/onboarding-bad-csrf"
    printf '%043d' 0 >"$work/onboarding-bad-csrf/csrf"
    panel_onboarding_apply 403 bad-csrf
    rm -- "$panel_onboarding_managers"
    panel_onboarding_apply 403 guarded
    install -o root -g root -m 0600 "$grant_copy" "$panel_onboarding_managers"
    panel_onboarding_request 403 "$admin_host" admin-session /stack
    panel_onboarding_request 200 "$admin_host" admin-session /
    [[ $(panel_onboarding_html 'boolean(//main//a[@href="/accounts"])') == true ]]
    panel_onboarding_form create onboard ''
    [[ $(panel_onboarding_html 'boolean(//select[@name="plan"]/option[@value="uat-starter"] and
        //select[@name="plan"]/option[@value="uat-larger"])') == true ]]
    [[ $(stat -c '%U:%G:%a' -- "$panel_onboarding_state") == root:root:700 ]]
    if getent passwd "$panel_onboarding_login" >/dev/null || [[ -e "$panel_onboarding_public" ]]; then
        printf 'A denied account request changed the host.\n' >&2
        return 1
    fi
    panel_onboarding_enter create "$panel_onboarding_subject" "$panel_onboarding_login" \
        "$panel_onboarding_domain" uat-starter
}

panel_onboarding_quota() {
    local uid="$1" disk="$2" files="$3"
    LC_ALL=C repquota -uvnp -O csv /home | awk -F, -v uid="#$uid" -v disk="$disk" -v files="$files" '
        $1 == uid && $6 == disk && $10 == files { matched++ }
        END { exit matched != 1 }
    '
}

panel_onboarding_website() {
    local expected="$1" attempt status=''
    for attempt in {1..30}; do
        status=$(curl "${curl_args[@]}" --resolve "$panel_onboarding_domain:80:127.0.0.1" \
            --output "$work/onboarding-site-response" --write-out '%{http_code}' \
            "http://$panel_onboarding_domain/uat-hosted.txt") || status=000
        if [[ "$status" == "$expected" ]]; then
            if [[ "$expected" != 200 ]]; then return 0; fi
            if cmp -s -- "$work/onboarding-site-content" "$work/onboarding-site-response"; then return 0; fi
        fi
        sleep .25
    done
    printf 'The new Nginx site did not serve the expected response (HTTP %s).\n' "$status" >&2
    return 1
}

panel_onboarding_resume() {
    local broken=/etc/nginx/conf.d/panel-account-uat.conf uid field status=0
    [[ ! -e "$broken" && ! -L "$broken" ]]
    # An unrelated invalid configuration blocks the normal production nginx -t.
    # The running listener remains up so the operator can see the pending result.
    printf 'panel_uat_invalid_directive;\n' >"$broken"
    panel_onboarding_apply 202 create || status=$?
    rm -- "$broken"
    [[ "$status" == 0 ]]
    nginx -t
    panel_onboarding_result pending site
    panel_onboarding_no_invitation
    uid=$(id -u "$panel_onboarding_login")
    (( uid >= 1000 && uid != 65534 ))
    [[ ! -e "$panel_publication/tenant/$panel_onboarding_subject.json" ]]
    panel_onboarding_quota "$uid" 1024 128
    systemctl stop lemper-panel-accounts.service
    panel_onboarding_request 200 "$admin_host" admin-session /accounts
    panel_onboarding_read_form resume '//form[@action="/accounts/apply" and @data-account-retry]'
    for field in "${panel_onboarding_fields[@]:1}"; do
        cmp -s -- "$work/onboarding-create/$field" "$work/onboarding-resume/$field"
    done
    panel_onboarding_apply 200 resume
    panel_onboarding_result complete
    panel_onboarding_invitation onboarding-active
    [[ $(id -u "$panel_onboarding_login") == "$uid" ]]
    [[ $(id -G "$panel_onboarding_login") == "$uid" ]]
    # sudo versions differ in the exit status for a successful negative policy lookup.
    local policy policy_status=0
    policy=$(LC_ALL=C sudo -n -l -U "$panel_onboarding_login" 2>&1) || policy_status=$?
    ((policy_status <= 1))
    [[ "$policy" == "User $panel_onboarding_login is not allowed to run sudo on $(hostname)." ]]
    [[ $(stat -c '%u' -- "$panel_onboarding_public") == "$uid" ]]
    panel_onboarding_quota "$uid" 1024 128
    printf 'new hosting account static UAT content\n' >"$work/onboarding-site-content"
    runuser -u "$panel_onboarding_login" -- tee "$panel_onboarding_public/uat-hosted.txt" \
        <"$work/onboarding-site-content" >/dev/null
    runuser -u "$panel_onboarding_login" -- chmod 0644 -- "$panel_onboarding_public/uat-hosted.txt"
    panel_onboarding_website 200
    panel_onboarding_apply 200 resume
    panel_onboarding_result complete
    panel_onboarding_no_invitation
    panel_onboarding_request 200 "$admin_host" admin-session /accounts
    panel_onboarding_no_invitation
}

panel_onboarding_tenant_and_plan() {
    local uid sessions quota_probe="$panel_onboarding_public/.uat-quota-probe"
    local tenantdb=/var/lib/lemper-panel-tenant/access.db
    uid=$(id -u "$panel_onboarding_login")
    panel_account_redeem accept "$tenant_host" onboarding-active "$panel_onboarding_subject" \
        onboarding-active onboarding-active
    panel_account_login accept "$tenant_host" onboarding-active "$panel_onboarding_subject" onboarding-active
    panel_account_home "$tenant_host" onboarding-active "$panel_onboarding_subject"
    panel_admin_expect_status 200 "$tenant_host" onboarding-active /sites
    grep -qF -- "$panel_onboarding_domain" "$work/account.html"
    panel_admin_expect_xpath '//section[@aria-labelledby="quota"]//dd[contains(., " / 1024 KiB")]' 'tenant disk quota'
    jq -e '.quota.disk_limit_kib == 1024 and .quota.inodes_limit == 128 and (.sites | length == 1)' \
        "$panel_publication/tenant/$panel_onboarding_subject.dashboard.json" >/dev/null
    sessions=$(sqlite3 -readonly "$tenantdb" \
        "SELECT count(*) FROM sessions WHERE subject = '$panel_onboarding_subject';")
    [[ "$sessions" -gt 0 ]]

    if runuser -u "$panel_onboarding_login" -- env LC_ALL=C dd if=/dev/zero of="$quota_probe" \
        bs=1M count=2 status=none 2>"$work/onboarding-quota.stderr"; then
        printf 'The new account exceeded its expected kernel hard limit.\n' >&2
        return 1
    fi
    grep -Fq 'Disk quota exceeded' "$work/onboarding-quota.stderr"
    rm -- "$quota_probe"

    # A provider can advance a site's grant generation independently of its account and plan.
    local enrollment="$panel_inputs/enrollments.json"
    jq --arg owner "$panel_onboarding_subject" '(.resources[] | select(.owner == $owner) | .generation) += 1' \
        "$enrollment" >"$work/onboarding-updated-grants"
    install -m 0600 -- "$work/onboarding-updated-grants" "$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    "$panel_publisher"
    panel_onboarding_plan_review enlarge uat-larger
    [[ $(panel_onboarding_html 'boolean(//dd[contains(., "1 registered, 0 reserved, 1 allowed")])') == true ]]
    if lemperctl site create extra.panel-uat.test --runtime-user="$panel_onboarding_login" >"$work/site-limit" 2>&1; then
        return 1
    fi
    grep -Fq 'Managed site limit reached' "$work/site-limit"
    [[ ! -e /etc/nginx/sites-available/extra.panel-uat.test.conf ]]
    [[ $(lemperctl hosting site-usage "$panel_onboarding_login") == $'REGISTERED RESERVED\n1 0' ]]
    # Save an independent request against the same revision for the stale check.
    panel_onboarding_plan_review stale-plan uat-starter
    panel_onboarding_assign_reviewed 200 enlarge
    panel_onboarding_result complete
    panel_onboarding_quota "$uid" 16384 512
    panel_admin_expect_status 200 "$tenant_host" onboarding-active /sites
    panel_admin_expect_xpath '//section[@aria-labelledby="quota"]//dd[contains(., " / 16384 KiB")]' 'updated tenant disk quota'
    panel_onboarding_assign_reviewed 409 stale-plan
    panel_onboarding_no_invitation
    runuser -u "$panel_onboarding_login" -- dd if=/dev/zero of="$quota_probe" bs=1M count=2 status=none
    panel_onboarding_plan_review downgrade uat-starter
    panel_onboarding_no_invitation
    panel_onboarding_quota "$uid" 16384 512
    [[ $(stat -c '%s' -- "$quota_probe") == 2097152 ]]
}

panel_onboarding_contacts() {
    local path="/accounts/contact/$panel_onboarding_subject" email='contact@customer.example'
    local selector="//form[@action='$path']" csrf revision newer_csrf newer_revision
    panel_onboarding_request 404 "$tenant_host" onboarding-active "$path" || return 1
    panel_onboarding_request 200 "$admin_host" admin-session "$path" || return 1
    panel_onboarding_private_response || return 1
    [[ $(panel_onboarding_html "boolean($selector//input[@name='email' and @value=''])") == true ]] || return 1
    csrf=$(panel_onboarding_html "string($selector//input[@name='csrf']/@value)") || return 1
    revision=$(panel_onboarding_html "string($selector//input[@name='revision']/@value)") || return 1
    local save=(--data-urlencode "csrf=$csrf" --data-urlencode "revision=$revision"
        --data-urlencode 'display_name=Hosting UAT contact' --data-urlencode "email=$email")
    panel_onboarding_request 403 "$admin_host" admin-session "$path" \
        --header "Origin: https://$tenant_host" "${save[@]}" || return 1
    panel_onboarding_request 200 "$admin_host" admin-session "$path" \
        --header "Origin: https://$admin_host" "${save[@]}" || return 1
    panel_onboarding_private_response || return 1
    [[ $(panel_onboarding_html "string($selector//input[@name='email']/@value)") == "$email" ]] || return 1
    newer_csrf=$(panel_onboarding_html "string($selector//input[@name='csrf']/@value)") || return 1
    newer_revision=$(panel_onboarding_html "string($selector//input[@name='revision']/@value)") || return 1
    [[ "$revision" =~ ^[a-f0-9]{32}$ && "$newer_revision" =~ ^[a-f0-9]{32}$ && "$revision" != "$newer_revision" ]] ||
        return 1
    panel_onboarding_request 409 "$admin_host" admin-session "$path" \
        --header "Origin: https://$admin_host" "${save[@]}" || return 1
    panel_onboarding_request 200 "$admin_host" admin-session "$path" --header "Origin: https://$admin_host" \
        --data-urlencode "csrf=$newer_csrf" --data-urlencode "revision=$newer_revision" \
        --data 'display_name=' --data 'email=' || return 1
    [[ $(panel_onboarding_html "boolean($selector//input[@name='email' and @value=''] and
        $selector//input[@name='display_name' and @value=''])") == true ]]
}

panel_onboarding_site_controls() (
    local marker=/etc/lemper/installed/nginx created=false uid path="/accounts/site/$panel_onboarding_subject"
    local selector="//form[@action='$path']" operation state http csrf revision request_id
    trap 'if [[ "$created" == true ]]; then rm -- "$marker"; fi' EXIT
    # Package acceptance uses nginx from APT. Attest the same stock instance
    # as the service controls fixture without replacing its running unit.
    if [[ ! -e "$marker" && ! -L "$marker" ]]; then
        install -m 0600 /dev/null "$marker" || return 1
        created=true
    fi
    uid=$(id -u "$panel_onboarding_login") || return 1
    panel_onboarding_request 404 "$tenant_host" onboarding-active "$path" || return 1
    panel_onboarding_website 200 || return 1
    for operation in pause resume; do
        state=paused http=503
        if [[ "$operation" == resume ]]; then state=live http=200; fi
        panel_onboarding_request 200 "$admin_host" admin-session "$path" || return 1
        [[ $(panel_onboarding_html "string($selector//input[@name='operation']/@value)") == "$operation" ]] || return 1
        csrf=$(panel_onboarding_html "string($selector//input[@name='csrf']/@value)") || return 1
        revision=$(panel_onboarding_html "string($selector//input[@name='revision']/@value)") || return 1
        request_id=$(panel_onboarding_html "string($selector//input[@name='request_id']/@value)") || return 1
        panel_onboarding_request 200 "$admin_host" admin-session "$path" --header "Origin: https://$admin_host" \
            --data-urlencode "csrf=$csrf" --data-urlencode "operation=$operation" \
            --data-urlencode "revision=$revision" --data-urlencode "request_id=$request_id" || return 1
        [[ $(panel_onboarding_html "boolean(//section[@data-site-state='$state'])") == true ]] || return 1
        panel_onboarding_website "$http" || return 1
        if [[ "$operation" == pause ]] && lemperctl site enable "$panel_onboarding_domain" >"$work/site-enable" 2>&1; then
            printf 'CLI site enable accepted a provider-paused site.\n' >&2
            return 1
        fi
        cmp -s -- "$work/onboarding-site-content" "$panel_onboarding_public/uat-hosted.txt" || return 1
        panel_onboarding_quota "$uid" 16384 512 || return 1
        panel_account_home "$tenant_host" onboarding-active "$panel_onboarding_subject" || return 1
        site_survives || return 1
    done
)

panel_onboarding_lifecycle() (
    local marker=/etc/lemper/installed/nginx created=false uid
    local path="/accounts/lifecycle/$panel_onboarding_subject" operation state selector field value generation http
    local -a data
    trap 'if [[ "$created" == true ]]; then rm -- "$marker"; fi' EXIT
    if [[ ! -e "$marker" && ! -L "$marker" ]]; then
        install -m 0600 /dev/null "$marker" || return 1
        created=true
    fi
    uid=$(id -u "$panel_onboarding_login") || return 1
    generation=$(jq -er '.grants[0].generation' "$panel_publication/tenant/$panel_onboarding_subject.json") || return 1
    cp -- "$work/onboarding-active.cookies" "$work/before-suspension.cookies" || return 1
    selector="//form[@action='$path']"
    panel_onboarding_request 404 "$tenant_host" onboarding-active "$path" || return 1
    for operation in suspend reinstate; do
        panel_onboarding_request 200 "$admin_host" admin-session "$path" || return 1
        [[ $(panel_onboarding_html "string($selector//input[@name='operation']/@value)") == "$operation" ]] || return 1
        data=()
        for field in csrf operation revision request_id; do
            value=$(panel_onboarding_html "string($selector//input[@name='$field']/@value)") || return 1
            printf '%s' "$value" >"$work/lifecycle-$field" || return 1
            data+=(--data-urlencode "$field@$work/lifecycle-$field")
        done
        state=suspended http=503
        if [[ "$operation" == reinstate ]]; then state=active http=200; fi
        panel_onboarding_request 200 "$admin_host" admin-session "$path" \
            --header "Origin: https://$admin_host" "${data[@]}" || return 1
        [[ $(panel_onboarding_html "boolean(//section[@data-site-state='$state'])") == true ]] || return 1
        panel_onboarding_website "$http" || return 1
        panel_onboarding_quota "$uid" 16384 512 || return 1
        site_survives || return 1
        cp -- "$work/before-suspension.cookies" "$work/revoked-tenant.cookies" || return 1
        panel_account_home "$tenant_host" revoked-tenant || return 1
        panel_account_login deny "$tenant_host" old-tenant-credentials "$panel_onboarding_subject" onboarding-active || return 1
        if [[ "$operation" == suspend ]]; then
            "$panel_publisher" || return 1
            [[ ! -e "$panel_publication/tenant/$panel_onboarding_subject.json" ]] || return 1
        fi
    done
    jq -e --argjson generation "$generation" 'any(.grants[]; .generation == ($generation + 1))' \
        "$panel_publication/tenant/$panel_onboarding_subject.json" >/dev/null || return 1
    panel_account_issue_credentials tenant "$panel_onboarding_subject" reinstated recover tenant || return 1
    openssl rand -hex 24 | tr -d '\n' > "$work/onboarding-active.password" || return 1
    panel_account_redeem accept "$tenant_host" reinstated "$panel_onboarding_subject" reinstated onboarding-active || return 1
    panel_account_login accept "$tenant_host" onboarding-active "$panel_onboarding_subject" onboarding-active || return 1
    panel_account_home "$tenant_host" onboarding-active "$panel_onboarding_subject"
)

panel_onboarding_retention_change() {
    local path="$1" operation="$2" state="$3" selector="//form[@action='$1']" field value
    local -a data=()
    panel_onboarding_request 200 "$admin_host" admin-session "$path" || return 1
    [[ $(panel_onboarding_html "string($selector//input[@name='operation']/@value)") == "$operation" ]] || return 1
    for field in csrf operation revision request_id; do
        value=$(panel_onboarding_html "string($selector//input[@name='$field']/@value)") || return 1
        printf '%s' "$value" >"$work/retention-$field" || return 1
        data+=(--data-urlencode "$field@$work/retention-$field")
    done
    panel_onboarding_request 200 "$admin_host" admin-session "$path" \
        --header "Origin: https://$admin_host" "${data[@]}" || return 1
    [[ $(panel_onboarding_html "boolean(//section[@data-site-state='$state'])") == true ]]
}

panel_onboarding_retention() (
    local marker=/etc/lemper/installed/nginx created=false uid
    local lifecycle="/accounts/lifecycle/$panel_onboarding_subject" retention="/accounts/retention/$panel_onboarding_subject"
    local bindings="$panel_inputs/current-bindings.json"
    trap 'if [[ "$created" == true ]]; then rm -- "$marker"; fi' EXIT
    if [[ ! -e "$marker" && ! -L "$marker" ]]; then
        install -m 0600 /dev/null "$marker" || return 1
        created=true
    fi
    uid=$(id -u "$panel_onboarding_login") || return 1
    panel_onboarding_request 404 "$tenant_host" onboarding-active "$retention" || return 1
    panel_onboarding_retention_change "$lifecycle" suspend suspended || return 1
    panel_onboarding_retention_change "$retention" terminate retained || return 1
    [[ $(panel_onboarding_html 'boolean(//p[contains(., "Retention deadline")])') == true ]] || return 1
    [[ $(panel_onboarding_html "boolean(//tbody//bdi[.='$panel_onboarding_domain'])") == true ]] || return 1
    jq -e --arg subject "$panel_onboarding_subject" '
        all(.identities[]; .subject != $subject) and all(.resources[]; .owner != $subject)
    ' "$bindings" >/dev/null || return 1
    panel_onboarding_website 503 && panel_onboarding_quota "$uid" 16384 512 && site_survives || return 1
    panel_onboarding_request 409 "$admin_host" admin-session "$lifecycle" || return 1
    panel_onboarding_retention_change "$retention" recover suspended || return 1
    [[ ! -e "$panel_publication/tenant/$panel_onboarding_subject.json" ]] || return 1
    panel_onboarding_website 503 || return 1
    panel_account_login deny "$tenant_host" retained-tenant "$panel_onboarding_subject" onboarding-active || return 1
    panel_onboarding_retention_change "$lifecycle" reinstate active || return 1
    panel_onboarding_website 200 && panel_onboarding_quota "$uid" 16384 512 || return 1
    panel_account_issue_credentials tenant "$panel_onboarding_subject" retention-recovery recover tenant || return 1
    openssl rand -hex 24 | tr -d '\n' >"$work/onboarding-active.password" || return 1
    panel_account_redeem accept "$tenant_host" retention-recovery "$panel_onboarding_subject" retention-recovery onboarding-active ||
        return 1
    panel_account_login accept "$tenant_host" onboarding-active "$panel_onboarding_subject" onboarding-active || return 1
    panel_account_home "$tenant_host" onboarding-active "$panel_onboarding_subject"
)

panel_onboarding_imap() (
    local expected="$1" incoming outgoing greeting
    trap mail_close EXIT
    coproc ACCOUNT_IMAP {
        openssl s_client -quiet -connect 127.0.0.1:993 -servername "$panel_onboarding_mailhost" \
            -verify_hostname "$panel_onboarding_mailhost" -verify_return_error \
            -CAfile "/etc/letsencrypt/live/$panel_onboarding_mailhost/fullchain.pem" 2>/dev/null
    }
    mail_pid="$ACCOUNT_IMAP_PID"
    incoming="${ACCOUNT_IMAP[0]}" outgoing="${ACCOUNT_IMAP[1]}"
    exec {mail_in}>&"$outgoing" {mail_out}<&"$incoming"
    exec {outgoing}>&- {incoming}<&-
    IFS= read -r -t 15 greeting <&"$mail_out"
    [[ "$greeting" == '* OK '* ]]
    if [[ "$expected" == allowed ]]; then
        imap_login "$panel_onboarding_mailbox" "$work/onboarding-mail.password"
        imap_command 'SELECT INBOX'
        imap_command 'UID SEARCH SUBJECT "LEMPer account lifecycle UAT"'
        [[ "$imap_response" =~ \*\ SEARCH\ [0-9]+ ]]
    else
        if imap_login "$panel_onboarding_mailbox" "$work/onboarding-mail.password"; then
            printf 'IMAP login succeeded for the disabled mailbox.\n' >&2
            return 1
        fi
        [[ "$imap_response" == *'A1 NO '* ]]
    fi
)

panel_onboarding_mail_fixture() {
    local attempt
    certificate "$panel_onboarding_mailhost"
    uat_profile_set "$config" MAILER_HOSTNAME "\"$panel_onboarding_mailhost\""
    uat_profile_set "$config" MAILER_CERT_PATH "\"/etc/letsencrypt/live/$panel_onboarding_mailhost\""
    uat_profile_set "$config" SENDER_DOMAIN "\"$panel_onboarding_domain\""
    uat_profile_set "$config" INSTALL_SPFDKIM false
    lemperctl stack install mailer --yes
    openssl rand -hex 24 >"$work/onboarding-mail.password"
    lemperctl mail account add "$panel_onboarding_mailbox" --password-file "$work/onboarding-mail.password"
    (
        trap mail_close EXIT
        smtp_open 127.0.0.1 25
        smtp_send "probe@$panel_onboarding_domain" "$panel_onboarding_mailbox" 'LEMPer account lifecycle UAT'
    )
    for attempt in {1..40}; do
        if [[ -d "$panel_onboarding_maildir" ]] &&
            grep -rFq -- 'Subject: LEMPer account lifecycle UAT' "$panel_onboarding_maildir/new"; then
            panel_onboarding_imap allowed
            return
        fi
        sleep .25
    done
    printf 'The mailbox did not receive the local SMTP fixture.\n' >&2
    return 1
}

panel_onboarding_offboard() {
    local tenantdb=/var/lib/lemper-panel-tenant/access.db
    local uid pending_uid subject state disabled
    uid=$(id -u "$panel_onboarding_login")
    panel_onboarding_admin_login admin-session
    panel_onboarding_form dormant onboard ''
    panel_onboarding_enter dormant "$panel_onboarding_pending" paneluatpending pending.panel-uat.test uat-starter
    panel_onboarding_apply 200 dormant
    panel_onboarding_result complete
    panel_onboarding_invitation onboarding-pending
    state=$(sqlite3 -readonly "$tenantdb" "SELECT state FROM accounts WHERE subject = '$panel_onboarding_pending';")
    [[ "$state" == pending ]]
    pending_uid=$(id -u paneluatpending)

    panel_onboarding_form no-confirmation offboard "$panel_onboarding_subject"
    : >"$work/onboarding-no-confirmation/operation"
    panel_onboarding_apply 400 no-confirmation
    panel_onboarding_no_invitation
    panel_account_home "$tenant_host" onboarding-active "$panel_onboarding_subject"
    sha256sum -- "$panel_onboarding_public/uat-hosted.txt" "$panel_onboarding_public/.uat-quota-probe" \
        "/etc/lemper/accounts/$panel_onboarding_login.conf" "/etc/lemper/sites/$panel_onboarding_domain.conf" \
        "/etc/lemper/hosting/assignments/$panel_onboarding_login.conf" \
        "/etc/nginx/sites-available/$panel_onboarding_domain.conf" \
        >"$work/onboarding-preserved.sha256"
    for subject in "$panel_onboarding_subject" "$panel_onboarding_pending"; do
        panel_onboarding_form offboard offboard "$subject"
        panel_onboarding_apply 200 offboard
        panel_onboarding_result complete
        panel_onboarding_no_invitation
        [[ ! -e "$panel_publication/tenant/$subject.json" ]]
        disabled=$(sqlite3 -readonly "$tenantdb" "SELECT count(*) FROM accounts WHERE subject = '$subject'
            AND state = 'disabled' AND invite_digest IS NULL;")
        [[ "$disabled" == 1 ]]
        [[ $(sqlite3 -readonly "$tenantdb" "SELECT count(*) FROM sessions WHERE subject = '$subject';") == 0 ]]
    done
    [[ ! -e "$panel_publication/workers/$uid.json" && ! -e "$panel_publication/workers/$pending_uid.json" ]]
    panel_account_home "$tenant_host" onboarding-active
    panel_account_login deny "$tenant_host" onboarding-active "$panel_onboarding_subject" onboarding-active
    panel_account_redeem deny "$tenant_host" onboarding-pending "$panel_onboarding_pending" \
        onboarding-pending onboarding-pending
    panel_onboarding_preserved
    panel_onboarding_imap allowed
}

panel_onboarding_preserved() {
    sha256sum --strict --check "$work/onboarding-preserved.sha256"
    panel_onboarding_quota "$(id -u "$panel_onboarding_login")" 16384 512
    panel_onboarding_website 200
    systemctl is-active --quiet nginx
    systemctl is-active --quiet dovecot
    systemctl is-active --quiet postfix
}

panel_onboarding_service_controls() {
    lemperctl site disable "$panel_onboarding_domain"
    panel_onboarding_website 404
    panel_onboarding_imap allowed
    lemperctl site enable "$panel_onboarding_domain"
    panel_onboarding_website 200
    lemperctl mail account edit "$panel_onboarding_mailbox" --disable
    panel_onboarding_imap denied
    panel_onboarding_website 200
    lemperctl mail account edit "$panel_onboarding_mailbox" --enable
    panel_onboarding_imap allowed
    panel_onboarding_preserved
}

panel_onboarding_audit() {
    local status=0
    panel_onboarding_request 200 "$admin_host" admin-session /accounts
    panel_onboarding_no_invitation
    journalctl --no-pager -b -u 'lemper-panel@*' -u 'lemper-panel-accounts.*' >"$work/onboarding.journal"
    [[ -n $(find "$panel_onboarding_state" -type f -print -quit) ]]
    [[ -z $(find "$panel_onboarding_state" -type f \( ! -uid 0 -o -perm /077 \) -print -quit) ]]
    grep -raFq -f "$work/onboarding-active.token" -f "$work/onboarding-pending.token" -- \
        "$logs" "$work/onboarding.journal" "$work/onboarding.html" "$work/onboarding.headers" \
        "$panel_onboarding_state" /var/lib/lemper-panel-tenant || status=$?
    if [[ "$status" != 1 ]]; then
        printf 'The invitation secrecy check found a token or could not check its destinations.\n' >&2
        return 1
    fi
    rm -- "$panel_onboarding_managers"
    panel_onboarding_request 403 "$admin_host" admin-session /accounts
}

panel_onboarding_cleanup() {
    local login
    for login in "${panel_onboarding_existing_homes[@]}"; do umount -- "/home/$login"; done
    umount -- /home "$panel_onboarding_original_home"
    rmdir -- "$panel_onboarding_original_home"
    site_survives
    cmp -- "$work/second-payload" "$second_site_root/second.txt"
}

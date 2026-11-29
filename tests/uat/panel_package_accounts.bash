#!/usr/bin/env bash
# shellcheck shell=bash
# Secrets and response bodies stay in the root-only temporary UAT directory.
# shellcheck disable=SC2154 # The entry point and dashboard helpers supply the fixtures and HTTPS settings.
# shellcheck source=tests/uat/panel_package_totp.bash
. /source/tests/uat/panel_package_totp.bash

tenant_subject=uat-customer
admin_subject=uat-operator
admin_fixture_user=paneluatops
panel_inputs=/etc/lemper/panel
panel_publication=/run/lemper-panel-inventory/current
panel_publisher=/opt/lemper/current/scripts/panel_publish_inventory.sh

panel_account_fixtures() {
    useradd --no-create-home --shell /usr/sbin/nologin "$admin_fixture_user"
    install -d -o root -g root -m 0700 "$panel_inputs"
    panel_file_resources >"$work/file-resources.json"
    {
        panel_account_identity "$tenant_subject" hosting "$fixture_user"
        panel_account_identity "$second_subject" hosting "$second_fixture_user"
        panel_account_identity "$admin_subject" operator "$admin_fixture_user"
    } | jq -s --slurpfile resources "$work/file-resources.json" --arg admin "$admin_subject" \
        --arg stack "$admin_stack" --argjson generation "$admin_stack_generation" '
        {version:1, subjects:., resources:($resources[0] + [
            {id:$stack, kind:"stack", key:"localhost", owner:$admin, generation:$generation, actions:["health.read"]}
        ])}
        ' >"$panel_inputs/enrollments.json"
    # The operator's enrollment does not establish a current stack binding.
    jq '{version, identities:[.subjects[] | {subject:.id, login, uid}],
         resources:[.resources[] | select(.kind == "site") | del(.generation, .actions)]}' \
        "$panel_inputs/enrollments.json" >"$panel_inputs/current-bindings.json"

    "$panel_publisher"
    jq -e --arg subject "$tenant_subject" '.subject == $subject and .role == "hosting"' \
        "$panel_publication/tenant/$tenant_subject.json" >/dev/null
    jq -e --arg subject "$admin_subject" '.subject == $subject and .role == "operator"' \
        "$panel_publication/admin/$admin_subject.json" >/dev/null

    local password
    for password in admin-initial admin-recovered tenant-initial tenant-new tenant-recovered second-initial rejected; do
        openssl rand -hex 24 | tr -d '\n' >"$work/$password.password"
    done
}

panel_account_identity() {
    getent passwd "$3" | jq -Rn --arg subject "$1" --arg role "$2" \
        'input | split(":") | {id:$subject, role:$role, login:.[0], uid:(.[2] | tonumber)}'
}

panel_account_cli() {
    if lemperctl panel "$@" >"$work/account-cli-output" 2>&1; then return 0; fi
    printf 'Installed panel CLI returned failure for %s.\n' "$1" >&2
    return 1
}

panel_account_issue_credentials() {
    local role="$1" subject="$2" label="$3" file="$work/$3.credentials"
    shift 3
    panel_account_cli "$@" "$subject" --output "$file"
    [[ -f "$file" && ! -L "$file" && $(stat -c '%u:%a:%h' -- "$file") == 0:600:1 ]]
    awk -v subject="$subject" -v role="$role" '
        $0 == "subject=" subject { subjects++; next }
        /^token=[^[:space:]]+$/ { tokens++; next }
        /^totp_secret=[A-Z2-7]+=*$/ { secrets++; next }
        { malformed = 1 }
        END { exit malformed || subjects != 1 || tokens != 1 || secrets != (role == "admin") }
        ' "$file"
    awk '/^token=/ { printf "%s", substr($0,7) }' "$file" >"$work/$label.token"
    if [[ "$role" == admin ]]; then
        awk '/^totp_secret=/ { printf "%s", substr($0,13) }' "$file" >"$work/$label.totp"
        if grep -aqFf "$work/$label.totp" "$work/account-cli-output"; then return 1; fi
    fi
    if grep -aqFf "$work/$label.token" "$work/account-cli-output"; then return 1; fi
}

panel_account_deny_issue() {
    if panel_account_cli "$@" --output "$work/rejected.credentials" 2>/dev/null; then
        printf 'Credential issuance unexpectedly succeeded.\n' >&2
        return 1
    fi
    [[ ! -e "$work/rejected.credentials" && ! -L "$work/rejected.credentials" ]]
}

panel_account_issue() {
    panel_account_deny_issue bootstrap-admin "$tenant_subject"
    panel_account_deny_issue invite "$admin_subject"
    panel_account_issue_credentials admin "$admin_subject" admin-initial bootstrap-admin
    panel_account_issue_credentials tenant "$tenant_subject" tenant-initial invite
    panel_account_deny_issue bootstrap-admin "$admin_subject"
    panel_account_deny_issue invite "$tenant_subject"
}

panel_browser_request() {
    local host="$1" browser="$2" path="$3" response="$4" jar="$work/$2.cookies"
    shift 4
    curl "${curl_args[@]}" --resolve "$host:443:127.0.0.1" \
        --cacert "/etc/letsencrypt/live/$host/fullchain.pem" --cookie "$jar" --cookie-jar "$jar" \
        --dump-header "$response.headers" --output "$response.html" --write-out '%{http_code}' \
        "$@" "https://$host$path"
}

panel_account_request() {
    local host="$1" browser="$2" path="$3"
    shift 3
    if ! account_status=$(panel_browser_request "$host" "$browser" "$path" "$work/account" "$@" 2>/dev/null); then
        printf 'HTTPS account request failed for %s%s.\n' "$host" "$path" >&2
        return 1
    fi
    # Do not follow redirects or print headers. Account redirects have no query parameters.
    awk '
        tolower($1) == "location:" {
            sub(/\r$/, ""); if (NF != 2 || $2 !~ /^\/(login|redeem)?$/) exit 1
        }
        ' "$work/account.headers"
}

panel_account_expect_http() {
    local expectation="$1" path="$2"
    case "$expectation:$account_status" in
        get:200|accept:200|accept:204|accept:302|accept:303|deny:400|deny:401|deny:403|deny:409|deny:422) return 0 ;;
    esac
    printf 'Unexpected HTTP %s for %s (%s).\n' "$account_status" "$path" "$expectation" >&2
    return 1
}

panel_account_post() {
    local expectation="$1" host="$2" browser="$3" path="$4" form_page="$4"
    shift 4
    case "$path" in /password|/logout) form_page=/ ;; esac
    panel_account_request "$host" "$browser" "$form_page"
    panel_account_expect_http get "$form_page"
    xmllint --nonet --html --xpath "string(//form[@action='$path']//input[@name='csrf']/@value)" \
        "$work/account.html" 2>/dev/null | tr -d '\n' >"$work/account.csrf"
    [[ -s "$work/account.csrf" ]]
    panel_account_request "$host" "$browser" "$path" --header "Origin: https://$host" \
        --data-urlencode "csrf@$work/account.csrf" "$@"
    panel_account_expect_http "$expectation" "$path"
}

panel_account_redeem() {
    local expectation="$1" host="$2" browser="$3" subject="$4" label="$5" password="$6"
    shift 6
    panel_account_post "$expectation" "$host" "$browser" /redeem --data-urlencode "subject=$subject" \
        --data-urlencode "token@$work/$label.token" --data-urlencode "password@$work/$password.password" "$@"
}

panel_account_login() {
    local expectation="$1" host="$2" browser="$3" subject="$4" password="$5"
    shift 5
    panel_account_post "$expectation" "$host" "$browser" /login --data-urlencode "subject=$subject" \
        --data-urlencode "password@$work/$password.password" "$@"
}

panel_account_home() {
    local host="$1" browser="$2" subject="${3:-}" query
    panel_account_request "$host" "$browser" /
    panel_account_expect_http get /
    if [[ -n "$subject" ]]; then
        query='boolean(//form[@action="/password"] and //form[@action="/logout"])'
    else
        query='boolean(//form[@action="/login"]//input[@name="subject"] and not(//form[@action="/password"]))'
    fi
    [[ $(xmllint --nonet --html --xpath "$query" "$work/account.html" 2>/dev/null) == true ]]
    if [[ -n "$subject" ]]; then grep -qF -- "$subject" "$work/account.html"; fi
}

panel_admin_redeem() {
    panel_account_redeem deny "$tenant_host" foreign-admin-invite "$admin_subject" admin-initial rejected
    panel_account_redeem deny "$admin_host" admin-no-otp "$admin_subject" admin-initial rejected --data-urlencode otp=
    panel_otp_fresh "$work" admin-initial
    panel_account_redeem accept "$admin_host" admin-invite "$admin_subject" admin-initial admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
}

panel_tenant_redeem() {
    panel_account_redeem accept "$tenant_host" tenant-invite "$tenant_subject" tenant-initial tenant-initial
    panel_account_redeem deny "$tenant_host" spent-tenant-invite "$tenant_subject" tenant-initial rejected
    panel_account_login deny "$tenant_host" changed-by-replay "$tenant_subject" rejected
    panel_account_home "$tenant_host" changed-by-replay
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-initial
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
}

panel_account_transplant_cookies() {
    local source_role="$1" role="$2" host="$3"
    # Submit the other origin's session token under the destination's session cookie name.
    awk -F '\t' -v host="$host" -v name="__Host-lemper-$role-session" '
        BEGIN {OFS=FS; print "# Netscape HTTP Cookie File"}
        NF == 7 && $6 ~ /-session$/ {
            $1=($1 ~ /^#HttpOnly_/ ? "#HttpOnly_" : "") host; $6=name; print; copied++
        }
        END { exit copied != 1 }
        ' "$work/$source_role-session.cookies" >"$work/$source_role-on-$role.cookies"
}

panel_account_isolation() {
    panel_account_login deny "$admin_host" admin-password-alone "$admin_subject" admin-initial --data-urlencode otp=
    panel_account_home "$admin_host" admin-password-alone
    panel_otp_fresh "$work" admin-initial
    panel_account_login accept "$admin_host" admin-session "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
    panel_account_home "$admin_host" admin-session "$admin_subject"
    panel_account_login deny "$admin_host" reused-otp "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
    panel_account_home "$admin_host" reused-otp

    panel_account_login deny "$tenant_host" foreign-admin "$admin_subject" admin-initial
    panel_account_home "$tenant_host" foreign-admin
    panel_account_transplant_cookies admin tenant "$tenant_host"
    panel_account_home "$tenant_host" admin-on-tenant
    grep -iqE '^set-cookie:[[:space:]]*__Host-lemper-tenant-session=;' "$work/account.headers"
    panel_account_transplant_cookies tenant admin "$admin_host"
    panel_account_home "$admin_host" tenant-on-admin
    grep -iqE '^set-cookie:[[:space:]]*__Host-lemper-admin-session=;' "$work/account.headers"
}

panel_account_restart() {
    local role other directory uid
    for role in tenant admin; do
        other='admin'
        [[ "$role" == tenant ]] || other='tenant'
        directory="/var/lib/lemper-panel-$role"
        uid=$(id -u "lemper-panel-$role")
        [[ $(systemctl show -p StateDirectory --value "lemper-panel@$role.service") == "lemper-panel-$role" ]]
        [[ $(stat -c '%u:%a' -- "$directory") == "$uid:700" ]]
        [[ $(stat -c '%u:%a' -- "$directory/access.db") == "$uid:600" ]]
        runuser -u "lemper-panel-$role" -- test -r "$directory/access.db"
        if runuser -u "lemper-panel-$other" -- test -r "$directory/access.db"; then return 1; fi
    done
    systemctl restart lemper-panel@tenant.service lemper-panel@admin.service
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    tenant_window_start=$SECONDS
    panel_account_home "$admin_host" admin-session "$admin_subject"
}

panel_tenant_password_and_logout() {
    cp -- "$work/tenant-session.cookies" "$work/before-password-change.cookies"
    panel_account_post accept "$tenant_host" tenant-session /password \
        --data-urlencode "current_password@$work/tenant-initial.password" \
        --data-urlencode "new_password@$work/tenant-new.password"
    panel_account_home "$tenant_host" before-password-change
    panel_account_login deny "$tenant_host" tenant-old-password "$tenant_subject" tenant-initial
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-new
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"

    cp -- "$work/tenant-session.cookies" "$work/before-logout.cookies"
    panel_account_post accept "$tenant_host" tenant-session /logout
    panel_account_home "$tenant_host" tenant-session
    panel_account_home "$tenant_host" before-logout
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-new
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
}

panel_account_recovery() {
    panel_account_issue_credentials tenant "$tenant_subject" tenant-recovered recover tenant
    panel_account_home "$tenant_host" tenant-session
    panel_account_redeem accept "$tenant_host" tenant-recovery "$tenant_subject" tenant-recovered tenant-recovered
    panel_account_login deny "$tenant_host" tenant-before-recovery "$tenant_subject" tenant-new
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-recovered
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"

    panel_account_issue_credentials admin "$admin_subject" admin-recovered recover admin
    if cmp -s -- "$work/admin-initial.totp" "$work/admin-recovered.totp"; then return 1; fi
    panel_account_home "$admin_host" admin-session
    panel_otp_fresh "$work" admin-recovered
    panel_account_redeem accept "$admin_host" admin-recovery "$admin_subject" admin-recovered admin-recovered \
        --data-urlencode "otp@$work/admin-recovered.otp"
}

panel_account_disable() {
    local remaining=$((61 - (SECONDS - tenant_window_start)))
    # Wait out the one-minute window shared by the earlier tenant requests.
    if (( remaining > 0 )); then sleep "$remaining"; fi
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_account_cli disable tenant "$tenant_subject"
    panel_account_home "$tenant_host" tenant-session
    panel_account_login deny "$tenant_host" disabled-tenant "$tenant_subject" tenant-recovered

    panel_account_issue_credentials tenant "$tenant_subject" disabled-recovery recover tenant
    panel_account_cli disable tenant "$tenant_subject"
    panel_account_redeem deny "$tenant_host" disabled-tenant "$tenant_subject" disabled-recovery rejected
}

panel_account_unpublish() {
    panel_otp_fresh "$work" admin-recovered
    panel_account_login accept "$admin_host" admin-session "$admin_subject" admin-recovered \
        --data-urlencode "otp@$work/admin-recovered.otp"
    panel_account_home "$admin_host" admin-session "$admin_subject"

    local bindings="$panel_inputs/current-bindings.json"
    jq --arg subject "$admin_subject" '.identities |= map(select(.subject != $subject))' \
        "$bindings" >"$bindings.next"
    mv -T -- "$bindings.next" "$bindings"
    "$panel_publisher"
    [[ ! -e "$panel_publication/admin/$admin_subject.json" && -f "$panel_publication/tenant/$tenant_subject.json" ]]
    panel_account_request "$admin_host" admin-session /
    [[ "$account_status" == 403 ]]
    [[ $(xmllint --nonet --html --xpath 'boolean(//form[@action="/password"])' \
        "$work/account.html" 2>/dev/null) == false ]]
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_account_deny_issue recover admin "$admin_subject"
}

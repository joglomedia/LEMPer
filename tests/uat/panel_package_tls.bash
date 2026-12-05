#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # Credentials and disposable-host fixtures come from the package UAT.

tls_gateway_unit=lemper-panel-gateway
tls_gateway_socket=/run/lemper-panel-gateway/admin.sock
tls_tenant_socket=/run/lemper-panel-gateway/tenant.sock
tls_jobs_dir=/var/lib/lemper-panel-jobs
tls_adapter=/opt/lemper/current/scripts/panel_tls_job.sh
tls_enrollments="$panel_inputs/enrollments.json"
tls_bindings="$panel_inputs/current-bindings.json"
tls_companion="$panel_publication/tls/$admin_subject.json"
tls_site=uat-tls-site
tls_generation=1
tls_host=renewal.panel-uat.test
tls_root=/var/www/panel-uat-tls
tls_nginx="/etc/nginx/sites-available/$tls_host.conf"
tls_live="/etc/letsencrypt/live/$tls_host"
tls_archive="/etc/letsencrypt/archive/$tls_host"
tls_renewal="/etc/letsencrypt/renewal/$tls_host.conf"
tls_control=/etc/letsencrypt/.lemper-panel-uat
tls_ca=/usr/local/share/ca-certificates/lemper-panel-uat.crt
tls_certbot=/usr/bin/certbot
tls_webroot=/var/lib/letsencrypt

panel_tls_request() {
    local host="$1" browser="$2" path="$3"
    shift 3
    if ! tls_http=$(panel_browser_request "$host" "$browser" "$path" "$work/tls" "$@" 2>/dev/null); then
        printf 'TLS page request failed for %s%s.\n' "$host" "${path%%\?*}" >&2
        return 1
    fi
}

panel_tls_expect_http() {
    local expected="$1" host="$2" browser="$3" path="$4"
    shift 4
    panel_tls_request "$host" "$browser" "$path" "$@"
    if [[ "$tls_http" != "$expected" ]]; then
        printf 'Expected HTTP %s at %s%s, received %s.\n' "$expected" "$host" "${path%%\?*}" "$tls_http" >&2
        return 1
    fi
}

panel_tls_no_grant() {
    if [[ -e "$tls_companion" || -L "$tls_companion" ]]; then
        [[ -f "$tls_companion" && ! -L "$tls_companion" ]]
        jq -e --arg actor "$admin_subject" '. == {version:1, actor:$actor, targets:[]}' \
            "$tls_companion" >/dev/null
    fi
}

panel_tls_readonly() {
    local role
    systemctl is-active --quiet "$tls_gateway_unit.socket"
    systemctl is-enabled --quiet "$tls_gateway_unit.socket"
    [[ -S "$tls_gateway_socket" && ! -L "$tls_gateway_socket" ]]
    [[ $(stat -c '%u:%g:%a' -- "${tls_gateway_socket%/*}") == 0:0:711 ]]
    [[ $(stat -c '%u:%g:%a' -- "$tls_gateway_socket") == "0:$(id -g lemper-panel-admin):660" ]]
    for role in lemper-panel-tenant "$fixture_user"; do
        if runuser -u "$role" -- test -w "$tls_gateway_socket"; then
            printf 'Unexpected gateway access for %s.\n' "$role" >&2
            return 1
        fi
    done
    runuser -u lemper-panel-admin -- test -w "$tls_gateway_socket"
    systemctl is-active --quiet lemper-panel-tenant-tls.socket
    systemctl is-enabled --quiet lemper-panel-tenant-tls.socket
    [[ -S "$tls_tenant_socket" && ! -L "$tls_tenant_socket" ]]
    [[ $(stat -c '%u:%g:%a' -- "$tls_tenant_socket") == "0:$(id -g lemper-panel-tenant):660" ]]
    runuser -u lemper-panel-tenant -- test -w "$tls_tenant_socket"
    for role in lemper-panel-admin "$fixture_user"; do
        if runuser -u "$role" -- test -w "$tls_tenant_socket"; then return 1; fi
    done
    panel_tls_no_grant
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_tls_expect_http 200 "$admin_host" admin-session /tls
    if grep -Fq '/tls/review?' "$work/tls.html"; then return 1; fi
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/review?site=first-site&generation=3"
    panel_tls_expect_http 303 "$admin_host" anonymous-tls /tls
    panel_tls_expect_http 200 "$tenant_host" tenant-session /tls
    [[ $(panel_tls_xpath 'count(//main//a[starts-with(@href,"/tls/review?")])') == 0 ]]
    panel_tls_expect_http 303 "$tenant_host" admin-on-tenant "/tls/review?site=first-site&generation=3"
    panel_tls_expect_http 303 "$admin_host" tenant-on-admin /tls
}

panel_tls_leaf() {
    local revision="$1"
    openssl req -new -newkey rsa:2048 -noenc -subj "/CN=$tls_host" \
        -keyout "$tls_archive/privkey$revision.pem" -out "$work/tls.csr" 2>/dev/null
    openssl x509 -req -in "$work/tls.csr" -CA "$tls_ca" -CAkey "$work/tls-ca.key" \
        -set_serial "$revision" -days "$((89 + revision))" -extfile "$work/tls-ext" \
        -out "$tls_archive/cert$revision.pem" 2>/dev/null
    install -m 0600 "$tls_ca" "$tls_archive/chain$revision.pem"
    cat "$tls_archive/cert$revision.pem" "$tls_archive/chain$revision.pem" >"$tls_archive/fullchain$revision.pem"
    [[ $(stat -c '%u:%a' "$tls_archive/privkey$revision.pem") == 0:600 ]]
}

panel_tls_fingerprint() {
    openssl x509 -outform DER | sha256sum | cut -d ' ' -f 1
}

panel_tls_wait_served() {
    local revision="$1" expected served _attempt
    expected=$(panel_tls_fingerprint <"$tls_archive/cert$revision.pem")
    for _attempt in {1..40}; do
        if served=$(timeout 2 openssl s_client -connect 127.0.0.1:443 -servername "$tls_host" \
            -verify_return_error -verify_hostname "$tls_host" -CAfile "$tls_ca" \
            </dev/null 2>/dev/null | panel_tls_fingerprint 2>/dev/null) && [[ "$served" == "$expected" ]]; then
            return 0
        fi
        sleep 0.25
    done
    printf 'Nginx did not serve TLS fixture revision %s.\n' "$revision" >&2
    return 1
}

panel_tls_certbot_fixture() {
    [[ ! -e "$tls_certbot" && ! -L "$tls_certbot" ]]
    install -d -m 0700 "$tls_control"
    : >"$tls_control/renewals"
    printf 'not_due\n' >"$tls_control/action"
    cat >"$work/certbot" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
umask 077

control=/etc/letsencrypt/.lemper-panel-uat
host=renewal.panel-uat.test
live="/etc/letsencrypt/live/$host"
# Reject any invocation except renewal of the single locally provisioned lineage.
[[ ${1:-} == renew ]]
shift
saw_name=false
while (($#)); do
    case "$1" in
        --cert-name)
            [[ "$saw_name" == false && ${2:-} == "$host" ]]
            saw_name=true
            shift
            ;;
        --config|--config-dir|--work-dir|--logs-dir|--server)
            case "$1=${2:-}" in
                --config=/dev/null|--config-dir=/etc/letsencrypt|--work-dir=/var/lib/letsencrypt|\
                --logs-dir=/var/log/letsencrypt|--server=https://acme-v02.api.letsencrypt.org/directory) ;;
                *) exit 2 ;;
            esac
            shift
            ;;
        --noninteractive|--non-interactive|-n|--no-random-sleep-on-renew|--no-directory-hooks) ;;
        *) exit 2 ;;
    esac
    shift
done
[[ "$saw_name" == true ]]
printf 'renew\n' >>"$control/renewals"
read -r action <"$control/action"

advance() {
    local revision="$1" part
    for part in cert chain fullchain privkey; do
        ln -s "../../archive/$host/$part$revision.pem" "$live/.$part.pem.next"
        mv -Tf -- "$live/.$part.pem.next" "$live/$part.pem"
    done
}

case "$action" in
    not_due) exit 0 ;;
    tenant_replace) advance 4 ;;
    replace)
        : >"$control/waiting-to-replace"
        for ((attempt=0; attempt<200; attempt++)); do
            if [[ -f "$control/release" ]]; then
                advance 2
                exit 0
            fi
            sleep 0.1
        done
        exit 1
        ;;
    interrupted)
        advance 3
        nginx -t >/dev/null 2>&1
        systemctl reload nginx
        : >"$control/waiting-after-reload"
        # The test kills the gateway cgroup after proving this revision is served.
        sleep 30
        exit 1
        ;;
    uncertain)
        : >"$control/waiting-without-replacement"
        sleep 30
        exit 1
        ;;
    *) exit 2 ;;
esac
SH
    install -o root -g root -m 0755 "$work/certbot" "$tls_certbot"
}

panel_tls_seed_lineage() {
    local part revision
    install -d -m 0700 /etc/letsencrypt/renewal /var/log/letsencrypt "$tls_archive" "$tls_live"
    install -d -m 0755 "$tls_webroot/.well-known/acme-challenge"
    install -d -o "$fixture_user" -m 0755 "$tls_root"
    panel_file_site_record "$tls_host" "$fixture_user" "$tls_root" ''
    openssl req -x509 -newkey rsa:2048 -noenc -days 365 -subj '/CN=LEMPer Package UAT CA' \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
        -keyout "$work/tls-ca.key" -out "$tls_ca" 2>/dev/null
    chmod 0644 "$tls_ca"
    update-ca-certificates
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\n' \
        "$tls_host" >"$work/tls-ext"
    for revision in 1 2 3 4; do panel_tls_leaf "$revision"; done
    for part in cert chain fullchain privkey; do
        ln -s "../../archive/$tls_host/${part}1.pem" "$tls_live/$part.pem"
    done
    cat >"$tls_renewal" <<RENEWAL
version = 2.0.0
archive_dir = $tls_archive
cert = $tls_live/cert.pem
privkey = $tls_live/privkey.pem
chain = $tls_live/chain.pem
fullchain = $tls_live/fullchain.pem

[renewalparams]
authenticator = webroot
server = https://acme-v02.api.letsencrypt.org/directory
[[webroot_map]]
$tls_host = $tls_webroot
RENEWAL
    cat >"$tls_nginx" <<NGINX
server {
    listen 80;
    server_name $tls_host;
    location ^~ /.well-known/acme-challenge/ {
        alias $tls_webroot/.well-known/acme-challenge/;
    }
    location / {
        return 301 https://$tls_host\$request_uri;
    }
}
server {
    listen 443 ssl;
    server_name $tls_host;
    root $tls_root;
    ssl_certificate $tls_live/fullchain.pem;
    ssl_certificate_key $tls_live/privkey.pem;
}
NGINX
    ln -s "$tls_nginx" "/etc/nginx/sites-enabled/$tls_host.conf"
    nginx -t
    systemctl reload nginx
    panel_tls_wait_served 1
    panel_tls_certbot_fixture
}

panel_tls_fixtures() {
    cp -- "$tls_enrollments" "$work/tls-enrollments.original"
    cp -- "$tls_bindings" "$work/tls-bindings.original"
    panel_tls_seed_lineage
    jq --arg id "$tls_site" --arg host "$tls_host" --arg owner "$tenant_subject" --arg root "$tls_root" \
        --arg actor "$admin_subject" --argjson generation "$tls_generation" '
        .resources += [{id:$id, kind:"site", key:$host, owner:$owner, root:$root, generation:$generation,
                        actions:["site.read"]}]
        | .tls_renewals = [{actor:$actor, site:$id, generation:$generation}]
        ' "$tls_enrollments" >"$tls_enrollments.next"
    jq --arg id "$tls_site" --arg host "$tls_host" --arg owner "$tenant_subject" --arg root "$tls_root" '
        .resources += [{id:$id, kind:"site", key:$host, owner:$owner, root:$root}]
        ' "$tls_bindings" >"$tls_bindings.next"
    mv -T -- "$tls_enrollments.next" "$tls_enrollments"
    mv -T -- "$tls_bindings.next" "$tls_bindings"
    "$panel_publisher"
    [[ $(stat -c '%u:%g:%a' -- "${tls_companion%/*}") == 0:0:700 ]]
    [[ $(stat -c '%u:%g:%a:%h' -- "$tls_companion") == 0:0:600:1 ]]
    jq -e --arg actor "$admin_subject" --arg id "$tls_site" --arg host "$tls_host" --arg root "$tls_root" \
        --arg owner "$tenant_subject" --arg login "$fixture_user" --argjson uid "$(id -u "$fixture_user")" \
        --argjson generation "$tls_generation" '
        . == {version:1, actor:$actor, targets:[{site:$id, generation:$generation,
            domain:$host, owner:$owner, login:$login, uid:$uid, root:$root}]}
        ' "$tls_companion" >/dev/null
    "$tls_adapter" inspect "$admin_subject" "$tls_site" "$tls_generation" >"$work/tls-adapter-target"
    jq -e --arg site "$tls_site" --argjson generation "$tls_generation" --arg domain "$tls_host" \
        --arg fingerprint "$(panel_tls_fingerprint <"$tls_archive/cert1.pem")" '
        .site == $site and .generation == $generation and .domain == $domain and .fingerprint == $fingerprint
        ' "$work/tls-adapter-target" >/dev/null
    panel_tls_expect_http 200 "$admin_host" admin-session /tls
    [[ $(xmllint --nonet --html --xpath 'count(//main//a[starts-with(@href,"/tls/review?")])' \
        "$work/tls.html" 2>/dev/null) == 1 ]]
    panel_tls_review baseline 1
    [[ ! -s "$tls_control/renewals" ]]
}

panel_tls_xpath() {
    xmllint --nonet --html --xpath "$1" "$work/tls.html" 2>/dev/null
}

panel_tls_review() {
    local label="$1" revision="$2" field expected expiry
    panel_tls_expect_http 200 "${tls_origin:-$admin_host}" "${tls_browser:-admin-session}" \
        "/tls/review?site=$tls_site&generation=$tls_generation"
    expected=$(panel_tls_fingerprint <"$tls_archive/cert$revision.pem")
    expiry=$(openssl x509 -noout -enddate -in "$tls_archive/cert$revision.pem")
    expiry=$(date -u -d "${expiry#*=}" +%FT%TZ)
    [[ $(panel_tls_xpath 'string(//main/p/strong/bdi)') == "${tls_actor:-$admin_subject}" ]]
    [[ $(panel_tls_xpath 'string(//main//h2/bdi)') == "$tls_host" ]]
    [[ $(panel_tls_xpath 'string(//main//time/@datetime)') == "$expiry" ]]
    [[ $(panel_tls_xpath 'string(//main//dd/code)') == "$expected" ]]
    for field in csrf site generation baseline request_id; do
        panel_tls_xpath "string(//form[@action='/tls/renew' and @method='post']//input[@name='$field']/@value)" \
            | tr -d '\n' >"$work/tls-$label.$field"
        [[ -s "$work/tls-$label.$field" ]]
    done
    [[ $(cat "$work/tls-$label.site") == "$tls_site" && $(cat "$work/tls-$label.generation") == "$tls_generation" ]]
    [[ $(cat "$work/tls-$label.baseline") == "$expected" && $(cat "$work/tls-$label.request_id") =~ ^[a-f0-9]{32}$ ]]
    if grep -qF -e "$tls_root" -e /etc/letsencrypt/ -- "$work/tls.html"; then return 1; fi
}

panel_tls_submit() {
    local expected="$1" label="$2" field location
    local -a form=(--header "Origin: https://${tls_origin:-$admin_host}")
    shift 2
    for field in csrf site generation baseline request_id; do
        form+=(--data-urlencode "$field@$work/tls-$label.$field")
    done
    panel_tls_expect_http "$expected" "${tls_origin:-$admin_host}" "${tls_browser:-admin-session}" /tls/renew "${form[@]}" "$@"
    if [[ "$expected" == 303 ]]; then
        location=$(awk 'tolower($1) == "location:" {sub(/\r$/, ""); print $2}' "$work/tls.headers")
        [[ "$location" =~ ^/tls/job\?id=[a-f0-9]{32}$ ]]
        tls_job_id="${location##*=}"
    else
        [[ $(panel_tls_xpath 'boolean(//main//h2 or //main//dd/code)') == false ]]
    fi
}

panel_tls_wait_job() {
    local job="$1" expected="$2" result='' _attempt
    for _attempt in {1..24}; do
        panel_tls_request "${tls_origin:-$admin_host}" "${tls_browser:-admin-session}" "/tls/job?id=$job"
        if [[ "$tls_http" == 503 ]]; then
            sleep 0.5
            continue
        fi
        if [[ "$tls_http" != 200 ]]; then
            printf 'TLS job status returned HTTP %s.\n' "$tls_http" >&2
            return 1
        fi
        [[ $(panel_tls_xpath 'string(//main//dd/code)') == "$job" ]]
        [[ $(panel_tls_xpath 'string(//main//h2/bdi)') == "$tls_host" ]]
        result=$(panel_tls_xpath 'string(//main/div/p/strong)')
        if [[ "$result" == "$expected" ]]; then return 0; fi
        if [[ "$result" != Queued && "$result" != Running ]]; then break; fi
        sleep 0.5
    done
    printf 'TLS job reached "%s", expected "%s".\n' "$result" "$expected" >&2
    return 1
}

panel_tls_expect_count() {
    local count
    count=$(wc -l <"$tls_control/renewals")
    if ((count != $1)); then
        printf 'Expected %s local Certbot renewals, recorded %s.\n' "$1" "$count" >&2
        return 1
    fi
}

panel_tls_wait_marker() {
    local marker="$1" _attempt
    for _attempt in {1..40}; do
        if [[ -f "$tls_control/$marker" ]]; then return 0; fi
        sleep 0.25
    done
    printf 'Certbot fixture did not reach %s.\n' "$marker" >&2
    return 1
}

panel_tls_not_due() {
    panel_tls_submit 400 baseline --data-urlencode "actor=$tenant_subject"
    panel_tls_expect_http 403 "$admin_host" admin-session /tls/renew \
        --header "Origin: https://$tenant_host" --data ''
    cp -- "$work/tls-baseline.csrf" "$work/tls-foreign.csrf"
    cp -- "$work/tls-baseline.baseline" "$work/tls-foreign.baseline"
    cp -- "$work/tls-baseline.request_id" "$work/tls-foreign.request_id"
    printf 'first-site' >"$work/tls-foreign.site"
    printf '3' >"$work/tls-foreign.generation"
    panel_tls_submit 403 foreign
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/review?site=$tls_site&generation=$((tls_generation + 1))"
    panel_tls_expect_count 0

    # A system-wide Certbot override introduced after review withdraws this target.
    local defaults=/etc/letsencrypt/cli.ini
    [[ ! -e "$defaults" && ! -L "$defaults" ]]
    printf 'dry-run = true\n' >"$defaults"
    panel_tls_submit 403 baseline
    panel_tls_expect_count 0
    rm -- "$defaults"
    panel_tls_submit 303 baseline
    tls_not_due_id="$tls_job_id"
    panel_tls_wait_job "$tls_not_due_id" 'Not due'
    panel_tls_wait_served 1
    panel_tls_expect_count 1
    panel_tls_submit 303 baseline
    [[ "$tls_job_id" == "$tls_not_due_id" ]]
    panel_tls_expect_count 1
}

panel_tls_replace() {
    local _attempt
    panel_tls_review replace 1
    panel_tls_review stale 1
    printf 'replace\n' >"$tls_control/action"
    panel_tls_submit 303 replace
    tls_renewed_id="$tls_job_id"
    panel_tls_wait_marker waiting-to-replace
    panel_tls_expect_http 503 "$admin_host" admin-session "/tls/job?id=$tls_renewed_id"
    panel_tls_submit 503 replace
    [[ -f /run/lemper/operation.lock ]]
    if flock -n /run/lemper/operation.lock true; then
        printf 'Gateway renewal did not hold the core operation lock.\n' >&2
        return 1
    fi
    if lemperctl site update --ssl-renew "$tls_host" >"$work/tls-cli" 2>&1 ||
        ! grep -Fq 'Another LEMPer operation is running.' "$work/tls-cli"; then
        printf 'Installed CLI did not report a busy LEMPer operation.\n' >&2
        return 1
    fi
    if "$panel_publisher" >"$work/tls-publisher" 2>&1; then
        printf 'Publisher acquired the core lock during renewal.\n' >&2
        return 1
    fi
    : >"$tls_control/release"
    # A busy publication intentionally withdraws the previous snapshot. Restore
    # it after the renewal has released the lock before requesting job status.
    for _attempt in {1..60}; do
        if "$panel_publisher" >"$work/tls-publisher" 2>&1; then break; fi
        sleep 0.25
    done
    [[ -s "$tls_companion" ]]
    panel_tls_wait_job "$tls_renewed_id" Renewed
    panel_tls_wait_served 2
    panel_tls_submit 303 replace
    [[ "$tls_job_id" == "$tls_renewed_id" ]]
    panel_tls_submit 409 stale
    panel_tls_review current 2
    panel_tls_expect_count 2
}

panel_tls_interrupt_gateway() {
    # Kill the journal owner at the fixture marker. Stopping the unit then
    # reaps the adapter's remaining processes through systemd's control group.
    systemctl kill --kill-whom=main --signal=SIGKILL "$tls_gateway_unit.service"
    systemctl stop "$tls_gateway_unit.socket" lemper-panel-tenant-tls.socket "$tls_gateway_unit.service"
    [[ ! -S "$tls_gateway_socket" ]]
}

panel_tls_restart_and_check_recovery() {
    local job="$1" expected="$2" state _attempt
    systemctl start "$tls_gateway_unit.socket" lemper-panel-tenant-tls.socket
    systemctl start "$tls_gateway_unit.service"
    # Wait for the startup worker's persisted reconciliation before making a
    # status request, which independently takes the core lock to check authority.
    for _attempt in {1..40}; do
        state=$(sqlite3 -batch -bail -readonly "$tls_jobs_dir/jobs.db" \
            "SELECT state FROM jobs WHERE id = '$job';" 2>/dev/null) || true
        if [[ "$state" == "$expected" ]]; then return 0; fi
        if [[ -n "$state" && "$state" != running ]]; then break; fi
        sleep 0.25
    done
    printf 'Gateway startup recovery recorded "%s", expected "%s".\n' "$state" "$expected" >&2
    return 1
}

panel_tls_reconcile() {
    printf 'interrupted\n' >"$tls_control/action"
    panel_tls_submit 303 current
    tls_interrupted_id="$tls_job_id"
    panel_tls_wait_marker waiting-after-reload
    panel_tls_wait_served 3
    panel_tls_interrupt_gateway
    panel_tls_expect_http 503 "$admin_host" admin-session "/tls/job?id=$tls_interrupted_id"
    panel_tls_submit 503 current
    panel_admin_expect_status 200 "$admin_host" admin-session /stack
    panel_tls_expect_count 3
    panel_tls_restart_and_check_recovery "$tls_interrupted_id" renewed
    panel_tls_wait_job "$tls_interrupted_id" Renewed
    panel_tls_expect_count 3
    panel_tls_submit 303 current
    [[ "$tls_job_id" == "$tls_interrupted_id" ]]
    panel_tls_expect_count 3

    panel_tls_review uncertain 3
    printf 'uncertain\n' >"$tls_control/action"
    panel_tls_submit 303 uncertain
    tls_uncertain_id="$tls_job_id"
    panel_tls_wait_marker waiting-without-replacement
    panel_tls_interrupt_gateway
    panel_tls_restart_and_check_recovery "$tls_uncertain_id" needs_review
    panel_tls_wait_job "$tls_uncertain_id" 'Needs review'
    panel_tls_submit 303 uncertain
    [[ "$tls_job_id" == "$tls_uncertain_id" ]]
    panel_tls_review retry 3
    panel_tls_submit 409 retry
    panel_tls_expect_count 4
    panel_tls_wait_served 3
}

panel_tls_audit() {
    local file="$tls_jobs_dir/jobs.db" role actual revision observed
    [[ ! -L "$tls_jobs_dir" && $(stat -c '%u:%g:%a' -- "$tls_jobs_dir") == 0:0:700 ]]
    [[ -f "$file" && ! -L "$file" && $(stat -c '%u:%g:%a:%h' -- "$file") == 0:0:600:1 ]]
    for role in lemper-panel-admin lemper-panel-tenant "$fixture_user"; do
        if runuser -u "$role" -- test -x "$tls_jobs_dir" ||
            runuser -u "$role" -- test -r "$file" ||
            runuser -u "$role" -- test -w "$file"; then
            printf 'Unexpected access to the TLS job audit for %s.\n' "$role" >&2
            return 1
        fi
    done
    actual=$(sqlite3 -batch -bail -readonly "$file" \
        'SELECT actor, site, generation, domain, state FROM jobs ORDER BY rowid;')
    local recorded="$admin_subject|$tls_site|$tls_generation|$tls_host"
    [[ "$actual" == "$recorded|not_due"$'\n'"$recorded|renewed"$'\n'"$recorded|renewed"$'\n'"$recorded|needs_review" ]]
    actual=$(sqlite3 -batch -bail -readonly "$file" \
        "SELECT job_id, group_concat(state, ',') FROM
            (SELECT job_id, state FROM job_events ORDER BY sequence)
            GROUP BY job_id;")
    for observed in "$tls_not_due_id|queued,running,not_due" "$tls_renewed_id|queued,running,renewed" \
        "$tls_interrupted_id|queued,running,renewed" "$tls_uncertain_id|queued,running,needs_review"; do
        grep -Fxq "$observed" <<<"$actual"
    done
    actual=$(sqlite3 -batch -bail -readonly "$file" \
        "SELECT fingerprint FROM job_events WHERE reason = 'replacement_verified_on_recovery'
            AND job_id = '$tls_interrupted_id';")
    revision=$(panel_tls_fingerprint <"$tls_archive/cert3.pem")
    [[ "$actual" == "$revision" ]]
    sha256sum -- "$file" >"$work/tls-audit.sha256"
}

panel_tls_revoke() {
    panel_tls_review revoked 3
    jq --arg id "$tls_site" --argjson generation "$((tls_generation + 1))" '
        del(.tls_renewals)
        | .resources[] |= if .id == $id then .generation = $generation else . end
        ' "$tls_enrollments" >"$tls_enrollments.next"
    mv -T -- "$tls_enrollments.next" "$tls_enrollments"
    # The published companion still exists. The gateway must recheck the
    # authoritative enrollment and reject the now-revoked review.
    [[ -f "$tls_companion" ]]
    panel_tls_submit 403 revoked
    "$panel_publisher"
    panel_tls_no_grant
    panel_tls_expect_http 200 "$admin_host" admin-session /tls
    [[ $(panel_tls_xpath 'boolean(//main//a[starts-with(@href,"/tls/review?")])') == false ]]
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/review?site=$tls_site&generation=$tls_generation"
    panel_tls_submit 403 revoked
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/job?id=$tls_renewed_id"
    panel_tls_expect_http 403 "$tenant_host" tenant-session "/tls/job?id=$tls_renewed_id"
    panel_tls_expect_count 4
    panel_tls_wait_served 3
    panel_tls_audit
}

panel_tls_tenant_renewal() {
    local tls_origin="$tenant_host" tls_browser=tenant-session tls_actor="$tenant_subject"
    local tls_generation=$((tls_generation + 1)) delegated_id
    jq --arg actor "$tenant_subject" --arg site "$tls_site" --argjson gen "$tls_generation" \
        '.tls_renewals = [{actor:$actor, site:$site, generation:$gen}]' "$tls_enrollments" >"$tls_enrollments.next"
    mv -T -- "$tls_enrollments.next" "$tls_enrollments"
    "$panel_publisher"
    panel_tls_review delegated 3
    panel_tls_expect_http 403 "$tenant_host" second-session "/tls/review?site=$tls_site&generation=$tls_generation"
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/review?site=$tls_site&generation=$tls_generation"
    panel_tls_expect_http 403 "$tenant_host" tenant-session "/tls/review?site=$tls_site&generation=1"
    tls_browser=second-session panel_tls_submit 403 delegated
    printf 'tenant_replace\n' >"$tls_control/action"
    panel_tls_submit 303 delegated
    delegated_id="$tls_job_id"
    panel_tls_wait_job "$delegated_id" Renewed
    panel_tls_wait_served 4
    panel_tls_submit 303 delegated
    [[ "$tls_job_id" == "$delegated_id" ]]
    panel_tls_expect_count 5
    panel_tls_expect_http 403 "$tenant_host" second-session "/tls/job?id=$delegated_id"
    panel_tls_expect_http 403 "$admin_host" admin-session "/tls/job?id=$delegated_id"
    panel_tls_review withdrawal 4
    jq 'del(.tls_renewals)' "$tls_enrollments" >"$tls_enrollments.next"
    mv -T -- "$tls_enrollments.next" "$tls_enrollments"
    panel_tls_submit 403 withdrawal
    panel_tls_submit 403 delegated
    panel_tls_expect_http 403 "$tenant_host" tenant-session "/tls/job?id=$delegated_id"
    panel_tls_expect_count 5
    [[ $(sqlite3 -batch -bail -readonly "$tls_jobs_dir/jobs.db" \
        "SELECT actor, state FROM jobs WHERE id = '$delegated_id';") == "tenant:$tenant_subject|renewed" ]]
    sha256sum -- "$tls_jobs_dir/jobs.db" >"$work/tls-audit.sha256"
}

panel_tls_cleanup() {
    install -o root -g root -m 0600 "$work/tls-enrollments.original" "$tls_enrollments.next"
    install -o root -g root -m 0600 "$work/tls-bindings.original" "$tls_bindings.next"
    mv -T -- "$tls_enrollments.next" "$tls_enrollments"
    mv -T -- "$tls_bindings.next" "$tls_bindings"
    "$panel_publisher"
    rm -- "/etc/nginx/sites-enabled/$tls_host.conf" "$tls_nginx" "/etc/lemper/sites/$tls_host.conf"
    nginx -t
    systemctl reload nginx
    rm -- "$tls_renewal" "$tls_certbot" "$tls_ca"
    rm -r -- "$tls_archive" "$tls_live" "$tls_control"
    rmdir -- "$tls_root"
    update-ca-certificates --fresh
}

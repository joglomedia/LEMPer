#!/usr/bin/env bash
# Exercise the signed package through the installed CLI on a disposable host.
set +x
set -Eeuo pipefail
umask 077

if [[ ( $# != 1 && ( $# != 2 || ${2:-} != --rollback ) ) || $1 != --disposable || $EUID != 0 || ! -f /run/.containerenv ||
    $(cat /proc/1/comm) != systemd ]]; then
    printf 'Run with --disposable inside a disposable Podman/systemd container.\n' >&2
    exit 2
fi
for mountpoint in /source /artifacts; do
    if [[ ! $(findmnt -no OPTIONS --mountpoint "$mountpoint") =~ (^|,)ro(,|$) ]]; then
        printf '%s must be a read-only mount.\n' "$mountpoint" >&2
        exit 2
    fi
done
# shellcheck source=/dev/null
. /etc/os-release
if [[ "$ID:$VERSION_ID" != debian:12 && "$ID:$VERSION_ID" != ubuntu:24.04 ]]; then
    printf 'Use Debian 12 or Ubuntu 24.04 for the panel pilot.\n' >&2
    exit 2
fi

logs=/var/log/lemper-panel-uat
step=fixture-initialization
exec 3>&2
trap 'printf "FAIL %s at %s:%s (log %s/%s.log)\n" "$step" "${BASH_SOURCE[0]}" "$LINENO" "$logs" "$step" >&3' ERR
# shellcheck source=tests/uat/helpers.bash
. /source/tests/uat/helpers.bash
uat_wait_systemd
work=$(mktemp -d /run/lemper-panel-uat.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
install -d -m 0700 "$logs"

package_root=/artifacts
panel_version=0.16.0
if [[ ${2:-} == --rollback ]]; then
    package_root=/artifacts/previous
    panel_version=0.15.0
fi
bundle="$package_root/panel-release"
cache=/var/cache/lemper/panel-release
pin=/etc/lemper/panel-release.pub
binary=/usr/local/lib/lemper-panel/lemper-panel
config=/etc/lemper/lemper.conf
tenant_host=tenant.panel-uat.test
admin_host=admin.panel-uat.test
site_host=site.panel-uat.test
site_conf="/etc/nginx/sites-available/$site_host.conf"
site_enabled="/etc/nginx/sites-enabled/$site_host.conf"
site_root=/var/www/panel-uat
fixture_user=paneluat
worker_unit="lemper-panel-worker@$fixture_user"
worker_socket="/run/lemper-panel-workers/$fixture_user.sock"
tenant_socket=/run/lemper-panel/tenant.sock
admin_socket=/run/lemper-panel/admin.sock
arch=$(dpkg --print-architecture)
artifact="lemper-panel-v$panel_version-linux-$arch"
curl_args=(--noproxy '*' --silent --show-error --max-time 10)

check() {
    step="$1"
    shift
    "$@" >"$logs/$step.log" 2>&1
    printf 'PASS %s\n' "$step"
}

bootstrap_cli() {
    local version checksum archive
    [[ ! -e /opt/lemper/current && ! -e "$config" ]]
    read -r version <"$package_root/core-version"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]]
    archive="lemper-v$version.tar.gz"
    (cd "$package_root" && sha256sum --strict --check core.sha256)
    checksum=$(sha256sum "$package_root/$archive")
    bash "$package_root/get-lemper" --version "$version" --archive "$package_root/$archive" --sha256 "${checksum%% *}"
    [[ $(lemperctl --version) == "lemperctl version $version" ]]
    grep -qx 'INSTALL_PANEL=false' "$config"
    uat_profile_set "$config" PANEL_TENANT_HOST "\"$tenant_host\""
    uat_profile_set "$config" PANEL_ADMIN_HOST "\"$admin_host\""
}

certificate() {
    local host="$1" archive="/etc/letsencrypt/archive/$1" live="/etc/letsencrypt/live/$1"
    install -d -m 0755 "$archive" "$live"
    openssl req -x509 -newkey rsa:2048 -noenc -days 1 -subj "/CN=$host" \
        -addext "subjectAltName=DNS:$host" -keyout "$archive/privkey1.pem" -out "$archive/fullchain1.pem"
    ln -s "../../archive/$host/fullchain1.pem" "$live/fullchain.pem"
    ln -s "../../archive/$host/privkey1.pem" "$live/privkey.pem"
}

seed_fixtures() {
    local host
    for host in "$tenant_host" "$admin_host" "$site_host"; do
        certificate "$host"
    done
    install -d -m 0755 "$site_root" "$cache"
    printf 'pre-existing hosted site\n' >"$site_root/index.html"
    chmod 0644 "$site_root/index.html"
    cat >"$site_conf" <<NGINX
server {
    listen 443 ssl default_server;
    server_name $site_host;
    ssl_certificate /etc/letsencrypt/live/$site_host/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$site_host/privkey.pem;
    root $site_root;
}
NGINX
    ln -s "$site_conf" "$site_enabled"
    useradd --create-home --shell /bin/bash "$fixture_user"
    printf 'fixture home\n' | runuser -u "$fixture_user" -- tee "/home/$fixture_user/probe" >/dev/null
    id -u "$fixture_user" >"$work/fixture-uid"
    sha256sum "$site_conf" "$site_root/index.html" "/home/$fixture_user/probe" >"$work/site.sha256"
    install -m 0644 "$bundle/SHA256SUMS" "$bundle/SHA256SUMS.sig" "$cache/"
    install -m 0755 "$bundle/lemper-panel-v$panel_version-linux-amd64" \
        "$bundle/lemper-panel-v$panel_version-linux-arm64" "$cache/"
    install -o root -g root -m 0644 /artifacts/panel-release.pub "$pin"
    nginx -t
    systemctl restart nginx
}

https_get() {
    local host="$1" path="$2" ca="${3:-$1}"
    local headers=()
    if [[ -n ${4:-} ]]; then headers=(--header "Host: $4"); fi
    curl "${curl_args[@]}" "${headers[@]}" --resolve "$host:443:127.0.0.1" \
        --cacert "/etc/letsencrypt/live/$ca/fullchain.pem" \
        --output "$work/response" --write-out '%{http_code}' "https://$host$path"
}

wait_https() {
    local host="$1" path="$2" expected="$3" result rc _attempt
    # Nginx applies systemd reloads asynchronously.
    for _attempt in {1..20}; do
        rc=0
        result=$(https_get "$host" "$path" 2>"$work/curl.stderr") || rc=$?
        if [[ "$rc:$result" == "$expected" ]]; then return 0; fi
        sleep 0.25
    done
    cat "$work/curl.stderr" >&2
    printf 'HTTPS probe for %s%s returned %s:%s, expected %s.\n' "$host" "$path" "$rc" "$result" "$expected" >&2
    return 1
}

socket_get() {
    curl "${curl_args[@]}" --unix-socket "$1" --output "$work/response" \
        --write-out '%{http_code}' "http://localhost$2"
}

site_survives() {
    [[ $(readlink "$site_enabled") == "$site_conf" && $(id -u "$fixture_user") == "$(cat "$work/fixture-uid")" ]]
    sha256sum --strict --check "$work/site.sha256"
    [[ $(https_get "$site_host" /) == 200 ]]
    cmp "$site_root/index.html" "$work/response"
}

panel_absent() {
    local active units leftover state
    [[ ! -e "$binary" && ! -L "$binary" && ! -e /etc/lemper/installed/panel ]]
    for state in "$tenant_socket" "$admin_socket" "$worker_socket" "$second_worker_socket" \
        "$tls_gateway_socket" "$tls_tenant_socket" "$accounts_gateway_socket" "$apps_gateway_socket" "$services_socket" \
        /run/lemper-panel-mail/tenant.sock /run/lemper-panel-dns/tenant.sock /run/lemper-panel-dns-edit/tenant.sock; do
        [[ ! -e "$state" && ! -L "$state" ]]
    done
    units=$(systemctl list-unit-files --no-legend --no-pager \
        'lemper-panel@*' 'lemper-panel-worker@*' 'lemper-panel-gateway.*' 'lemper-panel-accounts.*' \
        'lemper-panel-apps.*' 'lemper-panel-services.*' 'lemper-panel-tenant-tls.*' 'lemper-panel-mail.*' \
        'lemper-panel-dns.*' 'lemper-panel-dns-edit.*' 2>&1) ||
        [[ $? == 1 && -z "$units" ]]
    [[ -z "$units" ]]
    leftover=$(find /etc/systemd/system /run/systemd/system \
        \( -name 'lemper-panel@*' -o -name 'lemper-panel-worker@*' -o -name 'lemper-panel-gateway.*' \
        -o -name 'lemper-panel-accounts.*' -o -name 'lemper-panel-apps.*' -o -name 'lemper-panel-tenant-tls.*' \
        -o -name 'lemper-panel-mail.*' -o -name 'lemper-panel-services.*' -o -name 'lemper-panel-dns.*' \
        -o -name 'lemper-panel-dns-edit.*' \) -print -quit)
    [[ -z "$leftover" ]]
    active=$(systemctl list-units --no-legend --no-pager --plain --state=active,activating \
        'lemper-panel@*' 'lemper-panel-worker@*' 'lemper-panel-gateway.*' 'lemper-panel-accounts.*' \
        'lemper-panel-apps.*' 'lemper-panel-services.*' 'lemper-panel-tenant-tls.*' 'lemper-panel-mail.*' \
        'lemper-panel-dns.*' 'lemper-panel-dns-edit.*')
    [[ -z "$active" ]]
    nginx -T >"$work/nginx.conf" 2>&1
    if grep -Fq -e "$tenant_host" -e "$admin_host" -e "$tenant_socket" -e "$admin_socket" \
        -e "$tls_gateway_socket" -e "$tls_tenant_socket" -e "$accounts_gateway_socket" -e "$apps_gateway_socket" \
        -e "$services_socket" -e '/services/nginx' \
        -e /run/lemper-panel-mail/tenant.sock -e /run/lemper-panel-dns/tenant.sock -e /run/lemper-panel-dns-edit/tenant.sock "$work/nginx.conf"; then
        return 1
    fi
    site_survives
}

panel_unprovisioned() {
    panel_absent
    if getent passwd lemper-panel-tenant || getent passwd lemper-panel-admin; then return 1; fi
}

install_panel() {
    lemperctl stack install panel --yes
}

reject_tampered_binary() {
    printf 'synthetic binary tamper\n' >>"$cache/$artifact"
    if install_panel; then return 1; fi
    panel_unprovisioned
    install -m 0755 "$bundle/$artifact" "$cache/$artifact"
}

reject_tampered_manifest() {
    # The manifest still contains the right binary digest, but its signature is stale.
    printf '\n' >>"$cache/SHA256SUMS"
    if install_panel; then return 1; fi
    panel_unprovisioned
    install -m 0644 "$bundle/SHA256SUMS" "$cache/SHA256SUMS"
}

check_process() {
    local unit="$1" user="$2" pid uid executable
    systemctl is-active --quiet "$unit"
    uid=$(id -u "$user")
    pid=$(systemctl show -p MainPID --value "$unit")
    [[ "$uid" -gt 0 && "$pid" -gt 1 ]]
    IFS= read -r -d '' executable <"/proc/$pid/cmdline"
    [[ "$executable" == "$binary" ]]
    awk -v uid="$uid" '$1 == "Uid:" && $2 == uid && $3 == uid && $4 == uid && $5 == uid {ok=1} END {exit !ok}' \
        "/proc/$pid/status"
}

web_origins() {
    local role host socket other asset
    [[ $("$binary" version) == "lemper-panel $panel_version inventory-v1" ]]
    cmp "$bundle/$artifact" "$binary"
    [[ -S "$tenant_socket" && -S "$admin_socket" && ! "$tenant_socket" -ef "$admin_socket" ]]
    [[ $(id -u lemper-panel-tenant) != "$(id -u lemper-panel-admin)" ]]
    for role in tenant admin; do
        case "$role" in
            tenant) host="$tenant_host"; socket="$tenant_socket"; other="$admin_host" ;;
            admin) host="$admin_host"; socket="$admin_socket"; other="$tenant_host" ;;
        esac
        systemctl is-active --quiet "lemper-panel@$role.socket"
        systemctl is-enabled --quiet "lemper-panel@$role.socket"
        wait_https "$host" /healthz '0:200'
        printf '%s ready\n' "$role" | cmp - "$work/response"
        [[ $(socket_get "$socket" /healthz) == 200 ]]
        printf '%s ready\n' "$role" | cmp - "$work/response"
        if https_get "$host" /healthz "$other"; then return 1; fi
        [[ $(https_get "$host" /healthz "$host" "$other") == 421 ]]
        [[ $(https_get "$host" /) == 200 ]]
        grep -Fq 'href="/assets/panel.css"' "$work/response"
        for asset in panel.css lemper-logo.svg lemper-icon.svg; do
            [[ $(https_get "$host" "/assets/$asset") == 200 && -s "$work/response" ]]
        done
        check_process "lemper-panel@$role.service" "lemper-panel-$role"
    done
}

activate_worker() {
    systemctl enable --now "$worker_unit.socket"
    [[ -S "$worker_socket" && ! "$worker_socket" -ef "$tenant_socket" && ! "$worker_socket" -ef "$admin_socket" ]]
    [[ $(systemctl show -p ActiveState --value "$worker_unit.service") == inactive ]]
}

worker_health() {
    [[ $(socket_get "$worker_socket" /healthz) == 200 ]]
    printf 'worker ready\n' | cmp - "$work/response"
    [[ $(socket_get "$worker_socket" /) == 404 ]]
    check_process "$worker_unit.service" "$fixture_user"
}

removed_origins() {
    local host
    panel_absent
    # A stale Nginx worker can still serve the old certificate after a reload.
    # Verify the live listener in addition to the Nginx configuration on disk.
    for host in "$tenant_host" "$admin_host"; do
        wait_https "$host" /healthz '60:000'
    done
    wait_https "$admin_host" /services/nginx '60:000'
    cmp /artifacts/panel-release.pub "$pin"
    for host in "$tenant_host" "$admin_host"; do
        [[ -f "/etc/letsencrypt/live/$host/fullchain.pem" && -f "/etc/letsencrypt/live/$host/privkey.pem" ]]
    done
}

runtime_tools_absent() {
    if command -v go || command -v bun; then return 1; fi
}

# shellcheck source=tests/uat/panel_package_accounts.bash
. /source/tests/uat/panel_package_accounts.bash
# shellcheck source=tests/uat/panel_package_files.bash
. /source/tests/uat/panel_package_files.bash
# shellcheck source=tests/uat/panel_package_write.bash
. /source/tests/uat/panel_package_write.bash
# shellcheck source=tests/uat/panel_package_admin.bash
. /source/tests/uat/panel_package_admin.bash
# shellcheck source=tests/uat/panel_package_services.bash
. /source/tests/uat/panel_package_services.bash
# shellcheck source=tests/uat/panel_package_site_status.bash
. /source/tests/uat/panel_package_site_status.bash
# shellcheck source=tests/uat/panel_package_tls.bash
. /source/tests/uat/panel_package_tls.bash
# shellcheck source=tests/uat/panel_package_onboarding.bash
. /source/tests/uat/panel_package_onboarding.bash
# shellcheck source=tests/uat/panel_package_apps.bash
. /source/tests/uat/panel_package_apps.bash
# shellcheck source=tests/uat/panel_package_deploy.bash
. /source/tests/uat/panel_package_deploy.bash
# shellcheck source=tests/uat/panel_package_mail.bash
. /source/tests/uat/panel_package_mail.bash
# shellcheck source=tests/uat/panel_package_dns.bash
. /source/tests/uat/panel_package_dns.bash
# shellcheck source=tests/uat/panel_package_dns_edit.bash
. /source/tests/uat/panel_package_dns_edit.bash
# shellcheck source=tests/uat/panel_package_migration.bash
. /source/tests/uat/panel_package_migration.bash
# shellcheck source=tests/uat/panel_package_recovery.bash
. /source/tests/uat/panel_package_recovery.bash
# shellcheck source=tests/uat/panel_package_upgrade.bash
. /source/tests/uat/panel_package_upgrade.bash

check runtime-without-go-or-bun runtime_tools_absent
check apt-update apt-get update -qq
check package-uat-prerequisites apt-get install -y -qq --no-install-recommends nginx openssl sqlite3
check cli-bootstrap bootstrap_cli
check fixture-setup seed_fixtures
if [[ ${2:-} == --rollback ]]; then
    check previous-signed-package-installed install_panel
    check previous-https-origins web_origins
    check previous-tenant-file-exports panel_file_fixtures
    check previous-account-enrollment panel_account_fixtures
    check previous-role-invitations panel_account_issue
    check previous-admin-redemption panel_admin_redeem
    check previous-tenant-redemption panel_tenant_redeem
    check previous-role-sessions panel_account_isolation
    check prepare-current-core-for-upgrade panel_upgrade_stage
    check checkpoint-prior-release panel_recovery_before_update
    check signed-update-failure-restores-installed-package panel_upgrade_fail
    check previous-databases-and-fresh-sessions panel_recovery_after_failed_update
    check retry-signed-update install_panel
    check updated-https-origins web_origins
    check hosted-site-after-recovery site_survives
    printf 'Panel rollback acceptance passed on %s %s (%s).\n' "$ID" "$VERSION_ID" "$arch"
    exit 0
fi
check optional-panel-disabled panel_unprovisioned
check tampered-binary-rejected reject_tampered_binary
check tampered-manifest-rejected reject_tampered_manifest
check normal-install install_panel
check apps-gateway-ready-before-first-mount panel_apps_first_activation
check distinct-https-origins-and-sockets web_origins
check existing-site-after-install site_survives
check provision-tenant-file-exports panel_file_fixtures
check worker-socket-activation activate_worker
check unprivileged-worker worker_health
check repeat-install install_panel
check origins-after-repeat-install web_origins
check worker-after-repeat-install worker_health
check publish-live-account-fixtures panel_account_fixtures
check named-admin-bootstrap-and-tenant-invitation panel_account_issue
check admin-redemption-requires-totp panel_admin_redeem
check tenant-invitation-is-single-use panel_tenant_redeem
check admin-login-and-role-isolation panel_account_isolation
check explicit-local-stack-binding-and-empty-inventory panel_admin_enrollment
check published-stack-health-and-ownership panel_admin_health
check stale-stack-companion-denies-until-republish panel_admin_companion_recovery
check operator-stack-origin-and-legacy-path-isolation panel_admin_isolation
check nginx-services-read-only-operator-and-tenant-boundaries panel_services_boundaries
check nginx-services-granted-preview-and-socket-peers panel_services_preview
check nginx-services-origin-csrf-and-totp-enforcement panel_services_authorization
check nginx-services-invalid-config-and-stale-include-review panel_services_stale
check nginx-services-observable-reload-and-replay panel_services_reload
check nginx-services-unmanaged-and-live-grant-revocation panel_services_withdraw
check nginx-services-offline-cli-recovery-and-cleanup panel_services_recover
check second-hosting-account-and-file-grants panel_file_accounts
check site-status-grants-and-unavailable-evidence panel_status_fixtures
check shared-site-backup-and-tenant-https-isolation panel_status_shared_backup
check site-status-revocation-reassignment-and-stale-receipt panel_status_reassign
check restore-site-status-fixtures panel_status_cleanup
check dns-attested-owner-and-published-zone-grant panel_dns_enrollment
check dns-authoritative-udp-tcp-and-apex-records panel_dns_external
check dns-live-withdrawal-reenrollment-and-stale-forms panel_dns_withdrawal
check dns-knot-publication-resume-and-retirement panel_dns_knot
check dns-edit-enrollment-and-tenant-boundaries panel_dns_edit_enroll
check dns-edit-reviewed-record-sets-and-served-answers panel_dns_edit_records_uat
check dns-edit-stale-review-and-revoked-grant panel_dns_edit_stale
check dns-edit-primary-and-secondary-convergence panel_dns_edit_secondaries
check dns-edit-interrupted-publication-resume-and-rollback panel_dns_edit_recovery
check dns-edit-fixture-cleanup panel_dns_edit_cleanup
check mail-tenant-route-with-managed-mail-absent panel_mail_absent
check authenticated-site-dashboard-and-read-only-files panel_file_routes
check worker-export-isolation panel_file_sandbox
check apps-gateway-and-tenant-origin-boundaries panel_apps_boundaries
check snappymail-dedicated-vhost-and-site-grant panel_deploy_fixtures
check snappymail-operator-staging-and-checksum panel_deploy_staging
check snappymail-shared-managed-app-capacity panel_deploy_capacity
check snappymail-host-bind-after-review panel_deploy_alias_denial
check snappymail-tenant-review-authority-and-nonempty-targets panel_deploy_denials
check snappymail-tenant-deployment-replay-and-served-release panel_deploy_publish
if [[ "$ID" == ubuntu ]]; then
    check apps-php-runtime-packages panel_apps_runtime_packages
    check apps-installed-php-routing panel_apps_fixtures
    check apps-published-grants-without-file-permissions panel_apps_publish
    check apps-tenant-visibility-and-pool-ownership panel_apps_visibility
    check apps-authorized-switch-and-stale-forms panel_apps_switch
    check apps-unhealthy-candidate-restores-running-route panel_apps_rollback
    check apps-live-withdrawal-and-independent-binding panel_apps_withdraw
fi
check read-only-admin-cannot-renew-tls panel_tls_readonly
check publish-dedicated-tls-target-and-verify-review panel_tls_fixtures
check tls-not-due-and-stale-review panel_tls_not_due
check tls-operation-lock-deduplication-and-served-replacement panel_tls_replace
check tls-gateway-outage-and-reconciliation panel_tls_reconcile
check tls-revocation-and-durable-root-audit panel_tls_revoke
check tenant-tls-renewal-served-certificate-replay-and-revocation panel_tls_tenant_renewal
check remove-tls-renewal-fixture panel_tls_cleanup
check operator-writable-workspace-opt-in panel_write_fixtures
check writable-browser-files-and-read-only-siblings panel_write_routes
check stale-revoked-and-disconnected-uploads panel_write_interrupted
if [[ -b "$panel_write_quota_device" ]]; then
    check ext4-kernel-byte-and-inode-quota-enforcement panel_write_quotas
fi
check remove-writable-workspace-fixture panel_write_cleanup
check file-access-reassignment-revokes-live-session-grants panel_file_reassign
check stack-health-revocation-keeps-account-sessions panel_admin_revoke
check hosting-account-manager-opt-in-and-role-boundaries panel_onboarding_boundaries
if [[ -b "$panel_write_quota_device" ]]; then
    check hosting-account-quota-filesystem-and-plans panel_onboarding_quota_fixture
    check hosting-account-authority-origin-csrf-and-mfa panel_onboarding_authorization
    check hosting-account-onboard-interrupt-and-resume panel_onboarding_resume
    check hosting-tenant-redemption-and-plan-limits panel_onboarding_tenant_and_plan
    check hosting-admin-contact-authority-and-stale-edit panel_onboarding_contacts
    check hosting-admin-site-pause-and-resume panel_onboarding_site_controls
    check hosting-account-suspension-and-reinstatement panel_onboarding_lifecycle
    check hosting-account-retention-and-recovery panel_onboarding_retention
    check hosting-account-prepare-independent-mailbox panel_onboarding_mail_fixture
    check mail-two-hosting-owners-and-independent-bindings panel_mail_fixtures
    check mail-live-cross-domain-alias-reassignment panel_mail_alias_move
    check mail-rotation-authority-csrf-and-origin panel_mail_authorization
    check mail-password-rotation-and-real-imap-isolation panel_mail_rotate
    check mail-disabled-revoked-and-recreated-mailbox panel_mail_withdrawal
    check mail-job-history-responses-and-journal-secrecy panel_mail_audit
    check hosting-account-offboard-revokes-active-and-pending-access panel_onboarding_offboard
    check hosting-account-independent-site-and-mail-controls panel_onboarding_service_controls
    check hosting-account-invitation-secrecy-and-manager-revocation panel_onboarding_audit
else
    printf 'SKIP hosting account lifecycle needs LEMPER_PANEL_UAT_QUOTA=1.\n'
    printf 'SKIP managed mailbox acceptance needs the hosting mail fixture (LEMPER_PANEL_UAT_QUOTA=1).\n'
fi
check accounts-survive-role-service-restarts panel_account_restart
check tenant-password-change-and-logout panel_tenant_password_and_logout
check recovery-invalidates-sessions-and-rotates-credentials panel_account_recovery
check unpublished-subject-loses-access panel_account_unpublish
check disable-invalidates-session-and-invitation panel_account_disable
check review-two-legacy-file-accounts panel_migration_setup
check migrate-registered-site-with-fresh-invitation panel_migration_site
check migrate-custom-storage-and-retire-file-route panel_migration_directory
check remove-panel lemperctl stack remove panel --yes
check routes-units-removed-and-site-preserved removed_origins
check legacy-file-route-stays-retired-after-removal panel_migration_preserved
if [[ "$ID" == ubuntu ]]; then
    check apps-routes-preserved-after-panel-removal panel_apps_preserved
fi
check root-audit-preserved-after-removal sha256sum --strict --check "$work/tls-audit.sha256"
check nginx-services-audit-preserved-after-removal sha256sum --strict --check --status "$services_work/audit.sha256"
if [[ -b "$panel_write_quota_device" ]]; then
    check offboarded-hosting-account-survives-panel-removal panel_onboarding_preserved
fi
check remove-migration-export-mounts panel_migration_cleanup
check remove-test-export-mounts panel_file_cleanup
if [[ -b "$panel_write_quota_device" ]]; then
    check remove-hosting-account-quota-fixture panel_onboarding_cleanup
fi
check runtime-still-without-go-or-bun runtime_tools_absent
printf 'Panel package acceptance passed on %s %s (%s).\n' "$ID" "$VERSION_ID" "$arch"

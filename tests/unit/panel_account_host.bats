#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'requires root in disposable Linux'
    base="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/validation.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/config.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/schema.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/nginx/site.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/publication.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-authority.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/account-host.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/account-host-site.sh"
    lemper_load_module services/hosting/quota
    lemper_load_module services/hosting/plans
    lemper_load_module runtime/site/state
    # shellcheck disable=SC2317,SC2329 # Called through the sourced host modules.
    lemper_panel_host_tree() { printf '%s\n' "$fixture_tree"; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced host modules.
    lemper_panel_host_nginx_dump() { fixture_nginx_dump; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced host modules.
    lemper_panel_host_site_reload() { fixture_site_reload; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced hosting modules.
    lemper_quota_mount() { echo 11111111-1111-1111-1111-111111111111; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced hosting modules.
    lemper_quota_read() { cat "$fixture_tree/quota"; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced hosting modules.
    lemper_hosting_user() { echo "$uid"; }
    # shellcheck disable=SC2317,SC2329 # Called through the sourced publication module.
    safe_webroot() {
        # The fixture owner exists only in the mocked NSS database.
        [[ "$2" == "$login" && "$(stat -c %u -- "$1")" == "$uid" ]] && realpath -e -- "$1"
    }
    fixture_tree=$(mktemp -d /tmp/lemper-panel-host.XXXXXXXX)
    login=panel-fixture
    uid=1000
    request=01234567890123456789012345678901
    other_request=ab234567890123456789012345678901
    domain=tenant.example
    mkdir -p "$fixture_tree/home" "$fixture_tree/etc/lemper/hosting/plans" "$fixture_tree/etc/nginx/sites-available" \
        "$fixture_tree/etc/nginx/sites-enabled" "$fixture_tree/var/lib"
    install -d -m 0700 "$fixture_tree/var/lib/lemper-panel-accounts"
    chmod 0711 "$fixture_tree"
    touch "$fixture_tree/etc/nginx/nginx.conf"
    printf '1 256 1 100\n' > "$fixture_tree/etc/lemper/hosting/plans/small.conf"
    printf '5 512 5 200\n' > "$fixture_tree/etc/lemper/hosting/plans/large.conf"
    chmod 0600 "$fixture_tree/etc/lemper/hosting/plans/"*.conf
    printf '0 0 0 0 0 0\n' > "$fixture_tree/quota"
    printf 'root:x:0:0::/root:/bin/bash\n' > "$fixture_tree/passwd"
    printf 'root:x:0:\n' > "$fixture_tree/group"
    home="$fixture_tree/home/$login"
    workspace="$home/webapps/$domain"
    site="$workspace/public"
    claim="$fixture_tree/var/lib/lemper-panel-accounts/host/user-$login"
    marker="$fixture_tree/etc/lemper/sites/$domain.conf"
    available="$fixture_tree/etc/nginx/sites-available/$domain.conf"
    enabled="$fixture_tree/etc/nginx/sites-enabled/$domain.conf"
    assignment="$fixture_tree/etc/lemper/hosting/assignments/$login.conf"
}

teardown() {
    if [[ -n "${fixture_tree:-}" ]]; then rm -rf -- "$fixture_tree"; fi
}

findmnt() { printf '%s\n' "$fixture_tree/home"; }
error() { printf '%s\n' "$*" >&2; }
setquota() {
    [[ ! -e "$fixture_tree/fail-quota" ]] || return 1
    local blocks inodes
    read -r blocks inodes _ < "$fixture_tree/quota"
    if [[ -e "$fixture_tree/usage-race" && "$4" == 256 ]]; then blocks=257; fi
    printf '%s %s %s %s %s %s\n' "$blocks" "$inodes" "$3" "$4" "$5" "$6" > "$fixture_tree/quota"
    printf 'set\n' >> "$fixture_tree/quota-changes"
}
getent() {
    if [[ "$1" == -s ]]; then shift 2; fi
    [[ "$1" == passwd || "$1" == group ]] || return 3
    if [[ $# == 1 ]]; then cat "$fixture_tree/$1"; return; fi
    awk -F: -v key="$2" '$1 == key || $3 == key {print; found=1} END {if (!found) exit 2}' "$fixture_tree/$1"
}
groupadd() {
    [[ "$1" == -g && "$3" == -- ]] || return 1
    printf '%s:x:%s:\n' "$4" "$2" >> "$fixture_tree/group"
}
useradd() {
    if [[ "$1" == -D ]]; then echo CREATE_MAIL_SPOOL=no; return; fi
    [[ ! -e "$fixture_tree/fail-user" ]] || return 1
    [[ "$1 $2 $3 $4 $6 $8 ${10} ${12} ${14}" == '-M -N -l -g -u -d -s -c --' ]] || return 1
    printf '%s:x:%s:%s:%s:%s:%s\n' "${15}" "$7" "$5" "${13}" "$9" "${11}" >> "$fixture_tree/passwd"
}
id() {
    case "$1" in
        -G) echo "${test_groups:-$uid}" ;;
        -u) [[ "$2" == -- ]] && getent passwd "$3" | cut -d: -f3 ;;
        *) return 1 ;;
    esac
}
passwd() { printf '%s L 2026-11-01 0 99999 7 -1\n' "$3"; }
# shellcheck disable=SC2317,SC2329 # Called through the sourced host module.
sudo() { printf 'User %s is not allowed to run sudo on unit-test.\n' "$4"; }
fixture_nginx_dump() {
    [[ ! -e "$fixture_tree/invalid-nginx" ]] || return 1
    printf '# configuration file %s/etc/nginx/nginx.conf:\nhttp { }\n' "$fixture_tree"
    if [[ -f "$fixture_tree/extra-vhost" ]]; then
        printf '# configuration file %s/etc/nginx/conf.d/other.conf:\n' "$fixture_tree"
        cat "$fixture_tree/extra-vhost"
    fi
    if [[ -f "$enabled" ]]; then
        printf '# configuration file %s:\n' "$enabled"
        cat "$enabled"
    fi
}
fixture_site_reload() {
    printf 'reload\n' >> "$fixture_tree/reloads"
    [[ ! -e "$fixture_tree/fail-reload" ]]
}

@test "panel plans expose valid hard limits on quota-ready storage" {
    ln -s small.conf "$fixture_tree/etc/lemper/hosting/plans/link.conf"
    printf '0 0 0 0\n' > "$fixture_tree/etc/lemper/hosting/plans/invalid.conf"
    chmod 0600 "$fixture_tree/etc/lemper/hosting/plans/invalid.conf"
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [ "$output" = '[{"name":"large","disk_hard_kib":512,"inode_hard":200},{"name":"small","disk_hard_kib":256,"inode_hard":100}]' ]
    lemper_quota_mount() { return 1; }
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [ "$output" = '[]' ]
}

@test "panel plans use only the protected profile's canonical quota mount" {
    profile="$fixture_tree/etc/lemper/lemper.conf"
    printf 'HOSTING_QUOTA_MOUNT="/"\n' > "$profile"
    chmod 0600 "$profile"
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [ "$output" = '[]' ]
    printf 'HOSTING_QUOTA_MOUNT="/home"\n' > "$profile"
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [[ "$output" == *'"name":"small"'* ]]
    key="${profile%/*}/.config_key"
    printf 'disposable test fixture only\n' > "$key"
    chmod 0600 "$key"
    openssl enc -aes-256-cbc -a -md sha256 -pbkdf2 -pass "file:$key" -in "$profile" -out "$profile.enc"
    mv -- "$profile.enc" "$profile"
    chmod 0600 "$profile"
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [[ "$output" == *'"name":"small"'* ]]
    chmod 0644 "$profile"
    run lemper_panel_account_plans
    [ "$status" -eq 0 ]
    [ "$output" = '[]' ]
}

@test "panel user resumes only the request that reserved its interrupted account" {
    touch "$fixture_tree/fail-user"
    run lemper_panel_account_user "$login" small "$request"
    [ "$status" -eq 1 ]
    [ "$(cat "$claim")" = "1 $request $uid" ]
    [ "$(getent group "$uid")" = "lp-${request:0:29}:x:$uid:" ]
    rm -- "$fixture_tree/fail-user"
    run lemper_panel_account_user "$login" small "$other_request"
    [ "$status" -eq 4 ]
    run lemper_panel_account_user "$login" small "$request"
    [ "$status" -eq 0 ]
    [ "$output" = "$uid" ]
    [ "$(stat -c '%u:%g:%a' "$home" "$home/webapps")" = $'0:0:711\n0:0:711' ]
    lemper_panel_account_verify_user "$login" "$uid" "$request"
    run lemper_panel_account_verify_user "$login" "$uid" "$other_request"
    [ "$status" -eq 4 ]
}

@test "panel user rejects existing accounts, existing homes and privileged drift" {
    printf '%s:x:%s:%s::/home/%s:/bin/bash\n' "$login" "$uid" "$uid" "$login" >> "$fixture_tree/passwd"
    run lemper_panel_account_user "$login" small "$request"
    [ "$status" -eq 4 ]
    [ ! -e "$claim" ]
    sed -i '/^panel-fixture:/d' "$fixture_tree/passwd"
    ln -s "$fixture_tree" "$home"
    run lemper_panel_account_user "$login" small "$request"
    [ "$status" -eq 4 ]
    rm -- "$home"
    lemper_panel_account_user "$login" small "$request" >/dev/null
    test_groups="$uid 27" run lemper_panel_account_verify_user "$login" "$uid" "$request"
    [ "$status" -eq 4 ]
    sudo() { printf 'User %s may run the following commands:\n    (ALL) ALL\n' "$4"; }
    run lemper_panel_account_verify_user "$login" "$uid" "$request"
    [ "$status" -eq 4 ]
}

@test "panel plan recovers an interrupted assignment and preserves its baseline" {
    lemper_panel_account_user "$login" small "$request" >/dev/null
    touch "$fixture_tree/fail-quota"
    run lemper_panel_account_plan "$login" "$uid" small
    [ "$status" -eq 1 ]
    [[ "$(cat "$assignment")" == *' 0 0 0 0 0 0 0 0 1 256 1 100 pending' ]]
    rm -- "$fixture_tree/fail-quota"
    run lemper_panel_account_plan "$login" "$uid" large
    [ "$status" -eq 4 ]
    # The kernel update can have completed before the final metadata write.
    printf '0 0 1 256 1 100\n' > "$fixture_tree/quota"
    run lemper_panel_account_plan "$login" "$uid" small
    [ "$status" -eq 0 ]
    [ ! -e "$fixture_tree/quota-changes" ]
    run lemper_panel_account_plan "$login" "$uid" large
    [ "$status" -eq 0 ]
    [[ "$(cat "$assignment")" == *' 0 0 0 0 1 256 1 100 5 512 5 200 active' ]]
}

@test "panel plan rejects quota under disk or inode usage and unexpected external changes" {
    lemper_panel_account_user "$login" large "$request" >/dev/null
    lemper_panel_account_plan "$login" "$uid" large
    for usage in '257 4' '128 101'; do
        printf '%s 5 512 5 200\n' "$usage" > "$fixture_tree/quota"
        run lemper_panel_account_plan "$login" "$uid" small
        [ "$status" -eq 4 ]
    done
    printf '1 1 5 511 5 200\n' > "$fixture_tree/quota"
    run lemper_panel_account_plan "$login" "$uid" small
    [ "$status" -eq 4 ]
    [ "$(wc -l < "$fixture_tree/quota-changes")" -eq 1 ]
}

@test "panel plan restores the previous plan if concurrent writes exceed the new hard limit" {
    lemper_panel_account_user "$login" large "$request" >/dev/null
    lemper_panel_account_plan "$login" "$uid" large
    touch "$fixture_tree/usage-race"
    run lemper_panel_account_plan "$login" "$uid" small
    [ "$status" -eq 4 ]
    [[ "$(cat "$assignment")" == '1 large '* ]] && [[ "$(cat "$assignment")" == *' active' ]]
    [ "$(cat "$fixture_tree/quota")" = '257 0 5 512 5 200' ]
}

@test "panel preflight rejects a conflicting active hostname before provisioning a login" {
    printf 'server { server_name ".example"; }\n' > "$fixture_tree/extra-vhost"
    run lemper_panel_account_preflight "$login" "$domain"
    [ "$status" -eq 4 ]
    [ ! -e "$claim" ]
    rm -- "$fixture_tree/extra-vhost"
    touch "$fixture_tree/invalid-nginx"
    run lemper_panel_account_preflight "$login" "$domain"
    [ "$status" -eq 0 ]
    [ ! -e "$claim" ]
}

@test "panel site resumes without touching uploaded data after a reload failure" {
    printf '1 256 1 100 sites=1\n' > "$fixture_tree/etc/lemper/hosting/plans/small.conf"
    lemper_panel_account_user "$login" small "$request" >/dev/null
    lemper_panel_account_plan "$login" "$uid" small
    touch "$fixture_tree/invalid-nginx"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 1 ]
    [ ! -e "$site" ]
    rm -- "$fixture_tree/invalid-nginx"
    touch "$fixture_tree/fail-reload"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 1 ]
    [ "$(stat -c '%u:%g:%a' "$site")" = "$uid:$uid:755" ]
    [ "$(stat -c '%u:%g:%a' "$workspace" "$workspace/private")" = $'0:0:711\n'"$uid:$uid:700" ]
    printf 'existing data\n' > "$site/index.html"
    rm -- "$fixture_tree/fail-reload"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 0 ]
    [ "$output" = "$site" ]
    [ "$(cat "$site/index.html")" = 'existing data' ]
    grep -Fxq 'RUNTIME=static' "$marker"
    grep -Fxq '    disable_symlinks on;' "$available"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$fixture_tree/reloads")" -eq 2 ]
}

@test "panel site rejects another vhost, symlinked root and unrelated ownership" {
    lemper_panel_account_user "$login" small "$request" >/dev/null
    lemper_panel_account_plan "$login" "$uid" small
    printf 'server { server_name ignored.example\n  "TENANT.EXAMPLE"; }\n' > "$fixture_tree/extra-vhost"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 4 ]
    [ ! -e "$available" ]
    rm -- "$fixture_tree/extra-vhost"
    ln -s "$fixture_tree/home" "$workspace"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 4 ]
    rm -- "$workspace"
    printf 'server { server_name %s; }\n' "$domain" > "$available"
    mkdir -p "${marker%/*}"
    printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=%s\nOWNER=other\nWEBROOT=%s\n' "$domain" "$site" > "$marker"
    chmod 0600 "$marker"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 4 ]
    [ ! -e "$enabled" ]
}

@test "panel site can enroll an independently registered active site of the exact same owner" {
    lemper_panel_account_user "$login" small "$request" >/dev/null
    lemper_panel_account_plan "$login" "$uid" small
    install -d -m 0711 "$workspace"
    install -d -m 0755 -o "$uid" -g "$uid" "$site"
    LEMPER_SITE_STATE_DIR="${marker%/*}" lemper_site_record "$domain" "$login" "$site" php@8.4 false
    printf 'server {\n  server_name %s;\n  root %s;\n}\n' "$domain" "$site" > "$available"
    ln -s "../sites-available/$domain.conf" "$enabled"
    run lemper_panel_account_site "$login" "$uid" "$domain" "$request"
    [ "$status" -eq 0 ]
    [ "$output" = "$site" ]
    [ ! -e "$fixture_tree/reloads" ]
    grep -Fxq 'RUNTIME=php@8.4' "$marker"
}

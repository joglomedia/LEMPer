#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 ]] || skip "tests root ownership on disposable Linux"
    base=$(cd -- "$BATS_TEST_DIRNAME/../.." && pwd)
    . "$base/lib/core/security.sh"
    . "$base/lib/core/execution.sh"
    . "$base/lib/services/tools/legacy-filemanager.sh"
    tree="$BATS_TEST_TMPDIR/host"
    html="$tree/usr/share/nginx/html"
    app="$html/lcp/filemanager"
    plugins="$tree/etc/lemper/cli-plugins"
    nginx_dir="$tree/etc/nginx"
    vhost="$nginx_dir/sites-available/default"
    marker="$nginx_dir/lemper-admin.d/filemanager-retired.conf"
    mkdir -p "$html/lcp" "$plugins" "$nginx_dir/sites-available" "$nginx_dir/sites-enabled"
    error() { printf '%s\n' "$*" >&2; }
    DRYRUN=false
}

fixture_admin() {
    sed '/include \/etc\/nginx\/lemper-admin\.d\//d' "$base/etc/nginx/sites-available/default" > "$vhost"
    ln -s ../sites-available/default "$nginx_dir/sites-enabled/00-default"
    lemper_panel_migration_ready() { [[ -f "$tree/ready" ]]; }
    lemper_legacy_nginx() {
        case "$2" in
            dump)
                printf '# configuration file /etc/nginx/sites-enabled/00-default:\n'
                cat "$vhost" ;;
            test) [[ ! -f "$tree/invalid" ]] ;;
            reload)
                printf 'reload\n' >> "$tree/reloads"
                [[ ! -f "$tree/reject" ]] ;;
        esac
    }
}

@test "fresh file manager publishes the verified entrypoint with no usable credential or privileged helper" {
    printf 'exit 1\n' > "$plugins/lemper-tfm"
    lemper_legacy_filemanager_install "$tree"
    [[ ! -e "$plugins/lemper-tfm" && ! -e "$app/adduser-tfm.sh" ]]
    cmp -s "$app/config/auth.php" <(printf '%s\n' '<?php' 'return [' '];')
    [[ "$(stat -c '%U %G %a' "$app/config/auth.php")" == 'root www-data 640' ]]
    [[ "$(sha256sum < "$app/index.php")" == 'd1e34b290a2c970b6e0f1cb7d718f69520683b750be06c6130d73a7fba0ab9b2 '* ]]
    lemper_legacy_entrypoint_verified "$app/index.php" hardened
    [[ -s "$app/translation.json" && -s "$app/LICENSE" ]]
    before=$(stat -c %i "$app/index.php")
    lemper_legacy_filemanager_install "$tree"
    [[ "$(stat -c %i "$app/index.php")" == "$before" ]]
}

@test "refresh atomically replaces stock code and preserves custom configuration and owner storage" {
    lemper_legacy_filemanager_install "$tree"
    tar -xOzf "$base"/share/tools/tinyfilemanager-*.tar.gz index.php > "$app/index.php"
    lemper_legacy_entrypoint_verified "$app/index.php"
    run lemper_legacy_entrypoint_verified "$app/index.php" hardened
    [[ "$status" != 0 ]]
    chgrp www-data "$app/index.php"
    chmod 0640 "$app/index.php"
    printf 'opaque PHP configuration\n' > "$app/config/auth.php"
    printf 'opaque data\n' > "$app/translation.json"
    printf 'exit 99\n' > "$app/adduser-tfm.sh"
    mkdir -p "$app/storage/tenant"
    chown 12345:12345 "$app/storage/tenant"
    printf 'preserved\n' > "$app/storage/tenant/file"
    ln -s "$tree" "$app/storage/tenant/link"
    cfg=$(stat -c '%i:%u:%g:%a' "$app/config/auth.php")
    storage=$(stat -c '%i:%u:%g:%a' "$app/storage/tenant")
    old=$(stat -c %i "$app/index.php")
    lemper_web_tools_tree_safe "$html"
    lemper_legacy_filemanager_install "$tree"
    [[ "$(stat -c %i "$app/index.php")" != "$old" ]]
    [[ "$(stat -c '%U:%G:%a' "$app/index.php")" == root:www-data:640 ]]
    [[ "$(stat -c '%i:%u:%g:%a' "$app/config/auth.php")" == "$cfg" && "$(cat "$app/config/auth.php")" == 'opaque PHP configuration' ]]
    [[ "$(cat "$app/translation.json")" == 'opaque data' ]]
    [[ "$(stat -c '%i:%u:%g:%a' "$app/storage/tenant")" == "$storage" && -L "$app/storage/tenant/link" ]]
    [[ ! -e "$plugins/lemper-tfm" ]]
    printf 'custom entrypoint with operator-managed accounts\n' > "$app/index.php"
    run lemper_legacy_filemanager_install "$tree"
    [[ "$status" != 0 && "$(cat "$app/index.php")" == 'custom entrypoint with operator-managed accounts' ]]
}

@test "a corrupt release artifact, linked config or dry run cannot replace the entrypoint or publish a partial fresh app" {
    local copy="$BATS_TEST_TMPDIR/copy"
    mkdir -p "$copy/lib/services/tools" "$copy/share/tools"
    cp "$base/lib/services/tools/legacy-filemanager.sh" "$copy/lib/services/tools/"
    cp "$base/share/tools"/tinyfilemanager-*.tar.gz "$copy/share/tools/"
    . "$copy/lib/services/tools/legacy-filemanager.sh"
    DRYRUN=true lemper_legacy_filemanager_install "$tree"
    [[ ! -e "$app" ]]
    archive=("$copy/share/tools/"*.tar.gz)
    printf 'changed' >> "${archive[0]}"
    run lemper_legacy_filemanager_install "$tree"
    [[ "$status" != 0 && ! -e "$app" ]]
    . "$base/lib/services/tools/legacy-filemanager.sh"
    lemper_legacy_filemanager_install "$tree"
    printf 'keep\n' > "$app/index.php"
    mv "$app/config/auth.php" "$app/config/other.php"
    ln -s other.php "$app/config/auth.php"
    run lemper_legacy_filemanager_install "$tree"
    [[ "$status" != 0 && "$(cat "$app/index.php")" == keep ]]
}

@test "the shared web tree guard protects sibling tools and PHP config while allowing tenant storage" {
    lemper_legacy_filemanager_install "$tree"
    mkdir -p "$app/storage/tenant" "$html/lcp/dbadmin"
    chown 12345:12345 "$app/storage/tenant"
    touch "$app/storage/tenant/file"
    lemper_web_tools_tree_safe "$html"
    ln -s ../filemanager/storage/tenant/file "$html/lcp/dbadmin/index.php"
    run lemper_web_tools_tree_safe "$html"
    [[ "$status" != 0 ]]
    rm "$html/lcp/dbadmin/index.php"
    chown 12345:12345 "$html/lcp/dbadmin"
    run lemper_web_tools_tree_safe "$html"
    [[ "$status" != 0 ]]
    chown root:root "$html/lcp/dbadmin"
    chown 12345:12345 "$app/config"
    run lemper_web_tools_tree_safe "$html"
    [[ "$status" != 0 ]]
}

@test "old active vhost is backported only after cohort readiness and retired refresh leaves even a missing app alone" {
    fixture_admin
    cp "$vhost" "$tree/before"
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 && ! -e "$marker" && ! -e "$tree/reloads" ]]
    cmp "$vhost" "$tree/before"
    touch "$tree/ready"
    lemper_panel_migration_retire_route "$tree"
    cmp "$vhost" "$base/etc/nginx/sites-available/default"
    [[ -L "$nginx_dir/sites-enabled/00-default" ]]
    cmp "$marker" <(lemper_legacy_route_policy)
    lemper_panel_migration_retire_route "$tree"
    [[ "$(wc -l < "$tree/reloads")" -eq 2 ]]
    lemper_legacy_filemanager_install "$tree"
    [[ ! -e "$app" ]]
    mkdir -p "$app/config" "$app/storage/tenant"
    printf 'keep\n' > "$app/storage/tenant/file"
    lemper_legacy_filemanager_install "$tree"
    [[ ! -e "$app/index.php" && "$(cat "$app/storage/tenant/file")" == keep ]]
}

@test "validation and reload errors restore the pre-upgrade active vhost without disturbing already retired hosts" {
    fixture_admin
    touch "$tree/ready"
    cp "$vhost" "$tree/before"
    for failure in invalid reject; do
        touch "$tree/$failure"
        run lemper_panel_migration_retire_route "$tree"
        [[ "$status" != 0 && ! -e "$marker" ]]
        cmp "$tree/before" "$vhost"
        rm "$tree/$failure"
    done
    lemper_panel_migration_retire_route "$tree"
    touch "$tree/reject"
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 ]]
    cmp "$marker" <(lemper_legacy_route_policy)
}

@test "retirement fails closed when the active graph contains only a different site" {
    fixture_admin
    touch "$tree/ready"
    sed -i 's|/usr/share/nginx/html;|/srv/unrelated;|g' "$vhost"
    cp "$vhost" "$tree/before"
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 && ! -e "$marker" && ! -e "$tree/reloads" ]]
    cmp "$vhost" "$tree/before"
}

@test "an unclassified admin credential scope blocks a partial cutover" {
    fixture_admin
    touch "$tree/ready"
    printf '%s\n' 'server {' '    root /usr/share/nginx/html;' '    location /other {' \
        '        auth_basic_user_file /etc/nginx/lemper-admin.htpasswd;' '    }' '}' >> "$vhost"
    cp "$vhost" "$tree/before"
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 && ! -e "$marker" && ! -e "$tree/reloads" ]]
    cmp "$vhost" "$tree/before"
}

@test "old HTTPS admin and its HTTP redirect are backported without changing the public SSL server" {
    fixture_admin
    sed '/include \/etc\/nginx\/lemper-admin\.d\//d' "$base/etc/nginx/sites-available/default-ssl" > "$vhost"
    cp "$vhost" "$tree/before"
    touch "$tree/ready"
    lemper_panel_migration_retire_route "$tree"
    [[ $(grep -Fc 'include /etc/nginx/lemper-admin.d/filemanager-*.conf;' "$vhost") == 2 ]]
    sed '/include \/etc\/nginx\/lemper-admin\.d\//d' "$vhost" | cmp - "$tree/before"
    awk '/^## LEMPer Web-based Administration/{exit} {print}' "$vhost" > "$tree/public"
    ! grep -q 'lemper-admin.d/' "$tree/public"
}

@test "an interrupted approved cutover retries the active config, checks readiness again, and keeps its deny" {
    fixture_admin
    touch "$tree/ready"
    lemper_legacy_nginx() {
        case "$2" in
            dump) printf '# configuration file /etc/nginx/sites-enabled/00-default:\n'; cat "$vhost" ;;
            test) return 0 ;;
            reload) kill -KILL "$BASHPID" ;;
        esac
    }
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 ]]
    cmp "$marker" <(lemper_legacy_route_policy)
    rm "$tree/ready"
    run lemper_panel_migration_retire_route "$tree"
    [[ "$status" != 0 ]]
    touch "$tree/ready"
    lemper_legacy_nginx() {
        case "$2" in
            dump) printf '# configuration file /etc/nginx/sites-enabled/00-default:\n'; cat "$vhost" ;;
            test) return 0 ;;
            reload) touch "$tree/reloaded" ;;
        esac
    }
    lemper_panel_migration_retire_route "$tree"
    [[ -f "$tree/reloaded" && $(grep -Fc 'include /etc/nginx/lemper-admin.d/filemanager-*.conf;' "$vhost") == 1 ]]
    [[ ! -e "${marker%/*}/.filemanager-retirement" ]]
}

@test "native validation accepts only root-protected main files, prefixes and fixed service globals" {
    local -a flags=()
    touch "$nginx_dir/nginx.conf" "$nginx_dir/other.conf"
    lemper_legacy_nginx_options "$tree" 'nginx: master process /usr/sbin/nginx -p /etc/nginx/ -c /etc/nginx/other.conf -g daemon on; master_process on;' flags
    [[ "${flags[*]}" == '-c /etc/nginx/other.conf -p /etc/nginx -g daemon on; master_process on;' ]]
    run lemper_legacy_nginx_options "$tree" 'nginx: master process nginx -g worker_processes 3;' flags
    [[ "$status" != 0 ]]
    run lemper_legacy_nginx_options "$tree" 'nginx: master process nginx -p /tmp/' flags
    [[ "$status" != 0 ]]
    run lemper_legacy_nginx_options "$tree" 'nginx: master process nginx -c /tmp/other.conf' flags
    [[ "$status" != 0 ]]
    chmod 0666 "$nginx_dir/other.conf"
    run lemper_legacy_nginx_options "$tree" 'nginx: master process nginx -c /etc/nginx/other.conf' flags
    [[ "$status" != 0 ]]
    ln -s nginx.conf "$nginx_dir/link.conf"
    run lemper_legacy_nginx_options "$tree" 'nginx: master process nginx -c /etc/nginx/link.conf' flags
    [[ "$status" != 0 ]]
}

@test "a root PID running another executable cannot identify the Nginx service or authorize its reload" {
    local other="$BASHPID" route_instance=fixture-master
    systemctl() {
        case "$1" in show) printf '%s\n' "$other" ;; reload) touch "$tree/signalled" ;; esac
    }
    run lemper_legacy_nginx_instance
    [[ "$status" != 0 ]]
    run lemper_legacy_nginx_reload
    [[ "$status" != 0 && ! -e "$tree/signalled" ]]
}

@test "worker replacement reports successful rollback from the failing transaction's EXIT trap" {
    local route_instance=123:fixture
    lemper_legacy_nginx_instance() { printf '%s\n' "$route_instance"; }
    lemper_legacy_nginx_workers() {
        if [[ -f "$tree/signalled" ]]; then echo 222; else echo 111; fi
    }
    systemctl() { touch "$tree/signalled"; }
    (trap 'if lemper_legacy_nginx_reload; then touch "$tree/reverted"; fi' EXIT; exit 1) || :
    [[ -e "$tree/reverted" ]]
}

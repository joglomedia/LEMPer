#!/usr/bin/env bash
# Sourced by nginx_cache_operator.sh after its disposable fixture checks.
# shellcheck disable=SC2154 # The operator fixture supplies the paths and PHP service.

function panel_wordpress_cache_fixture() {
    local wp=/var/www/cache-uat/wordpress name=cachewp kind=wordpress
    local pool="/etc/php/$php/fpm/pool.d/cachewp.conf" socket="/run/php/php$php-cachewp.sock" file
    local archive=/artifacts/wordpress.tar.gz
    useradd -U -u 14020 -M -d "$wp" "$name"
    useradd -U -u 14021 -M cachepeer
    tar -xzf "$archive" -C /var/www/cache-uat
    unzip -q /artifacts/nginx-helper.zip -d "$wp/wp-content/plugins"
    unzip -q /artifacts/autoptimize.zip -d "$wp/wp-content/plugins"
    install -d -m 0755 "$wp/wp-content/mu-plugins" "$wp/wp-content/uploads" "$wp/wp-content/themes/cache-fixture"
    cp -a "$source_root/share/wordpress/mu-plugins/." "$wp/wp-content/mu-plugins/"
    cat >"$wp/wp-content/themes/cache-fixture/style.css" <<'CSS'
/* Theme Name: Cache Fixture */
CSS
    cat >"$wp/wp-content/themes/cache-fixture/index.php" <<'PHP'
<!doctype html>
<html lang="en"><head><meta charset="UTF-8"><title>Cache fixture</title>
<?php $style = get_option('cache_fixture_updated') ? 'updated.css' : 'original.css'; ?>
<link rel="stylesheet" href="<?php echo esc_url(get_stylesheet_directory_uri() . '/' . $style); ?>">
</head><body>
<?php while (have_posts()) { the_post(); the_content(); } ?>
</body></html>
PHP
    printf 'body { color: #123456; }\n' >"$wp/wp-content/themes/cache-fixture/original.css"
    printf 'body { color: #654321; }\n' >"$wp/wp-content/themes/cache-fixture/updated.css"
    chown -R "$name:$name" "$wp"
    systemctl start mariadb.service
    mariadb <<'SQL'
CREATE DATABASE cachefixture;
CREATE USER 'cachefixture'@'localhost' IDENTIFIED BY 'cachefixture-only-password';
GRANT ALL ON cachefixture.* TO 'cachefixture'@'localhost';
SQL
    cat >"$wp/wp-config.php" <<'PHP'
<?php
define('DB_NAME', 'cachefixture');
define('DB_USER', 'cachefixture');
define('DB_PASSWORD', 'cachefixture-only-password');
define('DB_HOST', 'localhost');
define('WP_HOME', 'http://wp.cache.test');
define('WP_SITEURL', 'http://wp.cache.test');
define('DISABLE_WP_CRON', true);
define('WP_DEFAULT_THEME', 'cache-fixture');
define('LEMPER_CACHE_SITE_ID', 'wordpress');
define('LEMPER_CACHE_ASSET_SECONDS', 3600);
$table_prefix = 'wp_';
defined('ABSPATH') || define('ABSPATH', __DIR__ . '/');
require_once ABSPATH . 'wp-settings.php';
PHP
    chmod 0644 "$wp/wp-config.php"
    cat >"$pool" <<EOF
[$name]
user=$name
group=$name
listen=$socket
listen.owner=www-data
listen.group=www-data
pm=ondemand
pm.max_children=3
php_admin_value[open_basedir] = $wp:/var/lib/lemper-cache-wordpress/$kind:/run/lemper-cache-wordpress/$kind
EOF
    systemctl reload "$php_unit"
    wait_until test -S "$socket"
    cat >/etc/nginx/sites-available/wp.cache.test.conf <<EOF
server {
    listen 127.0.0.1:80;
    server_name wp.cache.test;
    root $wp;
    index index.php;
    include /etc/nginx/includes/wordpress_retained_assets.conf;
    #include /etc/nginx/includes/rules_fastcgi_cache.conf;
    location / { try_files \$uri \$uri/ /index.php?\$args; }
    location ~ \.php\$ {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:$socket;
        #include /etc/nginx/includes/fastcgi_cache.conf;
    }
    location @lemper_autoptimize_retained {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root/index.php;
        fastcgi_param LEMPER_AO_RETAIN 1;
        fastcgi_pass unix:$socket;
    }
}
EOF
    install -m 0644 "$source_root/etc/nginx/includes/wordpress_retained_assets.conf" /etc/nginx/includes/
    ln -s ../sites-available/wp.cache.test.conf /etc/nginx/sites-enabled/wp.cache.test.conf
    systemctl reload nginx
    lemper_load_module runtime/site/state
    lemper_site_record wp.cache.test "$name" "$wp" "php@$php" false
    cache enable wp.cache.test fastcgi
    install -d -m 0755 /var/lib/lemper-cache-wordpress/wordpress
    install -d -m 0555 /var/lib/lemper-cache-wordpress/wordpress/nginx-helper-empty
    install -d -m 0700 /var/lib/lemper/cache-operator/wordpress
    jq -n --arg site_id "$kind" --arg login "$name" --argjson uid "$(id -u "$name")" --argjson gid "$(id -g "$name")" \
        '{version:1,$site_id,generation:1,domain:"wp.cache.test",backend:"fastcgi",scheme:"http",port:80,
          warm_paths:["/article/","/"],wordpress:{$login,$uid,$gid}}' >/etc/lemper/cache-operator/wordpress.json
    chmod 0600 /etc/lemper/cache-operator/wordpress.json
    systemctl start lemper-cache-operator@wordpress.service
    wait_until test -S /run/lemper-cache-wordpress/wordpress/jobs.sock

    file="$work/wp-install.php"
    cat >"$file" <<'PHP'
<?php
define('WP_INSTALLING', true);
require '/var/www/cache-uat/wordpress/wp-load.php';
require_once ABSPATH . 'wp-admin/includes/upgrade.php';
add_filter('pre_wp_mail', '__return_true');
wp_install('Cache fixture', 'cacheadmin', 'cacheadmin@example.test', false, '', 'fixture-only-long-password');
PHP
    # The PHP driver itself contains synthetic fixture values and can be read
    # by the fixture account. The socket and journal stay outside the webroot.
    chmod 0755 "$work"
    chmod 0644 "$file"
    runuser -u "$name" -- php "$file"
    cat >"$work/wp-manage.php" <<'PHP'
<?php
require '/var/www/cache-uat/wordpress/wp-load.php';
wp_set_current_user(1);
if ($argv[1] === 'setup') {
    require_once ABSPATH . 'wp-admin/includes/plugin.php';
    update_option('permalink_structure', '/%postname%/');
    foreach (['nginx-helper/nginx-helper.php', 'autoptimize/autoptimize.php'] as $plugin) {
        $result = activate_plugin($plugin);
        if (is_wp_error($result)) {
            throw new RuntimeException($result->get_error_message());
        }
    }
    $id = wp_insert_post(['post_title' => 'Article', 'post_name' => 'article',
        'post_status' => 'publish', 'post_content' => 'WordPress original body']);
    update_option('cache_fixture_article', $id);
    update_site_option('rt_wp_nginx_helper_options', ['enable_purge' => 1, 'cache_method' => 'enable_fastcgi',
        'purge_method' => 'get_request', 'purge_page_on_mod' => 1, 'purge_homepage_on_edit' => 0,
        'purge_archive_on_edit' => 0, 'purge_feeds' => 0, 'purge_amp_urls' => 0]);
    get_role('administrator')->add_cap('Nginx Helper | Purge cache');
    update_option('autoptimize_cache_nogzip', 1);
    return;
}
if ($argv[1] === 'edit') {
    wp_update_post(['ID' => (int) get_option('cache_fixture_article'), 'post_content' => 'WordPress updated body']);
} elseif ($argv[1] === 'edit-silently') {
    $wpdb->update($wpdb->posts, ['post_content' => 'WordPress full purge body'], ['ID' => (int) get_option('cache_fixture_article')]);
    update_option('cache_fixture_updated', 1);
} elseif ($argv[1] === 'actionless') {
    add_filter('autoptimize_filter_speedupper', '__return_false');
    if (!autoptimizeCache::clearall(false)) {
        throw new RuntimeException('Autoptimize actionless clear did not finish');
    }
} elseif ($argv[1] === 'drain') {
    $prefix = $wpdb->esc_like('lemper_cache_event_') . '%';
    foreach ($wpdb->get_col($wpdb->prepare("SELECT option_name FROM {$wpdb->options} WHERE option_name LIKE %s", $prefix)) as $key) {
        $event = get_option($key);
        $event['next'] = 0; // Advance the fixture clock to the next cron attempt.
        update_option($key, $event, false);
    }
    do_action('lemper_cache_drain');
    echo wp_json_encode(get_option('lemper_cache_last_result', []));
}
PHP
    chmod 0644 "$work/wp-manage.php"
    runuser -u "$name" -- php "$work/wp-manage.php" setup
    # Exercise the real Helper hook while the worker is down, then retry its
    # saved request through the same PHP account after restarting the units.
    wait_until wordpress_page HIT 'WordPress original body'
    systemctl stop lemper-cache-operator@wordpress.{service,socket}
    runuser -u "$name" -- php "$work/wp-manage.php" edit
    wordpress_page HIT 'WordPress original body'
    systemctl start lemper-cache-operator@wordpress.service
    wait_until wordpress_page_after_drain 'WordPress updated body'
    response b /article/ HIT b-v1
    usermod -a -G "$name" cachepeer
    if runuser -u cachepeer -- curl -s --max-time 2 --unix-socket /run/lemper-cache-wordpress/wordpress/jobs.sock http://localhost/v1/jobs; then
        return 1
    fi
    printf 'PASS real WordPress edit survived a socket outage and refreshed the enrolled FastCGI page only\n'

    local bundle before nonce purge_link event id new_bundle
    wordpress_admin /wp-login.php
    wordpress_admin /wp-login.php --data-urlencode log=cacheadmin --data-urlencode 'pwd=fixture-only-long-password' \
        --data-urlencode testcookie=1 --data-urlencode redirect_to=http://wp.cache.test/wp-admin/
    wordpress_admin '/wp-admin/tools.php?page=lemper-cache'
    grep -Fq 'Latest cache job: verified' "$work/wp-body"
    nonce=$(sed -nE 's/.*var autoptimize_ajax_object = .*"nonce":"([a-f0-9]+)".*/\1/p' "$work/wp-body")
    [[ "$nonce" =~ ^[a-f0-9]{10}$ ]]
    wait_until wordpress_page HIT 'WordPress updated body' /
    runuser -u "$name" -- php "$work/wp-manage.php" edit-silently
    wordpress_page HIT 'WordPress updated body' /
    bundle=$(wordpress_stylesheet)
    wordpress_fetch "$bundle"
    grep -Fq '#123456' "$work/wp-body"
    wordpress_page HIT 'WordPress updated body'
    before=$(sha256sum /etc/nginx/sites-available/wp.cache.test.conf)
    wordpress_admin "/wp-admin/admin-ajax.php?action=autoptimize_delete_cache&nonce=$nonce"
    [[ $(<"$work/wp-body") == true ]]
    event=$(wordpress_cli option list --search='lemper_cache_event_*' --field=option_name)
    [[ "$event" =~ ^lemper_cache_event_[a-f0-9-]{36}$ ]]
    wordpress_cli option get "$event" --format=json | jq -e '.request.operation == "purge_site"' >/dev/null
    wordpress_fetch "$bundle"
    grep -Fq '#123456' "$work/wp-body"
    grep -iq '^Content-Type: text/css' "$work/wp-headers"
    [[ ! -e "$wp$bundle" ]]
    wait_until wordpress_page_after_drain 'WordPress full purge body'
    wait_until wordpress_page HIT 'WordPress full purge body' /
    new_bundle=$(wordpress_stylesheet)
    [[ "$new_bundle" != "$bundle" ]]
    wordpress_fetch "$new_bundle"
    grep -Fq '#654321' "$work/wp-body"
    [[ $(sha256sum /etc/nginx/sites-available/wp.cache.test.conf) != "$before" ]]
    response b /article/ HIT b-v1
    response b / HIT b-v1
    before=$(sha256sum /etc/nginx/sites-available/wp.cache.test.conf)
    runuser -u "$name" -- php "$work/wp-manage.php" actionless
    [[ $(sha256sum /etc/nginx/sites-available/wp.cache.test.conf) == "$before" ]]
    printf 'PASS Autoptimize dashboard clear queued one job, refreshed two pages, and retained the original CSS URL\n'

    wordpress_admin '/wp-admin/tools.php?page=lemper-cache'
    purge_link=$(sed -nE "s/.*id='wp-admin-bar-nginx-helper-purge-all'[^>]*><a[^>]*href='([^']*)'.*/\1/p" "$work/wp-body")
    purge_link=${purge_link//&#038;/\&}
    purge_link=${purge_link//&amp;/\&}
    [[ "$purge_link" == *'nginx_helper_action=purge'* && "$purge_link" == *'_wpnonce='* ]]
    wordpress_admin "${purge_link#http://wp.cache.test}"
    grep -Eq '^HTTP/[0-9.]+ 302 ' "$work/wp-headers"
    wait_until wordpress_page_after_drain 'WordPress full purge body'
    wordpress_cli nginx-helper purge-all
    wordpress_cli lemper-cache retry | jq -e '.state == "queued" or .state == "running"' >/dev/null
    wait_until wordpress_page_after_drain 'WordPress full purge body'
    id=$(wordpress_cli lemper-cache status | jq -er 'select(.state == "verified") | .job_id')
    printf 'PASS Nginx Helper dashboard and WP-CLI purges reached verified state without the panel\n'

    # Simulate a core ownership update before the operator replaces the binding.
    lemper_with_lock lemper_site_record wp.cache.test cachepeer "$wp" "php@$php" false
    [[ $(wordpress_worker "/v1/jobs/$id") == 403 ]]
    [[ $(wordpress_worker /v1/jobs --header 'Content-Type: application/json' --data \
        '{"request_id":"f34665e0-9385-4463-807c-47ba01401861","operation":"purge_site"}') == 403 ]]
    printf 'PASS a changed core owner revoked the old WordPress peer on both admission and status\n'
}

function wordpress_fetch() {
    curl --noproxy '*' -fsS --max-time 3 --resolve wp.cache.test:80:127.0.0.1 \
        -D "$work/wp-headers" -o "$work/wp-body" "http://wp.cache.test$1"
}

function wordpress_page() {
    wordpress_fetch "${3:-/article/}" && grep -iq "^X-FastCGI-Cache: $1" "$work/wp-headers" && grep -Fq "$2" "$work/wp-body"
}

function wordpress_stylesheet() {
    grep -Eo '/wp-content/cache/autoptimize/css/autoptimize_(single_)?[a-f0-9]{32}\.css' "$work/wp-body"
}

function wordpress_admin() {
    curl --noproxy '*' -fsS --max-time 15 --resolve wp.cache.test:80:127.0.0.1 \
        -b "$work/wp-cookies" -c "$work/wp-cookies" -D "$work/wp-headers" -o "$work/wp-body" "http://wp.cache.test$1" "${@:2}"
}

function wordpress_cli() {
    runuser -u cachewp -- php /artifacts/wp-cli.phar --path=/var/www/cache-uat/wordpress "$@"
}

function wordpress_worker() {
    runuser -u cachewp -- curl -sS --max-time 3 --unix-socket /run/lemper-cache-wordpress/wordpress/jobs.sock \
        -o /dev/null -w '%{http_code}' "http://localhost$1" "${@:2}"
}

function wordpress_page_after_drain() {
    local result
    result=$(runuser -u cachewp -- php "$work/wp-manage.php" drain) || return 1
    jq -e '.state == "verified"' <<< "$result" >/dev/null && wordpress_page HIT "$1"
}

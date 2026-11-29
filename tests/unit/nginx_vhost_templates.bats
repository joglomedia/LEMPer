#!/usr/bin/env bats
load env_helper

setup() {
    unit_setup
    # shellcheck source=lib/core/loader.sh
    source "$REAL_BASE_DIR/lib/core/loader.sh"
    lemper_load_module services/nginx/vhost
    export LEMPER_NGINX_DIR="$TEST_TMPDIR/nginx"
    cp -R "$REAL_BASE_DIR/etc/nginx" "$LEMPER_NGINX_DIR"
}

@test "registered sites, complete packages and legacy app includes compile together in Nginx" {
    local root="$LEMPER_NGINX_DIR" type domain file
    mkdir -p "$root/rendered" "$root/logs"
    while IFS='|' read -r type _; do
        domain="$type.example.test"
        file="$root/rendered/$domain.conf"
        lemper_nginx_render_site "$type" "$domain" "/srv/project with space" fixture 8.3 >"$file"
        [ "$(lemper_nginx_vhost_type "$file")" = "$type" ]
        grep -Fq "include /etc/nginx/site-apps/$domain/*.conf;" "$file"
        grep -Fq 'unix:/run/php/php8.3-fpm.fixture.sock;' "$file"
        if grep -Eq '@[A-Z_]+@' "$file"; then return 1; fi
    done < <(lemper_site_application_registry)
    SERVERNAME=wordpress-ms.example.test prepare_vhost_wpms >"$root/wpms.map"
    for type in roundcube mautic; do
        lemper_nginx_render_site "$type" "$type-package.example.test" /srv/project fixture 8.3 package \
            >"$root/rendered/$type-package.conf"
    done
    for type in boxbilling moodle wordpress-bwps wordpress-w3tc wordpress-wpsc; do
        printf 'server { server_name %s.example.test; include /etc/nginx/vhost/site_%s.conf; }\n' "$type" "$type" \
            >"$root/rendered/$type.conf"
    done
    find "$root/rendered" "$root/includes" "$root/vhost" -type f -exec sed -i \
        -e "s|/etc/nginx/|$root/|g" -e "s|/var/log/nginx/|$root/logs/|g" {} +
    sed -i "s|/etc/nginx/|$root/|g" "$root/wpms.map" "$root/fastcgi_cache"
    sed -i "s|/var/cache/nginx/fastcgi_cache|$root/cache|" "$root/includes/fastcgi_cache_path.conf"
    cat >"$root/check.conf" <<EOF
events {}
http {
    include $root/fastcgi_cache;
    include $root/fastcgi_https_map;
    include $root/includes/static_cache_map.conf;
    include $root/wpms.map;
    include $root/rendered/*.conf;
}
EOF
    nginx -t -c "$root/check.conf"
}

@test "routing survives a tooling-only update and preserves installed custom includes" {
    local root="$LEMPER_NGINX_DIR" conf="$TEST_TMPDIR/site"
    lemper_nginx_render_site codeigniter example.test '/srv/one & @ROOT@' alice 8.3 >"$conf"
    grep -Fq '/srv/one & @ROOT@/public";' "$conf"
    grep -Fq 'include /etc/nginx/vhost/apps/codeigniter.stub;' "$conf"
    grep -Fq 'location = /index.php {' "$conf"
    cp "$root/vhost/apps/default.stub" "$root/vhost/site_default.conf"
    lemper_nginx_render_site default example.test /srv/project alice 8.3 >"$conf"
    grep -Fq 'include /etc/nginx/vhost/apps/default.stub;' "$conf"
    printf 'add_header X-Site-Owner "@OWNER@";\n' >>"$root/vhost/apps/slim.stub"
    lemper_nginx_render_site slim example.test /srv/project alice 8.3 >"$conf"
    grep -Fq 'add_header X-Site-Owner "alice";' "$conf"
    rm -r "$root/vhost/apps"
    lemper_nginx_render_site default example.test /srv/project alice 8.3 >"$conf"
    grep -Fq 'include /etc/nginx/vhost/site_default.conf;' "$conf"
    lemper_nginx_render_site symfony example.test /srv/project alice 8.3 >"$conf"
    grep -Fq 'try_files $uri $uri/ /index.php$is_args$args;' "$conf"
    printf 'location / { try_files $uri =404; }\n' >"$root/vhost/site_symfony.conf"
    lemper_nginx_render_site symfony example.test /srv/project alice 8.3 >"$conf"
    grep -Fq 'include /etc/nginx/vhost/site_symfony.conf;' "$conf"
    printf '    include /etc/nginx/vhost/site_wordpress-ms.conf;\n' >"$conf"
    [ "$(lemper_nginx_vhost_type "$conf")" = wordpress-ms ]
    printf '    include /etc/nginx/vhost/apps/wordpress.stub;\n' >"$conf"
    [ "$(lemper_nginx_vhost_type "$conf")" = wordpress ]
    printf '@MISSING2@\n' >"$conf"
    if lemper_nginx_render_stub "$conf"; then return 1; fi
}

@test "cache edits round-trip a generated site and detect an unsupported app before writing" {
    local site="$LEMPER_NGINX_DIR/sites-available/example.test.conf"
    lemper_load_module services/nginx/features
    verify_vhost() { :; }
    sed_inplace() { sed -i "$@"; }
    sync_site_cors_includes() { :; }
    reload_nginx() { :; }
    lemper_nginx_render_site wordpress example.test /srv/wp fixture 8.3 >"$site"
    cp "$site" "$TEST_TMPDIR/before"
    enable_fastcgi_cache example.test
    grep -Fxq '        include /etc/nginx/includes/fastcgi_cache.conf;' "$site"
    disable_fastcgi_cache example.test
    cmp "$site" "$TEST_TMPDIR/before"
    lemper_nginx_render_site nextcloud example.test /srv/files fixture 8.3 >"$site"
    cp "$site" "$TEST_TMPDIR/before"
    if enable_fastcgi_cache example.test; then return 1; fi
    cmp "$site" "$TEST_TMPDIR/before"
}

@test "config-only Symfony provisioning keeps an existing public index and selects its document root" {
    local FRAMEWORK=symfony INSTALL_APP=false SERVERNAME=example.test USERNAME=fixture PHP_VERSION=8.3
    local WEBROOT="$TEST_TMPDIR/project" VHOST_FILE="$TEST_TMPDIR/site.conf"
    lemper_load_module services/site/skeletons
    runuser() {
        [[ "$1" == -u && "$2" == fixture && "$3" == -- ]] || return 1
        shift 3
        "$@"
    }
    mkdir -p "$WEBROOT/public"
    printf 'Existing site\n' >"$WEBROOT/public/index.html"
    lemper_site_setup_skeleton
    grep -Fxq 'Existing site' "$WEBROOT/public/index.html"
    grep -Fq "set \$root_path \"$WEBROOT/public\";" "$VHOST_FILE"
    [ ! -e "$WEBROOT/index.html" ]
}

@test "install preserves deployed routes and mount verification follows a compatibility include" {
    local shipped="$REAL_BASE_DIR/etc/nginx/vhost" target="$TEST_TMPDIR/installed/vhost"
    # shellcheck source=lib/services/nginx/configure.sh
    source "$REAL_BASE_DIR/lib/services/nginx/configure.sh"
    DRYRUN=true configure_nginx_vhost_files "$shipped" "$target"
    [ ! -e "$target" ]
    configure_nginx_vhost_files "$shipped" "$target"
    cmp "$shipped/apps/default.stub" "$target/apps/default.stub"
    printf 'location / { return 410; }\n' >"$target/site_default.conf"
    configure_nginx_vhost_files "$shipped" "$target"
    grep -Fxq 'location / { return 410; }' "$target/site_default.conf"
    lemper_load_module services/nginx/apps
    lemper_nginx_app_check_include "$LEMPER_NGINX_DIR/vhost/site_default.conf"
    printf '# local routing policy\n' >>"$LEMPER_NGINX_DIR/vhost/apps/default.stub"
    if lemper_nginx_app_check_include "$LEMPER_NGINX_DIR/vhost/site_default.conf"; then return 1; fi
}

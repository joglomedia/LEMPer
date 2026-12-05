#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

##
# Copy Nginx configuration files
##
function configure_nginx_files() {
    echo "Creating Nginx configuration..."

    local SOURCE_DIR="${1:-.}"

    # Pick the main config template that matches the server profile.
    local RESOURCE_PROFILE NGINX_CONF_SRC
    RESOURCE_PROFILE=$(detect_resource_profile)
    NGINX_CONF_SRC="${SOURCE_DIR}/etc/nginx/nginx.conf"

    if [[ "${RESOURCE_PROFILE}" == "micro" ]]; then
        NGINX_CONF_SRC="${SOURCE_DIR}/etc/nginx/nginx-lowend.conf"
    fi

    lemper_web_tools_tree_safe || return 1

    # Backup existing nginx.conf
    [[ -f /etc/nginx/nginx.conf ]] && run mv /etc/nginx/nginx.conf /etc/nginx/nginx.conf~

    # Copy main configuration files
    run cp -f "${NGINX_CONF_SRC}" /etc/nginx/nginx.conf
    info "Applied Nginx '${RESOURCE_PROFILE}' resource profile."
    run cp -f "${SOURCE_DIR}/etc/nginx/charset" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/cors" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/fastcgi_cache" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/fastcgi_https_map" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/fastcgi_params" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/proxy_cache" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/proxy_params" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/http_cloudflare_ips" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/http_proxy_ips" /etc/nginx/
    run cp -f "${SOURCE_DIR}/etc/nginx/upstream" /etc/nginx/

    # Copy configuration directories
    run cp -fr "${SOURCE_DIR}/etc/nginx/conf.d" /etc/nginx/
    run cp -fr "${SOURCE_DIR}/etc/nginx/includes" /etc/nginx/
    configure_nginx_cache_size "${RESOURCE_PROFILE}" /etc/nginx/includes/fastcgi_cache_path.conf || return 1
    configure_nginx_vhost_files "${SOURCE_DIR}/etc/nginx/vhost" /etc/nginx/vhost || return 1

    # Copy custom error pages and index
    [[ ! -d /usr/share/nginx/html ]] && run mkdir -p /usr/share/nginx/html/
    run cp -fr "${SOURCE_DIR}/share/nginx/html/error-pages" /usr/share/nginx/html/
    run cp -f "${SOURCE_DIR}/share/nginx/html/index.html" /usr/share/nginx/html/

    # Let's Encrypt acme challenge directory
    run mkdir -p /usr/share/nginx/html/.well-known/acme-challenge/
}

# A legacy site can include these files directly. Fill missing files on an
# existing host without replacing the routing policy of its running sites.
function configure_nginx_vhost_files() {
    local source="$1" target="$2" directory file relative
    for directory in "$target" "$target/apps" "$target/handlers" "$target/mounts"; do
        [[ ! -L "$directory" ]] || return 1
        [[ -d "$directory" ]] || run install -d -m 0755 -- "$directory" || return 1
    done
    for file in "$source"/{README.md,site.stub,site_*.conf,apps/*.stub,handlers/*.stub,mounts/*.stub}; do
        relative="${file#"$source"/}"
        [[ -f "$file" ]] || return 1
        [[ -e "$target/$relative" || -L "$target/$relative" ]] \
            || run install -m 0644 -- "$file" "$target/$relative" || return 1
    done
}

# Size the shared zone in the freshly installed template. Keep any additional
# site zones and the stock medium/large limits intact.
function configure_nginx_cache_size() {
    local profile="$1" file="$2" zone_size disk_limit
    case "$profile" in
        micro)
            zone_size=8m
            disk_limit=128m
            ;;
        small)
            zone_size=16m
            disk_limit=256m
            ;;
        *) return 0 ;;
    esac
    sed_inplace "s/keys_zone=LEMPERCACHE:100m max_size=1g /keys_zone=LEMPERCACHE:$zone_size max_size=$disk_limit /" "$file"
}

##
# Create Nginx directories
##
function configure_nginx_directories() {
    echo "Creating Nginx directories..."

    # Create cache directories
    [[ ! -d /var/cache/nginx/fastcgi_cache ]] && run mkdir -p /var/cache/nginx/fastcgi_cache
    [[ ! -d /var/cache/nginx/proxy_cache ]] && run mkdir -p /var/cache/nginx/proxy_cache

    # Create vhost directories
    [[ ! -d /etc/nginx/sites-available ]] && run mkdir -p /etc/nginx/sites-available
    [[ ! -d /etc/nginx/sites-enabled ]] && run mkdir -p /etc/nginx/sites-enabled
    [[ ! -d /etc/nginx/site-apps ]] && run mkdir -p /etc/nginx/site-apps

    # Create stream vhost directories (only when the stream module is usable).
    if "${NGX_STREAM:-false}"; then
        local STREAM_AVAILABLE=false

        if nginx -V 2>&1 | grep -q -- '--with-stream' \
            || { [[ -d /etc/nginx/modules-enabled ]] && grep -rqs "ngx_stream_module" /etc/nginx/modules-enabled; }; then
            STREAM_AVAILABLE=true
        fi

        if [[ "${STREAM_AVAILABLE}" == true ]]; then
            [[ ! -d /etc/nginx/streams-available ]] && run mkdir -p /etc/nginx/streams-available
            [[ ! -d /etc/nginx/streams-enabled ]] && run mkdir -p /etc/nginx/streams-enabled

            # Append stream config to nginx.conf
            if ! grep -q "streams-enabled" /etc/nginx/nginx.conf; then
                cat >>/etc/nginx/nginx.conf <<EOL

stream {
    # Load stream vhost configs.
    include /etc/nginx/streams-enabled/*;
}
EOL
            fi
        else
            warning "NGX_STREAM is enabled but the Nginx stream module is not available, skipping stream configuration."
        fi
    fi

    # Custom PHP tmp, opcache & sessions dir (outside the web root).
    run mkdir -p /var/lib/php/lemper/www-data/tmp
    run mkdir -p /var/lib/php/lemper/www-data/sessions
    run mkdir -p /var/lib/php/lemper/www-data/opcache
    run mkdir -p /var/lib/php/lemper/www-data/wsdlcache
    run chmod 700 /var/lib/php/lemper/www-data /var/lib/php/lemper/www-data/tmp \
        /var/lib/php/lemper/www-data/sessions /var/lib/php/lemper/www-data/opcache \
        /var/lib/php/lemper/www-data/wsdlcache
    run chown -hR www-data:www-data /var/lib/php/lemper/www-data

    # Fix cache ownership.
    [[ -d /var/cache/nginx ]] && run chown -hR www-data:www-data /var/cache/nginx
}

##
# Configure Nginx performance settings
##
function configure_nginx_performance() {
    echo "Customizing Nginx configuration..."

    # Get CPU count and resource profile.
    local CPU_CORES RESOURCE_PROFILE
    CPU_CORES=$(get_cpu_cores)
    RESOURCE_PROFILE=$(detect_resource_profile)

    # Adjust worker processes: one per core, a single worker on micro hosts.
    local WORKERS=${CPU_CORES}
    [[ "${RESOURCE_PROFILE}" == "micro" ]] && WORKERS=1

    sed_inplace "s/^worker_processes .*/worker_processes ${WORKERS};/" /etc/nginx/nginx.conf

    # Adjust worker connections based on CPU cores, capped by profile.
    local NGX_CONNECTIONS
    case ${CPU_CORES} in
        1) NGX_CONNECTIONS=1024 ;;
        2 | 3) NGX_CONNECTIONS=2048 ;;
        *) NGX_CONNECTIONS=4096 ;;
    esac

    case "${RESOURCE_PROFILE}" in
        micro) ((NGX_CONNECTIONS > 512)) && NGX_CONNECTIONS=512 ;;
        small) ((NGX_CONNECTIONS > 1024)) && NGX_CONNECTIONS=1024 ;;
        medium) ((NGX_CONNECTIONS > 2048)) && NGX_CONNECTIONS=2048 ;;
    esac

    sed_inplace "s/^\( *\)worker_connections .*/\1worker_connections ${NGX_CONNECTIONS};/" \
        /etc/nginx/nginx.conf

    # Shrink the open file cache on constrained hosts.
    local OFC_MAX
    case "${RESOURCE_PROFILE}" in
        micro) OFC_MAX=10000 ;;
        small) OFC_MAX=50000 ;;
        *) OFC_MAX=200000 ;;
    esac

    sed_inplace "s/open_file_cache max=[0-9]*/open_file_cache max=${OFC_MAX}/" /etc/nginx/nginx.conf

    # ETag: off hides inode metadata, on enables 304 revalidation for statics.
    local ETAG_VALUE="${NGINX_ETAG:-off}"
    [[ "${ETAG_VALUE}" == "on" || "${ETAG_VALUE}" == "off" ]] || ETAG_VALUE="off"
    sed_inplace "s/^etag .*/etag ${ETAG_VALUE};/" /etc/nginx/nginx.conf

    # Rewrite logging is opt-in because it requires a notice-level error log.
    if [[ "${NGINX_REWRITE_LOG:-false}" == true ]]; then
        sed_inplace "s|^\( *\)#rewrite_log on;|\1rewrite_log on;|" /etc/nginx/nginx.conf
        sed_inplace "s|^\( *\)error_log /var/log/nginx/error.log warn;|\1error_log /var/log/nginx/error.log notice;|" \
            /etc/nginx/nginx.conf
    fi

    # Configure rate limiting if enabled.
    if [[ "${NGINX_RATE_LIMITING:-false}" == true ]]; then
        sed_inplace "s|#limit_|limit_|g" /etc/nginx/nginx.conf
        sed_inplace "s|rate=10r/s|rate=${NGINX_RATE_LIMIT_REQUESTS:-10}r/s|g" /etc/nginx/nginx.conf
        # Apply the limits to every vhost via the shared security include.
        sed_inplace "s|^#limit_req zone=|limit_req zone=|" /etc/nginx/includes/rules_security.conf
        sed_inplace "s|^#limit_conn conn=|limit_conn conn=|" /etc/nginx/includes/rules_security.conf
    fi

    # Deny downloadable archives left in web roots when requested.
    if [[ "${DENY_ARCHIVE_FILES:-false}" == true ]]; then
        sed_inplace "s|^#include /etc/nginx/includes/rules_archives.conf;|include /etc/nginx/includes/rules_archives.conf;|" \
            /etc/nginx/includes/rules_restriction.conf
    fi

    # Enable Headers More if available
    if [[ "${NGX_HTTP_HEADERS_MORE:-false}" == true &&
        -f /etc/nginx/modules-enabled/50-mod-http-headers-more-filter.conf ]]; then
        sed_inplace "s|#more_set_headers|more_set_headers|g" /etc/nginx/nginx.conf
    fi

    # Enable Lua package path if available
    if [[ "${NGX_HTTP_LUA:-false}" == true &&
        -f /etc/nginx/modules-enabled/40-mod-http-lua.conf ]]; then
        sed_inplace "s|#lua_package_path|lua_package_path|g" /etc/nginx/nginx.conf
    fi

    # Configure FastCGI cache purge access
    configure_fastcgi_cache_access
}

##
# Configure FastCGI cache purge access
##
function configure_fastcgi_cache_access() {
    local ALLOWED_SERVER_IP
    ALLOWED_SERVER_IP=$(get_ip_private)

    sed_inplace "s|#allow\ SERVER_IPV4|allow\ ${ALLOWED_SERVER_IP}|g" /etc/nginx/includes/rules_fastcgi_cache.conf

    local ALLOWED_SERVER_IPV6
    ALLOWED_SERVER_IPV6=$(get_ipv6_private)

    if [[ -n "${ALLOWED_SERVER_IPV6}" ]]; then
        sed_inplace "s|#allow\ SERVER_IPV6|allow\ ${ALLOWED_SERVER_IPV6}|g" /etc/nginx/includes/rules_fastcgi_cache.conf
    fi
}

##
# Generate DH parameters for SSL
##
function generate_dh_params() {
    local DH_GROUP="${DH_PARAM_GROUP:-ffdhe2048}"
    local DH_LENGTH="${DH_GROUP#ffdhe}"
    local DH_FILE="/etc/nginx/ssl/dhparam-${DH_LENGTH}.pem"

    if [[ ! -f "${DH_FILE}" ]]; then
        echo "Generating DH parameters using the predefined ${DH_GROUP} group..."

        [[ ! -d /etc/nginx/ssl ]] && mkdir -p /etc/nginx/ssl
        # Named RFC 7919 groups avoid the expensive prime search of `openssl dhparam`.
        run openssl genpkey -genparam -algorithm DH -pkeyopt "group:${DH_GROUP}" -out "${DH_FILE}"
    fi

    sed_inplace "s|dhparam-[0-9]*\\.pem|dhparam-${DH_LENGTH}.pem|g" /etc/nginx/includes/ssl.conf
}

##
# Configure Nginx systemd service
##
function configure_nginx_systemd() {
    local SOURCE_DIR="${1:-.}"

    echo "Configuring Nginx systemd service..."

    # Init script
    if [[ ! -f /etc/init.d/nginx ]]; then
        run cp "${SOURCE_DIR}/etc/init.d/nginx" /etc/init.d/
        run chmod ugo+x /etc/init.d/nginx
    fi

    # Systemd service file
    [[ ! -f /lib/systemd/system/nginx.service ]] \
        && run cp "${SOURCE_DIR}/etc/systemd/nginx.service" /lib/systemd/system/

    # Enable service
    [[ ! -f /etc/systemd/system/multi-user.target.wants/nginx.service ]] \
        && run ln -s /lib/systemd/system/nginx.service \
            /etc/systemd/system/multi-user.target.wants/nginx.service

    # Reload daemon
    run systemctl daemon-reload
    run systemctl unmask nginx.service
    run systemctl enable nginx.service
}

##
# Configure default vhost
##
function configure_default_vhost() {
    local SOURCE_DIR="${1:-.}"
    local HOSTNAME_CERT_PATH="${2:-}"

    echo "Configuring default virtual host..."

    # Backup existing default vhost
    [[ -f /etc/nginx/sites-available/default ]] \
        && run mv /etc/nginx/sites-available/default /etc/nginx/sites-available/default~

    # Copy appropriate default vhost (SSL or non-SSL)
    if [[ -n "${HOSTNAME_CERT_PATH}" && -f "${HOSTNAME_CERT_PATH}/fullchain.pem" ]]; then
        run cp -f "${SOURCE_DIR}/etc/nginx/sites-available/default-ssl" /etc/nginx/sites-available/default
        sed_inplace "s|HOSTNAME_CERT_PATH|${HOSTNAME_CERT_PATH}|g" /etc/nginx/sites-available/default
    else
        run cp -f "${SOURCE_DIR}/etc/nginx/sites-available/default" /etc/nginx/sites-available/default
    fi

    # Enable default vhost
    [[ -f /etc/nginx/sites-enabled/default ]] && run unlink /etc/nginx/sites-enabled/default
    [[ -f /etc/nginx/sites-enabled/00-default ]] && run unlink /etc/nginx/sites-enabled/00-default
    run ln -s /etc/nginx/sites-available/default /etc/nginx/sites-enabled/00-default

    # Configure hostname
    local SERVER_IP
    SERVER_IP=$(get_ip)

    if [[ $(dig "${HOSTNAME}" +short 2>/dev/null) == "${SERVER_IP}" ]]; then
        sed_inplace "s/localhost.localdomain/${HOSTNAME}/g" /etc/nginx/sites-available/default
    else
        sed_inplace "s/localhost.localdomain/${SERVER_IP}/g" /etc/nginx/sites-available/default
    fi
}

##
# Configure optional HTTP/3 (QUIC) support.
##
function configure_http3() {
    if [[ "${NGINX_HTTP3:-false}" != true ]]; then
        return 0
    fi

    if ! nginx -V 2>&1 | grep -q -- '--with-http_v3_module'; then
        warning "NGINX_HTTP3 is enabled, but this Nginx build lacks --with-http_v3_module."
        warning "Use a source build with a QUIC-capable TLS library, or a package that includes the module."
        return 0
    fi

    if [[ "${DRYRUN:-false}" == true ]]; then
        info "HTTP/3 (QUIC) configuration enabled in dry run mode."
        return 0
    fi

    echo "Enabling HTTP/3 (QUIC)..."

    cat >/etc/nginx/includes/http3.conf <<'EOL'
# HTTP/3 (QUIC) settings, generated by LEMPer.
# Included in HTTPS server blocks; requires --with-http_v3_module.

listen 443 quic;
listen [::]:443 quic;
http3 on;
add_header Alt-Svc 'h3=":443"; ma=86400' always;
EOL

    if [[ -f /etc/nginx/sites-available/default ]]; then
        if grep -qE '^[[:space:]]*#include[[:space:]]+/etc/nginx/includes/http3\.conf;' \
            /etc/nginx/sites-available/default; then
            sed_inplace 's|^\( *\)#include /etc/nginx/includes/http3.conf;|\1include /etc/nginx/includes/http3.conf;|' \
                /etc/nginx/sites-available/default
        elif ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/includes/http3\.conf;' \
            /etc/nginx/sites-available/default; then
            sed_inplace "/^[[:space:]]*http2 on;/a\\    include /etc/nginx/includes/http3.conf;" \
                /etc/nginx/sites-available/default
        fi
    fi

    success "HTTP/3 (QUIC) enabled. UDP port 443 must be reachable through the firewall."
}

##
# Start or reload Nginx service
##
function start_nginx_service() {
    local SERVER_IP
    SERVER_IP=$(get_ip)

    echo "Starting Nginx HTTP server for ${HOSTNAME} (${SERVER_IP})..."

    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Nginx HTTP server installed in dry run mode."
        return 0
    fi

    if [[ $(pgrep -c nginx) -gt 0 ]]; then
        # Nginx is already running, reload
        if nginx -t 2>/dev/null >/dev/null; then
            run systemctl reload nginx
            success "Nginx HTTP server restarted successfully."
        else
            error "Nginx configuration test failed:"
            nginx -t
            return 1
        fi
    elif [[ -n $(command -v nginx) ]]; then
        # Start Nginx
        if nginx -t 2>/dev/null >/dev/null; then
            run systemctl start nginx

            if [[ $(pgrep -c nginx) -gt 0 ]]; then
                success "Nginx HTTP server started successfully."
            else
                info "Something went wrong with Nginx installation."
                return 1
            fi
        else
            error "Nginx configuration test failed:"
            nginx -t
            return 1
        fi
    else
        error "Nginx binary not found."
        return 1
    fi
}

##
# Add Nginx logrotate configuration
##
function add_nginx_logrotate() {
    echo "Configuring Nginx logrotate..."

    [[ -f /etc/logrotate.d/nginx ]] && run rm -f /etc/logrotate.d/nginx

    cat >/etc/logrotate.d/nginx <<'EOL'
/var/log/nginx/*.log {
    weekly
    rotate 12
    compress
    delaycompress
    missingok
    notifempty
    create 0640 www-data adm
    sharedscripts
    prerotate
        if [ -d /etc/logrotate.d/httpd-prerotate ]; then
            run-parts /etc/logrotate.d/httpd-prerotate;
        fi
    endscript
    postrotate
        invoke-rc.d nginx rotate >/dev/null 2>&1
    endscript
}
EOL

    run chmod 0644 /etc/logrotate.d/nginx
}

##
# Run all post-installation configuration
##
function configure_nginx_post_install() {
    local SOURCE_DIR="${1:-.}"
    local HOSTNAME_CERT_PATH="${2:-}"

    configure_nginx_files "${SOURCE_DIR}" || return 1
    configure_nginx_directories
    configure_nginx_performance
    generate_dh_params
    add_nginx_logrotate
    configure_nginx_systemd "${SOURCE_DIR}"
    configure_default_vhost "${SOURCE_DIR}" "${HOSTNAME_CERT_PATH}"
    configure_http3
    start_nginx_service
}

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

# Template sources travel with the versioned CLI, including on tooling-only updates.
function lemper_nginx_vhost_dir() {
    local file
    file=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    (cd -- "${file%/*}/../../../etc/nginx/vhost" && pwd -P)
}

# Replace @NAME@ in the source once. Values are literal, including Nginx
# variables, regex backslashes, ampersands and multiline directive blocks.
function lemper_nginx_render_stub() {
    local file="$1"
    shift
    (($# % 2 == 0)) || return 1
    awk '
        BEGIN {
            for (i=1; i<ARGC-1; i+=2) {
                values[ARGV[i]]=ARGV[i+1]
                delete ARGV[i]; delete ARGV[i+1]
            }
        }
        {
            rest=$0; line=""
            while (match(rest, /@[A-Z][A-Z0-9_]*@/)) {
                key=substr(rest, RSTART+1, RLENGTH-2)
                if (!(key in values)) {
                    print "Unknown Nginx stub token: " key > "/dev/stderr"; exit 1
                }
                line=line substr(rest, 1, RSTART-1) values[key]
                rest=substr(rest, RSTART+RLENGTH)
            }
            if ($0 !~ /@[A-Z][A-Z0-9_]*@/ || line rest !~ /^[[:space:]]*$/) print line rest
        }
    ' "$@" "$file"
}

# Honor installed operator-specific routing on hosts upgraded by tooling only.
function lemper_nginx_site_routes() {
    local type="$1" directory="$2" installed="${LEMPER_NGINX_DIR:-/etc/nginx}/vhost"
    local legacy="site_$type.conf"
    if [[ -f "$installed/$legacy" ]] && ! cmp -s "$directory/$legacy" "$installed/$legacy" \
        && ! cmp -s "$directory/apps/$type.stub" "$installed/$legacy"; then
        printf '    include /etc/nginx/vhost/%s;\n' "$legacy"
    elif [[ -f "$installed/apps/$type.stub" ]]; then
        printf '    include /etc/nginx/vhost/apps/%s.stub;\n' "$type"
    elif cmp -s "$directory/apps/$type.stub" "$installed/$legacy"; then
        printf '    include /etc/nginx/vhost/%s;\n' "$legacy"
    else
        # A tooling-only upgrade ships the stubs with the CLI, without installing them into Nginx.
        cat -- "$directory/apps/$type.stub"
    fi
}

function lemper_nginx_vhost_type() {
    awk '
        /^# LEMPer site type: [a-z0-9_-]+$/ { print $5; exit }
        $1 == "include" && $2 ~ /^\/etc\/nginx\/vhost\/(site_[a-z0-9_-]+\.conf|apps\/[a-z0-9_-]+\.stub);$/ {
            sub(/^.*\/(site_|apps\/)/,"",$2); sub(/\.(conf|stub);$/,"",$2); print $2; exit
        }
    ' "$1"
}

function lemper_nginx_document_root() {
    local type="$1" project="$2" mode="${3:-site}"
    case "$type" in
        laravel | lumen | codeigniter | symfony | slim | phalcon | phalcon-cli | phalcon-micro | phalcon-modules)
            printf '%s/public\n' "$project"
            ;;
        phplist) printf '%s/public_html/lists\n' "$project" ;;
        roundcube)
            [[ "$mode" != package ]] || project="$project/public_html"
            printf '%s\n' "$project"
            ;;
        *) printf '%s\n' "$project" ;;
    esac
}

function lemper_nginx_render_site() {
    local type="$1" domain="$2" root="$3" owner="$4" php="$5" mode="${6:-site}"
    local directory app="$type" rules routes fragment php_location='~ \.php$' php_params='' php_deny=''
    local index='index index.php index.html index.htm;' body_size=50m extra_mime='' entries setup script
    local security='include /etc/nginx/includes/rules_security.conf;'
    core_is_valid_fqdn "$domain" true && is_valid_username "$owner" && [[ "$php" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
    # The path is a quoted Nginx literal. Reject variable expansion and quote delimiters.
    [[ "$root" == /* && "$root" != *[[:cntrl:]]* && "$root" != *'"'* && "$root" != *'$'* && "$root" != *\\* ]] || return 1
    lemper_load_module services/site/applications || return 1
    lemper_site_application_spec "$type" >/dev/null || {
        printf 'Unknown Nginx site type: %s\n' "$type" >&2
        return 1
    }
    directory=$(lemper_nginx_vhost_dir) || return 1
    root=$(lemper_nginx_document_root "$type" "$root" "$mode") || return 1
    case "$type" in
        lumen) app=laravel ;;
        woocommerce) app=wordpress ;;
        phalcon-cli | phalcon-micro | phalcon-modules) app=phalcon ;;
    esac
    case "$app" in
        laravel | codeigniter | symfony)
            php_location='= /index.php'
            php_deny='    location ~* \.(?:php[0-9]*|phtml|phar)(?:/|$) {
        return 404;
    }'
            ;;
        phalcon) php_params='fastcgi_param APPLICATION_ENV production;' ;;
        drupal) php_location="~ '\.php$|^/update.php'" ;;
    esac
    case "$app:$mode" in
        mautic:package | roundcube:package)
            index='index index.php index.html;'
            if [[ "$app" == mautic ]]; then
                entries=index
                setup='^/(index\.php/)?installer(/|$)'
                script=index.php
            else
                entries='index|static'
                setup='^/installer\.php$'
                script=installer.php
            fi
            routes=$(lemper_nginx_site_routes "$app" "$directory") || return 1
            rules=$(lemper_nginx_render_stub "$directory/handlers/release.stub" ROUTES "$routes" \
                ENTRIES "$entries" SETUP "$setup" SETUP_SCRIPT "$script" PHP "$php" OWNER "$owner") || return 1
            ;;
        owncloud:* | snappymail:* | nextcloud:* | mybb:* | phplist:* | ojs:* | slim:* | xenforo:*)
            index='index index.php index.html;'
            body_size=512m
            if [[ "$app" == nextcloud ]]; then
                security=''
                index=''
                grep -Eq '[[:space:]]mjs[[:space:];]' /etc/nginx/mime.types 2>/dev/null || extra_mime+='text/javascript mjs; '
                grep -Eq '[[:space:]]wasm[[:space:];]' /etc/nginx/mime.types 2>/dev/null || extra_mime+='application/wasm wasm; '
                [[ -z "$extra_mime" ]] || extra_mime="types { $extra_mime }"
            fi
            fragment="${LEMPER_NGINX_DIR:-/etc/nginx}/vhost/apps/$app.stub"
            [[ -f "$fragment" ]] || fragment="$directory/apps/$app.stub"
            rules=$(lemper_nginx_render_stub "$fragment" EXTRA_MIME "$extra_mime" PHP "$php" OWNER "$owner") || return 1
            ;;
        *)
            routes=$(lemper_nginx_site_routes "$app" "$directory") || return 1
            rules=$(lemper_nginx_render_stub "$directory/handlers/php.stub" ROUTES "$routes" PHP_LOCATION "$php_location" \
                PHP_PARAMS "$php_params" PHP_DENY "$php_deny" PHP "$php" OWNER "$owner") || return 1
            ;;
    esac
    lemper_nginx_render_stub "$directory/site.stub" TYPE "$type" DOMAIN "$domain" ROOT "$root" \
        INDEX "$index" BODY_SIZE "$body_size" SECURITY "$security" APP_RULES "$rules"
}

function create_vhost_default() {
    [[ "${DRYRUN:-false}" != true ]] || return 0
    lemper_nginx_render_site "${FRAMEWORK:-default}" "$SERVERNAME" "$WEBROOT" "$USERNAME" "$PHP_VERSION"
}

# Compatibility entry points for callers supplying the legacy site context.
function create_vhost_drupal() { FRAMEWORK=drupal create_vhost_default; }
function create_vhost_laravel() { FRAMEWORK=laravel create_vhost_default; }
function create_vhost_phalcon() { FRAMEWORK=phalcon create_vhost_default; }

##
# Output Wordpress Multisite vHost header.
#
function prepare_vhost_wpms() {
    cat <<-EOL
# Operator-maintained hostname map for legacy WordPress Multisite media.
map \$http_host \$blogid {
    default 0;
    include /etc/nginx/wpms/${SERVERNAME}/*.conf;
}

EOL
}

##
# Output server block for HTTP to HTTPS redirection.
#
function redirect_http_to_https() {
    cat <<-EOL

# HTTP to HTTPS redirection
server {
    listen 80;
    listen [::]:80;

    server_name ${SERVERNAME};

    # Automatically redirect site to HTTPS protocol.
    return 301 https://\$server_name\$request_uri;
}
EOL
}

#!/usr/bin/env bash

# Run in disposable Debian/Ubuntu with nginx, libnginx-mod-http-cache-purge,
# php-cgi, curl and openssl. Both services listen only on loopback.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
nginx_pid='' php_pid=''
cleanup() {
    local pid
    for pid in "$nginx_pid" "$php_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    done
    rm -rf -- "$work"
}
trap cleanup EXIT
chmod 0755 "$work"
mkdir -p "$work"/{logs,www/wp-admin}
cat >"$work/www/index.php" <<'PHP'
<?php
header('Content-Type: text/plain');
if (str_starts_with($_SERVER['REQUEST_URI'], '/refresh/')) {
    header('Cache-Control: max-age=1');
    header('X-Origin-Generation: ' . hrtime(true));
}
if ($_SERVER['REQUEST_URI'] === '/private/') {
    header('Cache-Control: private, no-store');
}
echo $_SERVER['REQUEST_METHOD'], ' ', $_SERVER['REQUEST_URI'], '|', $_SERVER['QUERY_STRING'];
PHP
cp "$work/www/index.php" "$work/www/wp-login.php"
cp "$work/www/index.php" "$work/www/wp-admin/index.php"
cp "$work/www/index.php" "$work/www/xmlrpc.php"
cp -R "$root/etc/nginx" "$work/nginx"
# WP Super Cache can look for a static page before PHP handles the request.
mkdir -p "$work/nginx/site-apps/cache.test" "$work/www/supercache/static-page"
printf 'static page\n' >"$work/www/supercache/static-page/index.html"
cat >"$work/nginx/site-apps/cache.test/static.conf" <<'NGINX'
location = /static-page {
    try_files /supercache$cache_uri/index.html /index.php?$args;
}
NGINX
port=$((18000 + BASHPID % 1000))
backend=$((port + 1000))
base="http://127.0.0.1:$port"
# shellcheck source=lib/core/loader.sh
source "$root/lib/core/loader.sh"
lemper_load_module services/nginx/vhost
LEMPER_NGINX_DIR="$work/nginx" DRYRUN=false DOMAIN=cache.test SERVERNAME=cache.test WEBROOT="$work/www" \
    FRAMEWORK=wordpress USERNAME=fixture PHP_VERSION=8.2 create_vhost_default |
    sed -e '/listen \[::\]:80;/d' -e "s/listen 80;/listen 127.0.0.1:$port;/" \
        -e 's/#include \(.*fastcgi_cache\.conf;\)/include \1/' \
        -e "s|unix:/run/php/[^;]*|127.0.0.1:$backend|g" >"$work/nginx/site.conf"
find "$work/nginx" -type f -exec sed -i \
    -e "s|/etc/nginx/|$work/nginx/|g" -e "s|/var/log/nginx/|$work/logs/|g" \
    -e "s|/var/cache/nginx/fastcgi_cache|$work/cache|g" {} +
sed -e 's/server_name cache.test;/server_name uncached.test;/' -e '/^[[:space:]]*include .*fastcgi_cache\.conf;/d' \
    "$work/nginx/site.conf" >"$work/nginx/uncached.conf"
tls_port=$((backend + 1000))
mkdir -p "$work/nginx/ssl"
openssl genpkey -genparam -algorithm DH -pkeyopt group:ffdhe2048 -out "$work/nginx/ssl/dhparam-2048.pem"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=127.0.0.1' \
    -addext 'subjectAltName=IP:127.0.0.1' -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
sed -e "s/listen 127.0.0.1:$port;/listen 127.0.0.1:$tls_port ssl;/" \
    -e "/^    #ssl_certificate /c\    ssl_certificate $work/cert.pem;" \
    -e "/^    #ssl_certificate_key /c\    ssl_certificate_key $work/key.pem;" \
    -e '/^    #include .*\/ssl\.conf;/s/#include/include/' \
    "$work/nginx/site.conf" >"$work/nginx/tls.conf"
printf 'body {}\n' >"$work/www/site.css"
cat >"$work/nginx.conf" <<EOF
daemon off;
pid $work/nginx.pid;
error_log $work/logs/nginx.log;
include /etc/nginx/modules-enabled/*.conf;
events {}
http {
    include $work/nginx/fastcgi_https_map;
    include $work/nginx/includes/static_cache_map.conf;
    include $work/nginx/fastcgi_cache;
    include $work/nginx/site.conf;
    include $work/nginx/uncached.conf;
    include $work/nginx/tls.conf;
}
EOF
nginx -t -c "$work/nginx.conf"
php-cgi -b "127.0.0.1:$backend" >"$work/logs/php.log" 2>&1 &
php_pid=$!
nginx -c "$work/nginx.conf" &
nginx_pid=$!
for _ in {1..50}; do
    if curl --noproxy '*' -fsS "$base/wp-login.php" >/dev/null 2>&1; then break; fi
    sleep 0.1
done
nginx -t -c "$work/nginx.conf" && nginx -s reload -c "$work/nginx.conf"

# Capture exactly one response per check. Following a redirect or retrying a
# tracking URL could mask a redirect or a separate per-click cache entry.
request() {
    local path="$1" expected="$2" status
    shift 2
    status=$(curl --noproxy '*' -sS --max-time 5 -H "Host: ${vhost:-cache.test}" "$@" \
        -D "$work/headers" -o "$work/body" -w '%{http_code} %{time_starttransfer}' "$base$path")
    if [[ "${show_headers:-false}" == true ]]; then
        printf '\n%s\n' "$path"
        cat "$work/headers"
        printf 'TTFB: %ss\n' "${status#* }"
    fi
    if [[ "${status%% *}" != 200 ]] || { [[ "$expected" != '-' ]] &&
        ! tr -d '\r' <"$work/headers" | grep -Fxiq "X-FastCGI-Cache: $expected"; }; then
        printf 'Unexpected response for %s (expected HTTP 200, cache %s)\n' "$path" "$expected" >&2
        cat "$work/headers" >&2
        return 1
    fi
}
page=/jasa-produksi-batik/
request "$page" MISS
show_headers=true
request "$page" HIT
request "${page}?gclid=verify_unique_click_001&gad_source=1" HIT
request "${page}?gclid=verify_unique_click_002&gad_source=1&gad_campaignid=21308642320&utm_source=google&utm_medium=cpc" HIT
request '/?s=seragam+batik' BYPASS
request /wp-login.php BYPASS
show_headers=false

for name in gclid gclsrc gad_source gad_campaignid gbraid wbraid dclid fbclid msclkid ttclid _gl srsltid \
    utm_source utm_medium utm_campaign utm_term utm_content utm_id; do
    request "${page}?$name=test" HIT
done
for query in 's=x&gclid=id' 'gclid=id&p=2' 'utm_term=z&preview=true&utm_source=a' 'wc-ajax=cart' \
    'rest_route=/posts' 'utm_other=x' 'GCLID=x' 'gclid=x;preview=true' 'gclid=x&&utm_id=y' 'gclid=x&'; do
    request "${page}?$query" BYPASS
    [[ "$(<"$work/body")" == "GET ${page}?${query}|${query}" ]]
done
for path in /wp-admin/ /wp-login.php /xmlrpc.php /wp-json/posts /feed/ /sitemap-news.xml /post-sitemap2.xml /cart/; do
    request "${path}?gclid=test" BYPASS
done
for cookie in wordpress_logged_in_test comment_author_test wp-postpass_test woocommerce_items_in_cart wp_woocommerce_session_test; do
    request "${page}?gclid=id" BYPASS -b "$cookie=1"
    [[ "$(<"$work/body")" == "GET ${page}?gclid=id|gclid=id" ]]
done
for header in 'Authorization: Bearer fixture' 'Cache-Control: no-cache' 'Pragma: no-cache' 'X-Custom-Header: fixture'; do
    request "${page}?gclid=id" BYPASS -H "$header"
    [[ "$(<"$work/body")" == "GET ${page}?gclid=id|gclid=id" ]]
done
request "${page}?utm_id=head" HIT --head
request '/head-first/?utm_id=head' MISS --head
request '/head-first/' MISS
[[ "$(<"$work/body")" == 'GET /head-first/|' ]]
request '/head-first/' HIT --head
request '/private/' MISS
request '/private/' MISS
if grep -qi '^Strict-Transport-Security:' "$work/headers"; then exit 1; fi
for path in /site.css / /; do
    curl --noproxy '*' --cacert "$work/cert.pem" -fsS -D "$work/headers" -o /dev/null "https://127.0.0.1:$tls_port$path"
    hsts=$(tr -d '\r' <"$work/headers" | grep -i '^Strict-Transport-Security:')
    [[ "${hsts#*: }" == 'max-age=31536000' ]]
done
request '/static-page?gclid=id' -
[[ "$(<"$work/body")" == 'static page' ]]
request '/static-page?gclid=id' BYPASS -H 'Authorization: Bearer fixture'
[[ "$(<"$work/body")" == 'GET /static-page?gclid=id|gclid=id' ]]
# Nginx does not attempt cache lookup for these methods. Check PHP's response.
for method in POST PUT PATCH; do
    request "${page}?gclid=id" - -X "$method"
    [[ "$(<"$work/body")" == "$method ${page}?gclid=id|gclid=id" ]]
done

# A cold tracking click fills its own permalink with visitor-independent HTML.
request '/second-page/?utm_source=first' MISS
[[ "$(<"$work/body")" == 'GET /second-page/|' ]]
request '/second-page/' HIT
[[ "$(<"$work/body")" == 'GET /second-page/|' ]]
request "/purge$page" - -X PURGE
request "${page}?gclid=after_purge" MISS
[[ "$(<"$work/body")" == "GET $page|" ]]
request "$page" HIT
request '/second-page/?utm_campaign=second' HIT

request '/caf%C3%A9/?gclid=first' MISS
request '/caf%C3%A9/' HIT
request '/purge/caf%C3%A9/' - -X PURGE
request '/caf%C3%A9/?utm_id=second' MISS
[[ "$(<"$work/body")" == 'GET /caf%C3%A9/|' ]]
vhost=uncached.test request "${page}?gclid=uncached" -
[[ "$(<"$work/body")" == "GET ${page}?gclid=uncached|gclid=uncached" ]]
if grep -qi '^X-FastCGI-Cache:' "$work/headers"; then exit 1; fi

# Exercise the background update path as well as a cold fill.
request '/refresh/' MISS
generation=$(grep -i '^X-Origin-Generation:' "$work/headers")
sleep 2
request '/refresh/?utm_id=refresh' STALE
for _ in {1..30}; do
    request '/refresh/' -
    if ! grep -Fxq "$generation" "$work/headers"; then break; fi
    sleep 0.05
done
grep -qi '^X-Origin-Generation:' "$work/headers"
if grep -Fxq "$generation" "$work/headers"; then exit 1; fi
[[ "$(<"$work/body")" == 'GET /refresh/|' ]]
# Graceful shutdown flushes the generated vhost's buffered access log.
nginx -s quit -c "$work/nginx.conf"
wait "$nginx_pid"
nginx_pid=''
timing='[0-9]+\.[0-9]{3}'
log="$work/logs/cache.test.access.log"
grep -Eq "X-FastCGI-Cache HIT .* request_time=$timing upstream_header_time=\"-\" upstream_response_time=\"-\"$" "$log"
grep -Eq "X-FastCGI-Cache MISS .* request_time=$timing upstream_header_time=\"$timing\" upstream_response_time=\"$timing\"$" "$log"
printf '\nFastCGI tracking, bypass, cold fill and purge checks passed.\n'

#!/usr/bin/env bash
# Disposable Linux fixture. Nginx, PHP-FPM and the HTTP origin use local sockets only.
set -euo pipefail
checkout=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
work=$(mktemp -d)
nginx_pid='' php_pid=''
cleanup() {
    local pid
    for pid in "$nginx_pid" "$php_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    done
    rm -r -- "$work"
}
trap cleanup EXIT
chmod 0755 "$work"
LEMPER_NGINX_DIR="$work/nginx"
LEMPER_NGINX_CACHE_ROOT="$work/dedicated"
LEMPER_OPERATION_LOCK="$work/operation.lock"
config="$LEMPER_NGINX_DIR/nginx.conf"
available="$LEMPER_NGINX_DIR/sites-available"
enabled="$LEMPER_NGINX_DIR/sites-enabled"
mkdir -p "$available" "$enabled" "$LEMPER_NGINX_DIR/includes" "$work"/{origin,temp}
cp "$checkout/etc/nginx/includes/security_headers.conf" "$LEMPER_NGINX_DIR/includes/"
cp "$checkout/etc/nginx/fastcgi_cache" "$work/fastcgi.conf"
cp "$checkout/etc/nginx/includes/fastcgi_cache_path.conf" "$work/legacy-fastcgi"
cp "$checkout/etc/nginx/proxy_cache" "$work/legacy-proxy"
sed -i "s|/etc/nginx/includes/fastcgi_cache_path.conf|$work/legacy-fastcgi|" "$work/fastcgi.conf"
sed -i "s|/var/cache/nginx/fastcgi_cache|$work/legacy-fastcgi-disk|" "$work/legacy-fastcgi"
sed -i "s|/var/cache/nginx/proxy_cache|$work/legacy-proxy-disk|" "$work/legacy-proxy"
base_port=$((22000 + BASHPID % 1000))
origin_port=$((base_port + 1000))
for site in a b; do
    mkdir -p "$work/origin/$site"
    install -d -o www-data -g www-data -m 0755 "$work/origin/$site/events"
    for page in index.html article; do printf '%s-v1\n' "$site" >"$work/origin/$site/$page"; done
    cat >"$work/origin/$site/index.php" <<'PHP'
<?php
if (!empty($_SERVER['HTTP_COOKIE'])) { echo "private\n"; return; }
$body = file_get_contents(__DIR__ . '/index.html');
$gate = __DIR__ . '/events/hold';
if ($_SERVER['REQUEST_URI'] === '/late-fill' && is_file($gate)) {
    touch(__DIR__ . '/events/started');
    for ($i = 0; $i < 100 && is_file($gate); ++$i) {
        usleep(50000);
        clearstatcache(true, $gate);
    }
}
echo $body;
PHP
done
php_fpm=$(find /usr/sbin -maxdepth 1 -name 'php-fpm[0-9]*' -print -quit)
test -x "$php_fpm"
cat >"$work/php.conf" <<EOF
[global]
pid = $work/php.pid
error_log = $work/php.log
[test]
user = www-data
group = www-data
listen = $work/php.sock
listen.owner = www-data
listen.group = www-data
pm = static
pm.max_children = 2
EOF
"$php_fpm" --nodaemonize --fpm-config "$work/php.conf" &
php_pid=$!
for _ in {1..50}; do [[ ! -S "$work/php.sock" ]] || break; sleep 0.1; done
test -S "$work/php.sock"

cat >"$config" <<EOF
daemon off;
user www-data;
pid $work/nginx.pid;
error_log $work/nginx.log notice;
events {}
http {
    access_log off;
    client_body_temp_path $work/temp/body;
    proxy_temp_path $work/temp/proxy;
    fastcgi_temp_path $work/temp/fastcgi;
    uwsgi_temp_path $work/temp/uwsgi;
    scgi_temp_path $work/temp/scgi;
    map \$scheme \$lemper_cache_hsts { default ""; }
    include $work/fastcgi.conf;
    include $work/legacy-proxy;
    include $enabled/*.conf;
    server {
        listen 127.0.0.1:$origin_port;
        root $work/origin;
        location = /a/article {
            if (\$http_cookie != "") { return 200 "private\n"; }
            try_files \$uri =503;
        }
    }
}
EOF
for site in a b; do
    cat >"$available/$site.cache.test.conf" <<EOF
server {
    listen 127.0.0.1:$base_port;
    server_name $site.cache.test alias-$site.cache.test;
    #include $LEMPER_NGINX_DIR/includes/rules_fastcgi_cache.conf;
    location / {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $work/origin/$site/index.php;
        fastcgi_pass unix:$work/php.sock;
        #include $LEMPER_NGINX_DIR/includes/fastcgi_cache.conf;
    }
}
EOF
    cat >"$available/$site.proxy.test.conf" <<EOF
server {
    listen 127.0.0.1:$base_port;
    server_name $site.proxy.test;
    location / {
        #include $LEMPER_NGINX_DIR/includes/proxy_cache.conf;
        add_header X-Test-Cache \$upstream_cache_status always;
        proxy_pass http://127.0.0.1:$origin_port/$site/;
    }
}
EOF
done
for vhost in "$available"/*.conf; do ln -s -- "$vhost" "$enabled/${vhost##*/}"; done
printf '%s\n' 'add_header Access-Control-Allow-Origin "https://cors.test" always;' \
    >"$LEMPER_NGINX_DIR/includes/cors-a.cache.test.conf"
sed -i "/server_name a.cache.test/a\    include $LEMPER_NGINX_DIR/includes/cors-a.cache.test.conf;" \
    "$available/a.cache.test.conf"

# Exercise the public command dispatcher and real config validation. The
# fixture signal adapter sends HUP to this Nginx master only.
# shellcheck source=lib/core/loader.sh
source "$checkout/lib/core/loader.sh"
lemper_load_module runtime/site/commands
# shellcheck disable=SC2034 # The sourced CLI logging functions use these.
RED=31 GREEN=32 YELLOW=33
nginx() {
    if [[ "$*" == -t ]]; then command nginx -t -c "$config"; else command nginx "$@"; fi
}
systemctl() {
    if [[ "$*" == 'show --value -p MainPID nginx.service' ]]; then printf '%s\n' "$nginx_pid"; return 0; fi
    [[ "$*" == 'reload nginx' ]] || return 1
    if [[ -f "$config.fail-reload" ]]; then rm -- "$config.fail-reload"; return 1; fi
    kill -HUP "$nginx_pid"
}
detect_resource_profile() { printf '%s\n' small; }
nginx -t
command nginx -c "$config" &
nginx_pid=$!
for _ in {1..50}; do [[ ! -s "$work/nginx.pid" ]] || break; sleep 0.1; done
[[ $(<"$work/nginx.pid") == "$nginx_pid" ]]

fetch() {
    local host="$1" path="$2" status
    shift 2
    status=$(curl --noproxy '*' --silent --show-error --max-time 2 --resolve "$host:$base_port:127.0.0.1" \
        -D "$work/headers" -o "$work/body" -w '%{http_code}' "http://$host:$base_port$path" "$@") || return 1
    [[ "$status" == 200 ]]
}
check_cache() {
    local host="$1" path="$2" state="$3" body="$4" _attempt
    shift 4
    for _attempt in {1..30}; do
        if fetch "$host" "$path" "$@" 2>/dev/null && [[ $(<"$work/body") == "$body" ]] &&
            grep -Eiq "^X-(FastCGI|Test)-Cache: $state" "$work/headers"; then return 0; fi
        sleep .1
    done
    printf 'Expected %s %s for %s%s\n' "$state" "$body" "$host" "$path" >&2
    cat "$work/headers" "$work/body" >&2
    return 1
}

init_lemper_site cache enable a.cache.test fastcgi --dry-run
[[ ! -e "$LEMPER_NGINX_CACHE_ROOT" ]]
cp "$available/a.proxy.test.conf" "$work/original-proxy"
sed -i 's/server_name a.proxy.test;/server_name unregistered.proxy.test;/' "$available/a.proxy.test.conf"
if init_lemper_site cache enable a.proxy.test proxy --dry-run; then exit 1; fi
cp "$work/original-proxy" "$available/a.proxy.test.conf"
# shellcheck disable=SC2016 # Nginx expands $request_uri.
sed -i '/add_header X-Test-Cache/a\        proxy_cache_key $request_uri;' "$available/a.proxy.test.conf"
before=$(sha256sum "$available/a.proxy.test.conf")
if init_lemper_site cache enable a.proxy.test proxy; then exit 1; fi
[[ $(sha256sum "$available/a.proxy.test.conf") == "$before" ]]
cp "$work/original-proxy" "$available/a.proxy.test.conf"
for site in a b; do
    init_lemper_site cache enable "$site.cache.test" fastcgi
    init_lemper_site cache enable "$site.proxy.test" proxy
done
before=$(stat -c %i "$available/a.cache.test.conf")
init_lemper_site cache enable a.cache.test fastcgi
[[ $(stat -c %i "$available/a.cache.test.conf") == "$before" ]]
for site in a b; do
    for backend in cache proxy; do
        for path in / /article; do
            check_cache "$site.$backend.test" "$path" MISS "$site-v1"
            check_cache "$site.$backend.test" "$path" HIT "$site-v1"
        done
    done
    for file in index.html article; do printf '%s-v2\n' "$site" >"$work/origin/$site/$file"; done
done
# Aliases are independently keyed, and a URL purge covers both aliases.
check_cache alias-a.cache.test /article MISS a-v2
check_cache alias-a.cache.test /article HIT a-v2
check_cache a.cache.test '/article?utm_source=fixture' HIT a-v1
grep -Eiq '^Access-Control-Allow-Origin: https://cors.test' "$work/headers"
check_cache a.cache.test /article BYPASS private -H 'Cookie: wordpress_logged_in_fixture=1'
check_cache a.proxy.test /article BYPASS private -H 'Cookie: panel_fixture=1'
check_cache a.proxy.test /article BYPASS a-v2 -H 'Cache-Control: No-Store'
check_cache a.proxy.test /article HIT a-v1 -H 'X-Cache-Purge: true'

before=$(sha256sum "$available/a.cache.test.conf")
if init_lemper_site cache purge-url a.cache.test '/article?query=1'; then exit 1; fi
[[ $(sha256sum "$available/a.cache.test.conf") == "$before" ]]
touch "$config.fail-reload"
if init_lemper_site cache purge a.cache.test; then exit 1; fi
[[ $(sha256sum "$available/a.cache.test.conf") == "$before" ]]
check_cache a.cache.test /article HIT a-v1

for backend in cache proxy; do
    init_lemper_site cache purge-url "a.$backend.test" /article
    check_cache "a.$backend.test" /article MISS a-v2
    check_cache "a.$backend.test" /article HIT a-v2
    if [[ "$backend" == cache ]]; then check_cache alias-a.cache.test /article MISS a-v2; fi
    check_cache "a.$backend.test" / HIT a-v1
    check_cache "b.$backend.test" / HIT b-v1
    check_cache "b.$backend.test" /article HIT b-v1
    init_lemper_site cache purge "a.$backend.test"
    check_cache "a.$backend.test" / MISS a-v2
    check_cache "a.$backend.test" /article MISS a-v2
    check_cache "b.$backend.test" /article HIT b-v1
done

check_cache a.cache.test '/caf%C3%A9.html' MISS a-v2
check_cache a.cache.test '/caf%C3%A9.html' HIT a-v2
init_lemper_site cache purge-url a.cache.test '/caf%C3%A9.html'
check_cache a.cache.test '/caf%C3%A9.html?utm_source=fixture' MISS a-v2
check_cache a.cache.test '/caf%C3%A9.html' HIT a-v2

touch "$work/origin/a/events/hold"
curl --noproxy '*' -fsS --max-time 10 --resolve "a.cache.test:$base_port:127.0.0.1" \
    "http://a.cache.test:$base_port/late-fill" >"$work/late" &
late_pid=$!
for _ in {1..30}; do [[ ! -e "$work/origin/a/events/started" ]] || break; sleep .1; done
[[ -e "$work/origin/a/events/started" ]]
printf 'a-v3\n' >"$work/origin/a/index.html"
init_lemper_site cache purge-url a.cache.test /late-fill
rm -- "$work/origin/a/events/hold"
wait "$late_pid"
[[ $(<"$work/late") == a-v2 ]]
check_cache a.cache.test /late-fill MISS a-v3
check_cache a.cache.test /late-fill HIT a-v3

# The worker's root adapter holds the operation lock for preparation and apply.
# Replay after a dropped acknowledgement re-confirms an installed epoch.
bindings="$work/operator-bindings"
install -d -m 0700 "$bindings"
printf '%s\n' '{"site_id":"site-a","domain":"a.cache.test","backend":"fastcgi"}' >"$bindings/site-a.json"
chmod 0600 "$bindings/site-a.json"
proof=$(sha256sum < "$bindings/site-a.json")
prepare=$(jq -nc --arg binding "${proof%% *}" '{site:"site-a",domain:"a.cache.test",backend:"fastcgi",$binding}')
baseline=$(lemper_with_lock lemper_nginx_operator_cache_job prepare "$prepare" "$bindings" | jq -er .baseline)
job=$(jq -ce --arg baseline "$baseline" --arg epoch 'ab0123456789ab0123456789ab012345' \
    '. + {operation:"purge_url",path:"/article",$baseline,$epoch}' <<< "$prepare")
lemper_with_lock lemper_nginx_operator_cache_job invalidate "$job" "$bindings"
before=$(sha256sum "$available/a.cache.test.conf")
lemper_with_lock lemper_nginx_operator_cache_job invalidate "$job" "$bindings"
[[ $(sha256sum "$available/a.cache.test.conf") == "$before" ]]
check_cache a.cache.test /article MISS a-v3
check_cache b.cache.test /article HIT b-v1
init_lemper_site cache purge-url a.cache.test /article
if lemper_with_lock lemper_nginx_operator_cache_job invalidate "$job" "$bindings"; then exit 1; else [[ $? == 4 ]]; fi
printf '\n' >>"$bindings/site-a.json"
if lemper_with_lock lemper_nginx_operator_cache_job prepare "$prepare" "$bindings"; then exit 1; else [[ $? == 3 ]]; fi

init_lemper_site cache disable a.cache.test
init_lemper_site cache disable a.proxy.test
[[ $(init_lemper_site cache status a.cache.test) == 'a.cache.test: no dedicated cache' ]]
fetch a.cache.test /article
[[ $(<"$work/body") == a-v3 ]]
grep -Eiq '^Access-Control-Allow-Origin: https://cors.test' "$work/headers"
[[ $(grep -Fc "include $LEMPER_NGINX_DIR/includes/cors-a.cache.test.conf;" "$available/a.cache.test.conf") == 1 ]]
if grep -qi '^X-FastCGI-Cache:' "$work/headers"; then exit 1; fi
DRYRUN=false init_lemper_site remove --yes b.proxy.test
[[ ! -e "$available/b.proxy.test.conf" && ! -L "$enabled/b.proxy.test.conf" ]]
[[ -d "$LEMPER_NGINX_CACHE_ROOT/proxy/b.proxy.test" ]]
nginx -t
check_cache b.cache.test /article HIT b-v1
printf 'Dedicated FastCGI and proxy caches passed URL and site invalidation, rollback and isolation checks.\n'

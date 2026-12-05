#!/usr/bin/env bash

# Run inside disposable Debian/Ubuntu with nginx and curl. All requests use loopback.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
pid=''
trap 'if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi; rm -rf -- "$work"' EXIT
chmod 0755 "$work"
mkdir -p "$work"/{www,origin,logs}
cp -R "$root/etc/nginx/includes" "$work/includes"
cp "$root/etc/nginx/proxy_cache" "$work/proxy_cache"
sed -i "s|/etc/nginx/includes/|$work/includes/|g" "$work/includes/"{rules_staticfiles,cache_static}.conf
sed -i "s|/var/cache/nginx/proxy_cache|$work/cache|" "$work/proxy_cache"
for file in theme.css theme.a1b2c3d4.min.css theme.a1b2c3d4.json font-a1b2c3d4.woff2 logo.a1b2c3d4.svg IMG_20261128.jpg; do
    printf 'static fixture\n' >"$work/www/$file"
done
port=$((20000 + BASHPID % 1000))
proxy=$((port + 1000)) origin=$((port + 2000))
cat >"$work/nginx.conf" <<EOF
daemon off;
pid $work/nginx.pid;
error_log $work/logs/nginx.log;
events {}
http {
    access_log off;
    etag off;
    include $work/includes/static_cache_map.conf;
    include $work/proxy_cache;
    server {
        listen 127.0.0.1:$port;
        root $work/www;
        expires 7d;
        include $work/includes/rules_staticfiles.conf;
    }
    server {
        listen 127.0.0.1:$proxy;
        include $work/includes/proxy_cache.conf;
        add_header X-Test-Cache \$upstream_cache_status always;
        location / { proxy_pass http://127.0.0.1:$origin; }
    }
    server {
        listen 127.0.0.1:$origin;
        root $work/origin;
        location / { try_files \$uri =503; }
        location = /explicit { add_header Cache-Control max-age=60 always; try_files \$uri =503; }
        location = /stale { add_header Cache-Control max-age=1; try_files \$uri =503; }
    }
}
EOF
nginx -t -c "$work/nginx.conf"
nginx -c "$work/nginx.conf" &
pid=$!
for _ in {1..50}; do
    if curl --noproxy '*' -fsS "http://127.0.0.1:$port/theme.css" >/dev/null 2>&1; then break; fi
    sleep 0.1
done
request() {
    local expected=$1 url=$2 status
    shift 2
    status=$(curl --noproxy '*' -sS --max-time 5 -D "$work/headers" -o "$work/body" -w '%{http_code}' "$url" "$@")
    [[ "$status" == "$expected" ]] || { echo "$url returned $status, expected $expected" >&2; return 1; }
}
header() {
    awk -v name="$1:" 'tolower($1) == tolower(name) { sub(/^[^:]+: /, ""); sub(/\r$/, ""); print }' "$work/headers"
}
static_policy() {
    local status=$1 path=$2 policy=$3
    shift 3
    request "$status" "http://127.0.0.1:$port/$path" "$@"
    # Duplicate Cache-Control fields would produce multiple lines here.
    [[ "$(header Cache-Control)" == "$policy" ]] || { cat "$work/headers" >&2; return 1; }
    [[ -z "$(header Expires)" && "$(header X-Content-Type-Options)" == nosniff ]]
}
short='public, max-age=3600'
long='public, max-age=31536000, immutable'
static_policy 200 'theme.css?ver=a1b2c3d4' "$short"
etag=$(header ETag | tr -d '"')
digest=$(sha256sum "$work/www/theme.css" | cut -c1-16)
revision="asset_rev=$digest.$etag"
static_policy 200 "theme.css?$revision" 'public, max-age=31536000'
static_policy 304 "theme.css?$revision" 'public, max-age=31536000' -H "If-None-Match: \"$etag\""
static_policy 206 "theme.css?$revision" 'public, max-age=31536000' -H 'Range: bytes=0-1'
static_policy 200 "theme.css?$revision&other=1" "$short"
static_policy 200 "theme.a1b2c3d4.json?$revision" "$short"
printf 'replacement\n' >> "$work/www/theme.css"
static_policy 200 "theme.css?$revision" "$short"
static_policy 404 "missing.css?$revision" no-store
static_policy 200 IMG_20261128.jpg "$short"
static_policy 200 theme.a1b2c3d4.min.css "$long"
modified=$(header Last-Modified)
static_policy 304 theme.a1b2c3d4.min.css "$long" -H "If-Modified-Since: $modified"
static_policy 206 theme.a1b2c3d4.min.css "$long" -H 'Range: bytes=0-1'
request 416 "http://127.0.0.1:$port/theme.a1b2c3d4.min.css" -H 'Range: bytes=999-'
# On builds that append headers twice for a range error, no-store must win.
header Cache-Control | grep -Fxiq no-store
static_policy 200 theme.a1b2c3d4.json "$short"
static_policy 404 missing.a1b2c3d4.css no-store
static_policy 200 font-a1b2c3d4.woff2 "$long"
[[ "$(header Access-Control-Allow-Origin)" == '*' ]]
static_policy 200 logo.a1b2c3d4.svg "$long"
[[ "$(header Content-Security-Policy)" == *sandbox* ]]

for page in plain explicit; do
    url="http://127.0.0.1:$proxy/$page"
    request 503 "$url"
    printf 'recovered\n' >"$work/origin/$page"
    request 200 "$url"
    [[ "$(header X-Test-Cache)" == MISS && "$(<"$work/body")" == recovered ]]
    request 200 "$url"
    [[ "$(header X-Test-Cache)" == HIT ]]
done
printf 'good page\n' >"$work/origin/stale"
request 200 "http://127.0.0.1:$proxy/stale"
mv "$work/origin/stale" "$work/origin/previous"
sleep 2
request 200 "http://127.0.0.1:$proxy/stale"
[[ "$(header X-Test-Cache)" == STALE && "$(<"$work/body")" == 'good page' ]]
printf 'Static cache headers, proxy recovery and stale-success checks passed.\n'

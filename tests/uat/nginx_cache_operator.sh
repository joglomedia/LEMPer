#!/usr/bin/env bash
# Run only in a fresh Podman systemd fixture with nginx and PHP-FPM.
set -euo pipefail
trap 'printf "Cache worker fixture failed at line %s\n" "$LINENO" >&2' ERR
source_root=/source
artifacts=/artifacts
[[ "${1:-}" == --disposable && $# == 1 && "$EUID" == 0 && -f /run/.containerenv &&
    "$(cat /proc/1/comm)" == systemd ]]
for mount in "$source_root" "$artifacts"; do
    [[ $(findmnt --mountpoint "$mount" -no OPTIONS) =~ (^|,)ro(,|$) ]]
done
[[ ! -e /opt/lemper/current && ! -e /etc/lemper/cache-operator ]]
# shellcheck source=tests/uat/helpers.bash
source "$source_root/tests/uat/helpers.bash"
uat_wait_systemd

version=$(<"$source_root/panel/VERSION")
arch=$(dpkg --print-architecture)
binary="lemper-panel-v$version-linux-$arch"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$arch" =~ ^(amd64|arm64)$ ]]
(
    cd "$artifacts/panel-release"
    openssl dgst -sha256 -verify ../panel-release.pub -signature SHA256SUMS.sig SHA256SUMS
    sha256sum --strict --check SHA256SUMS
    awk -v binary="$binary" '$2 == binary { found++ } END { exit found != 1 }' SHA256SUMS
)
release=/opt/lemper/cache-uat-release
install -d -m 0755 "$release" /usr/local/lib/lemper-cache /etc/nginx/{sites-available,sites-enabled,includes} /var/www/cache-uat
cp -a "$source_root"/{lib,scripts,etc} "$release/"
chown -R root:root "$release"
chmod -R go-w "$release"
ln -s "$release" /opt/lemper/current
install -m 0755 "$artifacts/panel-release/$binary" /usr/local/lib/lemper-cache/lemper-panel
install -m 0644 "$source_root"/etc/systemd/lemper-cache-operator@.{service,socket} /etc/systemd/system/
install -m 0644 "$source_root/etc/nginx/includes/security_headers.conf" /etc/nginx/includes/
sed '/^include .*fastcgi_cache_path.conf;/d' "$source_root/etc/nginx/fastcgi_cache" > /etc/nginx/fastcgi_fixture
install -d -m 0700 /etc/lemper/cache-operator /var/lib/lemper/cache-operator/{a,proxy}

php_unit=$(systemctl list-unit-files --type=service --no-legend 'php*-fpm.service' | awk 'NR==1 {print $1}')
[[ "$php_unit" =~ ^php([0-9]+[.][0-9]+)-fpm[.]service$ ]]
php="${BASH_REMATCH[1]}"
systemctl start "$php_unit"
[[ -S "/run/php/php$php-fpm.sock" ]]
mv /etc/nginx/sites-enabled/default /etc/nginx/sites-available/default.uat-disabled
cat >/etc/nginx/nginx.conf <<'NGINX'
user www-data;
worker_processes 1;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;
events {}
http {
    access_log /var/log/nginx/cache-uat-access.log;
    include /etc/nginx/fastcgi_fixture;
    map $scheme $lemper_cache_hsts { default ""; }
    include /etc/nginx/sites-enabled/*.conf;
    server {
        listen 127.0.0.1:8088;
        root /var/www/cache-uat/proxy;
    }
}
NGINX
for site in a b; do
    root="/var/www/cache-uat/$site"
    install -d -m 0755 "$root"
    printf '%s-v1\n' "$site" >"$root/body"
    cat >"$root/index.php" <<'PHP'
<?php
if ($_SERVER['REQUEST_URI'] === '/interrupted/' && !is_file(__DIR__ . '/ready')) {
    http_response_code(404);
    exit;
}
echo file_get_contents(__DIR__ . '/body');
PHP
    cat >"/etc/nginx/sites-available/$site.cache.test.conf" <<NGINX
server {
    listen 127.0.0.1:80;
    server_name $site.cache.test;
    #include /etc/nginx/includes/rules_fastcgi_cache.conf;
    location / {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $root/index.php;
        fastcgi_pass unix:/run/php/php$php-fpm.sock;
        #include /etc/nginx/includes/fastcgi_cache.conf;
    }
}
NGINX
done
install -d -m 0755 /var/www/cache-uat/proxy
printf 'proxy-v1\n' >/var/www/cache-uat/proxy/page
cat >/etc/nginx/sites-available/proxy.cache.test.conf <<'NGINX'
server {
    listen 127.0.0.1:80;
    server_name proxy.cache.test;
    location / {
        #include /etc/nginx/includes/proxy_cache.conf;
        add_header X-Cache-Status $upstream_cache_status always;
        proxy_pass http://127.0.0.1:8088;
    }
}
NGINX
for site in a b proxy; do
    conf="$site.cache.test.conf"
    ln -s "/etc/nginx/sites-available/$conf" "/etc/nginx/sites-enabled/$conf"
done
systemctl daemon-reload
systemctl restart nginx

# shellcheck source=lib/core/loader.sh
source "$source_root/lib/core/loader.sh"
lemper_load_module runtime/site/commands
# shellcheck disable=SC2034 # Shared CLI logging reads these values.
RED=31 GREEN=32 YELLOW=33 DRYRUN=false
cache() { init_lemper_site cache "$@"; }
cache enable a.cache.test fastcgi
cache enable b.cache.test fastcgi
cache enable proxy.cache.test proxy
for site in a proxy; do
    kind=proxy warm=/page
    if [[ "$site" == a ]]; then kind=fastcgi; warm=/article/; fi
    jq -n --arg site_id "$site" --arg domain "$site.cache.test" --arg backend "$kind" --arg warm "$warm" \
        '{version:1,$site_id,generation:1,$domain,$backend,scheme:"http",port:80,warm_paths:[$warm]}' \
        >"/etc/lemper/cache-operator/$site.json"
    chmod 0600 "/etc/lemper/cache-operator/$site.json"
    systemctl start "lemper-cache-operator@$site.service"
done

work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
response() {
    local site="$1" path="$2" state="$3" body="$4"
    curl --noproxy '*' -fsS --max-time 3 --resolve "$site.cache.test:80:127.0.0.1" \
        -D "$work/headers" -o "$work/body" "http://$site.cache.test$path" &&
        [[ $(<"$work/body") == "$body" ]] &&
        grep -Eiq "^X-(FastCGI-Cache|Cache-Status): $state" "$work/headers"
}
wait_until() {
    local _attempt
    for _attempt in {1..100}; do
        if "$@"; then return 0; fi
        sleep .2
    done
    return 1
}
verified() {
    cache job status "$1" "$2" | jq -e '.state == "verified"' >/dev/null
}
epoch_in_vhost() {
    grep -Fq -- "${1//-/};" /etc/nginx/sites-available/a.cache.test.conf
}

for site in a b; do
    for path in / /article/; do
        response "$site" "$path" MISS "$site-v1"
        response "$site" "$path" HIT "$site-v1"
    done
done
response proxy /page MISS proxy-v1
response proxy /page HIT proxy-v1
printf 'a-v2\n' >/var/www/cache-uat/a/body
printf 'proxy-v2\n' >/var/www/cache-uat/proxy/page

# Queue while the core lock is held, then restart with no incoming job request.
exec {lock_fd}>>/run/lemper/operation.lock
flock -x "$lock_fd"
request=be44ffd3-56c0-4153-902a-f6f285d09d47
id=$(cache job submit a purge_url "$request" /article/ | jq -er .job_id)
[[ $(cache job submit a purge_url "$request" /article/ | jq -er .job_id) == "$id" ]]
systemctl stop lemper-cache-operator@a.{service,socket}
exec {lock_fd}>&-
systemctl start lemper-cache-operator@a.service
wait_until response a /article/ HIT a-v2
wait_until verified a "$id"
response a / HIT a-v1
response b /article/ HIT b-v1
response b / HIT b-v1
printf 'PASS restarted worker recovered the accepted URL job and kept the neighboring pages warm\n'

# Verification fails after publication until the origin is made cacheable.
id=$(cache job submit a purge_url 3a8e990f-41c3-4d47-a46f-53c246b89bac /interrupted/ | jq -er .job_id)
wait_until epoch_in_vhost "$id"
wait_until grep -Fq '"GET /interrupted/ HTTP/1.1" 404' /var/log/nginx/cache-uat-access.log
systemctl stop lemper-cache-operator@a.{service,socket}
before=$(sha256sum /etc/nginx/sites-available/a.cache.test.conf)
touch /var/www/cache-uat/a/ready
systemctl start lemper-cache-operator@a.service
wait_until verified a "$id"
[[ $(sha256sum /etc/nginx/sites-available/a.cache.test.conf) == "$before" ]]
response a /interrupted/ HIT a-v2
printf 'PASS interrupted verification resumed with the same vhost epoch\n'

id=$(cache job submit proxy purge_site fc6109a8-1c48-4a68-95bb-f3785cf89fa8 | jq -er .job_id)
wait_until verified proxy "$id"
response proxy /page HIT proxy-v2
response b /article/ HIT b-v1
if runuser -u nobody -- curl --silent --max-time 2 --unix-socket /run/lemper/cache-operator/a.sock http://localhost/v1/jobs; then
    exit 1
fi
printf 'PASS proxy invalidation verified and an unprivileged socket connection was denied\n'

exec {lock_fd}>>/run/lemper/operation.lock
flock -x "$lock_fd"
id=$(cache job submit a purge_site 10aff6c5-8108-4771-ace2-7136e35bdb89 | jq -er .job_id)
systemctl stop lemper-cache-operator@a.{service,socket}
jq '.generation += 1' /etc/lemper/cache-operator/a.json >"$work/binding"
install -m 0600 "$work/binding" /etc/lemper/cache-operator/.a.next
mv -fT /etc/lemper/cache-operator/.a.next /etc/lemper/cache-operator/a.json
before=$(sha256sum /etc/nginx/sites-available/a.cache.test.conf)
exec {lock_fd}>&-
systemctl start lemper-cache-operator@a.service
if cache job status a "$id" >"$work/old-status" 2>"$work/old-error"; then exit 1; fi
grep -Fq 'HTTP 404' "$work/old-error"
id=$(cache job submit a purge_url a26915e6-a179-4d23-8654-2f74ab5b4bc2 /article/ | jq -er .job_id)
wait_until verified a "$id"
[[ $(sha256sum /etc/nginx/sites-available/a.cache.test.conf) != "$before" ]]
response a / HIT a-v1
printf 'PASS a replacement binding concealed and retired the previous generation jobs\n'

if [[ ${LEMPER_WORDPRESS_FIXTURE:-0} == 1 ]]; then
    # shellcheck source=tests/uat/wordpress_cache_bridge.bash
    source "$source_root/tests/uat/wordpress_cache_bridge.bash"
    panel_wordpress_cache_fixture
fi

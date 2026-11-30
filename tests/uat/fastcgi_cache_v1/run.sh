#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer FastCGI Cache Contract Fixture                                   |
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
# Private Debian container fixture. All writable paths live in its disposable layer.
set -euo pipefail
[[ $EUID == 0 && -f /etc/lemper-disposable-cache-fixture ]] || {
    echo 'Run in the designated FastCGI fixture image.' >&2
    exit 1
}
fixture=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$fixture/../../.." && pwd)
work=$(mktemp -d)
pids=()
cleanup() {
    local rc=$? pid
    if ((rc)); then
        for log in "$work"/*.log; do [[ ! -f "$log" ]] || cat "$log" >&2; done
    fi
    for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in "${pids[@]}"; do wait "$pid" || true; done
}
trap cleanup EXIT
chmod 0755 "$work"
install -d -m 0700 "$work/bindings"
install -m 0600 "$fixture"/site-{a,b}.json "$work/bindings/"
sites=("$work/bindings/site-a.json" "$work/bindings/site-b.json")

date -u '+%F %T UTC'
printf 'Debian %s %s\n' "$(cat /etc/debian_version)" "$(uname -m)"
nginx -v
php -v | head -1
go version
jq --version
bash --version | head -1
dpkg-query -W nginx php-fpm shellcheck python3-bashate

bash -n "$fixture/run.sh"
shellcheck -s bash -x "$fixture/run.sh"
bashate --ignore E001,E002,E003,E006,E010,E011,E012,E020,E042,E043,E044,E045 --max-line-length 120 "$fixture/run.sh"
php -l "$fixture/contract.php"
php -l "$fixture/origin.php"
php "$fixture/contract.php" >"$work/php.json"
jq -e --slurpfile php "$work/php.json" \
    '[.[] | select(.name == "accept-url" or .name == "accept-site") | .body] == $php[0]' "$fixture/api.json" >/dev/null
(
    cd "$root/panel"
    export LEMPER_CACHE_V1_PHP_REQUESTS="$work/php.json"
    go test -mod=readonly -count=1 -race ./internal/cachecontract
    go vet -mod=readonly ./internal/cachecontract
)
printf 'PHP -> jq -> Go: 2 submissions, %s request vectors, %s HTTP examples passed\n' \
    "$(jq length "$fixture/requests.json")" "$(jq length "$fixture/api.json")"

# Check the two fixture bindings and fail closed on malformed or overlapping records.
jq -se -f "$fixture/bindings.jq" "${sites[@]}" >/dev/null
for change in '.version = 2' '.cache_root = "/var/cache/nginx/lemper/site-b/nested"' \
    '.journal = (.cache_root + "/jobs.sqlite")' '.submit_uid = 12002'; do
    jq "$change" "${sites[0]}" >"$work/invalid-site.json"
    if jq -se -f "$fixture/bindings.jq" "$work/invalid-site.json" "${sites[1]}" >/dev/null; then
        echo "Accepted invalid binding: $change" >&2
        exit 1
    fi
done
echo 'jq rejected an unsupported version, a nested cache root, a journal in the cache and a shared fixture UID.'

# Inherit the repository HTTP key and original-URI maps. Substitute only the
# HTTP-context zone include; site A overrides the key to exercise the GET variant.
# shellcheck disable=SC2016 # Compare literal Nginx variables with the tracked directive.
grep -Fxq 'fastcgi_cache_key "$scheme$host$cache_uri";' "$root/etc/nginx/fastcgi_cache"
# shellcheck disable=SC2016 # Same check for the raw purge path.
grep -Fq 'fastcgi_cache_purge LEMPERCACHE "$scheme$host$cache_purge_path";' \
    "$root/etc/nginx/includes/rules_fastcgi_cache.conf"
sed "s|^include /etc/nginx/includes/fastcgi_cache_path.conf;|include $work/zones.conf;|" \
    "$root/etc/nginx/fastcgi_cache" >"$work/cache.conf"
cat >"$work/nginx.conf" <<EOF
user www-data;
daemon off;
worker_processes 1;
error_log $work/nginx.log;
pid $work/nginx.pid;
events {}
http {
    access_log off;
    include $work/cache.conf;
    server { listen 127.0.0.1:18080 default_server; return 404; }
    include $work/site-*.conf;
}
EOF
cat >"$work/fpm.conf" <<EOF
[global]
error_log = $work/fpm.log
include = $work/site-*.pool
EOF

configure_site() {
    local manifest=$1 site uid host aliases zone cache format key=''
    read -r site uid host zone cache format < <(
        jq -r '[.site_id,.submit_uid,.canonical_host,.zone,.cache_root,.key_format] | @tsv' "$manifest")
    aliases=$(jq -r '.aliases | join(" ")' "$manifest")
    useradd --no-create-home --user-group --uid "$uid" --shell /usr/sbin/nologin "$site"
    runuser -u "$site" -- test ! -r "$manifest"
    install -d -m 0750 -g "$site" "$work/$site"
    install -m 0640 -g "$site" "$fixture/origin.php" "$work/$site/index.php"
    printf '%s-v1\n' "$site" >"$work/$site/version"
    install -d -m 0700 -o www-data -g www-data "$cache"
    # shellcheck disable=SC2016 # Nginx expands its own variables when handling the GET.
    case "$format" in
        scheme-get-host-path) key='fastcgi_cache_key "${scheme}GET$host$cache_uri";' ;;
        scheme-host-path) ;; # inherited
        *) return 1 ;;
    esac
    printf 'fastcgi_cache_path %s levels=1:2 keys_zone=%s:1m max_size=16m use_temp_path=off;\n' \
        "$cache" "$zone" >>"$work/zones.conf"
    cat >"$work/$site.pool" <<EOF
[$site]
user = $site
group = $site
listen = $work/$site.fpm.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0600
pm = static
pm.max_children = 1
php_admin_value[open_basedir] = $work/$site
EOF
    cat >"$work/$site.conf" <<EOF
server {
    listen 127.0.0.1:18080;
    server_name $host $aliases;
    location / {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $work/$site/index.php;
        fastcgi_pass unix:$work/$site.fpm.sock;
        fastcgi_cache $zone;
        $key
        fastcgi_cache_valid 200 10m;
        fastcgi_cache_bypass \$http_x_fixture_origin;
        fastcgi_no_cache \$http_x_fixture_origin;
        add_header X-FastCGI-Cache \$upstream_cache_status always;
    }
}
EOF
    printf '%s uid=%s zone=%s root=%s key_format=%s\n' "$site" "$uid" "$zone" "$cache" "$format"
}
for manifest in "${sites[@]}"; do configure_site "$manifest"; done
nginx -t -c "$work/nginx.conf"
fpm="php-fpm$(php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;')"
"$fpm" -t -y "$work/fpm.conf"
"$fpm" -F -y "$work/fpm.conf" &
pids+=("$!")
nginx -c "$work/nginx.conf" &
pids+=("$!")
for ((i=0; i<100; i++)); do
    if [[ -S $work/site-a.fpm.sock && -S $work/site-b.fpm.sock ]] &&
        curl --noproxy '*' -s --max-time 1 http://127.0.0.1:18080/ -o /dev/null; then break; fi
    sleep 0.05
done

pages() {
    local manifest=$1 expected=$2 version=$3 host site uid path body status cache_header
    local -a options=()
    read -r site host uid < <(jq -r '[.site_id,.canonical_host,.submit_uid] | @tsv' "$manifest")
    if [[ $expected == BYPASS ]]; then options=(-H 'X-Fixture-Origin: 1'); fi
    while IFS= read -r path; do
        status=$(curl --noproxy '*' --path-as-is --max-time 5 -sS -H "Host: $host" "${options[@]}" \
            -D "$work/headers" -o "$work/body" -w '%{http_code}' "http://127.0.0.1:18080$path")
        cache_header=$(awk 'tolower($1) == "x-fastcgi-cache:" {sub(/\r$/, "", $2); print $2}' "$work/headers")
        body=$(<"$work/body")
        printf 'GET %s%s %s %s %s\n' "$host" "$path" "$status" "$cache_header" "$body"
        [[ $status == 200 && $cache_header == "$expected" && $body == "$site-$version uid=$uid $path" ]] || return 1
    done < <(jq -r '.warm_paths[]' "$manifest")
}

for manifest in "${sites[@]}"; do pages "$manifest" MISS v1; done
for manifest in "${sites[@]}"; do pages "$manifest" HIT v1; done

# Check Nginx's actual file name, hash levels and stored raw key under each root.
for manifest in "${sites[@]}"; do
    read -r site cache < <(jq -r '[.site_id,.cache_root] | @tsv' "$manifest")
    key=$(jq -er --arg site "$site" '.[] | select(.site_id == $site) | .key' "$fixture/keys.json")
    digest=$(printf %s "$key" | md5sum | cut -d' ' -f1)
    file="$cache/${digest: -1}/${digest: -3:2}/$digest"
    grep -aFx "KEY: $key" "$file"
    [[ $(find "$cache" -type f | wc -l) -eq 2 ]]
    for peer in site-a site-b; do runuser -u "$peer" -- test ! -w "$cache"; done
done

# Only change either origin after both pages for both sites have served a HIT.
for manifest in "${sites[@]}"; do
    site=$(jq -er '.site_id' "$manifest")
    printf '%s-v2\n' "$site" >"$work/$site/version"
done
for manifest in "${sites[@]}"; do pages "$manifest" BYPASS v2; done
for manifest in "${sites[@]}"; do pages "$manifest" HIT v1; done
echo 'PASS cache contract v1 and both isolated warm sites'

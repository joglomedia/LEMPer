#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Fixed PHP 8.3 FPM Instance                                       |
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


# This control requires the stock unit and executable from the installed package.
function lemper_panel_php83_package() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 3s dpkg-query -W -f='${Status}\t${Version}\t${source:Package}\n' php8.3-fpm
}

function lemper_panel_php83_unit() {
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p Id,LoadState,ActiveState,SubState,MainPID,UnitFileState,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID php8.3-fpm.service
}

function lemper_panel_php83_vendor() (
    set -o pipefail
    local tree="$1" fragment="$2" manifest="$1/var/lib/dpkg/info/php8.3-fpm.md5sums" binary="$1/usr/sbin/php-fpm8.3" digest file
    lemper_panel_root_file "$manifest" && lemper_panel_root_file "$binary" && [[ -x "$binary" ]] &&
        lemper_panel_root_file "$fragment" || return 1
    for file in "$binary" "$fragment"; do
        digest=$(awk -v path="${file#"$tree/"}" '$2 == path {print $1}' "$manifest") || return 1
        [[ "$digest" =~ ^[a-f0-9]{32}$ && "$(md5sum < "$file")" == "$digest  -" ]] || return 1
    done
)

function lemper_panel_php83_config() (
    set -o pipefail
    local tree="$1" scratch="$2" root="$1/etc/php/8.3" conf="$1/etc/php/8.3/fpm/php-fpm.conf" file target
    local -a files=()
    lemper_directory_trusted "$root/fpm/pool.d" && lemper_directory_trusted "$root/fpm/conf.d" &&
        lemper_directory_trusted "$root/mods-available" || return 3
    files=("$conf" "$root/fpm/php.ini" "$root/fpm/pool.d/"*.conf)
    (("${#files[@]}" <= 258)) || return 3
    for file in "${files[@]}"; do
        lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 1048576 ]] || return 3
    done
    awk -F= '
        /^[[:space:]]*include[[:space:]]*=/ {
            if (FILENAME != ARGV[1] || $2 !~ /^[[:space:]]*\/etc\/php\/8[.]3\/fpm\/pool[.]d\/\*[.]conf[[:space:]]*$/) exit 1
            includes++
        }
        END {if (includes != 1) exit 1}
    ' "${files[@]}" || return 3
    for file in "$root/fpm/conf.d/"*.ini; do
        [[ -e "$file" || -L "$file" ]] || continue
        if [[ -L "$file" ]]; then
            [[ "$(stat -c %u -- "$file")" == 0 ]] || return 3
            target=$(realpath -e -- "$file") && [[ "${target%/*}" == "$root/mods-available" ]] || return 3
        else
            target="$file"
        fi
        lemper_panel_root_file "$target" && [[ "$(stat -c %s -- "$target")" -le 1048576 ]] || return 3
        files+=("$target")
    done
    (("${#files[@]}" <= 386)) || return 3
    awk '
        /^[[:space:]]*\[/ {pool=$0; sub(/^[[:space:]]*\[/,"",pool); sub(/\].*$/,"",pool)}
        /^[[:space:]]*listen[[:space:]]*=/ {
            socket=$0
            sub(/^[^=]*=[[:space:]]*/,"",socket); sub(/[[:space:]]*(;.*)?$/,"",socket)
            gsub(/\$pool/,pool,socket)
            sub(/^\/var\/run\//,"/run/",socket)
            if (socket !~ /^\/run\/php\/php8[.]3-fpm([.][a-z0-9_-]+)?[.]sock$/ || seen[socket]++) exit 1
            print socket
        }
    ' "$root/fpm/pool.d/"*.conf > "$scratch/php-sockets" &&
        [[ -s "$scratch/php-sockets" ]] || return 3
    lemper_panel_php83_validate "$conf" || return 4
    # File names and digests stay inside the root adapter.
    { sha256sum "${files[@]}" && find "$root/fpm/conf.d" -maxdepth 1 -name '*.ini' -printf '%f:%l\n' | LC_ALL=C sort; } |
        sha256sum | cut -d ' ' -f 1
)

function lemper_panel_php83_validate() {
    PHPRC=/etc/php/8.3/fpm/php.ini PHP_INI_SCAN_DIR=/etc/php/8.3/fpm/conf.d \
        timeout -k 1s 8s /usr/sbin/php-fpm8.3 -t --fpm-config "$1" >/dev/null 2>&1
}

function lemper_panel_php83_sites() (
    set -o pipefail
    local tree="$1" scratch="$2" registered domain conf file hits
    local -A record=()
    registered=$(lemper_panel_service_sites "$tree" "$scratch") || return 1
    : > "$scratch/php-sites" || return 1
    jq -r '.[]' <<< "$registered" | while IFS= read -r domain; do
        conf=$(lemper_panel_publication_vhost "$tree" "$domain") || return 1
        lemper_directory_trusted "$tree/etc/nginx/site-apps/$domain" || return 1
        hits=false
        lemper_panel_publication_record "$tree/etc/lemper/sites/$domain.conf" record without-database || return 1
        if [[ "${record[RUNTIME]:-}" == php@8.3 ]]; then hits=true; fi
        for file in "$conf" "$tree/etc/nginx/site-apps/$domain/"*.conf; do
            [[ -e "$file" || -L "$file" ]] || continue
            lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 1048576 ]] || return 1
            if grep -Eq '^[[:space:]]*fastcgi_pass[[:space:]]+unix:/(var/)?run/php/php8[.]3-fpm([.][a-z0-9_-]+)?[.]sock;' "$file"; then hits=true; fi
        done
        if [[ "$hits" == true ]]; then printf '%s\n' "$domain"; fi
    done > "$scratch/php-sites" || return 1
    jq -Rsc 'split("\n") | map(select(length>0))' "$scratch/php-sites"
)

function lemper_panel_php83_start() {
    [[ -z "$1" ]] || return 1
    lemper_exec timeout -k 1s 8s /usr/bin/systemctl start php8.3-fpm.service
}

function lemper_panel_php83_confirm() {
    local scratch="$1" state sockets socket deadline=$((SECONDS + 5))
    while (( SECONDS < deadline )); do
        if state=$(lemper_panel_php83_unit) &&
            grep -Fxq 'ActiveState=active' <<< "$state" && grep -Fxq 'SubState=running' <<< "$state" &&
            grep -Eq '^MainPID=[1-9][0-9]*$' <<< "$state"; then
            sockets=$(timeout -k 1s 2s ss -Hxl) || return 1
            while IFS= read -r socket; do
                if [[ ! -S "$socket" ]] ||
                    ! awk -v path="$socket" '$2 == "LISTEN" && $5 == path {matched=1} END {exit !matched}' <<< "$sockets"; then
                    continue 2
                fi
            done < "$scratch/php-sockets"
            return 0
        fi
        sleep .1
    done
    return 1
}

function lemper_panel_php83_locked() {
    local tree="$1" verb="$2" request="$3" scratch="$4" subject policy generation status version source state key value sites
    local boot=unknown ownership=external health=unknown validation=unchecked revision='' config marker fragment directory id claim rc=0
    local observed
    local -A prop=()
    subject=$(jq -er .subject <<< "$request") && policy=$(lemper_panel_service_authority "$tree" "$subject" service.php83.start) || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    state=$(lemper_panel_php83_unit) || state=''
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Za-z]+$ ]] || continue
        [[ -z "${prop[$key]+set}" ]] || return 1
        prop[$key]="$value"
    done <<< "$state"
    IFS=$'\t' read -r status version source <<< "$(lemper_panel_php83_package 2>/dev/null)" || return 1
    if [[ "$status" != 'install ok installed' ]]; then
        version='' source='' ownership=absent health=absent
    else
        [[ "$version" =~ ^[a-zA-Z0-9.+:~_-]{1,96}$ && "$source" =~ ^[a-z0-9.+-]{1,48}$ ]] || return 1
        case "${prop[ActiveState]:-}:${prop[SubState]:-}" in
            active:running) health=active ;; inactive:dead) health=stopped ;; failed:*) health=failed ;;
        esac
        case "${prop[UnitFileState]:-}" in
            enabled|enabled-runtime|disabled|static|masked) boot="${prop[UnitFileState]}" ;;
        esac
        marker="$tree/etc/lemper/installed/php-8.3"
        case "${prop[FragmentPath]:-}" in
            /lib/systemd/system/php8.3-fpm.service|/usr/lib/systemd/system/php8.3-fpm.service)
                fragment=$(realpath -e -- "$tree${prop[FragmentPath]}") || return 1 ;;
        esac
        if lemper_panel_root_file "$marker" && [[ ! -s "$marker" ]]; then
            ownership=managed
            if [[ "${fragment:-}" == "$tree/usr/lib/systemd/system/php8.3-fpm.service" &&
                "${prop[Id]:-}" == php8.3-fpm.service && "${prop[LoadState]:-}" == loaded &&
                "${prop[NeedDaemonReload]:-}" == no && -z "${prop[DropInPaths]-missing}" ]] &&
                lemper_panel_php83_vendor "$tree" "$fragment"; then
                ownership=verified
            fi
        fi
    fi
    sites=$(lemper_panel_php83_sites "$tree" "$scratch") || return 1
    directory="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION/php83"
    if [[ "$verb" == php-start ]]; then
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        lemper_panel_service_state_dir "${directory%/*}" && lemper_panel_service_state_dir "$directory" || return 1
        id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" '. + ($policy | {login,uid,stack:.id})' <<< "$request") || return 1
        lemper_panel_service_replay "$directory/$id.json" "$claim" "$id" "$health" php83 || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    local pending=false
    if [[ -e "$directory/pending" || -L "$directory/pending" ]]; then pending=true; fi
    if [[ "$ownership" == verified && "$health" == stopped && "$pending" == false ]]; then
        rc=0
        config=$(lemper_panel_php83_config "$tree" "$scratch") || rc=$?
        case "$rc" in
            0) revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$state" "$version" "$sites" "$config" \
                    "$(sha256sum "$fragment")" "$(stat -c '%d:%i:%z' -- "$marker")" | sha256sum) || return 1
                revision="${revision%% *}"; validation=valid ;;
            3) ;;
            4) validation=invalid ;;
            *) return 1 ;;
        esac
    fi
    if [[ "$verb" == php-review ]]; then
        observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
        jq -nc --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --argjson sites "$sites" --arg version "$version" --arg source "$source" \
            --arg boot "$boot" --arg ownership "$ownership" --argjson pending "$pending" --arg observed_at "$observed" \
            '{service:"php83",$generation,$revision,$validation,$health,$sites,$version,$source,$boot,$ownership,$pending,$observed_at}'
        return
    fi
    [[ "$validation" == valid && "$(jq -er .revision <<< "$request")" == "$revision" ]] || return 4
    lemper_panel_service_note "$directory/$id.json" "$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim")" &&
        lemper_panel_service_note "$directory/pending" "$id" || return 1
    if lemper_panel_php83_start "$tree" >/dev/null 2>&1 && lemper_panel_php83_confirm "$scratch"; then
        lemper_panel_service_note "$directory/$id.json" "$(jq -c '. + {outcome:"started"}' <<< "$claim")" &&
            lemper_exec rm -- "$directory/pending" && lemper_exec sync -- "$directory" || return 1
        lemper_panel_service_result "$id" started active php83
    else
        lemper_panel_service_result "$id" unconfirmed unknown php83
    fi
}

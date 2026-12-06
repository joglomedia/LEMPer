#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel PHP-FPM Instance Controls                                       |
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
function lemper_panel_php_package() {
    local branch="$1"
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 3s dpkg-query -W -f='${Status}\t${Version}\t${source:Package}\n' "php$branch-fpm"
}

function lemper_panel_php_unit() {
    local branch="$1"
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p Id,LoadState,ActiveState,SubState,MainPID,UnitFileState,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID "php$branch-fpm.service"
}

function lemper_panel_php_vendor() (
    set -o pipefail
    local tree="$1" fragment="$2" branch="$3" digest file relative alternate
    local manifest="$1/var/lib/dpkg/info/php$branch-fpm.md5sums" binary="$1/usr/sbin/php-fpm$branch"
    lemper_panel_root_file "$manifest" && lemper_panel_root_file "$binary" && [[ -x "$binary" ]] &&
        lemper_panel_root_file "$fragment" || return 1
    for file in "$binary" "$fragment"; do
        relative="${file#"$tree/"}"
        alternate=''
        # Debian packages can list the unit under lib/ on a merged-/usr host.
        # Accept that name only when it resolves to the exact loaded fragment.
        case "$relative" in
            usr/lib/systemd/system/*) alternate="${relative#usr/}" ;;
            lib/systemd/system/*) alternate="usr/$relative" ;;
        esac
        if [[ -n "$alternate" && "$(realpath -e -- "$tree/$alternate")" != "$file" ]]; then alternate=''; fi
        digest=$(awk -v path="$relative" -v alias="$alternate" \
            '$2 == path || (alias != "" && $2 == alias) {print $1}' "$manifest") || return 1
        [[ "$digest" =~ ^[a-f0-9]{32}$ && "$(md5sum < "$file")" == "$digest  -" ]] || return 1
    done
)

function lemper_panel_php_config() (
    set -o pipefail
    local tree="$1" scratch="$2" branch="$3" root="$1/etc/php/$3" file target
    local conf="$root/fpm/php-fpm.conf"
    local -a files=()
    lemper_directory_trusted "$root/fpm/pool.d" && lemper_directory_trusted "$root/fpm/conf.d" &&
        lemper_directory_trusted "$root/mods-available" || return 3
    files=("$conf" "$root/fpm/php.ini" "$root/fpm/pool.d/"*.conf)
    (("${#files[@]}" <= 258)) || return 3
    for file in "${files[@]}"; do
        lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 1048576 ]] || return 3
    done
    awk -F= -v include="/etc/php/$branch/fpm/pool.d/*.conf" '
        /^[[:space:]]*include[[:space:]]*=/ {
            path=$2; sub(/^[[:space:]]*/, "", path); sub(/[[:space:]]*$/, "", path)
            if (NF != 2 || FILENAME != ARGV[1] || path != include) exit 1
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
    awk -v prefix="/run/php/php$branch-fpm" '
        /^[[:space:]]*\[/ {pool=$0; sub(/^[[:space:]]*\[/,"",pool); sub(/\].*$/,"",pool)}
        /^[[:space:]]*listen[[:space:]]*=/ {
            socket=$0
            sub(/^[^=]*=[[:space:]]*/,"",socket); sub(/[[:space:]]*(;.*)?$/,"",socket)
            gsub(/\$pool/,pool,socket)
            sub(/^\/var\/run\//,"/run/",socket)
            if (index(socket, prefix) != 1 || substr(socket, length(prefix)+1) !~ /^([.][a-z0-9_-]+)?[.]sock$/ || seen[socket]++) exit 1
            print socket
        }
    ' "$root/fpm/pool.d/"*.conf > "$scratch/php-sockets" &&
        [[ -s "$scratch/php-sockets" ]] || return 3
    lemper_panel_php_validate "$conf" "$branch" || return 4
    # File names and digests stay inside the root adapter.
    { sha256sum "${files[@]}" && find "$root/fpm/conf.d" -maxdepth 1 -name '*.ini' -printf '%f:%l\n' | LC_ALL=C sort; } |
        sha256sum | cut -d ' ' -f 1
)

function lemper_panel_php_validate() {
    local branch="$2"
    PHPRC="/etc/php/$branch/fpm/php.ini" PHP_INI_SCAN_DIR="/etc/php/$branch/fpm/conf.d" \
        timeout -k 1s 8s "/usr/sbin/php-fpm$branch" -t --fpm-config "$1" >/dev/null 2>&1
}

function lemper_panel_php_sites() (
    set -o pipefail
    local tree="$1" scratch="$2" branch="$3" registered domain conf file hits
    local -A record=()
    registered=$(lemper_panel_service_sites "$tree" "$scratch") || return 1
    : > "$scratch/php-sites" || return 1
    jq -r '.[]' <<< "$registered" | while IFS= read -r domain; do
        conf=$(lemper_panel_publication_vhost "$tree" "$domain") || return 1
        lemper_directory_trusted "$tree/etc/nginx/site-apps/$domain" || return 1
        hits=false
        lemper_panel_publication_record "$tree/etc/lemper/sites/$domain.conf" record without-database || return 1
        if [[ "${record[RUNTIME]:-}" == "php@$branch" ]]; then hits=true; fi
        for file in "$conf" "$tree/etc/nginx/site-apps/$domain/"*.conf; do
            [[ -e "$file" || -L "$file" ]] || continue
            lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 1048576 ]] || return 1
            if grep -Eq "^[[:space:]]*fastcgi_pass[[:space:]]+unix:/(var/)?run/php/php8[.]${branch#8.}-fpm([.][a-z0-9_-]+)?[.]sock;" "$file"; then hits=true; fi
        done
        if [[ "$hits" == true ]]; then printf '%s\n' "$domain"; fi
    done > "$scratch/php-sites" || return 1
    jq -Rsc 'split("\n") | map(select(length>0))' "$scratch/php-sites"
)

function lemper_panel_php_change() {
    local tree="$1" action="$2" unit="php$3-fpm.service"
    [[ -z "$tree" ]] || return 1
    case "$action" in
        start) lemper_exec timeout -k 1s 8s /usr/bin/systemctl start "$unit" ;;
        restart)
            lemper_exec timeout -k 1s 15s /usr/bin/systemctl restart "$unit" ;;
        enable|disable)
            # The manager writes native systemd links on the host. The
            # systemctl CLI also invokes a local SysV compatibility script,
            # which would require granting this gateway filesystem writes.
            local -a manager=(/usr/bin/busctl --system --timeout=5s call org.freedesktop.systemd1
                /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager)
            if [[ "$action" == enable ]]; then
                lemper_exec "${manager[@]}" EnableUnitFiles asbb 1 "$unit" false false || return 1
            else
                lemper_exec "${manager[@]}" DisableUnitFiles asb 1 "$unit" false || return 1
            fi
            lemper_exec "${manager[@]}" Reload ;;
        *) return 1 ;;
    esac
}

function lemper_panel_php_confirm() {
    local scratch="$1" previous="$2" branch="$3" state sockets socket invocation ready deadline=$((SECONDS + 5))
    while (( SECONDS < deadline )); do
        if state=$(lemper_panel_php_unit "$branch") &&
            grep -Fxq 'ActiveState=active' <<< "$state" && grep -Fxq 'SubState=running' <<< "$state" &&
            grep -Eq '^MainPID=[1-9][0-9]*$' <<< "$state"; then
            if [[ -n "$previous" ]]; then
                invocation=$(awk -F= '$1 == "InvocationID" {print $2}' <<< "$state") || return 1
                if [[ ! "$invocation" =~ ^[a-f0-9]{32}$ || "$invocation" == "$previous" ]]; then
                    sleep .1
                    continue
                fi
            fi
            sockets=$(timeout -k 1s 2s ss -Hxl) || return 1
            ready=true
            while IFS= read -r socket; do
                if [[ ! -S "$socket" ]] ||
                    ! awk -v path="$socket" '$2 == "LISTEN" && $5 == path {matched=1} END {exit !matched}' <<< "$sockets"; then
                    ready=false
                    break
                fi
            done < "$scratch/php-sockets"
            if [[ "$ready" == true ]]; then return 0; fi
        fi
        sleep .1
    done
    return 1
}

function lemper_panel_php_confirm_boot() {
    local expected="$1" before="$2" health="$3" branch="$4" after before_runtime after_runtime
    local properties='^(ActiveState|SubState|MainPID|InvocationID)='
    after=$(lemper_panel_php_unit "$branch") && grep -Fxq "UnitFileState=$expected" <<< "$after" &&
        grep -Fxq 'NeedDaemonReload=no' <<< "$after" || return 1
    if [[ "$health" == stopped ]]; then properties='^(ActiveState|SubState|MainPID)='; fi
    before_runtime=$(grep -E "$properties" <<< "$before" | LC_ALL=C sort) &&
        after_runtime=$(grep -E "$properties" <<< "$after" | LC_ALL=C sort) &&
        [[ -n "$before_runtime" && "$before_runtime" == "$after_runtime" ]]
}

function lemper_panel_php_locked() {
    local tree="$1" verb="$2" request="$3" scratch="$4" subject policy generation status version source state key value sites
    local boot=unknown ownership=external health=unknown validation=unchecked revision='' config marker fragment directory id claim rc=0
    local observed action wire_action='' success=started review=false boot_action=false eligible=false confirmed=false output_boot=''
    local old_invocation='' config_data='' unit_digest marker_stamp
    local service="$5" branch unit
    local -A prop=()
    [[ "$service" =~ ^php8[2-5]$ ]] || return 3
    branch="8.${service:4}"
    unit="php$branch-fpm.service"
    case "$verb" in
        php-review) action=start; review=true ;;
        php-review-*) action="${verb#php-review-}"; review=true ;;
        php-*) action="${verb#php-}" ;;
    esac
    case "$action" in
        start) ;;
        restart) wire_action="$action"; success=restarted ;;
        enable|disable) wire_action="$action"; success="${action}d"; boot_action=true ;;
        *) return 3 ;;
    esac
    subject=$(jq -er .subject <<< "$request") &&
        policy=$(lemper_panel_service_authority "$tree" "$subject" "service.$service.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    state=$(lemper_panel_php_unit "$branch") || state=''
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Za-z]+$ ]] || continue
        [[ -z "${prop[$key]+set}" ]] || return 1
        prop[$key]="$value"
    done <<< "$state"
    IFS=$'\t' read -r status version source <<< "$(lemper_panel_php_package "$branch" 2>/dev/null)" || return 1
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
        marker="$tree/etc/lemper/installed/php-$branch"
        case "${prop[FragmentPath]:-}" in
            /lib/systemd/system/"$unit"|/usr/lib/systemd/system/"$unit")
                fragment=$(realpath -e -- "$tree${prop[FragmentPath]}") || return 1 ;;
        esac
        if lemper_panel_root_file "$marker" && [[ ! -s "$marker" ]]; then
            ownership=managed
            if [[ ( "${fragment:-}" == "$tree/usr/lib/systemd/system/$unit" ||
                    "${fragment:-}" == "$tree/lib/systemd/system/$unit" ) &&
                "${prop[Id]:-}" == "$unit" && "${prop[LoadState]:-}" == loaded &&
                "${prop[NeedDaemonReload]:-}" == no && -z "${prop[DropInPaths]-missing}" ]] &&
                lemper_panel_php_vendor "$tree" "$fragment" "$branch"; then
                ownership=verified
            fi
        fi
    fi
    sites=$(lemper_panel_php_sites "$tree" "$scratch" "$branch") || return 1
    directory="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION/$service"
    if [[ "$boot_action" == true ]]; then output_boot="$boot"; fi
    if [[ "$review" == false ]]; then
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        lemper_panel_service_state_dir "${directory%/*}" && lemper_panel_service_state_dir "$directory" || return 1
        id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" --arg action "$wire_action" '
                . + ($policy | {login,uid,stack:.id}) + (if $action == "" then {} else {$action} end)
            ' <<< "$request") || return 1
        lemper_panel_service_replay "$directory/$id.json" "$claim" "$id" "$health" "$service" "$success" "$wire_action" "$output_boot" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    local pending=false
    if [[ -e "$directory/pending" || -L "$directory/pending" ]]; then pending=true; fi
    case "$action:$health:$boot" in
        start:stopped:*) eligible=true ;;
        restart:active:*)
            old_invocation="${prop[InvocationID]:-}"
            if [[ "$old_invocation" =~ ^[a-f0-9]{32}$ && "${prop[MainPID]:-}" =~ ^[1-9][0-9]*$ ]]; then eligible=true; fi ;;
        enable:active:disabled|enable:stopped:disabled|disable:active:enabled|disable:stopped:enabled)
            if [[ "$health" == active && "${prop[MainPID]:-}" =~ ^[1-9][0-9]*$ &&
                "${prop[InvocationID]:-}" =~ ^[a-f0-9]{32}$ ]] ||
                [[ "$health" == stopped && "${prop[MainPID]:-}" == 0 ]]; then eligible=true; fi ;;
    esac
    if [[ "$ownership" == verified && "$eligible" == true && "$pending" == false ]]; then
        rc=0
        if [[ "$action" != disable ]]; then
            config=$(lemper_panel_php_config "$tree" "$scratch" "$branch") || rc=$?
            if [[ "$rc" == 0 ]]; then validation=valid; fi
        fi
        case "$rc" in
            0) unit_digest=$(sha256sum "$fragment") && marker_stamp=$(stat -c '%d:%i:%z' -- "$marker") || return 1
                config_data=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$state" "$version" "$sites" "${config:-}" \
                    "$unit_digest" "$marker_stamp" | sha256sum) || return 1
                if [[ -n "$wire_action" ]]; then config_data=$(printf '%s\0' "$wire_action" "$config_data" | sha256sum) || return 1; fi
                revision="${config_data%% *}" ;;
            3) ;;
            4) validation=invalid ;;
            *) return 1 ;;
        esac
    fi
    if [[ "$review" == true ]]; then
        observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
        jq -nc --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --argjson sites "$sites" --arg version "$version" --arg source "$source" \
            --arg boot "$boot" --arg ownership "$ownership" --argjson pending "$pending" --arg observed_at "$observed" \
            --arg action "$wire_action" --arg service "$service" \
            '{$service,$generation,$revision,$validation,$health,$sites,$version,$source,$boot,$ownership,$pending,$observed_at}
             + (if $action == "" then {} else {$action} end)'
        return
    fi
    [[ -n "$revision" && "$(jq -er .revision <<< "$request")" == "$revision" ]] || return 4
    lemper_panel_service_note "$directory/$id.json" "$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim")" &&
        lemper_panel_service_note "$directory/pending" "$id" || return 1
    if lemper_panel_php_change "$tree" "$action" "$branch" >/dev/null 2>&1; then
        if [[ "$boot_action" == true ]]; then
            if lemper_panel_php_confirm_boot "$success" "$state" "$health" "$branch"; then confirmed=true; output_boot="$success"; fi
        elif lemper_panel_php_confirm "$scratch" "$old_invocation" "$branch"; then
            confirmed=true health=active
        fi
    fi
    if [[ "$confirmed" == true ]]; then
        lemper_panel_service_note "$directory/$id.json" "$(jq -c --arg outcome "$success" '. + {$outcome}' <<< "$claim")" &&
            lemper_exec rm -- "$directory/pending" && lemper_exec sync -- "$directory" || return 1
        lemper_panel_service_result "$id" "$success" "$health" "$service" "$wire_action" "$output_boot"
    else
        lemper_panel_service_result "$id" unconfirmed unknown "$service" "$wire_action"
    fi
}

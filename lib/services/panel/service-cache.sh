#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Redis and Valkey Service Controls                                       |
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


function lemper_panel_cache_service_unit() {
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p Id,LoadState,ActiveState,SubState,MainPID,UnitFileState,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID \
        "$1-server.service"
}

function lemper_panel_cache_service_package() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 3s dpkg-query -W -f='${Status}\t${Version}\t${source:Package}\n' "$1-server"
}

function lemper_panel_cache_service_proof() {
    local tree="$1" backend="$2" path="$3" service="$2-server" unit binary client config
    config="/etc/$backend/$backend.conf"
    case "$path" in /lib/systemd/system/"$service.service"|/usr/lib/systemd/system/"$service.service") ;; *) return 1 ;; esac
    unit=$(realpath -e -- "$tree$path") && [[ "$unit" == "$tree/usr/lib/systemd/system/$service.service" ||
        "$unit" == "$tree/lib/systemd/system/$service.service" ]] || return 1
    binary=$(realpath -e -- "$tree/usr/bin/$service") &&
        [[ "$binary" == "$tree/usr/bin/$service" || "$binary" == "$tree/usr/bin/$backend-check-rdb" ]] || return 1
    client="$tree/usr/bin/$backend-cli"
    [[ -x "$binary" && -x "$client" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/$service.md5sums" "$unit" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/$backend-tools.md5sums" "$binary" "$client" &&
        grep -Fxq "ExecStart=/usr/bin/$service $config --supervised systemd --daemonize no" "$unit"
}

# Read the installer-shaped listener and authentication policy in memory.
# Keep the password inside the adapter and feed it to the local client on stdin.
function lemper_panel_cache_service_password() {
    local config="$1" backend="$2"
    lemper_panel_root_file "$config" && [[ "$(stat -c '%G:%a' -- "$config")" == "$backend:640" &&
        "$(stat -c %s -- "$config")" -le 1048576 ]] || return 1
    awk '
        /^# BEGIN LEMPer cache configuration$/ {begins++; managed=1; next}
        /^# END LEMPer cache configuration$/ {ends++; managed=0; next}
        /^[[:blank:]]*(#|$)/ {next}
        {
            option=tolower($1)
            if (option !~ /^[a-z][a-z0-9-]*$/) {bad=1; exit}
            if (option ~ /^(include|aclfile|user|loadmodule|replicaof|slaveof|rename-command|sentinel|unixsocket)$/) {bad=1; exit}
            if (option == "tls-port" && (NF != 2 || $2 != "0")) {bad=1; exit}
            if (option == "cluster-enabled" && (NF != 2 || $2 != "no")) {bad=1; exit}
            if (option == "bind") {
                binds++
                if ($2 != "127.0.0.1" || NF > 3 || (NF == 3 && $3 != "::1" && $3 != "-::1")) {bad=1; exit}
            }
            if (option == "port") {ports++; if (NF != 2 || $2 != "6379") {bad=1; exit}}
            if (option == "protected-mode") {protection++; if (NF != 2 || $2 != "yes") {bad=1; exit}}
            if (option == "requirepass") {
                passwords++
                if (NF != 2 || $2 !~ /^[A-Za-z0-9_.+-]+$/ || length($2)<16 || length($2)>256) {bad=1; exit}
                password=$2
            }
        }
        END {
            if (bad || managed || begins != 1 || ends != 1 || binds != 1 || ports != 1 || protection != 1 || passwords > 1) exit 1
            print password
        }
    ' "$config"
}

function lemper_panel_cache_service_probe() {
    local backend="$1" pid="$2" password="$3" reply
    local -a client=(timeout -k 1s 4s env -u REDISCLI_AUTH -u VALKEYCLI_AUTH -u REDIS_PASSWORD
        REDISCLI_HISTFILE=/dev/null VALKEYCLI_HISTFILE=/dev/null "/usr/bin/$backend-cli" --raw -h 127.0.0.1 -p 6379)
    reply=$("${client[@]}" PING 2>/dev/null) || return 1
    if [[ -n "$password" ]]; then
        [[ "$reply" == 'NOAUTH '* ]] || return 1
        reply=$({ printf 'AUTH %s\n' "$password"; printf 'INFO server\n'; } | "${client[@]}" 2>/dev/null) || return 1
        [[ "$reply" == OK$'\n'* ]] || return 1
    else
        [[ "$reply" == PONG ]] || return 1
        reply=$("${client[@]}" INFO server 2>/dev/null) || return 1
    fi
    reply="${reply//$'\r'/}"
    grep -Fxq -- "process_id:$pid" <<< "$reply" && grep -Fxq 'redis_mode:standalone' <<< "$reply"
}

function lemper_panel_cache_service_change() {
    local tree="$1" backend="$2" action="$3"
    [[ -z "$tree" && "$backend" =~ ^(redis|valkey)$ && "$action" =~ ^(start|restart)$ ]] || return 1
    lemper_exec timeout -k 1s 20s /usr/bin/systemctl "$action" "$backend-server.service"
}

function lemper_panel_cache_service_confirm() {
    local backend="$1" previous="$2" password="$3" data
    local -A live=()
    data=$(lemper_panel_cache_service_unit "$backend") && lemper_panel_service_props live "$data" &&
        [[ "${live[Id]:-}:${live[LoadState]:-}:${live[ActiveState]:-}:${live[SubState]:-}" == "$backend-server.service:loaded:active:running" &&
        "${live[MainPID]:-}" =~ ^[1-9][0-9]*$ && "${live[InvocationID]:-}" =~ ^[0-9a-f]{32}$ &&
        "${live[InvocationID]}" != "$previous" ]] &&
        lemper_panel_cache_service_probe "$backend" "${live[MainPID]}" "$password"
}

function lemper_panel_cache_service_locked() {
    local tree="$1" request="$3" backend="${2%%-*}" action="${2#*-}" review=false
    [[ "$backend" =~ ^(redis|valkey)$ ]] || return 3
    if [[ "$action" == review-* ]]; then review=true; action="${action#review-}"; fi
    [[ "$action" =~ ^(start|restart)$ ]] || return 3
    local success="${action}ed" subject policy generation status version source data='' dir id claim observed config stamp password=''
    local health=absent ownership=absent boot=unknown validation=unchecked revision='' pending=false rc=0
    local -A unit=()
    subject=$(jq -er .subject <<< "$request") &&
        policy=$(lemper_panel_service_authority "$tree" "$subject" "service.$backend.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    IFS=$'\t' read -r status version source <<< "$(lemper_panel_cache_service_package "$backend" 2>/dev/null)" || return 1
    if [[ "$status" == 'install ok installed' ]]; then
        [[ "$source" == "$backend" && "$version" =~ ^[a-zA-Z0-9.+:~_-]{1,96}$ ]] || return 1
        ownership=external health=unknown
        if data=$(lemper_panel_cache_service_unit "$backend"); then lemper_panel_service_props unit "$data" || return 1; fi
        case "${unit[ActiveState]:-}:${unit[SubState]:-}" in
            active:running) health=active ;; inactive:dead) health=stopped ;; failed:*) health=failed ;;
        esac
        case "${unit[UnitFileState]:-}" in enabled|enabled-runtime|disabled|static|masked) boot="${unit[UnitFileState]}" ;; esac
        if lemper_panel_root_file "$tree/etc/lemper/installed/$backend"; then
            ownership=managed
            if [[ ! -s "$tree/etc/lemper/installed/$backend" &&
                "${unit[Id]:-}:${unit[LoadState]:-}:${unit[NeedDaemonReload]:-}" == "$backend-server.service:loaded:no" &&
                -z "${unit[DropInPaths]-missing}" ]] &&
                lemper_panel_cache_service_proof "$tree" "$backend" "${unit[FragmentPath]:-}"; then ownership=verified; fi
        fi
    else version='' source=''; fi
    dir="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION/$backend"
    if [[ "$review" == false ]]; then
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        lemper_panel_service_state_dir "${dir%/*}" && lemper_panel_service_state_dir "$dir" || return 1
        id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" --arg action "$action" '. + ($policy | {login,uid,stack:.id}) + {$action}' <<< "$request") ||
            return 1
        lemper_panel_service_replay "$dir/$id.json" "$claim" "$id" "$health" "$backend" "$success" "$action" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    if [[ -e "$dir/pending" || -L "$dir/pending" ]]; then pending=true; fi
    if [[ "$ownership" == verified && "$pending" == false ]] && {
        [[ "$action:$health" == start:stopped && "${unit[MainPID]:-}" == 0 ]] ||
        [[ "$action:$health" == restart:active && "${unit[MainPID]:-}" =~ ^[1-9][0-9]*$ &&
            "${unit[InvocationID]:-}" =~ ^[0-9a-f]{32}$ ]];
    }; then
        config="$tree/etc/$backend/$backend.conf"
        if password=$(lemper_panel_cache_service_password "$config" "$backend"); then
            stamp=$(sha256sum < "$config") &&
                revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$backend" "$action" "$data" "$version" "$stamp" | sha256sum) ||
                return 1
            revision="${revision%% *}" validation=valid
        else
            validation=invalid
        fi
    fi
    if [[ "$review" == true ]]; then
        observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
        jq -nc --arg service "$backend" --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --arg version "$version" --arg source "$source" \
            --arg ownership "$ownership" --arg boot "$boot" --argjson pending "$pending" --arg observed_at "$observed" --arg action "$action" \
            '{$service,$generation,$revision,$validation,$health,sites:[],$version,$source,$ownership,$pending,$observed_at,$action,$boot}'
        return
    fi
    [[ -n "$revision" && "$revision" == "$(jq -er .revision <<< "$request")" ]] || return 4
    lemper_panel_service_note "$dir/$id.json" "$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim")" &&
        lemper_panel_service_note "$dir/pending" "$id" || return 1
    if lemper_panel_cache_service_change "$tree" "$backend" "$action" >/dev/null 2>&1 &&
        lemper_panel_cache_service_confirm "$backend" "${unit[InvocationID]:-}" "$password"; then
        lemper_panel_service_note "$dir/$id.json" "$(jq -c --arg outcome "$success" '. + {$outcome}' <<< "$claim")" &&
            lemper_exec rm -- "$dir/pending" && lemper_exec sync -- "$dir" || return 1
        lemper_panel_service_result "$id" "$success" active "$backend" "$action"
    else
        lemper_panel_service_result "$id" unconfirmed unknown "$backend" "$action"
    fi
}

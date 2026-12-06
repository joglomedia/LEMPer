#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Knot DNS Instance Controls                                       |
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


function lemper_panel_dns_service_unit() {
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p Id,LoadState,ActiveState,SubState,MainPID,UnitFileState,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID knot.service
}

function lemper_panel_dns_service_package() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 3s dpkg-query -W -f='${Status}\t${Version}\t${source:Package}\n' knot
}

function lemper_panel_dns_service_control() {
    lemper_exec timeout -k 1s 10s /usr/sbin/knotc -t 8 -s /run/knot/knot.sock -b "$@"
}

function lemper_panel_dns_service_change() {
    local tree="$1" action="$2"
    [[ -z "$tree" ]] || return 1
    case "$action" in
        reload) lemper_panel_dns_service_control reload ;;
        enable|disable) lemper_panel_service_set_boot "$action" knot.service ;;
        start|restart|stop) lemper_exec timeout -k 1s 20s /usr/bin/systemctl "$action" knot.service ;;
        *) return 1 ;;
    esac
}

function lemper_panel_dns_service_props() {
    local -n out="$1"
    local data key value
    out=()
    data=$(lemper_panel_dns_service_unit) || return 1
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Za-z]+$ && ! "${out[$key]+set}" ]] || return 1
        # shellcheck disable=SC2004 # Both callers pass associative arrays.
        out[$key]="$value"
    done <<< "$data"
}

function lemper_panel_dns_service_verified() {
    local tree="$1" path="$2" fragment
    local installed="$tree/etc/lemper/installed/dns" enabled="$tree/etc/knot/lemper/enabled"
    local drop="$tree/etc/systemd/system/knot.service.d/lemper.conf" source
    case "$path" in /lib/systemd/system/knot.service|/usr/lib/systemd/system/knot.service) ;; *) return 1 ;; esac
    fragment=$(realpath -e -- "$tree$path") || return 1
    [[ "$fragment" == "$tree/lib/systemd/system/knot.service" || "$fragment" == "$tree/usr/lib/systemd/system/knot.service" ]] ||
        return 1
    source=$(cd -P -- "${BASH_SOURCE[0]%/*}/../../.." && pwd -P) || return 1
    lemper_panel_root_file "$installed" && [[ ! -s "$installed" ]] &&
        lemper_panel_root_file "$enabled" && [[ ! -s "$enabled" ]] &&
        lemper_panel_root_file "$drop" && cmp -s "$source/etc/knot/lemper.conf" "$drop" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/knot.md5sums" \
            "$fragment" "$tree/usr/sbin/knotc" "$tree/usr/sbin/knotd"
}

function lemper_panel_dns_service_zones() (
    set -o pipefail
    local dir="$1/etc/knot/lemper/published" file domain count=0
    lemper_directory_trusted "$dir" || return 1
    for file in "$dir/"*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        domain="${file##*/}" domain="${domain%.conf}"
        [[ "$domain" == "${domain,,}" ]] && core_is_valid_fqdn "$domain" &&
            ((++count <= 256)) && printf '%s\n' "$domain" || return 1
    done | LC_ALL=C sort
)

function lemper_panel_dns_service_config() (
    set -o pipefail
    local tree="$1" scratch="$2" root="$1/etc/knot/lemper" domain path hash zone serial listen
    lemper_panel_root_file "$root/knot.conf" && [[ "$(stat -c %s -- "$root/knot.conf")" -le 1048576 ]] || return 3
    # The managed profile has one listener, a fixed include and no other zone
    # sources. Reject custom control sockets, inline zones and extra includes.
    listen=$(awk '
        /^[[:blank:]]*(#|$)/ {next}
        /^include: "\/etc\/knot\/lemper\/published\/\*\.conf"$/ {includes++; next}
        /^[^[:space:]]/ && !/^(server|database|key|remote|acl|mod-queryacl|template):$/ {exit 1}
        /^[[:blank:]]+listen:/ {
            if (NF != 2 || !sub(/@53$/, "", $2)) exit 1
            address=$2; listeners++
        }
        END {if (includes != 1 || listeners != 1) exit 1; print address}
    ' "$root/knot.conf") && core_is_valid_ipv4 "$listen" || return 3
    printf '%s\n' "$listen" > "$scratch/dns-listen" || return 1
    : > "$scratch/dns-serials" || return 1
    local -a files=("$root/knot.conf")
    while IFS= read -r domain; do
        [[ -n "$domain" ]] || continue
        path="$root/published/$domain.conf" zone="$root/zones/$domain"
        lemper_panel_root_file "$path" && [[ ! -e "$zone/pending" && ! -L "$zone/pending" ]] &&
            lemper_panel_root_file "$zone/committed" && [[ "$(stat -c %s -- "$zone/committed")" -le 65 ]] || return 3
        hash=$(< "$zone/committed")
        [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 3
        cmp -s -- "$path" <(printf 'zone:\n  - domain: %s\n    file: "/etc/knot/lemper/zones/%s/%s.zone"\n' \
            "$domain" "$domain" "$hash") || return 3
        zone="$zone/$hash.zone"
        lemper_panel_root_file "$zone" && [[ "$(stat -c %s -- "$zone")" -le 1048576 ]] &&
            [[ "$(sha256sum < "$zone")" == "$hash  -" ]] || return 3
        serial=$(awk '$3=="IN" && $4=="SOA" {print $7}' "$zone") &&
            [[ "$serial" =~ ^[0-9]{1,10}$ ]] || return 3
        printf '%s %s\n' "$domain" "$serial" >> "$scratch/dns-serials" || return 1
        files+=("$path")
    done < "$scratch/dns-domains"
    lemper_panel_dns_service_validate "$root/knot.conf" || return 4
    sha256sum -- "${files[@]}" "$scratch/dns-serials" | sed 's/  .*$//' | sha256sum | cut -d' ' -f1
)

function lemper_panel_dns_service_validate() {
    timeout -k 1s 8s /usr/sbin/knotc -c "$1" conf-check >/dev/null 2>&1
}

function lemper_panel_dns_service_confirm() {
    local action="$1" previous="$2" scratch="$3" address sockets domain expected actual transport
    local -A live=()
    lemper_panel_dns_service_props live || return 1
    if [[ "$action" == stop ]]; then
        [[ "${live[ActiveState]:-}:${live[SubState]:-}:${live[MainPID]:-}" == inactive:dead:0 ]] &&
            [[ ! -e /run/knot/knot.sock ]]
        return
    fi
    [[ "${live[ActiveState]:-}:${live[SubState]:-}" == active:running && "${live[MainPID]:-}" =~ ^[1-9][0-9]*$ &&
        "${live[InvocationID]:-}" =~ ^[0-9a-f]{32}$ ]] || return 1
    case "$action" in
        reload) [[ "${live[InvocationID]}" == "$previous" ]] || return 1 ;;
        restart) [[ "${live[InvocationID]}" != "$previous" ]] || return 1 ;;
    esac
    address=$(< "$scratch/dns-listen")
    lemper_panel_dns_service_control status >/dev/null && sockets=$(timeout -k 1s 3s ss -H -lntu 'sport = :53') &&
        awk -v endpoint="$address:53" '$5 == endpoint {seen[$1]=1} END {exit !(seen["tcp"] && seen["udp"])}' <<< "$sockets" ||
        return 1
    while read -r domain expected; do
        for transport in +notcp +tcp; do
            actual=$(lemper_dns_answer "$domain" "$address" "$transport" SOA) && [[ "$actual" == "$expected" ]] || return 1
        done
    done < "$scratch/dns-serials"
}

function lemper_panel_dns_service_confirm_boot() {
    local success="$1" health="$2" pid="$3" invocation="$4"
    local -A live=()
    lemper_panel_dns_service_props live &&
        [[ "${live[Id]:-}:${live[LoadState]:-}:${live[NeedDaemonReload]:-}" == knot.service:loaded:no &&
        "${live[UnitFileState]:-}" == "$success" && "${live[MainPID]:-}" == "$pid" ]] || return 1
    case "$health" in
        active) [[ "${live[ActiveState]:-}:${live[SubState]:-}" == active:running &&
            "${live[InvocationID]:-}" == "$invocation" ]] ;;
        stopped) [[ "${live[ActiveState]:-}:${live[SubState]:-}" == inactive:dead ]] ;;
        *) return 1 ;;
    esac
}

function lemper_panel_dns_service_locked() {
    local tree="$1" verb="$2" request="$3" scratch="$4" action review=false success subject policy generation
    local status version source ownership=absent health=absent validation=unchecked revision='' pending=false rc=0
    local zones directory request_id claim observed outcome result_health candidate
    local boot=unknown result_boot='' boot_action=false stable=false eligible=false confirmed=false
    local -A unit=()
    action="${verb#dns-}"
    if [[ "$action" == review-* ]]; then review=true; action="${action#review-}"; fi
    case "$action" in
        start|restart|reload) success="${action}ed" ;;
        stop) success=stopped ;;
        enable|disable) success="${action}d"; boot_action=true ;;
        *) return 3 ;;
    esac
    subject=$(jq -er .subject <<< "$request") &&
        policy=$(lemper_panel_service_authority "$tree" "$subject" "service.dns.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    IFS=$'\t' read -r status version source <<< "$(lemper_panel_dns_service_package 2>/dev/null)" || return 1
    if [[ "$status" == 'install ok installed' ]]; then
        [[ "$source" == knot && "$version" =~ ^[a-zA-Z0-9.+:~_-]{1,96}$ ]] || return 1
        ownership=external health=unknown
        lemper_panel_dns_service_props unit || unit=()
        case "${unit[ActiveState]:-}:${unit[SubState]:-}" in
            active:running) health=active ;; inactive:dead) health=stopped ;; failed:*) health=failed ;;
        esac
        case "${unit[UnitFileState]:-}" in
            enabled|enabled-runtime|disabled|static|masked) boot="${unit[UnitFileState]}" ;;
        esac
        if lemper_panel_root_file "$tree/etc/lemper/installed/dns"; then
            ownership=managed
            if [[ "${unit[Id]:-}:${unit[LoadState]:-}:${unit[NeedDaemonReload]:-}" == knot.service:loaded:no &&
                "${unit[DropInPaths]:-}" == /etc/systemd/system/knot.service.d/lemper.conf ]] &&
                lemper_panel_dns_service_verified "$tree" "${unit[FragmentPath]:-}"; then
                ownership=verified
            fi
        fi
    else version='' source=''; fi
    lemper_panel_dns_service_zones "$tree" > "$scratch/dns-domains" || return 1
    zones=$(jq -Rsc 'split("\n") | map(select(length>0))' "$scratch/dns-domains") || return 1
    directory="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION/dns"
    if [[ "$boot_action" == true ]]; then result_boot="$boot"; fi
    if [[ "$review" == false ]]; then
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        lemper_panel_service_state_dir "${directory%/*}" && lemper_panel_service_state_dir "$directory" || return 1
        request_id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" --arg action "$action" '. + ($policy | {login,uid,stack:.id}) + {$action}' <<< "$request") ||
            return 1
        lemper_panel_service_replay "$directory/$request_id.json" "$claim" "$request_id" "$health" dns "$success" "$action" "$result_boot" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    if [[ -e "$directory/pending" || -L "$directory/pending" ]]; then pending=true; fi
    if [[ "$health" == active && "${unit[MainPID]:-}" =~ ^[1-9][0-9]*$ &&
        "${unit[InvocationID]:-}" =~ ^[0-9a-f]{32}$ ]] ||
        [[ "$health" == stopped && "${unit[MainPID]:-}" == 0 ]]; then stable=true; fi
    case "$action:$health:$boot" in
        start:stopped:*|restart:active:*|reload:active:*|enable:*:disabled) eligible=true ;;
        stop:active:*|disable:*:enabled)
            if [[ "$zones" == '[]' ]]; then eligible=true; fi ;;
    esac
    if [[ "$ownership" == verified && "$pending" == false && "$stable" == true && "$eligible" == true ]]; then
        rc=0
        candidate=$(lemper_panel_dns_service_config "$tree" "$scratch") || rc=$?
        case "$rc" in
            0)
                revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$action" "$version" "$health" \
                    "${unit[InvocationID]:-}" "${unit[MainPID]:-}" "$candidate" "$result_boot" | sha256sum) || return 1
                revision="${revision%% *}" validation=valid ;;
            3) ;;
            4) validation=invalid ;;
            *) return 1 ;;
        esac
    fi
    if [[ "$review" == true ]]; then
        observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
        jq -nc --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --argjson sites "$zones" --arg version "$version" --arg source "$source" \
            --arg ownership "$ownership" --arg boot "$boot" --argjson pending "$pending" --arg observed_at "$observed" --arg action "$action" \
            '{service:"dns",$generation,$revision,$validation,$health,$sites,$version,$source,$ownership,$pending,$observed_at,$action,$boot}'
        return
    fi
    [[ -n "$revision" && "$revision" == "$(jq -er .revision <<< "$request")" ]] || return 4
    lemper_panel_service_note "$directory/$request_id.json" "$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim")" &&
        lemper_panel_service_note "$directory/pending" "$request_id" || return 1
    outcome=unconfirmed result_health=unknown
    result_boot=''
    if lemper_panel_dns_service_change "$tree" "$action" >/dev/null 2>&1; then
        if [[ "$boot_action" == true ]]; then
            if lemper_panel_dns_service_confirm_boot "$success" "$health" "${unit[MainPID]}" "${unit[InvocationID]:-}"; then
                confirmed=true result_health="$health" result_boot="$success"
            fi
        elif lemper_panel_dns_service_confirm "$action" "${unit[InvocationID]:-}" "$scratch"; then
            confirmed=true result_health=active
            if [[ "$action" == stop ]]; then result_health=stopped; fi
        fi
    fi
    if [[ "$confirmed" == true ]]; then
        outcome="$success"
        lemper_panel_service_note "$directory/$request_id.json" "$(jq -c --arg outcome "$outcome" '. + {$outcome}' <<< "$claim")" &&
            lemper_exec rm -- "$directory/pending" && lemper_exec sync -- "$directory" || return 1
    fi
    lemper_panel_service_result "$request_id" "$outcome" "$result_health" dns "$action" "$result_boot"
}

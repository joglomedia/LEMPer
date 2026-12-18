#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Managed Service Start and Restart                         |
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


function lemper_panel_runtime_service_unit_name() {
    case "$1" in
        mariadb) printf 'mariadb.service\n' ;;
        mongodb) printf 'mongod.service\n' ;;
        pureftpd) printf 'pure-ftpd.service\n' ;;
        vsftpd) printf 'vsftpd.service\n' ;;
        postfix) printf 'postfix@-.service\n' ;;
        dovecot) printf 'dovecot.service\n' ;;
        opendkim|lemper-mail-author|fail2ban|crowdsec) printf '%s.service\n' "$1" ;;
        monit) printf 'lemper-monit.service\n' ;;
        postgres)
            [[ "${2:-}" =~ ^[1-9][0-9]{0,2}$ ]] && printf 'postgresql@%s-main.service\n' "$2" ;;
        postgres-*)
            local cluster
            cluster=$(lemper_panel_postgres_cluster_target "$1") &&
                printf 'postgresql@%s.service\n' "${cluster/ /-}" ;;
        redis|valkey) printf '%s-server.service\n' "$1" ;;
        memcached-memcache|memcached-www-data) printf 'memcached@%s.service\n' "${1#memcached-}" ;;
        *) return 1 ;;
    esac
}

function lemper_panel_runtime_service_unit() {
    local props=Id,LoadState,ActiveState,SubState,MainPID,UnitFileState,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID
    props+=,CanStop,RefuseManualStop,RequiredBy,BoundBy,ConsistsOf,PropagatesStopTo,TriggeredBy
    case "$1" in pure-ftpd.service|vsftpd.service) props+=,SourcePath ;; esac
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p "$props" "$1"
}

function lemper_panel_runtime_service_package() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 3s dpkg-query -W -f='${Status}\t${Version}\t${source:Package}\n' "$1"
}

function lemper_panel_runtime_service_action() {
    case "$1:$2" in
        fail2ban:start|fail2ban:reload|crowdsec:reload|crowdsec:enable|crowdsec:disable) return 0 ;;
        postgres:stop) return 1 ;;
        *:stop)
            if [[ "$1" == postgres-* ]]; then lemper_panel_postgres_cluster_target "$1" >/dev/null
            else lemper_panel_runtime_service_unit_name "$1" >/dev/null; fi ;;
        fail2ban:*) return 1 ;;
        postgres-*:disable) lemper_panel_postgres_cluster_target "$1" >/dev/null ;;
        *:start|*:restart) return 0 ;;
        *) return 1 ;;
    esac
}

function lemper_panel_runtime_service_change() {
    local tree="$1" target="$2" action="$3" unit limit=20
    [[ -z "$tree" && "$action" != disable && "$action" != enable ]] && lemper_panel_runtime_service_action "$target" "$action" &&
        unit=$(lemper_panel_runtime_service_unit_name "$target" "${4:-}") || return 1
    case "$target" in mariadb|postgres|postgres-*|mongodb) limit=30 ;; esac
    lemper_exec timeout -k 1s "${limit}s" /usr/bin/systemctl "$action" "$unit"
}

function lemper_panel_runtime_service_confirm() {
    local target="$1" unit="$2" previous="$3" password="$4" action="$8" data
    local -A live=()
    data=$(lemper_panel_runtime_service_unit "$unit") && lemper_panel_service_props live "$data" &&
        [[ "${live[Id]:-}:${live[LoadState]:-}:${live[ActiveState]:-}" == "$unit:loaded:active" &&
            "${live[InvocationID]:-}" =~ ^[0-9a-f]{32}$ ]] || return 1
    if [[ "$action" == reload ]]; then
        [[ ( "$target" == fail2ban || "$target" == crowdsec ) && "${live[InvocationID]}" == "$previous" && "${live[MainPID]:-}" == "$6" ]] || return 1
    else
        [[ "${live[InvocationID]}" != "$previous" ]] || return 1
    fi
    case "$target" in
        pureftpd|vsftpd)
            lemper_panel_ftp_service_probe "$target" "$unit" "${live[SubState]:-}" "${live[MainPID]:-}" "$6" "$7" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]]
            return ;;
        postfix|dovecot)
            lemper_panel_mail_service_probe "$target" "${live[SubState]:-}" "${live[MainPID]:-}" "$6" "$7" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]]
            return ;;
    esac
    [[ "${live[SubState]:-}" == running && "${live[MainPID]:-}" =~ ^[1-9][0-9]*$ ]] || return 1
    case "$target" in
        mariadb) lemper_panel_mariadb_service_probe "${live[MainPID]}" ;;
        mongodb) lemper_panel_mongodb_service_probe "${live[MainPID]}" ;;
        opendkim|lemper-mail-author)
            [[ "${live[MainPID]}" != "$6" ]] && lemper_panel_mail_filter_probe "$target" "${live[MainPID]}" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]] ;;
        fail2ban)
            lemper_panel_fail2ban_ready "${live[MainPID]}" "$7/fail2ban.jails" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]] ;;
        crowdsec)
            [[ "$action" == reload || "${live[MainPID]}" != "$6" ]] && lemper_panel_crowdsec_ready "$7/crowdsec.ports" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]] ;;
        monit)
            [[ "${live[MainPID]}" != "$6" ]] && lemper_panel_monit_ready "${live[MainPID]}" "$5" &&
                [[ "$(lemper_panel_runtime_service_unit "$unit")" == "$data" ]] ;;
        postgres|postgres-*) lemper_panel_postgres_service_probe "${live[MainPID]}" "$5" ;;
        memcached-*) lemper_panel_memcached_service_probe "${target#memcached-}" "${live[MainPID]}" ;;
        *) lemper_panel_cache_service_probe "$target" "${live[MainPID]}" "$password" ;;
    esac
}

function lemper_panel_runtime_service_locked() {
    local tree="$1" request="$3" scratch="$4" target="${2%-*}" action="${2##*-}" review=false
    if [[ "$target" == *-review ]]; then review=true; target="${target%-review}"; fi
    local unit_name='' package expected_source instance='' config marker major='' port='' profile='' runtime_pid=''
    local cluster='' selection cluster_identity='' cross_pending='' guarded=false roster impact=null start_mode='' output_boot=''
    local success="${action}ed" subject policy generation status version source data='' dir id claim observed stamp password=''
    local health=absent ownership=absent boot=unknown validation=unchecked revision='' pending=false rc=0
    local -A unit=()
    lemper_panel_runtime_service_action "$target" "$action" || return 3
    subject=$(jq -er .subject <<< "$request") &&
        policy=$(lemper_panel_service_authority "$tree" "$subject" "service.$target.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    case "$target" in
        mariadb) package=mariadb-server expected_source=mariadb ;;
        mongodb) package=mongodb-org-server expected_source=mongodb-org ;;
        pureftpd) package=pure-ftpd expected_source=pure-ftpd ;;
        vsftpd) package=vsftpd expected_source=vsftpd ;;
        postfix) package=postfix expected_source=postfix ;;
        dovecot) package=dovecot-core expected_source=dovecot ;;
        opendkim) package=opendkim expected_source=opendkim ;;
        lemper-mail-author) package=rspamd expected_source=rspamd ;;
        fail2ban) package=fail2ban expected_source=fail2ban ;;
        crowdsec|monit) package="$target" expected_source="$target" ;;
        postgres)
            # Keep package observations available when there is no unique cluster to manage.
            major=$(lemper_panel_postgres_service_major "$tree") || major=''
            package="postgresql-${major:-common}" expected_source="$package" ;;
        postgres-*)
            selection=$(lemper_panel_postgres_cluster_target "$target") &&
                read -r major cluster <<< "$selection" || return 3
            package="postgresql-$major" expected_source="$package" ;;
        memcached-*)
            instance="${target#memcached-}" package=memcached expected_source=memcached
            config="$tree/etc/memcached_$instance.conf" ;;
        *)
            package="$target-server" expected_source="$target" config="$tree/etc/$target/$target.conf" ;;
    esac
    marker="$tree/etc/lemper/installed/$expected_source"
    case "$target" in
        postgres) marker="$tree/etc/lemper/installed/postgres" ;;
        postgres-*) marker="$tree/etc/lemper/panel/postgres-clusters/${target#postgres-}" ;;
        mongodb) marker="$tree/var/lib/lemper/mongodb/configured" ;;
        pureftpd) marker="$tree/etc/lemper/installed/pureftpd" ;;
        postfix|dovecot) marker="$tree/etc/lemper-mail/managed" ;;
        opendkim) marker="$tree/etc/lemper-mail/dkim-enabled" ;;
        lemper-mail-author) marker="$tree/etc/lemper-mail/submission-author-user" ;;
    esac
    if [[ "$target" != postgres || -n "$major" ]]; then
        unit_name=$(lemper_panel_runtime_service_unit_name "$target" "$major") || return 3
    fi
    status=''
    if [[ -z "$cluster" || -f "$tree/etc/postgresql/$major/$cluster/postgresql.conf" ]]; then
        IFS=$'\t' read -r status version source <<< "$(lemper_panel_runtime_service_package "$package" 2>/dev/null)" || return 1
    fi
    if [[ "$status" == 'install ok installed' ]]; then
        [[ "$source" == "$expected_source" && "$version" =~ ^[a-zA-Z0-9.+:~_-]{1,96}$ ]] || return 1
        ownership=external health=unknown
        if [[ -n "$unit_name" ]] && data=$(lemper_panel_runtime_service_unit "$unit_name"); then
            lemper_panel_service_props unit "$data" || return 1
        fi
        case "${unit[ActiveState]:-}:${unit[SubState]:-}" in
            active:running) health=active ;; inactive:dead) health=stopped ;; failed:*) health=failed ;;
        esac
        case "${unit[UnitFileState]:-}" in enabled|enabled-runtime|disabled|static|masked) boot="${unit[UnitFileState]}" ;; esac
        if lemper_panel_root_file "$marker"; then
            ownership=managed
            if [[ ( -n "$cluster" || ! -s "$marker" ) &&
                "${unit[Id]:-}:${unit[LoadState]:-}:${unit[NeedDaemonReload]:-}" == "$unit_name:loaded:no" ]]; then
                case "$target" in
                    mariadb)
                        if lemper_panel_mariadb_service_proof "$tree" "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}" "$version"; then
                            ownership=verified
                        fi ;;
                    mongodb)
                        if lemper_panel_mongodb_service_proof "$tree" "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}"; then
                            ownership=verified
                        fi ;;
                    postgres|postgres-*)
                        if lemper_panel_postgres_service_proof "$tree" "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}" "$major" &&
                            { [[ -z "$cluster" ]] || cluster_identity=$(lemper_panel_postgres_cluster_registration "$tree" "$major" "$cluster"); }; then
                            ownership=verified
                        fi ;;
                    memcached-*)
                        if lemper_panel_memcached_service_proof "$tree" "$instance" "${unit[FragmentPath]:-}" "${unit[DropInPaths]:-}"; then
                            ownership=verified
                        fi ;;
                    pureftpd|vsftpd)
                        if lemper_panel_ftp_service_proof "$tree" "$target" "${unit[FragmentPath]:-}" \
                            "${unit[DropInPaths]-missing}" "${unit[SourcePath]-missing}"; then
                            ownership=verified
                            if [[ "${unit[ActiveState]:-}" == active ]]; then
                                health=unknown
                                if runtime_pid=$(lemper_panel_ftp_service_pid "$tree" "$target" "$unit_name" \
                                    "${unit[SubState]:-}" "${unit[MainPID]:-}"); then health=active; fi
                            fi
                        fi ;;
                    postfix|dovecot)
                        if lemper_panel_mail_service_proof "$tree" "$target" \
                            "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}"; then
                            ownership=verified
                            if [[ "$health" == active ]] && ! runtime_pid=$(lemper_panel_mail_service_pid "$tree" "$target" \
                                "${unit[SubState]:-}" "${unit[MainPID]:-}"); then health=unknown; fi
                        fi ;;
                    opendkim|lemper-mail-author)
                        if lemper_panel_mail_filter_proof "$tree" "$target" \
                            "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}"; then
                            ownership=verified
                            if [[ "$health" == active ]]; then
                                if lemper_panel_mail_filter_pid "$tree" "$target" "${unit[MainPID]:-}"; then
                                    runtime_pid="${unit[MainPID]}"
                                else health=unknown; fi
                            fi
                        fi ;;
                    fail2ban)
                        if lemper_panel_fail2ban_proof "$tree" "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}"; then
                            ownership=verified
                            runtime_pid="${unit[MainPID]:-}"
                        fi ;;
                    crowdsec|monit)
                        if "lemper_panel_${target}_proof" "$tree" "${unit[FragmentPath]:-}" "${unit[DropInPaths]-missing}"; then
                            ownership=verified
                            runtime_pid="${unit[MainPID]:-}"
                        fi ;;
                    *)
                        if [[ -z "${unit[DropInPaths]-missing}" ]] &&
                            lemper_panel_cache_service_proof "$tree" "$target" "${unit[FragmentPath]:-}"; then
                            ownership=verified
                        fi ;;
                esac
            fi
        fi
    else version='' source=''; fi
    dir="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION/$target"
    if [[ -n "$cluster" && ( "$action" == stop || "$action" == disable ) ]]; then
        guarded=true
        roster=$(lemper_panel_postgres_workloads "$tree" "$major" "$cluster" "$cluster_identity") &&
            impact=$(jq -c '. + {links:"unchecked", clients:"unchecked"}' <<< "$roster") || return 1
        if [[ "$ownership" == verified && "$health" =~ ^(active|stopped)$ ]] &&
            profile=$(lemper_panel_postgres_service_config "$tree" "$major" "$scratch" "$cluster") &&
            [[ "$(lemper_panel_postgres_cluster_registration "$tree" "$major" "$cluster")" == "$cluster_identity" ]]; then
            read -r port stamp start_mode <<< "$profile" || return 1
        else
            profile=''
        fi
        boot=$(lemper_panel_postgres_boot_state "$start_mode" "${unit[UnitFileState]:-}") || return 1
        if [[ "$action" == disable ]]; then
            success=disabled
            output_boot="$boot"
        else
            success=stopped
        fi
    fi
    if [[ "$action" == stop ]]; then success=stopped; fi
    if [[ "$target" == crowdsec && ( "$action" == enable || "$action" == disable ) ]]; then
        success="${action}d"
        output_boot="$boot"
    fi
    if [[ "$review" == false ]]; then
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        lemper_panel_service_state_dir "${dir%/*}" && lemper_panel_service_state_dir "$dir" || return 1
        id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" --arg action "$action" --arg cluster_identity "$cluster_identity" '
                . + ($policy | {login,uid,stack:.id}) + {$action}
                + (if $cluster_identity == "" then {} else {$cluster_identity} end)
            ' <<< "$request") || return 1
        lemper_panel_service_replay "$dir/$id.json" "$claim" "$id" "$health" "$target" "$success" "$action" "$output_boot" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    # The legacy main-cluster operation and its explicit alias can share a
    # physical target. A pending legacy request can predate a new cluster.
    if [[ "$cluster" == main ]]; then cross_pending="${dir%/*}/postgres/pending"
    elif [[ "$target" == postgres && -n "$major" ]]; then cross_pending="${dir%/*}/postgres-$major-main/pending"; fi
    case "$target" in
        crowdsec|fail2ban|monit) cross_pending="${dir%/*}/$target-packages/pending" ;;
    esac
    if [[ -e "$dir/pending" || -L "$dir/pending" || -e "$cross_pending" || -L "$cross_pending" ]]; then pending=true; fi
    local eligible=false
    case "$action:$health" in
        start:stopped|enable:stopped|disable:stopped)
            if [[ "${unit[MainPID]:-}" == 0 ]]; then eligible=true; fi ;;
        restart:active|reload:active|stop:active|enable:active|disable:active)
            if [[ "${runtime_pid:-${unit[MainPID]:-}}" =~ ^[1-9][0-9]*$ &&
                "${unit[InvocationID]:-}" =~ ^[0-9a-f]{32}$ ]]; then eligible=true; fi ;;
    esac
    if [[ "$action" == stop && -z "$cluster" ]]; then
        if ! lemper_panel_service_can_stop unit; then eligible=false; fi
        case "$target" in
            dovecot|opendkim|lemper-mail-author)
                local smtp_data
                local -A smtp=()
                if ! smtp_data=$(lemper_panel_runtime_service_unit postfix@-.service) ||
                    ! lemper_panel_service_props smtp "$smtp_data" ||
                    [[ "${smtp[Id]:-}:${smtp[LoadState]:-}:${smtp[ActiveState]:-}:${smtp[SubState]:-}:${smtp[MainPID]:-}" != postfix@-.service:loaded:inactive:dead:0 ]]; then
                    eligible=false
                fi ;;
        esac
    fi
    if [[ "$action" == enable && "$boot" != disabled ]]; then eligible=false; fi
    if [[ "$action" == disable && "$boot" != enabled ]]; then eligible=false; fi
    if [[ "$ownership" == verified && "$pending" == false && "$eligible" == true ]]; then
        case "$target" in
            mariadb)
                if ! stamp=$(lemper_panel_mariadb_service_config "$tree"); then validation=invalid; fi ;;
            mongodb)
                if ! stamp=$(lemper_panel_mongodb_service_config "$tree"); then validation=invalid; fi ;;
            postgres)
                if profile=$(lemper_panel_postgres_service_config "$tree" "$major" "$scratch"); then
                    read -r port stamp <<< "$profile" || return 1
                else validation=invalid; fi ;;
            postgres-*)
                if [[ "$guarded" == true ]]; then
                    if [[ -z "$profile" ]] || { [[ "$action" == disable ]] &&
                        ! lemper_panel_postgres_boot_layout "$tree" "$unit_name" "$start_mode" \
                            "${unit[UnitFileState]}" "${unit[FragmentPath]}"; }; then
                        validation=invalid
                    else
                        impact=$(lemper_panel_postgres_impact "$roster" "$unit_name" "$health" "${unit[MainPID]}" "$port") || return 1
                        if ! jq -e '.links == "clear" and .clients == "idle"' <<< "$impact" >/dev/null; then eligible=false; fi
                    fi
                elif profile=$(lemper_panel_postgres_service_config "$tree" "$major" "$scratch" "$cluster") &&
                    [[ "$(lemper_panel_postgres_cluster_registration "$tree" "$major" "$cluster")" == "$cluster_identity" ]]; then
                    read -r port stamp start_mode <<< "$profile" || return 1
                else validation=invalid; fi ;;
            memcached-*)
                if lemper_panel_memcached_service_config "$config" "$instance"; then
                    stamp=$(sha256sum < "$config") || return 1
                else validation=invalid; fi ;;
            pureftpd|vsftpd)
                if { [[ "$action" == start ]] && ! lemper_panel_ftp_port_available "$tree" "$target"; } ||
                    ! stamp=$(lemper_panel_ftp_service_config "$tree" "$target" "$scratch"); then validation=invalid; fi ;;
            postfix|dovecot)
                if ! stamp=$(lemper_panel_mail_service_config "$tree" "$target" "$scratch" "$version" "$action"); then
                    validation=invalid
                fi ;;
            opendkim|lemper-mail-author)
                if ! stamp=$(lemper_panel_mail_filter_config "$tree" "$target" "$action" "$scratch"); then
                    validation=invalid
                fi ;;
            fail2ban)
                if ! stamp=$(lemper_panel_fail2ban_config "$tree" "$action" "$runtime_pid" "$scratch"); then validation=invalid; fi ;;
            crowdsec)
                local mode=active
                if [[ "$health" == stopped ]]; then mode=start; elif [[ "$action" == restart ]]; then mode=restart; fi
                if ! stamp=$(lemper_panel_crowdsec_config "$tree" "$mode" "$scratch"); then validation=invalid; fi ;;
            monit)
                if profile=$(lemper_panel_monit_config "$tree" "${action/stop/active}"); then
                    read -r port stamp <<< "$profile" || return 1
                else validation=invalid; fi ;;
            *)
                if password=$(lemper_panel_cache_service_password "$config" "$target"); then
                    stamp=$(sha256sum < "$config") || return 1
                else validation=invalid; fi ;;
        esac
        if [[ "$validation" != invalid && "$eligible" == true ]]; then
            if [[ -n "$runtime_pid" ]]; then stamp+=":$runtime_pid"; fi
            if [[ -n "$cluster_identity" ]]; then stamp+=":$cluster_identity"; fi
            if [[ "$guarded" == true ]]; then stamp+=":$impact"; fi
            revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$target" "$action" "$data" "$version" "$stamp" | sha256sum) ||
                return 1
            revision="${revision%% *}" validation=valid
        fi
    fi
    if [[ "$review" == true ]]; then
        observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
        jq -nc --arg service "$target" --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --arg version "$version" --arg source "$source" \
            --arg ownership "$ownership" --arg boot "$boot" --argjson pending "$pending" --arg observed_at "$observed" --arg action "$action" \
            --argjson impact "$impact" '{$service,$generation,$revision,$validation,$health,sites:[],$version,$source,
                $ownership,$pending,$observed_at,$action,$boot} + (if $impact == null then {} else {impact:($impact | del(.stamp))} end)'
        return
    fi
    [[ -n "$revision" && "$revision" == "$(jq -er .revision <<< "$request")" ]] || return 4
    lemper_panel_service_note "$dir/$id.json" "$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim")" &&
        lemper_panel_service_note "$dir/pending" "$id" || return 1
    local confirmed=false result_health=active
    lemper_panel_service_phase applying
    case "$target:$action" in
        crowdsec:enable|crowdsec:disable)
            result_health="$health"
            if lemper_panel_service_set_boot "$action" "$unit_name" >/dev/null 2>&1 &&
                lemper_panel_service_phase verifying &&
                [[ "$(lemper_panel_runtime_service_unit "$unit_name")" == "${data/UnitFileState=$boot/UnitFileState=$success}" ]]; then
                output_boot="$success"
                confirmed=true
            fi ;;
        postgres-*:stop)
            result_health=stopped
            if lemper_panel_runtime_service_change "$tree" "$target" "$action" "$major" >/dev/null 2>&1 &&
                lemper_panel_service_phase verifying &&
                lemper_panel_postgres_confirm_stop "$tree" "$unit_name" "$port"; then confirmed=true; fi ;;
        *:stop)
            result_health=stopped
            if lemper_panel_runtime_service_change "$tree" "$target" stop >/dev/null 2>&1 &&
                lemper_panel_service_phase verifying &&
                lemper_panel_service_confirm_stopped "$tree" "$unit_name" "${runtime_pid:-${unit[MainPID]}}" "$boot"; then
                confirmed=true
            fi ;;
        *:disable)
            result_health="$health"
            local start_file="$tree/etc/postgresql/$major/$cluster/start.conf"
            if lemper_panel_postgres_disable_boot "$unit_name" "${unit[UnitFileState]}" "$start_file" "$dir/$id.start.conf" \
                "$start_mode" "$scratch" >/dev/null 2>&1 &&
                lemper_panel_service_phase verifying &&
                lemper_panel_postgres_confirm_disabled "$tree" "$unit_name" "$start_file" "$scratch" "$port" unit; then
                confirmed=true
                output_boot=disabled
            fi ;;
        *)
            if lemper_panel_runtime_service_change "$tree" "$target" "$action" "$major" >/dev/null 2>&1 &&
                lemper_panel_service_phase verifying &&
                lemper_panel_runtime_service_confirm "$target" "$unit_name" "${unit[InvocationID]:-}" "$password" "$port" \
                    "$runtime_pid" "$scratch" "$action"; then confirmed=true; fi ;;
    esac
    if [[ "$confirmed" == true ]] &&
        { [[ -z "$cluster" ]] || [[ "$(lemper_panel_postgres_cluster_registration "$tree" "$major" "$cluster")" == "$cluster_identity" ]]; }; then
        lemper_panel_service_note "$dir/$id.json" "$(jq -c --arg outcome "$success" '. + {$outcome}' <<< "$claim")" &&
            lemper_exec rm -- "$dir/pending" && lemper_exec sync -- "$dir" || return 1
        lemper_panel_service_result "$id" "$success" "$result_health" "$target" "$action" "$output_boot"
    else
        lemper_panel_service_result "$id" unconfirmed unknown "$target" "$action"
    fi
}

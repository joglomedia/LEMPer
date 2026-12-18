#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel PostgreSQL Workloads and Lifecycle                          |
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

function lemper_panel_postgres_workload_document() {
    jq -cesS --arg identity "$1" '
        def reference:
            type == "string" and (
                (length <= 258 and test("\\Asite:([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,63}\\z")) or
                test("\\Aunit:[A-Za-z0-9_][A-Za-z0-9_.@:-]{0,119}[.](service|timer|socket|target|mount|path)\\z") or
                test("\\Aexternal:[a-z0-9][a-z0-9._-]{0,63}\\z"));
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["bindings","complete","identity","version"] and
            .version == 1 and (.complete | type == "boolean") and .identity == $identity and
            (.bindings | type == "array" and length <= 32 and . == unique and all(.[]; reference)))
    ' 2>/dev/null
}

function lemper_panel_postgres_workloads() {
    local file="$1/etc/lemper/panel/postgres-workloads/$2-$3.json" identity="$4" record stamp
    if [[ ! -e "$file" && ! -L "$file" ]]; then
        printf '%s\n' '{"inventory":"absent","bindings":[]}'
    elif [[ "$identity" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_root_file "$file" 07077 &&
        lemper_panel_publication_private_file "$file" && [[ "$(stat -c %s -- "$file")" -le 10000 ]] &&
        stamp=$(stat -c '%d:%i:%y:%z' -- "$file") &&
        record=$(lemper_panel_postgres_workload_document "$identity" < "$file") &&
        cmp -s -- "$file" <(printf '%s\n' "$record") && [[ "$(stat -c '%d:%i:%y:%z' -- "$file")" == "$stamp" ]]; then
        jq -c --arg stamp "$stamp" '{inventory:(if .complete then "complete" else "incomplete" end), bindings, $stamp}' <<< "$record"
    else
        printf '%s\n' '{"inventory":"invalid","bindings":[]}'
    fi
}

function lemper_panel_postgres_workload_command() {
    local tree="$1" operation="$2" major="$3" cluster="$4"
    shift 4
    local dir="$tree/etc/lemper/panel/postgres-workloads" file="$tree/etc/lemper/panel/postgres-workloads/$major-$cluster.json"
    local identity ref domain record payload complete=false
    local -A site=()
    [[ "$EUID" == 0 ]] && lemper_panel_postgres_cluster_target "postgres-$major-$cluster" >/dev/null &&
        lemper_panel_publication_installed "$tree" &&
        identity=$(lemper_panel_postgres_cluster_registration "$tree" "$major" "$cluster") || return 1
    if [[ "$operation" == show && $# == 0 ]]; then
        lemper_panel_postgres_workloads "$tree" "$major" "$cluster" "$identity" | jq -c 'del(.stamp)'
        return
    fi
    [[ "$operation" == set && "${DRYRUN:-false}" != true ]] || return 1
    if [[ "${1:-}" == --complete ]]; then complete=true; shift; fi
    (( $# <= 32 )) || return 1
    payload=$(jq -ncS --arg identity "$identity" --argjson complete "$complete" \
        '{version:1,$identity,$complete,bindings:($ARGS.positional | sort)}' --args "$@") &&
        record=$(lemper_panel_postgres_workload_document "$identity" <<< "$payload") || return 1
    for ref; do
        [[ "$ref" == site:* ]] || continue
        domain="${ref#site:}"
        core_is_valid_fqdn "$domain" && lemper_directory_trusted "$tree/etc/lemper/sites" &&
            lemper_panel_publication_record "$tree/etc/lemper/sites/$domain.conf" site identity &&
            [[ "${site[OWNER_MARKER]:-}:${site[DOMAIN]:-}" == "lemper-site-v1:$domain" ]] || return 1
    done
    lemper_directory_trusted "$dir" || return 1
    if [[ ! -d "$dir" ]]; then lemper_exec install -d -m 0700 -- "$dir" || return 1; fi
    if [[ -e "$file" || -L "$file" ]]; then
        lemper_panel_root_file "$file" 07077 && lemper_panel_publication_private_file "$file" || return 1
        if cmp -s -- "$file" <(printf '%s\n' "$record"); then return 0; fi
    fi
    lemper_panel_service_note "$file" "$record"
}

# A stop can take down units that depend on this cluster even without a database connection.
# The packaged aggregate and explicit multi-user boot links are checked separately.
function lemper_panel_postgres_unit_dependencies() {
    local unit="$1" data field upstream
    local -A props=()
    local -a dependencies=(RequiredBy RequisiteOf BoundBy UpheldBy ConsistsOf PropagatesStopTo TriggeredBy)
    local field_list
    field_list=$(IFS=,; printf '%s' "${dependencies[*]}")
    data=$(timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager \
        -p "Id,LoadState,WantedBy,RefuseManualStop,$field_list" "$unit") &&
        lemper_panel_service_props props "$data" &&
        [[ "${props[Id]:-}:${props[LoadState]:-}" == "$unit:loaded" &&
            "${props[RefuseManualStop]:-}" =~ ^(yes|no)$ && "${props[WantedBy]+present}" ]] || return 1
    for field in "${dependencies[@]}"; do
        [[ "${props[$field]+present}" ]] || return 1
        [[ -z "${props[$field]}" ]] || return 4
    done
    [[ "${props[RefuseManualStop]}" == no ]] || return 4
    local -a wants=()
    read -r -a wants <<< "${props[WantedBy]}"
    for upstream in "${wants[@]}"; do
        [[ "$upstream" == postgresql.service || "$upstream" == multi-user.target ]] || return 4
    done
}

function lemper_panel_postgres_clients_idle() {
    local pid="$1" port="$2" connections dir
    lemper_panel_postgres_service_probe "$pid" "$port" || return 1
    connections=$(timeout -k 1s 3s /usr/bin/ss -Hnt state established sport = ":$port") || return 1
    [[ -z "$connections" ]] || return 4
    for dir in /run /var/run; do
        connections=$(timeout -k 1s 3s /usr/bin/ss -Hnx state established src "$dir/postgresql/.s.PGSQL.$port") || return 1
        [[ -z "$connections" ]] || return 4
    done
}

function lemper_panel_postgres_impact() {
    local roster="$1" unit="$2" health="$3" pid="$4" port="$5" rc=0 links=unchecked clients=unchecked
    if jq -e '.inventory == "complete" and (.bindings | length == 0)' <<< "$roster" >/dev/null; then
        lemper_panel_postgres_unit_dependencies "$unit" || rc=$?
        case "$rc" in 0) links=clear ;; 4) links=blocked ;; *) links=unknown ;; esac
        if [[ "$links" == clear ]]; then
            rc=0
            if [[ "$health" == active ]]; then lemper_panel_postgres_clients_idle "$pid" "$port" || rc=$?; fi
            case "$rc" in 0) clients=idle ;; 4) clients=busy ;; *) clients=unknown ;; esac
        fi
    fi
    jq -c --arg links "$links" --arg clients "$clients" '. + {$links,$clients}' <<< "$roster"
}

function lemper_panel_postgres_boot_state() {
    case "$1:$2" in
        auto:enabled|auto:enabled-runtime|auto:disabled|manual:enabled) printf 'enabled\n' ;;
        manual:disabled) printf 'disabled\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

function lemper_panel_postgres_boot_link() {
    local link="$1" fragment="$2" expected="$3"
    if [[ "$expected" == true ]]; then
        lemper_directory_trusted "${link%/*}" && [[ -L "$link" && "$(stat -c '%u' -- "$link")" == 0 &&
            "$(realpath -e -- "$link")" == "$fragment" ]]
    else
        [[ ! -e "$link" && ! -L "$link" ]]
    fi
}

# The stock generator wires start.conf=auto into postgresql.service. An earlier
# lemperctl install may also have enabled this instance directly at multi-user.target.
function lemper_panel_postgres_boot_layout() {
    local tree="$1" unit="$2" mode="$3" unit_state="$4" fragment="$5" generated=false direct=false
    [[ "$mode" == auto || "$mode" == manual ]] && fragment=$(realpath -e -- "$tree$fragment") || return 1
    case "$unit_state" in
        enabled) direct=true ;;
        # systemd reports the packaged generator's /run link as enabled-runtime.
        enabled-runtime) [[ "$mode" == auto ]] || return 1 ;;
        disabled) ;;
        *) return 1 ;;
    esac
    if [[ "$mode" == auto ]]; then generated=true; fi
    lemper_panel_postgres_boot_link "$tree/run/systemd/generator/postgresql.service.wants/$unit" "$fragment" "$generated" &&
        lemper_panel_postgres_boot_link "$tree/etc/systemd/system/multi-user.target.wants/$unit" "$fragment" "$direct" &&
        lemper_panel_postgres_boot_link "$tree/run/systemd/system/multi-user.target.wants/$unit" "$fragment" false &&
        lemper_panel_postgres_boot_link "$tree/run/systemd/system/postgresql.service.wants/$unit" "$fragment" false &&
        lemper_panel_postgres_boot_link "$tree/etc/systemd/system/postgresql.service.wants/$unit" "$fragment" false
}

function lemper_panel_postgres_write_start() (
    local file="$1" saved="$2" expected="$3" previous="$4" temporary metadata owner group mode
    [[ "${DRYRUN:-false}" != true && ! -e "$saved" && ! -L "$saved" ]] &&
        lemper_panel_postgres_option_copy "$file" "$previous" start &&
        [[ "$(lemper_panel_postgres_start_mode "$previous")" == "$expected" ]] &&
        lemper_exec install -m 0600 -- "$previous" "$saved" && lemper_exec sync -- "$saved" "${saved%/*}" || return 1
    [[ "$expected" == auto ]] || return 0
    metadata=$(stat -c '%u %g %a' -- "$file") && read -r owner group mode <<< "$metadata" &&
        (( (8#$mode & 07022) == 0 )) &&
        temporary=$(lemper_exec mktemp -- "${file%/*}/.lemper-start.XXXXXXXX") || return 1
    trap 'rm -f -- "$temporary"' EXIT
    awk '/^[[:blank:]]*auto([[:blank:]#]|$)/ {sub(/auto/, "manual")} {print}' "$previous" > "$temporary" &&
        [[ "$(lemper_panel_postgres_start_mode "$temporary")" == manual ]] &&
        lemper_exec chmod "$mode" -- "$temporary" && lemper_exec chown "$owner:$group" -- "$temporary" &&
        lemper_exec sync -- "$temporary" && cmp -s -- "$previous" "$file" &&
        [[ "$(stat -c '%u %g %a' -- "$file")" == "$metadata" && ! -L "$file" ]] &&
        lemper_exec mv -Tf -- "$temporary" "$file" && lemper_exec sync -- "${file%/*}"
)

function lemper_panel_postgres_disable_boot() {
    local unit="$1" unit_state="$2" file="$3" saved="$4" mode="$5" scratch="$6"
    lemper_panel_postgres_write_start "$file" "$saved" "$mode" "$scratch/start.before" || return 1
    if [[ "$unit_state" == enabled ]]; then
        lemper_panel_service_set_boot disable "$unit"
    else
        lemper_exec timeout -k 1s 8s /usr/bin/systemctl daemon-reload
    fi
}

function lemper_panel_postgres_confirm_stop() {
    local tree="$1" unit="$2" port="$3" data instance
    local -A stopped=()
    data=$(lemper_panel_runtime_service_unit "$unit") && lemper_panel_service_props stopped "$data" &&
        [[ "${stopped[Id]:-}:${stopped[LoadState]:-}:${stopped[ActiveState]:-}:${stopped[SubState]:-}:${stopped[MainPID]:-}" \
            == "$unit:loaded:inactive:dead:0" ]] || return 1
    instance="${unit#postgresql@}"
    local pidfile="$tree/run/postgresql/${instance%.service}.pid" socket="$tree/run/postgresql/.s.PGSQL.$port"
    [[ ! -e "$pidfile" && ! -L "$pidfile" && ! -e "$socket" && ! -L "$socket" ]]
}

function lemper_panel_postgres_confirm_disabled() {
    local tree="$1" unit_name="$2" file="$3" scratch="$4" port="$5" data field
    local -n prior="$6"
    local -A current=()
    data=$(lemper_panel_runtime_service_unit "$unit_name") && lemper_panel_service_props current "$data" &&
        [[ "${current[Id]:-}:${current[LoadState]:-}:${current[NeedDaemonReload]:-}:${current[UnitFileState]:-}" \
            == "$unit_name:loaded:no:disabled" && -z "${current[DropInPaths]-missing}" ]] || return 1
    for field in ActiveState SubState MainPID InvocationID FragmentPath; do
        [[ "${current[$field]-missing}" == "${prior[$field]-}" ]] || return 1
    done
    lemper_panel_postgres_option_copy "$file" "$scratch/start.after" start &&
        [[ "$(lemper_panel_postgres_start_mode "$scratch/start.after")" == manual ]] &&
        lemper_panel_postgres_boot_layout "$tree" "$unit_name" manual disabled "${current[FragmentPath]}" &&
        lemper_panel_postgres_unit_dependencies "$unit_name" || return 1
    if [[ "${current[ActiveState]}" == active ]]; then
        lemper_panel_postgres_service_probe "${current[MainPID]}" "$port"
    fi
}

# The adapter that reviews the request has a read-only /etc. A fixed host-local
# invocation takes the same core lock and revalidates before changing one cluster.
function lemper_panel_postgres_boot_worker() {
    local adapter="$1" verb="$2" installation="$3" selection major cluster
    [[ "$verb" == *-disable && "$installation" =~ ^[a-f0-9]{64}$ ]] &&
        selection=$(lemper_panel_postgres_cluster_target "${verb%-disable}") &&
        read -r major cluster <<< "$selection" || return 3
    lemper_exec timeout -k 1s 47s /usr/bin/systemd-run --quiet --wait --pipe --collect --service-type=exec \
        --setenv="LEMPER_PANEL_INSTALLATION=$installation" \
        --property=RuntimeMaxSec=45s --property=ProtectSystem=strict --property=PrivateTmp=yes \
        --property=ProtectHome=yes --property=NoNewPrivileges=yes --property=UMask=0077 --property=LimitCORE=0 \
        --property='CapabilityBoundingSet=CAP_DAC_OVERRIDE CAP_CHOWN' \
        --property='RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK' \
        --property="ReadWritePaths=/etc/postgresql/$major/$cluster /run/lemper /var/lib/lemper-panel-services" \
        -- "$adapter" "$verb" --postgres-boot-worker
}

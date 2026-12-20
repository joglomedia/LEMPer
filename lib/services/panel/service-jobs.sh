#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Nginx Review and Reload Jobs                               |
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

function lemper_panel_service_phase() {
    [[ "${LEMPER_PANEL_PROGRESS:-}" == 1 ]] || return 0
    case "$1" in
        applying|verifying|publishing) printf 'lemper-phase=%s\n' "$1" >&3 || : ;;
    esac
}

# The gateway cannot assign inventory files to their consumer groups. Run
# the fixed publisher separately after the job has released both locks.
function lemper_panel_service_refresh() {
    local root="$1" result="$2"
    jq -e 'has("state") and has("request_id")' <<< "$result" >/dev/null || return 0
    lemper_panel_service_phase publishing
    lemper_panel_refresh_after_job "$root"
}

function lemper_panel_refresh_after_job() {
    local root="$1"
    lemper_exec /usr/bin/systemd-run --quiet --wait --collect --service-type=exec \
        --property=ProtectSystem=strict --property=ProtectHome=read-only --property=PrivateTmp=yes \
        --property=NoNewPrivileges=yes --property=UMask=0077 --property=LimitCORE=0 \
        --property='CapabilityBoundingSet=CAP_DAC_OVERRIDE CAP_CHOWN' \
        --property='ReadWritePaths=/run/lemper /run/lemper-panel-inventory' \
        -- "$root/scripts/panel_publish_inventory.sh" >/dev/null
}

function lemper_panel_service_request() {
    local verb="$1" raw mode=submit count=4
    case "$verb" in
        modsec-review-enroll|modsec-review-unenroll) mode=site-review count=2 ;;
        modsec-enroll|modsec-unenroll) mode=site-submit count=5 ;;
        *-status) mode=status count=2 ;;
        review|*-review|*-review-*) mode=review count=1 ;;
    esac
    raw=$(timeout -k 1s 2s head -c 2049 | jq -Rers 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 3
    # Reject repeated fields and non-decimal number spellings before jq normalizes them.
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null && jq --stream -es --argjson count "$count" '
        [.[] | select(length == 2)] | length == $count
    ' <<< "$raw" >/dev/null || return 3
    jq -cesS --arg mode "$mode" '
        def digest: type == "string" and test("\\A[0-9a-f]{64}\\z");
        select(length == 1) | .[0] | select(type == "object" and
            (.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z")))
        | select(if $mode == "review" then keys == ["subject"]
            elif $mode == "site-review" then keys == ["site","subject"] and (.site | test("\\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}\\z") and length <= 253)
            elif $mode == "site-submit" then keys == ["generation","request_id","revision","site","subject"]
                and (.request_id|digest) and (.revision|digest) and (.site | test("\\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}\\z") and length <= 253)
                and (.generation|type == "number" and floor == . and . > 0 and . <= 2147483647)
            elif $mode == "status" then keys == ["request_id","subject"] and (.request_id == "" or (.request_id|digest))
            else keys == ["generation","request_id","revision","subject"] and (.request_id|digest) and (.revision|digest)
                and (.generation|type == "number" and floor == . and . > 0 and . <= 2147483647) end)
    ' <<< "$raw" || return 3
}

function lemper_panel_service_result() {
    jq -nc --arg request_id "$1" --arg state "$2" --arg health "$3" --arg service "${4:-nginx}" \
        --arg action "${5:-}" --arg boot "${6:-}" --arg site "${7:-}" \
        '{$service,$request_id,$state,$health} + (if $action == "" then {} else {$action} end)
          + (if $boot == "" then {} else {$boot} end) + (if $site == "" then {} else {$site} end)'
}

function lemper_panel_service_props() {
    local -n out="$1"
    local data="$2" key value
    out=()
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Za-z]+$ && ! "${out[$key]+set}" ]] || return 1
        # shellcheck disable=SC2004 # Callers supply associative arrays.
        out[$key]="$value"
    done <<< "$data"
}

function lemper_panel_service_package_files() (
    set -o pipefail
    local tree="$1" manifest="$2" file digest relative alternate
    shift 2
    lemper_panel_root_file "$manifest" || return 1
    for file; do
        lemper_panel_root_file "$file" || return 1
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

# Only stop one service. Reject activation sockets and systemd relationships
# that would propagate the stop to another unit.
function lemper_panel_service_can_stop() {
    local -n props="$1"
    local key
    [[ "${props[CanStop]:-}" == yes && "${props[RefuseManualStop]:-}" == no ]] || return 1
    for key in RequiredBy BoundBy ConsistsOf PropagatesStopTo TriggeredBy; do
        [[ "${props[$key]-missing}" == '' ]] || return 1
    done
}

function lemper_panel_service_confirm_stopped() {
    local tree="$1" name="$2" pid="$3" boot="$4" data
    local -A after=()
    data=$(lemper_panel_runtime_service_unit "$name") && lemper_panel_service_props after "$data" &&
        [[ "${after[Id]:-}" == "$name" && "${after[LoadState]:-}" == loaded &&
            "${after[ActiveState]:-}:${after[SubState]:-}:${after[MainPID]:-}" == inactive:dead:0 &&
            "${after[UnitFileState]:-}" == "$boot" && "$pid" =~ ^[1-9][0-9]*$ && ! -d "$tree/proc/$pid" ]]
}

# The service manager writes native activation links. Invoking systemctl's
# SysV compatibility helper would require additional gateway write access.
function lemper_panel_service_set_boot() {
    local action="$1" unit="$2"
    local -a manager=(/usr/bin/busctl --system --timeout=5s call org.freedesktop.systemd1
        /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager)
    case "$unit" in
        knot.service|crowdsec.service|php8.[2-5]-fpm.service) ;;
        postgresql@*.service)
            local instance="${unit#postgresql@}"
            [[ "$action" == disable ]] && lemper_panel_postgres_cluster_target "postgres-${instance%.service}" >/dev/null || return 1 ;;
        *) return 1 ;;
    esac
    case "$action" in
        enable) lemper_exec "${manager[@]}" EnableUnitFiles asbb 1 "$unit" false false || return 1 ;;
        disable) lemper_exec "${manager[@]}" DisableUnitFiles asb 1 "$unit" false || return 1 ;;
        *) return 1 ;;
    esac
    lemper_exec "${manager[@]}" Reload
}

function lemper_panel_service_state_dir() {
    local directory="$1"
    lemper_directory_trusted "${directory%/*}" && [[ "$(stat -c '%u:%g:%a' -- "${directory%/*}")" == 0:0:700 ]] ||
        return 1
    if [[ ! -e "$directory" && ! -L "$directory" ]]; then
        lemper_exec mkdir -m 0700 -- "$directory" && lemper_exec sync -- "${directory%/*}" || return 1
    fi
    lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]]
}

function lemper_panel_service_note() (
    local path="$1" data="$2" tmp
    tmp=$(lemper_exec mktemp -- "${path%/*}/.note.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$data" > "$tmp" && lemper_exec sync -- "$tmp" &&
        lemper_exec mv -Tf -- "$tmp" "$path" && lemper_exec sync -- "${path%/*}"
)

# Offline operator acknowledgement. Keep the receipt so that even an
# acknowledged unconfirmed request can never signal the service again.
function lemper_panel_service_acknowledge() {
    local tree="$1" id="$2" state="$1/var/lib/lemper-panel-services" installation dir file pending receipt
    local service="${3:-nginx}"
    [[ "$EUID" == 0 && "$id" =~ ^[0-9a-f]{64}$ && "${DRYRUN:-false}" != true ]] &&
        lemper_panel_publication_installed "$tree" && installation=$(lemper_panel_site_installation "$tree") || return 1
    dir="$state/$installation"
    case "$service" in
        nginx) ;;
        dns|redis|valkey|mariadb|postgres|mongodb|memcached-memcache|memcached-www-data|pureftpd|vsftpd|postfix|dovecot|\
        opendkim|lemper-mail-author|fail2ban|crowdsec|monit|php8[2-5])
            dir+="/$service" ;;
        postgres-*)
            lemper_panel_postgres_cluster_target "$service" >/dev/null || return 1
            dir+="/$service" ;;
        *) return 1 ;;
    esac
    for file in "$state" "$dir"; do
        lemper_directory_trusted "$file" && [[ "$(stat -c '%u:%g:%a' -- "$file")" == 0:0:700 ]] || return 1
    done
    pending="$dir/pending" receipt="$dir/$id.json"
    for file in "$pending" "$receipt"; do
        lemper_panel_publication_private_file "$file" && [[ "$(stat -c %g -- "$file")" == 0 &&
            "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    done
    cmp -s -- "$pending" <(printf '%s\n' "$id") && jq -es --arg id "$id" --arg service "$service" '
        def actor: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def valid_outcome($success): $success != null and (.outcome == "unconfirmed" or .outcome == $success);
        length == 1 and (.[0] |
            (del(.action,.cluster_identity) | keys) == ["generation","login","outcome","request_id","revision","stack","subject","uid"]
            and (if $service | startswith("postgres-") then (.cluster_identity | type == "string" and test("\\A[a-f0-9]{64}\\z"))
                 else has("cluster_identity") | not end)
            and (if $service == "nginx" then
                     if has("action") then (.action | IN("detect","enforce")) and
                         (valid_outcome("reloaded") or .outcome == "reverted")
                     else valid_outcome("reloaded") end
                 elif $service == "dns" then valid_outcome({start:"started",stop:"stopped",restart:"restarted",reload:"reloaded",
                     enable:"enabled",disable:"disabled"}[.action])
                 elif $service == "crowdsec" then valid_outcome({stop:"stopped",start:"started",restart:"restarted",reload:"reloaded",
                     enable:"enabled",disable:"disabled"}[.action])
                 elif $service == "fail2ban" then valid_outcome({stop:"stopped",start:"started",reload:"reloaded"}[.action])
                 elif $service | startswith("postgres-") then
                     valid_outcome({start:"started",restart:"restarted",stop:"stopped",disable:"disabled"}[.action])
                 elif ($service | IN("redis","valkey","mariadb","postgres","mongodb","memcached-memcache","memcached-www-data",
                                      "pureftpd","vsftpd","postfix","dovecot","opendkim","lemper-mail-author","monit")) then
                     if .action == "stop" then $service != "postgres" and valid_outcome("stopped")
                     else valid_outcome({start:"started",restart:"restarted"}[.action]) end
                 elif has("action") then valid_outcome({stop:"stopped",restart:"restarted",enable:"enabled",disable:"disabled"}[.action])
                 else valid_outcome("started") end)
            and .request_id == $id
            and (.subject|actor) and (.stack|actor) and (.login|type == "string" and test("\\A[a-z_][a-z0-9_-]{0,31}\\z"))
            and (.revision|type == "string" and test("\\A[a-f0-9]{64}\\z"))
            and (.uid|type == "number" and floor == . and . > 0 and . < 4294967295)
            and (.generation|type == "number" and floor == . and . > 0 and . <= 2147483647))
    ' "$receipt" >/dev/null || return 1
    lemper_exec rm -- "$pending" && lemper_exec sync -- "$dir"
}

# One root-private receipt per request is both the audit record and replay
# fence. Never evict IDs automatically. A durable pending ID fences all new
# submissions until a confirmed outcome, or explicit offline reconciliation.
function lemper_panel_service_replay() {
    local receipt="$1" claim="$2" request_id="$3" current_health="$4" service="${5:-nginx}"
    local success="${6:-reloaded}" action="${7:-}" boot="${8:-}" site="${9:-}" previous outcome
    if [[ ! -e "$receipt" && ! -L "$receipt" ]]; then return 2; fi
    lemper_panel_publication_private_file "$receipt" && [[ "$(stat -c %s -- "$receipt")" -le 2048 ]] || return 1
    previous=$(jq -ces 'select(length == 1) | .[0] | select(type == "object")' "$receipt") || return 1
    jq -e --argjson claim "$claim" 'del(.outcome) == $claim' <<< "$previous" >/dev/null || return 4
    outcome=$(jq -er --arg success "$success" --arg service "$service" '
        .outcome | select(. == $success or . == "unconfirmed" or ($service == "modsec" and . == "reverted"))
    ' <<< "$previous") || return 1
    if [[ "$service" != nginx ]]; then
        case "$success" in
            started|restarted|reloaded) [[ "$current_health" == active ]] || outcome=unconfirmed ;;
            stopped) [[ "$current_health" == stopped ]] || outcome=unconfirmed ;;
            enabled|disabled)
                if [[ "$boot" != "$success" || ! "$current_health" =~ ^(active|stopped)$ ]]; then outcome=unconfirmed; fi ;;
        esac
    fi
    lemper_panel_service_result "$request_id" "$outcome" "$current_health" "$service" "$action" "$boot" "$site"
}

function lemper_panel_service_begin() {
    local directory="$1" request_id="$2" claim="$3" pending="$1/pending" data
    if [[ -e "$pending" || -L "$pending" ]]; then return 4; fi
    data=$(jq -c '. + {outcome:"unconfirmed"}' <<< "$claim") &&
        lemper_panel_service_note "$directory/$request_id.json" "$data" &&
        lemper_panel_service_note "$pending" "$request_id"
}

function lemper_panel_service_finish() {
    local directory="$1" request_id="$2" claim="$3" outcome="$4" data
    data=$(jq -c --arg outcome "$outcome" '. + {$outcome}' <<< "$claim") &&
        lemper_panel_service_note "$directory/$request_id.json" "$data" &&
        lemper_exec rm -- "$directory/pending" && lemper_exec sync -- "$directory"
}

function lemper_panel_service_transaction() {
    local tree="$1" directory="$2" claim="$3" request_id="$4" master="$5" before="$6" instance="$7"
    local outcome=unconfirmed current_health=unknown live
    lemper_panel_service_begin "$directory" "$request_id" "$claim" || return "$?"
    lemper_panel_service_phase applying
    if lemper_panel_service_signal "$tree" >/dev/null 2>&1 &&
        lemper_panel_service_phase verifying &&
        lemper_panel_service_confirm "$tree" "$master" "$before" "$instance"; then
        outcome=reloaded current_health=active
        lemper_panel_service_finish "$directory" "$request_id" "$claim" "$outcome" || return 1
    elif live=$(lemper_panel_service_instance "$tree"); then
        current_health="${live%% *}"
    fi
    lemper_panel_service_result "$request_id" "$outcome" "$current_health"
}

function lemper_panel_service_locked() {
    local tree="$1" verb="$2" request="$3" scratch="$4" subject policy generation instance health master before sites
    local candidate validation=unchecked revision='' rc directory request_id claim
    subject=$(jq -er .subject <<< "$request") && policy=$(lemper_panel_service_authority "$tree" "$subject") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    instance=$(lemper_panel_service_instance "$tree") || return "$?"
    read -r health master _ <<< "$instance"
    if [[ "$verb" == reload ]]; then
        [[ "$health" == active && "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        directory="$tree/var/lib/lemper-panel-services"
        lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
        directory+="/$LEMPER_PANEL_INSTALLATION"
        if [[ ! -e "$directory" && ! -L "$directory" ]]; then
            lemper_exec mkdir -m 0700 -- "$directory" && lemper_exec sync -- "${directory%/*}" || return 1
        fi
        lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
        request_id=$(jq -er .request_id <<< "$request") &&
            claim=$(jq -c --argjson policy "$policy" '. + ($policy | {login,uid,stack:.id})' <<< "$request") || return 1
        rc=0
        lemper_panel_service_replay "$directory/$request_id.json" "$claim" "$request_id" "$health" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
        [[ ! -e "$directory/pending" && ! -L "$directory/pending" &&
            ! -e "$directory/modsec-packages/pending" && ! -L "$directory/modsec-packages/pending" ]] || return 4
    fi
    sites=$(lemper_panel_service_sites "$tree" "$scratch") && [[ -n "$sites" ]] || return 1
    if [[ "$health" == active ]]; then
        before=$(lemper_panel_service_workers "$master" | LC_ALL=C sort) && [[ -n "$before" ]] || return 1
        rc=0
        candidate=$(lemper_panel_service_candidate "$tree" "$scratch") || rc=$?
        case "$rc" in
            0)
                revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$instance" "$before" "$sites" "$candidate" |
                    sha256sum) || return 1
                revision="${revision%% *}" validation=valid ;;
            4) validation=invalid ;;
            *) return "$rc" ;;
        esac
    fi
    if [[ "$verb" == review ]]; then
        jq -nc --argjson generation "$generation" --arg health "$health" --arg revision "$revision" \
            --arg validation "$validation" --argjson sites "$sites" '{service:"nginx",$generation,$revision,$validation,$health,$sites}'
        return
    fi
    [[ "$validation" == valid && "$(jq -er .revision <<< "$request")" == "$revision" ]] || return 4
    lemper_panel_service_transaction "$tree" "$directory" "$claim" "$request_id" "$master" "$before" "$instance"
}

function lemper_panel_service_job() (
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" verb="$3" store="$1/run/lemper-panel-inventory" request fd inventory_fd scratch php_service
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 3
    case "$verb" in
        review|reload|dns-*|redis-*|valkey-*|mariadb-*|postgres-*|mongodb-*|memcached-*|pureftpd-*|vsftpd-*|postfix-*|\
        dovecot-*|opendkim-*|lemper-mail-author-*|fail2ban-*|crowdsec-*|monit-*|modsec-*) ;;
        php-*) php_service=php83 ;;
        php8[245]-*) php_service="${verb%%-*}"; verb="php-${verb#*-}" ;;
        *) return 3 ;;
    esac
    local existing='review|reload|php-review|php-(review-)?(start|restart|stop|enable|disable)|dns-(review-)?(start|stop|restart|reload|enable|disable)'
    local runtime='(redis|valkey|mariadb|postgres|mongodb|memcached-memcache|memcached-www-data|pureftpd|vsftpd|postfix|dovecot|opendkim|lemper-mail-author|crowdsec|monit)-(review-)?(start|restart|stop)'
    local cluster='postgres-[1-9][0-9]{0,2}-[a-z0-9][a-z0-9_]{0,31}-(review-)?(start|restart|stop|disable)'
    [[ "$verb" =~ ^($existing|$runtime|$cluster|crowdsec-(review-)?(reload|enable|disable)|fail2ban-(review-)?(start|reload|stop)|modsec-(review-)?(detect|enforce|enroll|unenroll))$ ]] || return 3
    request=$(lemper_panel_service_request "$verb") || return "$?"
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || { [[ $? == 5 ]] && return 5; return 1; }
    lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {inventory_fd}<"$store" || return 3
    flock -sn -E 5 "$inventory_fd" || { [[ $? == 5 ]] && return 5; return 1; }
    scratch=$(lemper_exec mktemp -d /tmp/.lemper-service.XXXXXXXX) || return 1
    trap 'rm -rf -- "$scratch"' EXIT
    case "$verb" in
        modsec-review-enroll|modsec-enroll|modsec-review-unenroll|modsec-unenroll)
            lemper_modsec_site_locked "$tree" "$verb" "$request" "$scratch" ;;
        redis-*|valkey-*|mariadb-*|postgres-*|mongodb-*|memcached-*|pureftpd-*|vsftpd-*|postfix-*|dovecot-*|opendkim-*|\
        lemper-mail-author-*|fail2ban-*|crowdsec-*|monit-*)
            lemper_panel_runtime_service_locked "$tree" "$verb" "$request" "$scratch" ;;
        dns-*) lemper_panel_dns_service_locked "$tree" "$verb" "$request" "$scratch" ;;
        modsec-*) lemper_panel_modsec_locked "$tree" "$verb" "$request" "$scratch" ;;
        php-*) lemper_panel_php_locked "$tree" "$verb" "$request" "$scratch" "$php_service" ;;
        *) lemper_panel_service_locked "$tree" "$verb" "$request" "$scratch" ;;
    esac
) 2>/dev/null

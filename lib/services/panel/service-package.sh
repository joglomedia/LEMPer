#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Package Jobs                                                |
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

function lemper_panel_package_directory() {
    local tree="$1" component="$2" installation="${LEMPER_PANEL_INSTALLATION:-}" dir
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && lemper_component_driver package "$component" >/dev/null || return 1
    dir="$tree/var/lib/lemper-panel-services/$installation/$component-packages"
    lemper_directory_trusted "$dir" || return 1
    if [[ -d "$dir" ]]; then [[ "$(stat -c '%u:%g:%a' -- "$dir")" == 0:0:700 ]] || return 1; fi
    printf '%s\n' "$dir"
}

function lemper_panel_package_receipt() {
    local file="$1" id="$2" component="$3" metadata
    [[ "$id" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_publication_private_file "$file" &&
        metadata=$(stat -c '%g:%s' -- "$file") && [[ "$metadata" =~ ^0:([0-9]{1,5})$ ]] &&
        (( BASH_REMATCH[1] <= 32768 )) || return 1
    jq -ces --arg id "$id" --arg component "$component" '
        select(length == 1) | .[0] | select(.service == $component and .request.request_id == $id and
            (.action | IN("install","update","remove") or ($component == "modsec" and . == "update-crs")) and
            (.state | IN("queued","running","succeeded","rejected","unconfirmed","interrupted")) and
            (.created_at | type == "number" and floor == . and . > 0) and
            (.request.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and
            (.request.revision | type == "string" and test("\\A[0-9a-f]{64}\\z")) and
            (.policy | type == "object") and .policy.subject == .request.subject and .policy.generation == .request.generation)
    ' "$file"
}

function lemper_panel_package_unit() {
    local id="$1" component="$2"
    [[ "$id" =~ ^[a-f0-9]{64}$ ]] || return 1
    case "$component" in
        restic) printf 'lemper-panel-package-%s.service\n' "$id" ;;
        quota|imagemagick|bun|modsec|fail2ban|monit|crowdsec) printf 'lemper-panel-package-%s-%s.service\n' "$component" "$id" ;;
        *) return 1 ;;
    esac
}

# Return 1 when the manager confirms that this specific unit has exited.
function lemper_panel_package_unit_live() {
    local unit state
    unit=$(lemper_panel_package_unit "$1" "$2") &&
        state=$(timeout -k 1s 4s systemctl show --value -p ActiveState "$unit") || return 2
    case "$state" in
        active|activating|reloading|deactivating|refreshing|maintenance) return 0 ;;
        inactive|failed) return 1 ;;
        *) return 2 ;;
    esac
}

function lemper_panel_package_result() {
    local record="$1" file="$2" component="$3" state id created rc=0
    state=$(jq -er .state <<< "$record") && id=$(jq -er .request.request_id <<< "$record") &&
        created=$(jq -er .created_at <<< "$record") || return 1
    if [[ "$state" == running ]] || { [[ "$state" == queued ]] && (( EPOCHSECONDS - created >= 10 )); }; then
        lemper_panel_package_unit_live "$id" "$component" || rc=$?
        if [[ "$rc" == 2 ]]; then return 1; fi
        if [[ "$rc" == 1 ]]; then
            record=$(lemper_panel_package_receipt "$file" "$id" "$component") && state=$(jq -er .state <<< "$record") || return 1
            if [[ "$state" == queued || "$state" == running ]]; then state=interrupted; fi
        fi
    fi
    jq -c --arg state "$state" --argjson now "$EPOCHSECONDS" '
        (if $state == "running" or $state == "queued" then $now else .finished_at end) as $ended |
        {service,action,request_id:.request.request_id,$state,
        health:(if $state != "succeeded" then "unknown" elif .action == "remove" then "absent" else "active" end)}
        + (if ($ended | type) == "number" and $ended >= .created_at then {elapsed_seconds:($ended - .created_at)} else {} end)
        + (if $state == "running" and (.phase | IN("preparing","applying","verifying")) then {phase} else {} end)' <<< "$record"
}

function lemper_panel_package_revision() {
    local scope="$LEMPER_PANEL_INSTALLATION" stamp
    # Keep existing Restic reviews and queued receipts compatible.
    if [[ "$4" != restic ]]; then scope="$scope:$4"; fi
    stamp=$(printf '%s\0' "$scope" "$1" "$2" "$3" | sha256sum) && printf '%s\n' "${stamp%% *}"
}

function lemper_panel_bun_review() {
    local file="$1" revision="$2" metadata
    lemper_panel_publication_private_file "$file" && metadata=$(stat -c '%g:%s' -- "$file") &&
        [[ "$metadata" =~ ^0:[0-9]{1,3}$ ]] || return 1
    jq -ces --arg revision "$revision" '
        select(length == 1) | .[0] | select(.revision == $revision) | {candidate,checksum}
    ' "$file"
}

function lemper_panel_package_plan() {
    local tree="$1" component="$2" action="$3" reviewed="$4" version checksum
    if [[ -n "$reviewed" ]]; then
        [[ "$component" == bun && "$action" != remove ]] &&
            version=$(jq -er '.candidate | select(type == "string" and length > 0)' <<< "$reviewed") &&
            checksum=$(jq -er '.checksum | select(type == "string" and test("\\A[0-9a-f]{64}\\z"))' <<< "$reviewed") || return 1
        lemper_component_apply package-review "$component" "$tree" "$action" "$version" "$checksum"
    else
        lemper_component_apply package-review "$component" "$tree" "$action"
    fi
}

function lemper_panel_package_finish() {
    local file="$1" record="$2" state="$3" dir="${1%/*}"
    record=$(jq -c --arg state "$state" --argjson now "$EPOCHSECONDS" '
        .state = $state | if $state == "interrupted" then . else .finished_at = $now end' <<< "$record") &&
        lemper_panel_service_note "$file" "$record" || return 1
    if [[ "$state" == succeeded || "$state" == rejected ]]; then
        lemper_exec rm -- "$dir/pending" && lemper_exec sync -- "$dir" || return 1
    fi
    printf '%s\n' "$record"
}

function lemper_panel_package_launch() {
    local adapter="$1" id="$2" component="$3" installation="$LEMPER_PANEL_INSTALLATION" unit
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && unit=$(lemper_panel_package_unit "$id" "$component") || return 1
    lemper_exec timeout -k 1s 8s systemd-run --no-block --quiet --collect --service-type=exec \
        --unit="$unit" --setenv="LEMPER_PANEL_INSTALLATION=$installation" --setenv="LEMPER_PANEL_PACKAGE_COMPONENT=$component" \
        --property=IgnoreSIGPIPE=no --property=RuntimeMaxSec=12min --property=TimeoutStopSec=30s --property=UMask=0077 \
        --property=LimitCORE=0 -- "$adapter" "$id" --package-worker
}

function lemper_panel_package_operation() {
    local verb="$1" component action review status mode=submit
    [[ "$verb" =~ ^(restic|quota|imagemagick|bun|modsec|fail2ban|monit|crowdsec)-(review-)?(install|update|update-crs|remove)(-status)?$ ]] || return 1
    component="${BASH_REMATCH[1]}" action="${BASH_REMATCH[3]}" review="${BASH_REMATCH[2]}" status="${BASH_REMATCH[4]}"
    [[ "$action" != update-crs || "$component" == modsec ]] || return 1
    [[ "$component" != fail2ban && "$component" != monit || "$action" =~ ^(install|update)$ ]] || return 1
    if [[ -n "$review" ]]; then mode=review; fi
    if [[ -n "$status" ]]; then
        [[ "$mode" == submit ]] || return 1
        mode=status
    fi
    printf '%s %s %s\n' "$component" "$action" "$mode"
}

function lemper_panel_package_job() (
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" verb="$3" adapter="$4" inventory="$1/run/lemper-panel-inventory"
    local mode component action request subject policy generation dir id file plan revision='' record pending=false fd inventory_fd latest target
    local approved='' requested_revision
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 3
    target=$(lemper_panel_package_operation "$verb") || return 3
    read -r component action mode <<< "$target"
    request=$(lemper_panel_service_request "$verb") || return "$?"
    if [[ "$mode" != status ]]; then
        lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
        lemper_acquire_operation_lock "$lock" "$fd" || return "$?"
    fi
    lemper_directory_trusted "$inventory" && exec {inventory_fd}<"$inventory" || return 3
    flock -sn -E 5 "$inventory_fd" || return "$?"
    subject=$(jq -er .subject <<< "$request") &&
        policy=$(lemper_panel_service_authority "$tree" "$subject" "service.$component.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") && dir=$(lemper_panel_package_directory "$tree" "$component") || return 1
    latest="$dir/last-$action-$subject"

    if [[ "$mode" != review ]]; then
        id=$(jq -er .request_id <<< "$request") || return 3
        if [[ "$mode" == status && -z "$id" ]]; then
            if [[ ! -e "$latest" && ! -L "$latest" ]]; then return 6; fi
            lemper_panel_publication_private_file "$latest" && [[ "$(stat -c %s -- "$latest")" == 65 ]] &&
                IFS= read -r id < "$latest" && [[ "$id" =~ ^[a-f0-9]{64}$ ]] || return 3
        fi
        file="$dir/$id.json"
        if [[ "$mode" == status ]]; then
            record=$(lemper_panel_package_receipt "$file" "$id" "$component") &&
                jq -e --argjson policy "$policy" --arg action "$action" \
                    '.action == $action and (.policy | del(.generation)) == ($policy | del(.generation))' \
                    <<< "$record" >/dev/null || return 3
            lemper_panel_package_result "$record" "$file" "$component"
            return
        fi
        [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
        if [[ -e "$file" || -L "$file" ]]; then
            record=$(lemper_panel_package_receipt "$file" "$id" "$component") || return 1
            jq -e --argjson request "$request" --argjson policy "$policy" --arg action "$action" \
                '.request == $request and .policy == $policy and .action == $action' <<< "$record" >/dev/null || return 4
            lemper_panel_package_result "$record" "$file" "$component"
            return
        fi
    fi

    if [[ "$component" == bun && "$action" != remove && "$mode" == submit ]]; then
        requested_revision=$(jq -er .revision <<< "$request") &&
            approved=$(lemper_panel_bun_review "$latest-review" "$requested_revision") || return 4
    fi
    plan=$(lemper_panel_package_plan "$tree" "$component" "$action" "$approved") || {
        if [[ -n "$approved" ]]; then return 4; fi
        return 1
    }
    if [[ -e "$dir/pending" || -L "$dir/pending" ]]; then pending=true; fi
    if [[ "$component" == crowdsec && ( -e "${dir%/*}/crowdsec/pending" || -L "${dir%/*}/crowdsec/pending" ) ]]; then pending=true; fi
    if [[ "$pending" == false ]] && jq -e '.reason == "ready"' <<< "$plan" >/dev/null; then
        revision=$(lemper_panel_package_revision "$policy" "$action" "$plan" "$component") || return 1
    fi
    if [[ "$mode" == review ]]; then
        if [[ "$component" == bun && "$action" != remove && -n "$revision" ]]; then
            lemper_panel_service_state_dir "${dir%/*}" && lemper_panel_service_state_dir "$dir" &&
                approved=$(jq -c --arg revision "$revision" '{$revision,candidate,checksum}' <<< "$plan") &&
                lemper_panel_service_note "$latest-review" "$approved" || return 1
        fi
        jq -nc --arg service "$component" --arg action "$action" --argjson generation "$generation" --arg revision "$revision" \
            --argjson pending "$pending" --argjson plan "$plan" --arg observed_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" '
            {$service,$action,$generation,$revision,$pending,$observed_at,sites:[],health:"unknown",
                validation:(if $revision == "" then "unchecked" else "valid" end),
                package:($plan | del(.owner,.sha,.cli,.selection,.dependency_revision))}'
        return
    fi
    [[ -n "$revision" && "$revision" == "$(jq -er .revision <<< "$request")" ]] || return 4
    lemper_panel_service_state_dir "${dir%/*}" && lemper_panel_service_state_dir "$dir" || return 1
    record=$(jq -nc --arg service "$component" --arg action "$action" --argjson request "$request" --argjson policy "$policy" --argjson plan "$plan" \
        --argjson created_at "$EPOCHSECONDS" '{$service,$action,$request,$policy,$created_at,
            reviewed:($plan | {installed,candidate,distro,release,arch} +
                (if has("changes") then {changes} + (if has("php_imagick") then {php_imagick} else {} end)
                 elif has("archive") then {archive,checksum} else {} end)),state:"queued"}') &&
        lemper_panel_service_note "$file" "$record" && lemper_panel_service_note "$dir/pending" "$id" &&
        lemper_panel_service_note "$latest" "$id" || return 1
    if ! lemper_panel_package_launch "$adapter" "$id" "$component" >/dev/null 2>&1; then
        record=$(lemper_panel_package_finish "$file" "$record" rejected) || return 1
    fi
    lemper_panel_package_result "$record" "$file" "$component"
)

function lemper_panel_package_worker() (
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" id="$3" component="${4:-restic}" dir file record action policy subject plan revision scratch
    local fd inventory_fd state=unconfirmed approved=''
    local -a apply_args=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true && "$id" =~ ^[a-f0-9]{64}$ ]] || return 1
    lemper_lock_path "$lock" && exec {fd}>>"$lock" && flock -w 60 "$fd" || return 1
    lemper_directory_trusted "$tree/run/lemper-panel-inventory" &&
        exec {inventory_fd}<"$tree/run/lemper-panel-inventory" && flock -s -w 5 "$inventory_fd" || return 1
    dir=$(lemper_panel_package_directory "$tree" "$component") && file="$dir/$id.json" &&
        lemper_panel_publication_private_file "$dir/pending" &&
        cmp -s -- "$dir/pending" <(printf '%s\n' "$id") &&
        record=$(lemper_panel_package_receipt "$file" "$id" "$component") &&
        [[ "$(jq -er .state <<< "$record")" == queued ]] || return 1
    subject=$(jq -er .request.subject <<< "$record") && action=$(jq -er .action <<< "$record") || return 1
    if [[ "$component" == bun && "$action" != remove ]]; then
        approved=$(jq -ce '.reviewed | select(type == "object")' <<< "$record") || return 1
    fi
    if ! policy=$(lemper_panel_service_authority "$tree" "$subject" "service.$component.$action") ||
        ! jq -e --argjson policy "$policy" '.policy == $policy' <<< "$record" >/dev/null ||
        ! plan=$(lemper_panel_package_plan "$tree" "$component" "$action" "$approved") ||
        ! revision=$(lemper_panel_package_revision "$policy" "$action" "$plan" "$component") ||
        [[ "$revision" != "$(jq -er .request.revision <<< "$record")" ]]; then
        lemper_panel_package_finish "$file" "$record" rejected >/dev/null
        return
    fi
    scratch=$(lemper_exec mktemp -d /var/tmp/.lemper-package.XXXXXXXX) || return 1
    trap 'rm -rf -- "$scratch"' EXIT
    record=$(jq -c '.state = "running"' <<< "$record") && lemper_panel_service_note "$file" "$record" || return 1
    # This callback exists only in the locked worker subshell. Report a
    # transient phase without changing the claim or the final receipt.
    local progress_file="$file" progress_record="$record"
    lemper_package_phase() {
        local update
        case "$1" in preparing|applying|verifying) ;; *) return 0 ;; esac
        update=$(jq -c --arg phase "$1" '. + {$phase}' <<< "$progress_record") &&
            lemper_panel_service_note "$progress_file" "$update" || :
    }
    lemper_package_phase preparing
    apply_args=("$action" "$plan" "$scratch")
    if [[ "$component" == modsec && "$action" != install ]]; then apply_args+=("$dir/$id.modsec-policy"); fi
    if lemper_component_apply package "$component" "${apply_args[@]}" >/dev/null 2>&1; then state=succeeded; fi
    lemper_panel_package_finish "$file" "$record" "$state" >/dev/null || return 1
    [[ "$state" == succeeded ]] || return 1
    # A rejected review also exits zero, but only a completed transaction
    # reaches this point. Publication must not change its durable outcome.
    if [[ -n "${5:-}" ]]; then
        exec {inventory_fd}<&- {fd}>&-
        lemper_panel_refresh_after_job "$5" || logger -t lemper-panel "Package inventory refresh failed"
    fi
    return 0
)

function lemper_panel_package_operator() {
    local tree="$1" action="$2" id="$3" component="${4:-restic}" file dir record rc=0
    [[ "$EUID" == 0 && "$id" =~ ^[a-f0-9]{64}$ ]] || return 1
    local LEMPER_PANEL_INSTALLATION
    LEMPER_PANEL_INSTALLATION=$(lemper_panel_site_installation "$tree") &&
        dir=$(lemper_panel_package_directory "$tree" "$component") &&
        file="$dir/$id.json" && record=$(lemper_panel_package_receipt "$file" "$id" "$component") || return 1
    if [[ "$action" == show ]]; then lemper_panel_package_result "$record" "$file" "$component"; return; fi
    [[ "$action" == acknowledge && "${DRYRUN:-false}" != true ]] &&
        lemper_panel_publication_private_file "$dir/pending" && cmp -s -- "$dir/pending" <(printf '%s\n' "$id") || return 1
    lemper_panel_package_unit_live "$id" "$component" || rc=$?
    [[ "$rc" == 1 ]] || return 1
    if jq -e '.state | IN("queued","running")' <<< "$record" >/dev/null; then
        lemper_panel_package_finish "$file" "$record" interrupted >/dev/null || return 1
    fi
    lemper_exec rm -- "$dir/pending" && lemper_exec sync -- "$dir"
}

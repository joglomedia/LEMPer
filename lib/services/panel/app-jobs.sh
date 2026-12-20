#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Application Runtime Jobs                                   |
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

# The gateway and direct adapter both validate the payload. Count leaves before
# decoding objects, since jq normally accepts duplicate fields.
function lemper_panel_app_request() {
    local verb="$1" raw
    raw=$(head -c 2049 | jq -Rers 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 3
    jq --stream -es --arg verb "$verb" '
        [.[] | select(length == 2)] | length == (if $verb == "catalog" then 1 else 6 end)
    ' <<< "$raw" >/dev/null || return 3
    jq -cesS --arg verb "$verb" '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        select(length == 1) | .[0] | select(type == "object" and (.subject | id))
        | select(if $verb == "catalog" then keys == ["subject"]
                 else (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                   and (.request_id | test("\\A[0-9a-f]{32}\\z")) and (.revision | test("\\A[0-9a-f]{64}\\z"))
                   and (if $verb == "deploy" then keys == ["application","generation","request_id","revision","site","subject"]
                        and (.site | id) and .application == "snappymail"
                        else keys == ["app","generation","request_id","revision","runtime","subject"]
                        and (.app | id) and (.runtime | test("\\Aphp@8\\.[2-5]\\z")) end) end)
    ' <<< "$raw" || return 3
}

function lemper_panel_app_probe() {
    local domain="$1" mount="$2" status
    core_is_valid_fqdn "$domain" && [[ "$mount" =~ ^/[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    status=$(curl --disable --silent --noproxy '*' --proto '=http' --connect-timeout 1 --max-time 3 \
        --max-filesize 1048576 --header "Host: $domain" --header 'Cache-Control: no-cache' \
        --output /dev/null --write-out '%{http_code}' "http://127.0.0.1${mount}/") || return 1
    [[ "$status" =~ ^2[0-9][0-9]$ ]]
}

# A successful signal does not mean the replacement workers have started.
# Wait for every former worker to exit or stop accepting new connections.
function lemper_panel_app_workers() {
    local master="$1" children pid name
    children=$(cat "/proc/$master/task/$master/children") || return 1
    for pid in $children; do
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        if IFS= read -r -d '' name 2>/dev/null < "/proc/$pid/cmdline" && [[ "$name" == 'nginx: worker process' ]]; then
            printf '%s\n' "$pid"
        fi
    done
    return 0
}

function lemper_panel_app_reload() {
    local master before after pid tries old
    master=$(systemctl show --value -p MainPID nginx.service) && [[ "$master" =~ ^[1-9][0-9]*$ ]] || return 1
    before=$(lemper_panel_app_workers "$master") && [[ -n "$before" ]] || return 1
    lemper_nginx_site_reload >/dev/null || return 1
    for ((tries=0; tries<50; tries++)); do
        after=$(lemper_panel_app_workers "$master") || return 1
        old=false
        for pid in $before; do
            if [[ $'\n'"$after"$'\n' == *$'\n'"$pid"$'\n'* ]]; then old=true; break; fi
        done
        if [[ -n "$after" && "$old" == false ]]; then return 0; fi
        sleep .1
    done
    return 1
}

function lemper_panel_app_note() (
    local file="$1" content="$2" tmp
    tmp=$(lemper_exec mktemp -- "${file%/*}/.note.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$content" > "$tmp" && sync -- "$tmp" &&
        lemper_exec mv -Tf -- "$tmp" "$file" && sync -- "${file%/*}"
)

function lemper_panel_app_file_id() (
    set -o pipefail
    lemper_panel_publication_root_file "$1" || return 1
    { stat -c '%d:%i:%u:%g:%a:%y' -- "$1" && sha256sum < "$1"; } | sha256sum | cut -d ' ' -f 1
)

# Save the candidate inode before rename. Recovery recognizes only those
# exact file incarnations, even if a CLI edit installs identical bytes later.
function lemper_panel_app_replace() (
    local key="$1" variant="$2" dest="$3" source tmp token
    source="$job/$key.$variant"
    tmp=$(lemper_exec mktemp -- "${dest%/*}/.panel-app.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    lemper_exec cp --preserve=mode,ownership -- "$source" "$tmp" && sync -- "$tmp" || return 1
    token=$(lemper_panel_app_file_id "$tmp") &&
        lemper_panel_app_note "$job/$key.$variant.id" "$token" &&
        lemper_exec mv -Tf -- "$tmp" "$dest" && sync -- "${dest%/*}"
)

function lemper_panel_app_result() {
    jq -nc --arg app "$app" --arg state "$1" --arg runtime "$2" '{$app,$runtime,$state}'
}

function lemper_panel_app_finish() {
    local outcome="$1" effective="$2"
    lemper_panel_app_note "$job/phase" "$outcome" || return 1
    if [[ -f "$pending" && "$(< "$pending")" == "$request_id" ]]; then
        lemper_exec rm -- "$pending" && sync -- "$state_dir" || return 1
    fi
    lemper_panel_app_result "$outcome" "$effective"
}

function lemper_panel_app_recovery_needed() {
    lemper_panel_app_note "$job/phase" recovery_required && lemper_panel_app_result recovery_required unknown
}

function lemper_panel_app_rollback() {
    local route key dest token variant found
    route=$(lemper_panel_apps_route "$tree" "$domain" "$mount" "$login" "$uid" "$public") &&
        [[ "$(jq -er '.host_fingerprint' <<< "$route")" == "$host_fingerprint" ]] &&
        [[ "$(jq -er '.fragment' <<< "$route")" == "$fragment" && "$(jq -er '.metadata' <<< "$route")" == "$metadata" ]] &&
        [[ "$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "$previous")" == "$previous_pool" ]] || {
        lemper_panel_app_recovery_needed; return "$?"
    }
    local replace=()
    for key in fragment metadata; do
        dest="${!key}"
        token=$(lemper_panel_app_file_id "$dest") || { lemper_panel_app_recovery_needed; return "$?"; }
        found=""
        for variant in original backup candidate; do
            if [[ -f "$job/$key.$variant.id" && "$(< "$job/$key.$variant.id")" == "$token" ]]; then
                found="$variant"
                break
            fi
        done
        [[ -n "$found" ]] || { lemper_panel_app_recovery_needed; return "$?"; }
        if [[ "$found" == candidate ]]; then replace+=("$key"); fi
    done
    lemper_panel_app_note "$job/phase" rolling_back || return 1
    for key in "${replace[@]}"; do
        lemper_panel_app_replace "$key" backup "${!key}" || { lemper_panel_app_recovery_needed; return "$?"; }
    done
    if lemper_panel_app_reload && lemper_panel_app_probe "$domain" "$mount"; then
        lemper_panel_app_finish rolled_back "$previous"
    else
        lemper_panel_app_recovery_needed
    fi
}

function lemper_panel_app_prepare() (
    local target="$1" pool="$2" staging key dest token socket
    staging=$(lemper_exec mktemp -d -- "$state_dir/.prepare.XXXXXXXX") || return 1
    trap 'if [[ -d "$staging" ]]; then rm -r -- "$staging"; fi' EXIT
    for key in fragment metadata; do
        dest="${!key}"
        token=$(lemper_panel_app_file_id "$dest") && printf '%s\n' "$token" > "$staging/$key.original.id" &&
            lemper_exec cp -p -- "$dest" "$staging/$key.backup" || return 1
    done
    socket=$(jq -er '.socket' <<< "$pool") || return 1
    lemper_nginx_app_render "$mount" "$public" "$socket" > "$staging/fragment.candidate" &&
        awk -v runtime="$runtime" '/^RUNTIME=/{print "RUNTIME=" runtime; count++; next} {print} END{exit count!=1}' \
            "$metadata" > "$staging/metadata.candidate" || return 1
    for key in fragment metadata; do
        dest="${!key}"
        chmod --reference="$dest" "$staging/$key.candidate" &&
            chown --reference="$dest" "$staging/$key.candidate" || return 1
    done
    jq -nc --arg installation "$installation" --argjson input "$request" --argjson target "$target" \
        --argjson previous_pool "$previous_pool" --argjson next_pool "$pool" --argjson created "$EPOCHSECONDS" \
        '{$installation,$input,$target,$previous_pool,$next_pool,$created}' > "$staging/request.json" &&
        printf 'prepared\n' > "$staging/phase" && sync -f -- "$staging" &&
        lemper_exec mv -T -- "$staging" "$job" && sync -- "$state_dir"
)

function lemper_panel_app_switch() {
    local app runtime request_id subject_generation job pending target grant snapshot phase previous previous_pool
    local domain mount login uid public metadata fragment host_fingerprint pool verified result
    IFS=$'\t' read -r app runtime request_id subject_generation < <(
        jq -r '[.app,.runtime,.request_id,.generation]|@tsv' <<< "$request"
    ) || return 3
    job="$state_dir/$request_id"
    pending="$state_dir/$app.pending"
    grant=$(lemper_panel_apps_grant "$tree" "$subject" "$app") || return "$?"
    jq -e --arg runtime "$runtime" --argjson generation "$subject_generation" \
        '.generation == $generation and (.runtimes | index($runtime) != null)' <<< "$grant" >/dev/null || return 4
    if [[ -f "$pending" && "$(< "$pending")" != "$request_id" ]]; then return 5; fi
    if [[ -d "$job" ]]; then
        snapshot=$(jq -ce --argjson input "$request" --arg installation "$installation" \
            'select(.input == $input and .installation == $installation)' "$job/request.json") || return 4
        target=$(jq -ce '.target' <<< "$snapshot") && previous_pool=$(jq -ce '.previous_pool' <<< "$snapshot") || return 1
        [[ "$(jq -er '.grant_fingerprint' <<< "$target")" == "$(jq -er '.grant_fingerprint' <<< "$grant")" ]] || return 3
    else
        target=$(lemper_panel_apps_target "$tree" "$subject" "$app") || return "$?"
        jq -e --argjson input "$request" \
            '.revision == $input.revision and (.choices | index($input.runtime) != null)' <<< "$target" >/dev/null || return 4
    fi
    IFS=$'\t' read -r domain mount login uid public metadata fragment previous host_fingerprint < <(
        jq -r '[.domain,.mount,.login,.uid,.document_root,.metadata,.fragment,.runtime,.host_fingerprint]|@tsv' <<< "$target"
    ) || return 1
    if [[ -d "$job" ]]; then
        phase=$(< "$job/phase") || return 1
        case "$phase" in
            applied|rolled_back)
                verified=$(lemper_panel_apps_target "$tree" "$subject" "$app") || return "$?"
                result="$runtime"
                if [[ "$phase" == rolled_back ]]; then result="$previous"; fi
                [[ "$(jq -er '.runtime' <<< "$verified")" == "$result" ]] || return 4
                # A completed journal records the earlier outcome. Confirm that
                # the current route still responds before reporting it again.
                lemper_panel_app_probe "$domain" "$mount" || return 1
                # A killed process may have finished the journal before removing the pending marker.
                if [[ -f "$pending" ]]; then lemper_exec rm -- "$pending" || return 1; fi
                lemper_panel_app_result "$phase" "$result"; return "$?" ;;
            prepared)
                # The applying phase is durable before the first route write. An
                # interrupted preparation must never claim or overwrite a later edit.
                if [[ -f "$pending" ]]; then
                    lemper_exec rm -- "$pending" && sync -- "$state_dir" || return 1
                fi
                verified=$(lemper_panel_apps_target "$tree" "$subject" "$app") && [[ "$verified" == "$target" ]] &&
                    lemper_panel_app_probe "$domain" "$mount" || return 4
                lemper_panel_app_finish rolled_back "$previous"; return "$?" ;;
            applying|rolling_back|recovery_required)
                [[ -f "$pending" ]] || return 4
                lemper_panel_app_rollback; return "$?" ;;
            *) return 1 ;;
        esac
    fi
    lemper_panel_app_probe "$domain" "$mount" || return 4
    previous_pool=$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "$previous") &&
        pool=$(lemper_panel_apps_pool_facts "$tree" "$login" "$uid" "$runtime") || return 4
    verified=$(lemper_panel_apps_target "$tree" "$subject" "$app") && [[ "$verified" == "$target" ]] || return 4
    lemper_panel_app_prepare "$target" "$pool" &&
        lemper_panel_app_note "$pending" "$request_id" && lemper_panel_app_note "$job/phase" applying || return 1
    if lemper_panel_app_replace fragment candidate "$fragment" &&
        lemper_panel_app_replace metadata candidate "$metadata" && lemper_panel_app_reload &&
        lemper_panel_app_probe "$domain" "$mount"; then
        verified=$(lemper_panel_apps_target "$tree" "$subject" "$app") || verified=null
        if jq -e --arg runtime "$runtime" --argjson grant "$grant" --argjson pool "$pool" \
            '.runtime == $runtime and .grant_fingerprint == $grant.grant_fingerprint
             and .pool_fingerprint == $pool.pool_fingerprint' <<< "$verified" >/dev/null; then
            lemper_panel_app_finish applied "$runtime"
            return "$?"
        fi
    fi
    lemper_panel_app_rollback
}

function lemper_panel_app_job() (
    local tree="$1" lock="$2" verb="$3" subject request fd inventory_fd
    local store="$1/run/lemper-panel-inventory" state_dir="$1/var/lib/lemper-panel-apps"
    local installation="${LEMPER_PANEL_APPS_INSTALLATION:-}" fence="$1/var/lib/lemper-panel-installation"
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true &&
        "$verb" =~ ^(catalog|switch|deploy|database-catalog|database-create|database-rotate|database-delete|database-login-delete|database-export|database-download|database-restore|backup-restore)$ ]] || return 3
    set -o pipefail
    umask 077
    case "$verb" in
        database-*) request=$(lemper_panel_db_request "$verb") || return "$?" ;;
        backup-restore) request=$(lemper_panel_backup_request) || return "$?" ;;
        *) request=$(lemper_panel_app_request "$verb") || return "$?" ;;
    esac
    subject=$(jq -er '.subject' <<< "$request") || return 3
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || return "$?"
    lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {inventory_fd}<"$store" || return 3
    flock -n -E 5 "$inventory_fd" || return "$?"
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_publication_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        cmp -s -- "$fence" <(printf '%s\n' "$installation") || return 3
    if [[ "$verb" == catalog ]]; then lemper_panel_apps_catalog "$tree" "$subject"; return "$?"; fi
    if [[ "$verb" == database-catalog ]]; then lemper_panel_db_catalog "$tree" "$subject" "$state_dir" "$installation"; return "$?"; fi
    lemper_directory_trusted "$state_dir" && [[ -d "$state_dir" && "$(stat -c '%u:%g:%a' -- "$state_dir")" == 0:0:700 ]] || return 1
    if [[ "$verb" == database-create ]]; then
        lemper_panel_db_create "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-rotate ]]; then
        lemper_panel_db_rotate "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-delete ]]; then
        lemper_panel_db_delete "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-login-delete ]]; then
        lemper_panel_db_login_delete "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-export ]]; then
        lemper_panel_db_export "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-download ]]; then
        lemper_panel_db_download "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == database-restore ]]; then
        lemper_panel_db_restore "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == backup-restore ]]; then
        lemper_panel_backup_restore "$tree" "$subject" "$request" "$state_dir" "$installation"
    elif [[ "$verb" == deploy ]]; then
        lemper_panel_deploy_job "$tree" "$subject" "$request" "$state_dir" "$installation"
    else
        lemper_panel_app_switch
    fi
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Commands                                           |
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

function lemper_panel_command_help() {
    printf '%s\n' 'Usage: lemperctl panel {bootstrap-admin|invite} SUBJECT --output /protected/credentials' \
        '       lemperctl panel recover {admin|tenant} SUBJECT --output /protected/credentials' \
        '       lemperctl panel disable {admin|tenant} SUBJECT' \
        '       lemperctl panel acknowledge-nginx REQUEST_ID' \
        '         After verifying the served configuration, release the pending reload and retain its audit record.'
}

function lemper_panel_command() (
    if [[ $# == 0 || ( $# == 1 && "$1" =~ ^(help|--help|-h)$ ) ]]; then
        lemper_panel_command_help
        return 0
    fi
    if [[ $# == 1 && "$1" =~ ^(version|--version|-v)$ ]]; then
        printf '%s panel version %s\n' "${PROG_NAME:-lemperctl}" "${PROG_VERSION}"
        return 0
    fi
    set +x
    local action="$1" operation role subject output=""
    # The lifecycle CLI and fixed job adapters use the same operation lock.
    # shellcheck disable=SC2034 # Used by lemper_with_lock through dynamic scope.
    local LEMPER_OPERATION_LOCK=/run/lemper/operation.lock
    local PATH=/usr/sbin:/usr/bin:/sbin:/bin
    export PATH
    shift
    case "$action" in
        acknowledge-nginx)
            [[ $# == 1 && "$1" =~ ^[0-9a-f]{64}$ ]] || { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Acknowledging an Nginx reload requires root."; return 1; }
            if [[ "${DRYRUN:-false}" == true ]]; then
                info "Would acknowledge the pending Nginx reload."
                return 0
            fi
            lemper_load_module services/panel/lifecycle && lemper_load_module services/panel/publication &&
                lemper_load_module services/panel/site-status && lemper_load_module services/panel/service-jobs || return 1
            lemper_with_lock lemper_panel_service_acknowledge '' "$1" || {
                error "Could not acknowledge this request. Check the installation, pending ID and private receipt."
                return 1
            }
            info "Acknowledged the pending Nginx reload."
            return ;;
        bootstrap-admin) operation=issue; role="admin" ;;
        invite) operation=issue; role=tenant ;;
        recover | disable) operation="$action"; role="${1:-}"; if (($#)); then shift; fi ;;
        *) lemper_panel_command_help >&2; return 2 ;;
    esac
    subject="${1:-}"
    if [[ ! "$role" =~ ^(admin|tenant)$ || ! "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] ||
        [[ "$operation" == disable && $# != 1 ]] ||
        [[ "$operation" != disable && ( $# != 3 || "${2:-}" != --output || -z "${3:-}" ) ]]; then
        lemper_panel_command_help >&2
        return 2
    fi
    output="${3:-}"
    [[ "$EUID" == 0 ]] || { error "Panel account management requires root."; return 1; }
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would $operation the panel account."
        return 0
    fi
    lemper_load_module services/panel/lifecycle && lemper_load_module services/panel/publication || return 1
    lemper_with_lock lemper_panel_access_command "$operation" "$role" "$subject" "$output"
)

function lemper_panel_access_command() (
    local operation="$1" role="$2" subject="$3" output="$4"
    local binary=/usr/local/lib/lemper-panel/lemper-panel parent created=false
    local identity="/etc/lemper/panel/identities" tenant admin uid gid
    if ! lemper_panel_publication_installed '' ||
        ! lemper_directory_trusted "${identity%/*}" || ! lemper_panel_publication_private_file "$identity" ||
        ! tenant=$(lemper_panel_account lemper-panel-tenant) ||
        ! admin=$(lemper_panel_account lemper-panel-admin) ||
        ! cmp -s -- "$identity" <(printf '%s\n' "$tenant" "$admin"); then
        error "Panel installation or service identities could not be verified."
        return 1
    fi
    tenant="${tenant#* }"
    admin="${admin#* }"
    if [[ "${tenant%:*}" == "${admin%:*}" || "${tenant#*:}" == "${admin#*:}" ]]; then
        error "The panel roles require separate service identities."
        return 1
    fi
    uid="${!role%:*}"
    gid="${!role#*:}"
    if [[ ! "$uid" =~ ^[1-9][0-9]{0,9}$ || ! "$gid" =~ ^[1-9][0-9]{0,9}$ ]]; then
        error "Panel service identity is invalid."
        return 1
    fi

    umask 077
    ulimit -c 0 || return 1
    if [[ "$operation" != disable && "$operation" != check-unused ]]; then
        parent="${output%/*}"
        if [[ "$output" != /* || "$output" =~ [[:cntrl:]] || "$output" != "$(realpath -ms -- "$output")" ||
            "${output##*/}" == "" || ! -d "$parent" ||
            -e "$output" || -L "$output" ]] ||
            ! lemper_directory_trusted "$parent" || [[ "$(stat -c '%u:%a' -- "$parent")" != 0:700 ]]; then
            error "Use a new credential file inside a trusted root-owned mode 0700 directory."
            return 1
        fi
        trap 'if [[ "$created" == true ]]; then lemper_exec rm -f -- "$output"; fi' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        set -o noclobber
        if ! exec 3>"$output"; then
            error "Could not create the private credential file."
            return 1
        fi
        created=true
        set +o noclobber
    else
        exec 3>&-
    fi
    local status=0
    (
        local timeout=(/usr/bin/timeout)
        # Keep the core lock in the root shell.
        # shellcheck disable=SC2154 # The core lock helper dynamically scopes its descriptor.
        exec {fd}>&-
        if [[ -n "${panel_accounts_store_fd:-}" ]]; then
            exec {panel_accounts_store_fd}>&-
            # Keep the child in the gateway's process group on interruption.
            timeout+=(--foreground)
        fi
        cd / || return 1
        lemper_exec "${timeout[@]}" --kill-after=2s 30s /usr/bin/env -i PATH=/usr/bin:/bin \
            /usr/bin/setpriv --reuid "$uid" --regid "$gid" --clear-groups --no-new-privs \
            --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
            "$binary" access "$operation" "$role" "$subject"
    ) </dev/null >/dev/null 2>&1 || status=$?
    if [[ "$operation" == check-unused ]]; then
        return "$status"
    fi
    if ((status != 0)); then
        error "Panel account $operation failed. Check the installed state and enrollment."
        return 1
    fi
    if [[ "$created" == true ]]; then
        created=false
        info "Panel credentials written to the private output file."
    else
        info "Panel account disabled."
    fi
)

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
        '       lemperctl panel stage-snappymail SUBJECT SITE' \
        '       lemperctl panel promote-site SITE REQUEST_ID [--confirm]' \
        '       lemperctl panel promote-database SITE EXPORT_REQUEST_ID [--confirm]' \
        '       lemperctl panel migration review [--decommission LOGIN]' \
        '       lemperctl panel migration invite SUBJECT --output /protected/credentials' \
        '       lemperctl panel migration confirm SUBJECT RESOURCE' \
        '       lemperctl panel migration retire' \
        '       lemperctl panel {checkpoint|restore-checkpoint} NAME' \
        '       lemperctl panel acknowledge-mariadb REQUEST_ID' \
        '       lemperctl panel package-job {show|acknowledge} REQUEST_ID [restic|quota|imagemagick|bun|modsec|fail2ban|monit|crowdsec]' \
        '       lemperctl panel register-postgres-cluster MAJOR CLUSTER [--replace]' \
        '       lemperctl panel postgres-workloads show MAJOR CLUSTER' \
        '       lemperctl panel postgres-workloads set MAJOR CLUSTER [--complete] [site:DOMAIN|unit:UNIT|external:NAME ...]' \
        '       lemperctl panel acknowledge-postgres REQUEST_ID [--cluster MAJOR CLUSTER]' \
        '       lemperctl panel acknowledge-mongodb REQUEST_ID' \
        '       lemperctl panel acknowledge-nginx REQUEST_ID' \
        '       lemperctl panel acknowledge-cache {redis|valkey|memcached-memcache|memcached-www-data} REQUEST_ID' \
        '       lemperctl panel acknowledge-ftp {pureftpd|vsftpd} REQUEST_ID' \
        '       lemperctl panel acknowledge-mail {postfix|dovecot|opendkim|lemper-mail-author} REQUEST_ID' \
        '       lemperctl panel acknowledge-fail2ban REQUEST_ID' \
        '       lemperctl panel acknowledge-crowdsec REQUEST_ID' \
        '       lemperctl panel acknowledge-monit REQUEST_ID' \
        '       lemperctl panel acknowledge-dns REQUEST_ID' \
        '       lemperctl panel acknowledge-php-fpm REQUEST_ID [--php-version VERSION]' \
        '         After verifying the service, release the pending operation and retain its audit record.'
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
    local action="$1" operation role subject module output=""
    # The lifecycle CLI and fixed job adapters use the same operation lock.
    # shellcheck disable=SC2034 # Used by lemper_with_lock through dynamic scope.
    local LEMPER_OPERATION_LOCK=/run/lemper/operation.lock
    local PATH=/usr/sbin:/usr/bin:/sbin:/bin
    export PATH
    shift
    case "$action" in
        promote-site)
            local confirm=false result
            [[ ( $# == 2 || ( $# == 3 && "$3" == --confirm ) ) &&
                "$1" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$2" =~ ^[0-9a-f]{32}$ ]] ||
                { lemper_panel_command_help >&2; return 2; }
            [[ $# == 2 ]] || confirm=true
            [[ "$EUID" == 0 ]] || { error "Promoting a verified site restore requires root."; return 1; }
            for module in services/panel/lifecycle services/panel/publication services/panel/inventory \
                services/panel/site-status services/panel/backup-jobs services/panel/site-promotion \
                services/restic/backup services/restic/site-backups services/nginx/site services/hosting/plans; do
                lemper_load_module "$module" || return 1
            done
            if [[ "$confirm" != true || "${DRYRUN:-false}" == true ]]; then
                result=$(lemper_with_lock lemper_panel_site_promotion_target '' "$1" "$2") || {
                    error "Could not resolve the applied restore receipt, current binding and staged tree."
                    return 1
                }
                jq -r '"Site: \(.site) (\(.domain))",
                    "Recovery point: \(.snapshot)",
                    "Staged tree: \(.staged)",
                    "Live tree: \(.site_root)",
                    "Files: \(.files), bytes: \(.bytes)",
                    "Previous tree after promotion: \(.previous)",
                    "State: \(.state)"' <<< "$result"
                if [[ "$confirm" == true ]]; then
                    info "Would promote the reviewed recovery point over the live site root."
                else
                    info "Review the staged tree, then repeat with --confirm to promote it."
                fi
                return 0
            fi
            result=$(lemper_with_lock lemper_panel_site_promote '' "$1" "$2") || {
                error "Promotion failed. Inspect the promotion receipt and the retained previous tree before retrying."
                return 1
            }
            jq -r '"Promoted \(.site) (\(.domain)) from \(.snapshot).",
                "Live tree: \(.site_root)",
                "Previous tree retained at \(.previous)"' <<< "$result"
            return ;;
        promote-database)
            local confirm=false result
            [[ ( $# == 2 || ( $# == 3 && "$3" == --confirm ) ) &&
                "$1" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$2" =~ ^[0-9a-f]{32}$ ]] ||
                { lemper_panel_command_help >&2; return 2; }
            [[ $# == 2 ]] || confirm=true
            [[ "$EUID" == 0 ]] || { error "Promoting a database archive requires root."; return 1; }
            for module in services/panel/lifecycle services/panel/publication services/panel/inventory \
                services/panel/account-host services/panel/app-authority services/panel/db-jobs \
                services/panel/database-promotion services/hosting/plans services/hosting/quota \
                services/hosting/sites services/hosting/database services/mariadb/database; do
                lemper_load_module "$module" || return 1
            done
            if [[ "$confirm" != true || "${DRYRUN:-false}" == true ]]; then
                result=$(lemper_with_lock lemper_panel_database_promotion_target '' "$1" "$2") || {
                    error "Could not resolve the applied export receipt, current claim and archive."
                    return 1
                }
                jq -r '"Site: \(.site) (\(.domain))",
                    "Database: \(.database)",
                    "Export request: \(.request_id)",
                    "Archive: \(.archive_path)",
                    "Previous schema archive after replacement: \(.previous_path)",
                    "State: \(.state)"' <<< "$result"
                if [[ "$confirm" == true ]]; then
                    info "Would replace the live database with the reviewed archive."
                else
                    info "Review the archive, then repeat with --confirm to replace the live database."
                fi
                return 0
            fi
            result=$(lemper_with_lock lemper_panel_database_promote '' "$1" "$2") || {
                error "Database promotion failed. Inspect the promotion receipt and previous archive before retrying."
                return 1
            }
            jq -r '"Promoted database \(.database) for \(.site) (\(.domain)).",
                "Live tables: \(.tables)",
                "Previous schema archived at \(.previous_path)"' <<< "$result"
            return ;;
        stage-snappymail)
            [[ $# == 2 && "$1" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$2" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] ||
                { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Staging a SnappyMail release requires root."; return 1; }
            if [[ "${DRYRUN:-false}" == true ]]; then info "Would stage SnappyMail for the reviewed site."; return 0; fi
            for module in services/panel/lifecycle services/panel/publication services/panel/inventory services/nginx/site \
                runtime/site/state services/panel/app-authority services/panel/app-deploy; do
                lemper_load_module "$module" || return 1
            done
            lemper_with_lock lemper_panel_stage_snappymail '' "$@" || {
                error "Staging failed. Verify the live grant, empty dedicated vhost, installation and upstream release."
                return 1
            }
            return ;;
        checkpoint | restore-checkpoint)
            [[ $# == 1 && "$1" =~ ^[a-z][a-z0-9_-]{0,47}$ ]] || { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Panel database maintenance requires root."; return 1; }
            if [[ "${DRYRUN:-false}" == true ]]; then info "Would run panel $action."; return 0; fi
            lemper_load_module services/panel/lifecycle && lemper_load_module services/panel/publication &&
                lemper_load_module services/panel/recovery || return 1
            lemper_with_lock lemper_panel_recovery_command "$action" "$@"
            return ;;
        migration)
            [[ "$EUID" == 0 ]] || { error "Legacy file migration requires root."; return 1; }
            for module in services/panel/lifecycle services/panel/publication services/panel/inventory services/nginx/site \
                runtime/site/state services/panel/site-status services/hosting/plans services/hosting/quota services/inventory \
                services/panel/app-authority services/tools/legacy-filemanager services/panel/migration; do
                lemper_load_module "$module" || return 1
            done
            lemper_with_lock lemper_panel_migration_command "$@"
            return ;;
        package-job)
            [[ ( $# == 2 || $# == 3 ) && "$1" =~ ^(show|acknowledge)$ && "$2" =~ ^[a-f0-9]{64}$ &&
                "${3:-restic}" =~ ^(restic|quota|imagemagick|bun|modsec|fail2ban|monit|crowdsec)$ ]] ||
                { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Package job recovery requires root."; return 1; }
            for module in lifecycle publication site-status service-jobs service-package; do
                lemper_load_module "services/panel/$module" || return 1
            done
            if [[ "$1" == show ]]; then
                lemper_panel_package_operator '' "$@"
                return
            fi
            if [[ "${DRYRUN:-false}" == true ]]; then info "Would acknowledge the reconciled package job."; return 0; fi
            lemper_with_lock lemper_panel_package_operator '' "$@" || {
                error "Check the pending receipt and verify that the package job has exited."
                return 1
            }
            return ;;
        register-postgres-cluster)
            local replace=false
            [[ $# == 2 || ( $# == 3 && "$3" == --replace ) ]] || { lemper_panel_command_help >&2; return 2; }
            lemper_load_module services/panel/service-postgres || return 1
            lemper_panel_postgres_cluster_target "postgres-$1-$2" >/dev/null || { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Registering a PostgreSQL cluster requires root."; return 1; }
            if [[ "${DRYRUN:-false}" == true ]]; then info "Would register PostgreSQL $1/$2."; return 0; fi
            if [[ $# == 3 ]]; then replace=true; fi
            for module in lifecycle publication site-status service-runtime service-jobs; do
                lemper_load_module "services/panel/$module" || return 1
            done
            lemper_with_lock lemper_panel_postgres_register_cluster '' "$1" "$2" "$replace" || {
                error "Could not register the PostgreSQL cluster. Check its package, configuration and pending operations. Use --replace after verifying a replacement cluster."
                return 1
            }
            info "Registered PostgreSQL $1/$2."
            return ;;
        postgres-workloads)
            [[ ( "${1:-}" == show && $# == 3 ) || ( "${1:-}" == set && $# -ge 3 ) ]] ||
                { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Managing PostgreSQL workload bindings requires root."; return 1; }
            for module in lifecycle publication service-postgres service-postgres-lifecycle service-jobs; do
                lemper_load_module "services/panel/$module" || return 1
            done
            lemper_panel_postgres_cluster_target "postgres-$2-$3" >/dev/null || { lemper_panel_command_help >&2; return 2; }
            if [[ "$1" == set && "${DRYRUN:-false}" == true ]]; then
                info "Would replace the PostgreSQL workload bindings for $2/$3."
                return 0
            fi
            lemper_with_lock lemper_panel_postgres_workload_command '' "$@" || {
                error "Check the registered PostgreSQL cluster and its workload references."
                return 1
            }
            return ;;
        acknowledge-nginx | acknowledge-php-fpm | acknowledge-dns | acknowledge-cache | acknowledge-mariadb | \
        acknowledge-postgres | acknowledge-mongodb | acknowledge-ftp | acknowledge-mail | acknowledge-fail2ban | \
        acknowledge-crowdsec | acknowledge-monit)
            local service=nginx description='Nginx reload'
            if [[ "$action" == acknowledge-cache ]]; then
                [[ $# == 2 && "$1" =~ ^(redis|valkey|memcached-memcache|memcached-www-data)$ ]] || { lemper_panel_command_help >&2; return 2; }
                service="$1" description="$1 service operation"
                shift
            fi
            if [[ "$action" == acknowledge-ftp ]]; then
                [[ $# == 2 && "$1" =~ ^(pureftpd|vsftpd)$ ]] || { lemper_panel_command_help >&2; return 2; }
                service="$1" description="$1 service operation"
                shift
            fi
            if [[ "$action" == acknowledge-mail ]]; then
                [[ $# == 2 && "$1" =~ ^(postfix|dovecot|opendkim|lemper-mail-author)$ ]] ||
                    { lemper_panel_command_help >&2; return 2; }
                service="$1" description="$1 service operation"
                shift
            fi
            if [[ "$action" == acknowledge-mariadb ]]; then service=mariadb; description='MariaDB operation'; fi
            if [[ "$action" == acknowledge-postgres ]]; then
                service=postgres description='PostgreSQL operation'
                if [[ $# != 1 ]]; then
                    [[ $# == 4 && "$2" == --cluster ]] || { lemper_panel_command_help >&2; return 2; }
                    lemper_load_module services/panel/service-postgres || return 1
                    service="postgres-$3-$4"
                    lemper_panel_postgres_cluster_target "$service" >/dev/null || { lemper_panel_command_help >&2; return 2; }
                    description="PostgreSQL $3/$4 operation"
                    set -- "$1"
                fi
            fi
            if [[ "$action" == acknowledge-mongodb ]]; then service=mongodb; description='MongoDB operation'; fi
            if [[ "$action" == acknowledge-fail2ban ]]; then service=fail2ban; description='Fail2ban operation'; fi
            if [[ "$action" == acknowledge-crowdsec ]]; then service=crowdsec; description='CrowdSec operation'; fi
            if [[ "$action" == acknowledge-monit ]]; then service=monit; description='Monit operation'; fi
            if [[ "$action" == acknowledge-dns ]]; then service=dns; description='Knot DNS operation'; fi
            if [[ "$action" == acknowledge-php-fpm ]]; then
                local branch=8.3
                if [[ $# == 3 && "$2" == --php-version && "$3" =~ ^8[.][2-5]$ ]]; then
                    branch="$3"
                    set -- "$1"
                fi
                service="php${branch/./}"
                description="PHP $branch FPM operation"
            fi
            [[ $# == 1 && "$1" =~ ^[0-9a-f]{64}$ ]] || { lemper_panel_command_help >&2; return 2; }
            [[ "$EUID" == 0 ]] || { error "Acknowledging a service request requires root."; return 1; }
            if [[ "${DRYRUN:-false}" == true ]]; then
                info "Would acknowledge the pending $description."
                return 0
            fi
            lemper_load_module services/panel/lifecycle && lemper_load_module services/panel/publication &&
                lemper_load_module services/panel/site-status && lemper_load_module services/panel/service-jobs || return 1
            lemper_with_lock lemper_panel_service_acknowledge '' "$1" "$service" || {
                error "Could not acknowledge this request. Check the installation, pending ID and private receipt."
                return 1
            }
            info "Acknowledged the pending $description."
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
    [[ ! -e /var/lib/lemper-panel-checkpoints/.transaction/closed ]] || {
        error "Panel account maintenance is in progress."
        return 1
    }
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
    if [[ "$operation" == issue || "$operation" == recover || "$operation" == reissue-pending ]]; then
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
        if [[ "$operation" != active-revision ]]; then exec >/dev/null; fi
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
    ) </dev/null 2>/dev/null || status=$?
    if [[ "$operation" == check-unused || "$operation" == active-revision ]]; then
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

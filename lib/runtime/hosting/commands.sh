#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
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

function lemper_hosting_help() {
    cat <<'HELP'
Usage: lemperctl hosting <command> [options]
  check                                   Check quota-ready ext4 filesystem.
  plan put NAME --disk-soft=1G --disk-hard=2G --files-soft=50000 --files-hard=60000
                [--max-sites=3] [--max-apps=5] [--max-databases=5] [--max-db-users=5]
                [--max-mailboxes=10] [--max-aliases=30]
  plan list                               Show assignable plans (disk sizes in KiB).
  plan retire NAME --yes                  Stop new assignments to a plan.
  plan delete NAME --yes                  Delete an unassigned plan.
  assign USER --plan=NAME                  Assign/upgrade a managed account.
  status                                  Show actual usage and limits.
  site-usage USER                         Show managed site use and outstanding reservations.
  release-site USER DOMAIN --yes           Release a reservation without a vhost.
  app-usage USER                          Show managed apps and outstanding reservations.
  release-app USER DOMAIN MOUNT --yes      Release a CLI app reservation without a registration.
  db-usage USER                           Show managed database and login use and outstanding reservations.
  confirm-db USER database|login NAME --yes  Confirm an existing resource after verifying its ownership.
  release-db USER database|login NAME --yes  Release a record after the resource is absent.
  mail-usage USER                         Show owned mailboxes and their assigned aliases.
  detach USER --yes                        Restore original limits, retain data.
  recover USER --yes                       Restore baseline after interruption.
All mutations support --dry-run. Quotas must already be enabled by the administrator.
Use account USER --plan=NAME to provision a new hosting account with limits.
HELP
}
function lemper_hosting_command() {
    local action="${1:-help}" sub="" name="" plan="" disk_soft="" disk_hard="" file_soft="" file_hard=""
    local yes=false DRYRUN="${DRYRUN:-false}" root file row max_sites="" max_apps="" domain="" mount=""
    local max_databases="" max_db_users=""
    local max_mailboxes="" max_aliases=""
    [[ $# == 0 ]] || shift
    if [[ "$action" == plan ]]; then
        sub="${1:-list}"
        [[ $# == 0 ]] || shift
    fi
    lemper_parse_args hv \
        'help,version,disk-soft:,disk-hard:,files-soft:,files-hard:,max-sites:,max-apps:,max-databases:,max-db-users:,max-mailboxes:,max-aliases:,plan:,yes,dry-run' \
        "$@" || return 1
    set -- "${LEMPER_PARSED_ARGS[@]}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h | --help)
                action=help
                shift
                ;;
            -v | --version)
                action=version
                shift
                ;;
            --disk-soft)
                disk_soft="$2"
                shift 2
                ;;
            --disk-hard)
                disk_hard="$2"
                shift 2
                ;;
            --files-soft)
                file_soft="$2"
                shift 2
                ;;
            --files-hard)
                file_hard="$2"
                shift 2
                ;;
            --max-sites)
                max_sites="$2"
                [[ -n "$max_sites" ]] || return 1
                shift 2
                ;;
            --max-apps)
                max_apps="$2"
                [[ -n "$max_apps" ]] || return 1
                shift 2
                ;;
            --max-databases)
                max_databases="$2"
                [[ -n "$max_databases" ]] || return 1
                shift 2
                ;;
            --max-db-users)
                max_db_users="$2"
                [[ -n "$max_db_users" ]] || return 1
                shift 2
                ;;
            --max-mailboxes)
                max_mailboxes="$2"
                [[ -n "$max_mailboxes" ]] || return 1
                shift 2
                ;;
            --max-aliases)
                max_aliases="$2"
                [[ -n "$max_aliases" ]] || return 1
                shift 2
                ;;
            --plan)
                plan="$2"
                shift 2
                ;;
            --yes)
                yes=true
                shift
                ;;
            --dry-run)
                DRYRUN=true
                shift
                ;;
            --)
                shift
                break
                ;;
            *) return 1 ;;
        esac
    done
    if [[ "$action" == release-app || "$action" == confirm-db || "$action" == release-db ]]; then
        [[ $# == 3 ]] || return 1
        domain="$2" mount="$3"
    elif [[ "$action" == release-site ]]; then
        [[ $# == 2 ]] || return 1
        domain="$2"
    else
        [[ $# -le 1 ]] || return 1
    fi
    name="${1:-}"
    case "$action" in
        help | -h | --help)
            lemper_hosting_help
            return 0
            ;;
        version | -v | --version)
            echo "${CMD_PARENT:-lemperctl} hosting version ${PROG_VERSION:-}"
            return 0
            ;;
    esac
    lemper_load_module services/hosting/quota || return 1
    lemper_load_module services/hosting/plans || return 1
    [[ -z "$max_sites$max_apps$max_databases$max_db_users$max_mailboxes$max_aliases" ||
        ("$action" == plan && "$sub" == put) ]] || return 1
    case "$action" in
        check)
            [[ -z "$name$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_quota_mount "${HOSTING_QUOTA_MOUNT:-/home}"
            ;;
        status)
            [[ -z "$name$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_hosting_status
            ;;
        site-usage | release-site)
            [[ -n "$name" && -z "$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_load_module services/hosting/sites || return 1
            if [[ "$action" == release-site ]]; then
                [[ "$yes" == true ]] || {
                    error "Releasing a site reservation requires --yes."
                    return 1
                }
                lemper_with_lock lemper_hosting_site_finish "$name" "$domain" release
            else
                is_valid_username "$name" || return 1
                local uid usage
                uid=$(id -u -- "$name") \
                    && usage=$(lemper_with_lock lemper_hosting_site_usage "$name" "$uid" true) || return 1
                printf 'REGISTERED RESERVED\n%s\n' "$usage"
            fi
            ;;
        app-usage | release-app)
            [[ -n "$name" && -z "$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_load_module services/hosting/sites && lemper_load_module services/hosting/apps || return 1
            if [[ "$action" == release-app ]]; then
                [[ "$yes" == true ]] || {
                    error "Releasing an app reservation requires --yes."
                    return 1
                }
                lemper_with_lock lemper_hosting_app_finish "$name" "$domain" "$mount" release
            else
                is_valid_username "$name" || return 1
                local app_uid app_usage
                app_uid=$(id -u -- "$name") \
                    && app_usage=$(lemper_with_lock lemper_hosting_app_usage "$name" "$app_uid" true) || return 1
                printf 'REGISTERED RESERVED\n%s\n' "$app_usage"
            fi
            ;;
        db-usage | confirm-db | release-db)
            [[ -n "$name" && -z "$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_load_module services/hosting/database || return 1
            if [[ "$action" == db-usage ]]; then
                local db_uid db_usage
                is_valid_username "$name" && db_uid=$(id -u -- "$name") \
                    && db_usage=$(lemper_with_lock lemper_hosting_database_usage "$name" "$db_uid" true) || return 1
                printf 'DATABASES RESERVED_DATABASES DB_USERS RESERVED_DB_USERS\n%s\n' "$db_usage"
            else
                [[ "$yes" == true ]] || {
                    error "Reconciling database records requires --yes."
                    return 1
                }
                lemper_with_lock lemper_hosting_database_reconcile "$name" "$domain" "$mount" "$action"
            fi
            ;;
        mail-usage)
            [[ -n "$name" && -z "$plan$disk_soft$disk_hard$file_soft$file_hard" ]] \
                && is_valid_username "$name" || return 1
            local mail_uid mail_usage
            lemper_load_module services/hosting/mail && mail_uid=$(id -u -- "$name") \
                && mail_usage=$(lemper_with_lock lemper_hosting_mail_usage "$name" "$mail_uid") || return 1
            printf 'MAILBOXES ALIASES\n%s\n' "$mail_usage"
            ;;
        plan)
            [[ -z "$plan" ]] || return 1
            case "$sub" in
                put)
                    disk_soft=$(lemper_hosting_size "$disk_soft") && disk_hard=$(lemper_hosting_size "$disk_hard") || return 1
                    lemper_with_lock lemper_hosting_plan_put "$name" "$disk_soft" "$disk_hard" "$file_soft" "$file_hard" \
                        "$max_sites" "$max_apps" "$max_databases" "$max_db_users" "$max_mailboxes" "$max_aliases"
                    ;;
                retire | delete)
                    [[ "$yes" == true && -z "$disk_soft$disk_hard$file_soft$file_hard" ]] || {
                        error "Plan $sub requires --yes and a plan name."
                        return 1
                    }
                    if [[ "$sub" == retire ]]; then
                        lemper_with_lock lemper_hosting_plan_retire "$name"
                    else
                        lemper_with_lock lemper_hosting_plan_delete "$name"
                    fi
                    ;;
                list)
                    [[ -z "$name$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
                    root=$(lemper_hosting_root) || return 1
                    [[ ! -L "$root/plans" ]] || return 1
                    echo 'PLAN SOFT_KIB HARD_KIB SOFT_FILES HARD_FILES MAX_SITES MAX_APPS MAX_DATABASES MAX_DB_USERS MAX_MAILBOXES MAX_ALIASES'
                    for file in "$root"/plans/*.conf; do
                        [[ -e "$file" ]] || continue
                        name=$(basename "$file" .conf)
                        row=$(lemper_hosting_plan_read "$name" resources) || return 1
                        [[ "$row" == *' active' ]] || continue
                        row="${row% active}"
                        printf '%s %s\n' "$name" "$row"
                    done
                    ;;
                *)
                    error "Unknown hosting plan command."
                    return 1
                    ;;
            esac
            ;;
        assign)
            [[ -n "$plan" && -z "$disk_soft$disk_hard$file_soft$file_hard" ]] || return 1
            lemper_with_lock lemper_hosting_assign "$name" "$plan"
            ;;
        detach | recover)
            [[ "$yes" == true && -z "$plan$disk_soft$disk_hard$file_soft$file_hard" ]] || {
                error "Detach/recover requires --yes and a username."
                return 1
            }
            local recovery=false
            [[ "$action" != recover ]] || recovery=true
            lemper_with_lock lemper_hosting_detach "$name" "$recovery"
            ;;
        *)
            error "Unknown hosting command."
            return 1
            ;;
    esac
}

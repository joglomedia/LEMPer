#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel Nginx Service Job Adapter                                  |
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

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ "$EUID" == 0 && ( $# == 1 || ( $# == 2 && ( "$2" == --postgres-boot-worker || "$2" == --package-worker ) ) ) ]] || exit 3
set +x
set -o pipefail
umask 077
ulimit -c 0 || exit 1
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
# shellcheck disable=SC2034 # Read by core and panel execution helpers.
DRYRUN=false
root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
# Preserve a channel for fixed stage names before suppressing diagnostics.
if [[ "${LEMPER_PANEL_PROGRESS:-}" == 1 ]]; then
    exec 3>&2
    printf 'lemper-phase=checking\n' >&3
fi
{
    # shellcheck source=lib/core/loader.sh
    . "$root/lib/core/loader.sh" || exit 1
    if [[ "${2:-}" == --package-worker ||
        "$1" =~ ^(restic|quota|imagemagick|bun|crowdsec)-(review-)?(install|update|remove)(-status)?$ ||
        "$1" =~ ^modsec-(review-)?(install|update|update-crs|remove)(-status)?$ ||
        "$1" =~ ^(fail2ban|monit)-(review-)?(install|update)(-status)?$ ]]; then
        for module in services/panel/lifecycle services/panel/publication services/panel/inventory \
            services/panel/site-status services/panel/service-authority services/panel/service-jobs \
            services/panel/service-package runtime/components/lifecycle; do
            lemper_load_module "$module" || exit 1
        done
        if [[ "${2:-}" == --package-worker ]]; then
            lemper_panel_package_worker '' /run/lemper/operation.lock "$1" "${LEMPER_PANEL_PACKAGE_COMPONENT:-restic}" "$root"
            exit "$?"
        fi
        [[ $# == 1 ]] || exit 3
        lemper_panel_package_job '' /run/lemper/operation.lock "$1" "$root/scripts/panel_service_job.sh"
        exit "$?"
    fi
    for module in services/panel/lifecycle services/panel/publication services/panel/inventory \
        services/panel/site-status services/panel/service-authority services/panel/service-config \
        services/panel/service-nginx services/panel/service-php services/panel/service-dns \
        services/panel/service-cache services/panel/service-memcached services/panel/service-mariadb \
        services/panel/service-postgres services/panel/service-postgres-lifecycle services/panel/service-mongodb \
        services/panel/service-ftp services/panel/service-mail \
        services/panel/service-mail-filter services/panel/service-fail2ban services/panel/service-crowdsec \
        services/panel/service-monit services/panel/service-modsec services/panel/service-modsec-site \
        services/panel/service-firewall services/monitoring/monit services/panel/service-runtime \
        services/panel/service-jobs services/dns/zones; do
        lemper_load_module "$module" || exit 1
    done
    if [[ "$1" == firewall-review ]]; then
        [[ $# == 1 ]] || exit 3
        lemper_panel_firewall_job '' /run/lemper/operation.lock review
        exit "$?"
    fi
    if [[ "$1" == firewall-policy-review ]]; then
        [[ $# == 1 ]] || exit 3
        lemper_panel_firewall_policy_job '' /run/lemper/operation.lock review
        exit "$?"
    fi
    if [[ "$1" == firewall-policy-apply ]]; then
        [[ $# == 1 ]] || exit 3
        result=$(lemper_panel_firewall_policy_job '' /run/lemper/operation.lock apply)
        rc=$?
        [[ -z "$result" ]] || printf '%s\n' "$result"
        if [[ "$rc" == 0 ]]; then
            lemper_panel_service_refresh "$root" "$result" || logger -t lemper-panel "Service inventory refresh failed"
        fi
        exit "$rc"
    fi
    if [[ "$1" == postgres-*-disable ]] && lemper_panel_postgres_cluster_target "${1%-disable}" >/dev/null; then
        if [[ $# == 1 ]]; then
            result=$(lemper_panel_postgres_boot_worker "$root/scripts/panel_service_job.sh" "$1" "${LEMPER_PANEL_INSTALLATION:-}")
            rc=$?
            [[ -z "$result" ]] || printf '%s\n' "$result"
            if [[ "$rc" == 0 ]]; then
                lemper_panel_service_refresh "$root" "$result" || logger -t lemper-panel "Service inventory refresh failed"
            fi
            exit "$rc"
        fi
    elif [[ $# == 2 ]]; then
        exit 3
    fi
    result=$(lemper_panel_service_job '' /run/lemper/operation.lock "$1")
    rc=$?
    [[ -z "$result" ]] || printf '%s\n' "$result"
    # A confirmed mutation must refresh the snapshot the dashboard reads.
    # Reviews carry no request ID and do not change the observed state.
    if [[ "${2:-}" != --postgres-boot-worker && "$rc" == 0 ]]; then
        lemper_panel_service_refresh "$root" "$result" || logger -t lemper-panel "Service inventory refresh failed"
    fi
    exit "$rc"
} 2>/dev/null

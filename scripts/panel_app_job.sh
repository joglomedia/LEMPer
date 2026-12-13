#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel App Job Adapter                                            |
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
[[ "$EUID" == 0 && $# == 1 ]] || exit 3
set +x
set -o pipefail
umask 077
ulimit -c 0 || exit 1
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
# shellcheck disable=SC2034 # Used by the core execution helpers.
DRYRUN=false
adapter_root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
{
    # shellcheck source=lib/core/loader.sh
    . "$adapter_root/lib/core/loader.sh" || exit 1
    # shellcheck source=lib/services/nginx/site.sh
    . "$adapter_root/lib/services/nginx/site.sh" || exit 1
    # shellcheck source=lib/services/panel/publication.sh
    . "$adapter_root/lib/services/panel/publication.sh" || exit 1
    # shellcheck source=lib/services/panel/app-authority.sh
    . "$adapter_root/lib/services/panel/app-authority.sh" || exit 1
    # shellcheck source=lib/services/panel/app-deploy.sh
    . "$adapter_root/lib/services/panel/app-deploy.sh" || exit 1
    # shellcheck source=lib/services/panel/app-jobs.sh
    . "$adapter_root/lib/services/panel/app-jobs.sh" || exit 1
    # shellcheck source=lib/services/panel/db-jobs.sh
    . "$adapter_root/lib/services/panel/db-jobs.sh" || exit 1
    # shellcheck source=lib/services/panel/backup-jobs.sh
    . "$adapter_root/lib/services/panel/backup-jobs.sh" || exit 1
    # shellcheck source=lib/services/panel/account-host.sh
    . "$adapter_root/lib/services/panel/account-host.sh" || exit 1
    lemper_load_module services/panel/lifecycle && lemper_load_module services/panel/inventory &&
        lemper_load_module runtime/site/state && lemper_load_module services/nginx/apps &&
        lemper_load_module services/hosting/plans && lemper_load_module services/hosting/database &&
        lemper_load_module services/hosting/quota && lemper_load_module services/panel/site-status &&
        lemper_load_module services/restic/backup && lemper_load_module services/restic/site-backups || exit 1
    lemper_panel_app_job '' /run/lemper/operation.lock "$1"
} 2>/dev/null

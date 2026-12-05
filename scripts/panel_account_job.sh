#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Job Adapter                                        |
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
[[ "$EUID" == 0 ]] || exit 1
set +x
set -o pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES SSL_CERT_FILE SSL_CERT_DIR
# shellcheck disable=SC2034 # Dynamically scoped core mutation setting.
DRYRUN=false

root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
{
    # shellcheck source=lib/core/loader.sh
    . "$root/lib/core/loader.sh" || exit 1
    # shellcheck source=lib/services/nginx/site.sh
    . "$root/lib/services/nginx/site.sh" || exit 1
    # shellcheck source=lib/services/panel/publication.sh
    . "$root/lib/services/panel/publication.sh" || exit 1
    # shellcheck source=lib/services/panel/app-authority.sh
    . "$root/lib/services/panel/app-authority.sh" || exit 1
    # shellcheck source=lib/services/panel/stack-dashboard.sh
    . "$root/lib/services/panel/stack-dashboard.sh" || exit 1
    # shellcheck source=lib/services/panel/account-host.sh
    . "$root/lib/services/panel/account-host.sh" || exit 1
    # shellcheck source=lib/services/panel/account-host-site.sh
    . "$root/lib/services/panel/account-host-site.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-authority.sh
    . "$root/lib/services/panel/account-ops-authority.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-ledger.sh
    . "$root/lib/services/panel/account-ops-ledger.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-stages.sh
    . "$root/lib/services/panel/account-ops-stages.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-plans.sh
    . "$root/lib/services/panel/account-ops-plans.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-contact.sh
    . "$root/lib/services/panel/account-ops-contact.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-site.sh
    . "$root/lib/services/panel/account-ops-site.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-suspension.sh
    . "$root/lib/services/panel/account-ops-suspension.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops-retention.sh
    . "$root/lib/services/panel/account-ops-retention.sh" || exit 1
    # shellcheck source=lib/services/panel/service-nginx.sh
    . "$root/lib/services/panel/service-nginx.sh" || exit 1
    # shellcheck source=lib/services/panel/account-ops.sh
    . "$root/lib/services/panel/account-ops.sh" || exit 1
    lemper_load_module services/panel/inventory && lemper_load_module services/panel/lifecycle &&
        lemper_load_module runtime/panel/commands && lemper_load_module runtime/site/state &&
        lemper_load_module services/hosting/plans && lemper_load_module services/hosting/quota &&
        lemper_load_module services/inventory && lemper_load_module services/php/lifecycle || exit 1
    lemper_panel_accounts_entry '' /run/lemper/operation.lock "$@"
} 2>/dev/null

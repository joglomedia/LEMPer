#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel TLS Renewal Adapter                                        |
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
    # shellcheck source=lib/services/panel/lifecycle.sh
    . "$root/lib/services/panel/lifecycle.sh" || exit 1
    # shellcheck source=lib/services/panel/tls-authority.sh
    . "$root/lib/services/panel/tls-authority.sh" || exit 1
    # shellcheck source=lib/services/panel/tls-lineage.sh
    . "$root/lib/services/panel/tls-lineage.sh" || exit 1
    # shellcheck source=lib/services/panel/tls.sh
    . "$root/lib/services/panel/tls.sh" || exit 1
    lemper_load_module runtime/site/state && lemper_load_module services/ssl/certificates || exit 1
    lemper_panel_tls_entry /run/lemper/operation.lock "$@"
} 2>/dev/null

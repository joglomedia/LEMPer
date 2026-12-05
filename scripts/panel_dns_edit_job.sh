#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel DNS Edit Job Adapter                                       |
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
# shellcheck disable=SC2034 # Used by core execution helpers.
DRYRUN=false
root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
{
    # shellcheck source=lib/core/loader.sh
    . "$root/lib/core/loader.sh" || exit 1
    for module in services/panel/lifecycle services/panel/inventory services/panel/publication \
        services/dns/access services/dns/zones services/dns/records services/panel/dns-authority services/panel/dns-edit; do
        lemper_load_module "$module" || exit 1
    done
    lemper_panel_dns_edit_job '' /run/lemper/operation.lock "$1"
} 2>/dev/null

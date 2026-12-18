#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | Hosting Panel Inventory Publication                                     |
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
if [[ $# == 1 && ( "$1" == --help || "$1" == -h ) ]]; then
    printf 'Usage: panel_publish_inventory.sh [--stack-only] (root only)\n'
    exit 0
fi
if [[ "$EUID" != 0 || ( $# != 0 && ( $# != 1 || "$1" != --stack-only ) ) ]]; then
    printf 'Panel inventory publication requires root and accepts only --stack-only.\n' >&2
    exit 1
fi

set +x
root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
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
lemper_load_module services/panel/inventory && lemper_load_module services/panel/lifecycle &&
    lemper_load_module runtime/site/state && lemper_load_module services/hosting/plans &&
    lemper_load_module services/hosting/quota && lemper_load_module services/inventory &&
    lemper_load_module services/php/lifecycle || exit 1

if [[ "${1:-}" == --stack-only ]]; then
    lemper_panel_reconcile_stack '' 2>/dev/null && exit 0
    printf 'Panel stack reconciliation failed.\n' >&2
    exit 1
fi
if ! lemper_panel_publish_inventory '' 2>/dev/null; then
    printf 'Panel inventory refresh failed.\n' >&2
    exit 1
fi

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

function lemper_site_release_render() {
    local type="$1" domain="$2" project="$3" owner="$4" php="$5"
    lemper_load_module services/site/applications || return 1
    lemper_site_application_uses_release "$type" || [[ "$type" == xenforo ]] || return 1
    is_valid_domain "$domain" && is_valid_username "$owner" && [[ "$php" =~ ^8\.[2-5]$ ]] || return 1
    lemper_site_release_target "$project" "$owner" || return 1
    lemper_load_module services/nginx/vhost || return 1
    lemper_nginx_render_site "$type" "$domain" "$project" "$owner" "$php" package
}

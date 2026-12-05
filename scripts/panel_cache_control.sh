#!/bin/bash -p

# +-------------------------------------------------------------------------+
# | LEMPer Panel Cache Control Adapter                                      |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain a copy through the world-wide-web, please send an email          |
# | to license@lemper.cloud for a copy immediately.                          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ "$EUID" == 0 && $# == 1 && "$1" =~ ^(read|enable|disable)$ ]] || exit 3
set +x
set -o pipefail
umask 077
ulimit -c 0 || exit 1
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
# shellcheck disable=SC2034 # Shared core execution settings.
DRYRUN=false LEMPER_OPERATION_LOCK=/run/lemper/operation.lock
root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
{
    # shellcheck source=lib/core/loader.sh
    . "$root/lib/core/loader.sh" || exit 1
    for module in services/panel/lifecycle services/panel/publication runtime/panel/commands \
        services/panel/app-authority services/panel/cache-control services/nginx/site services/nginx/cache; do
        lemper_load_module "$module" || exit 1
    done
    request=$(head -c 4097 | jq -Rers 'select(utf8bytelength <= 4096 and index("\u0000") == null)') || exit 3
    request=$(jq -ces --arg verb "$1" '
        def id($max): type == "string" and length <= $max and test("\\A[a-z][a-z0-9_-]*\\z");
        def uuid: type == "string" and test("\\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\z");
        select(length == 1) | .[0] | select(type == "object" and .operation == $verb and (.subject | id(64))
            and (.site | id(48)) and (.generation | type == "number" and floor == . and . >= 1 and . <= 2147483647)
            and (if $verb == "read" then (keys - ["request_id"]) == ["generation","operation","site","subject"]
                 and ((has("request_id") | not) or (.request_id | uuid))
                 else (keys - ["path"]) == ["generation","operation","request_id","revision","site","subject"]
                    and (.request_id | uuid) and (.revision | test("\\A[a-f0-9]{64}\\z"))
                    and (if $verb == "enable" then (.path | type == "string") else has("path") | not end)
                 end))
    ' <<< "$request") || exit 3
    if [[ "$1" == enable ]]; then
        path=$(jq -er .path <<< "$request") && lemper_nginx_cache_path_valid "$path" || exit 3
    fi
    response=$(lemper_with_lock lemper_panel_cache_control "$request" "$root") || exit "$?"
    if [[ "$1" == enable ]] && jq -e '.receipt.outcome == "checking"' <<< "$response" >/dev/null; then
        site=$(jq -er .site <<< "$request") || exit 3
        outcome=verified
        /usr/local/lib/lemper-panel/lemper-panel cache-verify "$site" >/dev/null || outcome=unverified
        response=$(lemper_with_lock lemper_panel_cache_control "$request" "$root" "$outcome") || exit "$?"
    fi
    jq -c 'if .receipt.outcome == "checking" then .receipt.outcome = "pending" else . end' <<< "$response"
} 2>/dev/null

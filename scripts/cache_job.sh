#!/bin/bash -p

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

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ "$EUID" == 0 && "$#" == 1 && "$1" =~ ^(authorize|prepare|invalidate|panel-authorize)$ ]] || exit 3
set +x
set -o pipefail
umask 077
ulimit -c 0 || exit 1
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
DRYRUN=false
LEMPER_OPERATION_LOCK=/run/lemper/operation.lock
adapter_root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
{
    # shellcheck source=lib/core/loader.sh
    . "$adapter_root/lib/core/loader.sh" || exit 1
    lemper_load_module services/nginx/cache && lemper_load_module services/nginx/site || exit 1
    request=$(head -c 4097 | jq -Rers 'select(utf8bytelength <= 4096 and index("\u0000") == null)') || exit 3
    request=$(jq -ces --arg verb "$1" '
        select(length == 1) | .[0] | select(type == "object") as $request
        | if has("panel") then
            select($verb != "authorize" and (.panel | keys == ["generation","operation","revision","subject"]
                and all(.[]; type == "string") and (.generation | test("\\A[1-9][0-9]{0,9}\\z"))
                and (.operation == "read" or .operation == "purge_url" or .operation == "purge_site")
                and (.revision | test("\\A([a-f0-9]{64})?\\z")))
                and ($verb == "panel-authorize" or
                    (.panel.operation != "read" and (.panel.revision | length) == 64
                     and ($verb == "prepare" or (.actor == "panel" and .operation == .panel.operation)))))
            | del(.panel)
          else select($verb != "panel-authorize" and .actor != "panel") end
        | select(all(.[]; type == "string"))
        | select(if $verb != "invalidate" then keys == ["backend","binding","domain","site"]
            else ((keys - ["actor"]) == ["backend","baseline","binding","domain","epoch","operation","site"]
                  or (keys - ["actor"]) == ["backend","baseline","binding","domain","epoch","operation","path","site"])
                 and ((has("actor") | not) or .actor == "wordpress" or .actor == "panel") end)
        | $request
    ' <<< "$request") || exit 3
    if jq -e 'has("panel")' <<< "$request" >/dev/null; then
        for module in services/panel/publication services/panel/cache-authority services/panel/cache-control \
            services/panel/lifecycle runtime/panel/commands; do
            lemper_load_module "$module" || exit 1
        done
        lemper_with_lock lemper_panel_cache_job "$1" "$request" /etc/lemper/cache-operator
        exit "$?"
    fi
    if [[ "$1" == authorize ]]; then
        # Ownership records are published by atomic replacement. Admission and
        # status can read them while the operation lock is held by another job.
        lemper_nginx_operator_cache_job "$1" "$request" /etc/lemper/cache-operator
        exit "$?"
    fi
    lemper_with_lock lemper_nginx_operator_cache_job "$1" "$request" /etc/lemper/cache-operator
} 2>/dev/null

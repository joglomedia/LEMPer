#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Cache Authority                                            |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.           |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

# The shared core lock is already held. Keep publication and its matching
# private inputs stable until the authorization and any apply both finish.
function lemper_panel_cache_job() (
    local verb="$1" request="$2" bindings="$3" store=/run/lemper-panel-inventory fd policy clean
    lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {fd}<"$store" || return 3
    flock -sn "$fd" || return 1
    policy=$(lemper_panel_cache_authorize "$request" "$bindings" "$store") || return "$?"
    clean=$(jq -ce 'del(.panel)' <<< "$request") || return 1
    if [[ "$verb" == panel-authorize ]]; then
        lemper_nginx_operator_cache_job prepare "$clean" "$bindings" >/dev/null || return "$?"
        printf '%s\n' "$policy"
    else
        lemper_nginx_operator_cache_job "$verb" "$clean" "$bindings"
    fi
)

function lemper_panel_cache_authorize() {
    local request="$1" bindings="$2" store="$3" input=/etc/lemper/panel
    local fence=/var/lib/lemper-panel-installation site subject domain policy snapshot file revision proof selected login uid root account
    local control=/var/lib/lemper-panel-cache-control owner
    site=$(jq -er .site <<< "$request") && subject=$(jq -er .panel.subject <<< "$request") &&
        domain=$(jq -er .domain <<< "$request") || return 3
    [[ "$site" =~ ^[a-z][a-z0-9_-]{0,47}$ && "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 3
    policy="$bindings/$site.panel.json"
    snapshot="$store/current/tenant/$subject.json"
    owner="$control/$site.owner.json"
    if [[ -e "$owner" || -L "$owner" ]]; then
        lemper_directory_trusted "$control" && lemper_panel_publication_private_file "$owner" &&
            lemper_panel_publication_private_file "$control/$site.json" || return 3
        if jq -e --argjson request "$request" '.binding == $request.binding' "$owner" >/dev/null; then
            lemper_panel_cache_self_service_policy "$subject" >/dev/null || return 3
            jq -e '.outcome != "pending" and .outcome != "checking"' "$control/$site.json" >/dev/null || return 3
        fi
    fi
    lemper_directory_trusted "$bindings" && lemper_directory_trusted "$input" &&
        lemper_directory_trusted "${snapshot%/*}" && lemper_directory_trusted "${fence%/*}" &&
        lemper_panel_publication_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] || return 3
    lemper_panel_publication_private_file "$policy" &&
        [[ "$(stat -c '%g:%s' -- "$policy")" =~ ^0:[0-9]{1,4}$ ]] || return 3
    for file in "$input/enrollments.json" "$input/current-bindings.json"; do
        lemper_panel_publication_private_file "$file" && [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    lemper_panel_publication_root_file "$snapshot" && [[ "$(stat -c %s -- "$snapshot")" -le 2097152 ]] || return 3
    revision=$(sha256sum < "$policy") || return 1
    revision="${revision%% *}"
    proof=$(jq -er .panel.revision <<< "$request") || return 3
    selected=$(jq -nec --argjson request "$request" --arg revision "$revision" --rawfile installation "$fence" \
        --slurpfile policies "$policy" --slurpfile enrolled "$input/enrollments.json" \
        --slurpfile bound "$input/current-bindings.json" --slurpfile published "$snapshot" '
        def one: select(length == 1) | .[0];
        def can($a): index($a) != null;
        $request as {$site,$domain,$binding,$panel,$backend}
        | $policies | one
        | select(keys == ["actions","binding","generation","installation","root_identity","subject","version"]
            and .version == 1 and (.installation | test("\\A[0-9a-f]{64}\\z")) and (.installation + "\n") == $installation
            and .subject == $panel.subject and .generation == ($panel.generation | tonumber)
            and .binding == $binding and (.root_identity | test("\\A[0-9]+:[1-9][0-9]*\\z"))
            and (.actions | type == "array" and can("read") and (. - ["read","purge_url","purge_site"] | length == 0)
                 and length == (unique | length))) as $grant
        | ($enrolled | one | select(.version == 1)) as $en
        | ($bound | one | select(.version == 1)) as $bo
        | [$en.subjects[] | select(.id == $grant.subject and .role == "hosting") | {subject:.id, login, uid}]
        | one | select(.uid > 0) as $who
        | select(any($bo.identities[]; . == $who))
        | [$en.resources[] | select(.id == $site and .kind == "site" and .key == $domain and .owner == $grant.subject
              and .generation == $grant.generation and (.actions | can("site.read"))) | {id,kind,key,owner,root}]
        | one as $resource | select(any($bo.resources[]; {id,kind,key,owner,root} == $resource))
        | ($published | one | select(.version == 1 and .subject == $grant.subject and .role == "hosting")).grants
        | [.[] | select(.id == $site and .kind == "site" and .name == $domain and .generation == $grant.generation
            and (.actions | can("site.read")))] | one
        | $who + {root:$resource.root, root_identity:$grant.root_identity, allowed:($grant.actions | can($panel.operation)),
            status:{$backend, $revision, purge_url:($grant.actions | can("purge_url")), purge_site:($grant.actions | can("purge_site"))}}
    ') || return 3
    jq -e '.allowed == true' <<< "$selected" >/dev/null || return 3
    login=$(jq -er .login <<< "$selected") && uid=$(jq -er .uid <<< "$selected") &&
        root=$(jq -er .root <<< "$selected") || return 3
    lemper_panel_publication_account "$login" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$login" "$uid" "$root" '' >/dev/null &&
        [[ "$(stat -c '%d:%i' -- "$root")" == "$(jq -er .root_identity <<< "$selected")" ]] || return 3
    account=$(lemper_panel_access_command active-revision tenant "$subject" '') &&
        [[ "$account" =~ ^[1-9][0-9]{0,18}$ ]] || return 3
    revision=$(printf '%s\n' "$revision" "$account" | sha256sum) || return 1
    revision="${revision%% *}"
    [[ -z "$proof" || "$proof" == "$revision" ]] || return 3
    jq -ce --arg revision "$revision" '.status + {$revision}' <<< "$selected"
}

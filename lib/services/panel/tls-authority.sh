#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel TLS Renewal Authority                                      |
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

# Compare the unpublished authority with both root sources on every operation.
# Publication and evaluation use the same core lock.
function lemper_panel_tls_targets() {
    local actor="$1" inventory=/run/lemper-panel-inventory/current/tls
    local enrollment=/etc/lemper/panel/enrollments.json bindings=/etc/lemper/panel/current-bindings.json
    local role="${2:-operator}" companion="$inventory/$actor.json" file snapshot=/dev/null
    if [[ "$role" == hosting ]]; then
        companion="$inventory/tenant.$actor.json"
        snapshot="${inventory%/*}/tenant/$actor.json"
        [[ -e "$snapshot" ]] || { printf '[]\n'; return; }
        lemper_directory_trusted "${snapshot%/*}" && lemper_panel_publication_root_file "$snapshot" &&
            [[ "$(stat -c %s -- "$snapshot")" -le 2097152 ]] || return 1
    fi
    [[ -e "$companion" || -L "$companion" ]] || { printf '[]\n'; return; }
    lemper_directory_trusted "$inventory" &&
        [[ "$(stat -c '%u:%g:%a' -- "$inventory")" == 0:0:700 ]] || return 1
    for file in "$companion" "$enrollment" "$bindings"; do
        [[ -e "$file" || -L "$file" ]] || { printf '[]\n'; return; }
        lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
            [[ "$(stat -c '%g' -- "$file")" == 0 && "$(stat -c '%s' -- "$file")" -le 1048576 ]] || return 1
    done
    lemper_panel_publication_bindings "$bindings" |
        lemper_panel_tls_authority "$actor" "$companion" "$enrollment" "$role" "$snapshot"
}

function lemper_panel_tls_authority() {
    jq -cen --arg actor "$1" --arg role "${4:-operator}" --slurpfile snapshot "${5:-/dev/null}" \
        --slurpfile private "$2" --slurpfile source "$3" --slurpfile bound_input /dev/stdin '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def login: type == "string" and test("\\A[a-z_][a-z0-9_-]{0,31}\\z");
        def positive($max): type == "number" and floor == . and . >= 1 and . <= $max;
        def distinct(f): length == (unique_by(f) | length);
        def document: if length == 1 and (.[0] | type == "object") then .[0] else error("invalid input") end;
        ($private | document) as $p | ($source | document) as $s | ($bound_input | document) as $bindings
        | ($s.tls_renewals // []) as $grants
        | if $p.version == 1 and $p.actor == $actor and ($p | keys == ["actor","targets","version"])
           and ($p.targets | type == "array" and distinct(.site)
                and all(.[]; keys == ["domain","generation","login","owner","root","site","uid"]
                         and (.site | id) and (.owner | id) and (.login | login)
                         and (.uid | positive(4294967294)) and (.generation | positive(2147483647))
                         and (.domain | type == "string" and length <= 253 and test("\\A[a-z0-9.-]+\\z"))
                         and (.root | type == "string" and length <= 4096
                              and (explode | all(.[]; . >= 32 and . != 127)))))
           and $s.version == 1
           and ($s.subjects | type == "array" and distinct(.id) and distinct(.login) and distinct(.uid))
           and ($s.resources | type == "array" and distinct(.id) and distinct([.kind,.key]))
           and ($grants | type == "array" and distinct([.actor,.site])
                and all(.[]; keys == ["actor","generation","site"] and (.actor | id)
                         and (.site | id) and (.generation | positive(2147483647))))
          then . else error("invalid TLS authority") end
        | INDEX($s.subjects[]; .id) as $subjects
        | INDEX($s.resources[]; .id) as $resources
        | INDEX($bindings.identities[]; .subject) as $identities
        | INDEX($bindings.resources[]; .id) as $bound
        | INDEX($grants[] | select(.actor == $actor); .site) as $approved
        | $subjects[$actor] as $operator
        | if ($role == "operator" or $role == "hosting") and $operator.role == $role
             and ($operator.login | login) and ($operator.uid | positive(4294967294))
             and $identities[$actor] == {subject:$actor, login:$operator.login, uid:$operator.uid}
          then [$p.targets[] as $t | $subjects[$t.owner] as $owner | $resources[$t.site] as $site
                | select($approved[$t.site].generation == $t.generation and $owner.role == "hosting"
                     and $owner.login == $t.login and $owner.uid == $t.uid
                     and $identities[$t.owner] == {subject:$t.owner, login:$t.login, uid:$t.uid}
                     and $site.kind == "site" and $site.key == $t.domain and $site.owner == $t.owner
                     and $site.root == $t.root and $site.generation == $t.generation
                     and $bound[$t.site] == {id:$t.site, kind:"site", key:$t.domain, owner:$t.owner, root:$t.root})
                | select($role == "operator" or ($owner.id == $actor and ($site.actions | index("site.read") != null)
                    and ($snapshot | length == 1) and ($snapshot[0] | .version == 1 and .role == "hosting" and .subject == $actor
                        and any(.grants[]; .kind == "site" and .id == $t.site and .generation == $t.generation
                            and .name == $t.domain and (.actions | index("site.read") != null)))))
                | $t + {actor_login:$operator.login, actor_uid:$operator.uid}]
          else [] end'
}

function lemper_panel_tls_site() {
    local domain="$1" login="$2" uid="$3" root="$4" conf enabled link
    local -A record=()
    core_is_valid_fqdn "$domain" && [[ "$domain" == "${domain,,}" ]] || return 3
    conf=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$root" '') || return 3
    lemper_panel_publication_record "/etc/lemper/sites/$domain.conf" record &&
        [[ "${record[OWNER_MARKER]:-}" == lemper-site-v1 && "${record[DOMAIN]:-}" == "$domain" &&
           "${record[OWNER]:-}" == "$login" && "${record[WEBROOT]:-}" == "$root" ]] || return 3
    enabled="/etc/nginx/sites-enabled/$domain.conf"
    lemper_directory_trusted "${enabled%/*}" &&
        [[ -L "$enabled" && "$(stat -c '%u' -- "$enabled")" == 0 ]] || return 3
    IFS= read -r -d '' link < <(readlink -z -- "$enabled") || return 3
    case "$link" in
        "../sites-available/$domain.conf"|"/etc/nginx/sites-available/$domain.conf") ;;
        *) return 3 ;;
    esac
    [[ "$(realpath -e -- "$enabled")" == "$conf" ]] || return 3
    printf '%s\n' "$conf"
}

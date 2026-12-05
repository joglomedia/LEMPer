#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Account Authority                                          |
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


# Request and installation context is scoped by the locked account adapter.
# shellcheck disable=SC2154

function lemper_panel_accounts_private() {
    lemper_directory_trusted "${1%/*}" && lemper_panel_publication_private_file "$1" &&
        [[ "$(stat -c %g -- "$1")" == 0 && "$(stat -c %s -- "$1")" -le "${2:-1048576}" ]]
}

function lemper_panel_accounts_inputs() {
    lemper_panel_accounts_private "$enrollment" && lemper_panel_accounts_private "$bindings" &&
        lemper_panel_publication_bindings "$bindings" >/dev/null &&
        lemper_panel_review_legacy "$enrollment" \
            <(printf '%s\n' '{"version":1,"identities":[],"resources":[],"aliases":[]}') \
            <(printf '[]\n') >/dev/null
}

function lemper_panel_accounts_authorize() {
    local fence="$tree/var/lib/lemper-panel-installation" allow="$inputs/account-managers.json"
    local private="$store/current/account-operators/$actor.json" snapshot="$store/current/admin/$actor.json"
    local admin_gid
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        cmp -s -- "$fence" <(printf '%s\n' "$installation") &&
        lemper_panel_publication_installed "$tree" || return 3
    lemper_panel_accounts_private "$allow" 65536 &&
        jq -es --arg actor "$actor" '
            length == 1 and (.[0] | type == "object" and keys == ["operators","version"] and .version == 1
                and (.operators | type == "array" and length == (unique | length)
                     and all(.[]; type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
                     and index($actor) != null))
        ' "$allow" >/dev/null || return 3
    lemper_panel_accounts_inputs || return 3
    admin_gid=$(lemper_panel_publication_gid admin) &&
        [[ "$(stat -c '%u:%g:%a' -- "$store" "$store/current" "$store/current/admin" "${private%/*}")" == \
            $'0:0:711\n0:0:711\n'"0:$admin_gid:710"$'\n0:0:700' ]] &&
        lemper_panel_publication_root_file "$snapshot" &&
        [[ "$(stat -c '%g:%a' -- "$snapshot")" == "$admin_gid:640" ]] &&
        [[ "$(stat -c %s -- "$snapshot")" -le 2097152 ]] &&
        jq -es --arg actor "$actor" '
            length == 1 and (.[0] | .version == 1 and .subject == $actor and .role == "operator")
        ' "$snapshot" >/dev/null && lemper_panel_accounts_private "$private" 1024 || return 3
    operator=$(jq -ers --arg actor "$actor" --slurpfile binding "$bindings" --slurpfile live "$private" '
        .[0].subjects[] | select(.id == $actor and .role == "operator") | {subject:.id, login, uid}
        | select($live == [.]) | . as $operator
        | select([$binding[0].identities[] | select(.subject == $actor) | {subject, login, uid}] == [$operator])
        | [.login, .uid] | join(":")
    ' "$enrollment") && lemper_panel_publication_account "${operator%:*}" "${operator#*:}" >/dev/null || return 3
}

function lemper_panel_accounts_site_identity() {
    local public="$1" login="$2" uid="$3" domain="$4" conf
    [[ "$public" == /home/"$login"/* && "$public" != *[[:cntrl:]]* && ${#public} -le 4096 ]] || return 4
    conf=$(lemper_panel_publication_site "$domain" "$login" "$uid" "$public" "$tree") || return 4
    [[ -n "$conf" ]] && stat -c '%d:%i' -- "$public"
}

# Verify the host incarnation separately from the panel registrations.
function lemper_panel_accounts_verify_host() {
    local actual uid login public domain birth site inode
    IFS=$'\t' read -r uid login public domain birth site inode < <(
        jq -r '[.uid, .login, .public, .domain, .birth, .site, .inode] | @tsv' <<< "$account"
    ) || return 1
    [[ "$uid" =~ ^[1-9][0-9]{0,9}$ && "$birth" =~ ^[a-f0-9]{32}$ && "$site" == "site-$birth" &&
        "$inode" =~ ^[0-9]+:[0-9]+$ ]] && is_valid_username "$login" && core_is_valid_fqdn "$domain" || return 1
    lemper_panel_account_verify_user "$login" "$uid" "$birth" || return "$?"
    actual=$(lemper_panel_accounts_site_identity "$public" "$login" "$uid" "$domain") || return "$?"
    [[ "$actual" == "$inode" ]] || return 4
}

function lemper_panel_accounts_verify_target() {
    local uid login public domain site verified
    lemper_panel_accounts_verify_host || return "$?"
    verified=$(lemper_panel_accounts_rows) || return "$?"
    # Offboarding can finish a partially withdrawn publication. Enrollment
    # similarly permits either new source row to be absent before publication.
    if [[ "$operation" == offboard || "$phase" == enroll ]]; then return 0; fi
    if [[ "$operation" == suspend || "$operation" == reinstate || "$operation" == review ]]; then
        IFS=$'\t' read -r uid login domain public site < <(jq -r '[.uid,.login,.domain,.public,.site] | @tsv' <<< "$account") ||
            return 1
        lemper_panel_lifecycle_binding "$uid" "$login" "$domain" "$public" "$site"
        return "$?"
    fi
    [[ "$verified" == true ]] || return 4
}

# Require exact rows where present. A retry may encounter either of the two
# files already written. Independently managed sibling rows are reread on retry.
function lemper_panel_accounts_rows() {
    jq -nce --arg subject "$subject" --arg operation "$operation" --argjson account "$account" \
        --slurpfile enroll "$enrollment" --slurpfile bound "$bindings" '
        $account as {$uid,$login,$domain,$public,$site}
        | {id:$site,kind:"site",key:$domain,owner:$subject,root:$public} as $resource
        | [$enroll[0].subjects[] | select(.id == $subject or .login == $login or .uid == $uid)
                                  | {id,role,login,uid}] as $subjects
        | [$bound[0].identities[] | select(.subject == $subject or .login == $login or .uid == $uid)
                                  | {subject,login,uid}] as $identities
        | [$enroll[0].resources[] | select(.id == $site or (.kind == "site" and (.key | ascii_downcase) == $domain))]
            as $grants
        | [$bound[0].resources[] | select(.id == $site or (.kind == "site" and (.key | ascii_downcase) == $domain))]
            as $sites
        | if ($subjects == [] or $subjects == [{id:$subject,role:"hosting",$login,$uid}])
             and ($identities == [] or $identities == [{$subject,$login,$uid}])
             and ($grants == [] or ([$grants[] | {id,kind,key,owner,root}] == [$resource]
                  and ($operation != "onboard" or ($grants[0] | .generation == 1 and (.actions | index("site.read")) != null))))
             and ($sites == [] or [$sites[] | {id,kind,key,owner,root}] == [$resource])
          then ($subjects != [] and $identities != [] and $grants != [] and $sites != [])
          else error("Conflicting account rows") end
    ' 2>/dev/null
    local status=$?
    ((status <= 1)) || return 4
    return 0
}

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Site Status                                                |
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

# Build the database index once per publication, including claims from sites with
# no panel enrollment. Only DATABASE in a marked site can supply the assignment.
# Both ownership and core vhost records can contradict it (as in purge preflight).
function lemper_panel_site_databases() {
    local tree="$1" directory file domain
    local files=()
    for directory in "$tree/etc/lemper/sites" "$tree/etc/lemper/vhost.d"; do
        lemper_directory_trusted "$directory" || return 1
        for file in "$directory"/*.conf; do
            [[ -e "$file" || -L "$file" ]] || continue
            domain="${file##*/}"
            core_is_valid_fqdn "${domain%.conf}" && lemper_panel_publication_private_file "$file" || return 1
            files+=("$file")
        done
    done
    (( ${#files[@]} )) || return 0
    # Match core dotenv spelling, including quoted legacy APP_DB_NAME. Only
    # inspect the two database keys; the other vhost values can be credentials.
    LC_ALL=C awk -v state="$tree/etc/lemper/sites/" -v sq="'" '
        # Bash read skips NULs. Binary data cannot rule out a conflicting claim.
        index($0, "\000") { binary = 1; exit }
        { sub(/\r$/, ""); sub(/^[[:space:]]*/, "") }
        /^(DATABASE|APP_DB_NAME)[[:space:]]*=/ {
            at = index($0, "="); key = substr($0, 1, at - 1); sub(/[[:space:]]*$/, "", key)
            name = substr($0, at + 1); q = substr(name, 1, 1)
            if (length(name) >= 2 && (q == "\"" || q == sq) && substr(name, length(name)) == q)
                name = substr(name, 2, length(name) - 2)
            domain = FILENAME; sub(/^.*\//, "", domain); sub(/\.conf$/, "", domain)
            if (++seen[FILENAME,key] > 1) bad[domain] = 1
            if (name == "") next
            if (length(name) > 64 || name !~ /^app_[a-z0-9]+$/) { bad[domain] = 1; next }
            if (name in owner && owner[name] != domain) shared[name] = 1
            if (domain in claimed && claimed[domain] != name) bad[domain] = 1
            owner[name] = domain; claimed[domain] = name
            if (index(FILENAME, state) == 1 && key == "DATABASE") assigned[domain] = name
        }
        END { if (binary) exit 1; for (domain in assigned)
            if (!bad[domain] && !shared[assigned[domain]]) print domain "\t" assigned[domain] }
    ' "${files[@]}"
}

function lemper_panel_site_installation() {
    local fence="$1/var/lib/lemper-panel-installation" token
    lemper_panel_root_file "$fence" && [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        IFS= read -r token < "$fence" && [[ "$token" =~ ^[a-f0-9]{64}$ ]] || return 1
    printf '%s\n' "$token"
}

# Accept only the grants produced by the shared inventory projector. The
# observation supplies identity and root, which the public snapshot omits.
function lemper_panel_site_backup_claims() {
    jq -c --slurpfile live "$2" '
        .subject as $subject | ($live[0].identities[] | select(.subject == $subject)) as $actor
        | INDEX($live[0].resources[]; .id) as $sites
        | .grants[] | select(.kind == "site" and (.actions | contains(["site.read","site.backup.read"])))
        | {site:.id, domain:.name, $subject, login:$actor.login, uid:$actor.uid, generation, root:$sites[.id].root}
    ' "$1"
}

# The caller has verified the registered site and live login under the core lock.
function lemper_panel_site_backup_identity() {
    local claim="$1" installation="$2" root uid owner kind dev ino
    IFS=$'\t' read -r root uid < <(jq -er '[.root,.uid] | join("\t")' <<< "$claim") || return 1
    [[ "$installation" =~ ^[0-9a-f]{64}$ && "$(realpath -e -- "$root")" == "$root" ]] &&
        IFS=: read -r owner kind dev ino < <(LC_ALL=C stat -c '%u:%F:%d:%i' -- "$root") &&
        [[ "$owner" == "$uid" && "$kind" == directory && "$dev" =~ ^[0-9]+$ && "$ino" =~ ^[1-9][0-9]*$ ]] || return 1
    jq -ceS --arg dev "$dev" --arg ino "$ino" --arg installation "$installation" '. + {$dev,$ino,$installation}' <<< "$claim"
}

# Derive the operator-owned claim for one site without reading its live root.
# This remains usable while a promotion has temporarily moved the root away.
function lemper_panel_site_backup_claim() (
    [[ $# == 2 && "$EUID" == 0 && "$2" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    set -o pipefail
    local tree="$1" site="$2" inputs="$1/etc/lemper/panel" installation observations subject snapshot claim
    lemper_panel_publication_installed "$tree" && installation=$(lemper_panel_site_installation "$tree") &&
        lemper_directory_trusted "$inputs" && lemper_panel_publication_private_file "$inputs/enrollments.json" &&
        lemper_panel_publication_private_file "$inputs/current-bindings.json" || return 1
    observations=$(lemper_panel_publication_bindings "$inputs/current-bindings.json" | jq -ce --arg site "$site" '
        (.resources[] | select(.kind == "site" and .id == $site)) as $r
        | .identities[] | select(.subject == $r.owner) as $actor
        | {version:1, identities:[$actor], resources:[($r + {root_uid:$actor.uid})], aliases:[]}
    ') || return 1
    subject=$(jq -er '.identities[0].subject' <<< "$observations") &&
        snapshot=$(lemper_panel_inventory "$inputs/enrollments.json" <(printf '%s\n' "$observations") "$subject") &&
        claim=$(lemper_panel_site_backup_claims <(printf '%s\n' "$snapshot") <(printf '%s\n' "$observations")) &&
        [[ -n "$claim" ]] || return 1
    printf '%s\n' "$claim"
)

# Operator entry point, called under the core lock. Project just the requested
# independently bound site. No published inventory or tenant input is authority.
function lemper_panel_site_backup_binding() (
    [[ $# == 2 && "$EUID" == 0 && "$2" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    local tree="$1" site="$2" installation claim login uid domain root
    claim=$(lemper_panel_site_backup_claim "$tree" "$site") || return $?
    installation=$(lemper_panel_site_installation "$tree") || return 1
    IFS=$'\t' read -r domain login uid root < <(jq -er '[.domain,.login,.uid,.root] | join("\t")' <<< "$claim") &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$login" "$uid" "$root" "$tree" >/dev/null &&
        lemper_panel_site_backup_identity "$claim" "$installation"
)

function lemper_panel_site_backup_document() {
    local claim="$2" installation="$3" store="$1/var/lib/lemper-panel-site-backups" id receipt binding
    id=$(jq -er '.site' <<< "$claim") && [[ "$id" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    receipt="$store/$id.json"
    lemper_directory_trusted "$store" && [[ -d "$store" && "$(stat -c '%u:%g:%a' -- "$store")" == 0:0:700 ]] &&
        lemper_panel_publication_private_file "$receipt" && [[ "$(stat -c %g -- "$receipt")" == 0 &&
        "$(stat -c %s -- "$receipt")" -le 32768 ]] && binding=$(lemper_panel_site_backup_identity "$claim" "$installation") ||
        return 1
    # jq's object parser otherwise keeps only the last occurrence of a key.
    # Reject repeated leaf paths and container nesting outside the receipt,
    # binding and bounded recovery-point list.
    jq --stream -es '
        (map(select(length == 2) | .[0]) | length == (unique | length)) and
        ([.[] | select(length == 1) | .[0][:-1]] | all(. == [] or . == ["binding"]
            or . == ["recovery_points"]
            or (length == 2 and .[0] == "recovery_points" and (.[1] | type == "number"))))
    ' "$receipt" >/dev/null || return 1
    jq -ces --argjson binding "$binding" '
        def timestamp: type == "number" and . > 0 and floor == . and . <= now;
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def point: type == "object" and keys == ["backed_up_at","snapshot","verified_at"]
            and (.snapshot | snapshot) and (.backed_up_at | timestamp)
            and (.verified_at | timestamp) and .backed_up_at <= .verified_at;
        select(length == 1) | .[0] | select(type == "object"
            and .binding == $binding
            and (.backed_up_at | timestamp) and (.verified_at | timestamp) and .backed_up_at <= .verified_at)
        | if .version == 1 and keys == ["backed_up_at","binding","verified_at","version"] then
              {id:$binding.site, version:1, backed_up_at, verified_at}
          elif .version == 2 and keys == ["backed_up_at","binding","snapshot","verified_at","version"]
               and (.snapshot | snapshot) then
              {id:$binding.site, version:2, snapshot, backed_up_at, verified_at,
               recovery_points:[{snapshot, backed_up_at, verified_at}]}
          elif .version == 3 and keys == ["backed_up_at","binding","recovery_points","snapshot","verified_at","version"]
               and (.snapshot | snapshot)
               and (.recovery_points | type == "array" and length > 0 and length <= 8
                    and all(.[]; point)
                    and (length == (map(.snapshot) | unique | length))
                    and ([range(1;length) as $i | .[$i].backed_up_at <= .[$i - 1].backed_up_at] | all))
               and .recovery_points[0].snapshot == .snapshot
               and .recovery_points[0].backed_up_at == .backed_up_at
               and .recovery_points[0].verified_at == .verified_at then
              {id:$binding.site, version:3, snapshot, backed_up_at, verified_at, recovery_points}
          else empty
          end
    ' "$receipt"
}

function lemper_panel_site_backup_receipt() {
    local document
    document=$(lemper_panel_site_backup_document "$@") || return 1
    jq -c 'if .version == 2 or .version == 3 then
               {id, backed_up_at, verified_at, restorable:true, recovery_points}
           else {id, backed_up_at, verified_at} end' <<< "$document"
}

function lemper_panel_site_backup_restore_point() {
    local document
    [[ $# == 4 && "$4" =~ ^[0-9a-f]{64}$ ]] || return 1
    document=$(lemper_panel_site_backup_document "$1" "$2" "$3") || return 1
    jq -ce --arg snapshot "$4" '
        .recovery_points[] | select(.snapshot == $snapshot) | {snapshot, backed_up_at, verified_at}
    ' <<< "$document"
}

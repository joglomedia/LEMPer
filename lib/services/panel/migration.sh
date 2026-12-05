#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Migration                                                  |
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

# Copy only configuration, never tenant content. All later parsing operates on
# this private snapshot. Compare the originals again before recording a result.
function lemper_panel_migration_source() {
    local config="$1" snapshot="$2" operation="$3" name index
    index="${config%/*}/index.php"
    lemper_directory_trusted "$config" && [[ -d "$config" ]] || return 1
    lemper_legacy_entrypoint_verified "$index" || {
        printf '%s\n' 'Verify the legacy entrypoint and reconcile any customized login sources before migration.' >&2
        return 1
    }
    if [[ "$operation" == copy ]]; then
        sha256sum < "$index" > "$snapshot/entrypoint.sha256" || return 1
    else
        lemper_panel_publication_private_file "$snapshot/entrypoint.sha256" &&
            cmp -s -- "$snapshot/entrypoint.sha256" <(sha256sum < "$index") || return 1
    fi
    for name in auth directories readonly exclude; do
        lemper_panel_publication_root_file "$config/$name.php" &&
            [[ "$(stat -c %s -- "$config/$name.php")" -le 262144 ]] || return 1
        if [[ "$operation" == copy ]]; then
            lemper_exec head -c 262145 -- "$config/$name.php" > "$snapshot/$name.php" &&
                [[ "$(stat -c %s -- "$snapshot/$name.php")" -le 262144 ]] || return 1
        else
            lemper_panel_publication_private_file "$snapshot/$name.php" &&
                cmp -s -- "$config/$name.php" "$snapshot/$name.php" || return 1
        fi
    done
}

# Return only a one-way per-login change detector from the auth map. Neither
# the projection nor the tenant invitation receives a legacy credential.
function lemper_panel_migration_parse() (
    set +x
    set -o pipefail
    local stage="$1" parser login value digest
    parser="$(dirname -- "${BASH_SOURCE[0]}")/migration-map.awk"
    iconv -f UTF-8 -t UTF-8 "$stage/config/directories.php" >/dev/null 2>&1 || return 1
    LC_ALL=C awk -f "$parser" "$stage/config/auth.php" |
        while IFS=$'\t' read -r login value; do
            digest=$(printf '%s' "$value" | sha256sum) || return 1
            printf '%s\t%s\n' "$login" "${digest%% *}" || return 1
        done > "$stage/auth" &&
        LC_ALL=C awk -f "$parser" "$stage/config/directories.php" > "$stage/dirs" &&
        LC_ALL=C awk -v mode=list -f "$parser" "$stage/config/readonly.php" > "$stage/readonly" &&
        LC_ALL=C awk -v mode=list -f "$parser" "$stage/config/exclude.php" > "$stage/exclude"
)

function lemper_panel_migration_observe() {
    local tree="$1" stage="$2" inputs="$1/etc/lemper/panel" file
    lemper_directory_trusted "$inputs" || return 1
    for file in enrollments current-bindings; do
        if [[ -e "$inputs/$file.json" || -L "$inputs/$file.json" ]]; then
            lemper_panel_publication_private_file "$inputs/$file.json" &&
                lemper_exec cp -- "$inputs/$file.json" "$stage/$file" || return 1
        else
            printf '%s\n' '{"version":1,"subjects":[],"identities":[],"resources":[]}' > "$stage/$file" || return 1
        fi
    done
    if [[ ! -e "$inputs/enrollments.json" ]]; then
        printf '%s\n' '{"version":1,"identities":[],"resources":[],"aliases":[]}' > "$stage/live" &&
            : > "$stage/file-authority"
        return
    fi
    lemper_panel_publication_bindings "$stage/current-bindings" > "$stage/bindings" &&
        lemper_panel_publication_observe "$tree" "$stage" &&
        lemper_panel_publication_file_authority "$tree" "$stage" "$stage/enrollments" &&
        jq --slurpfile files "$stage/file-authority" '
            INDEX($files[]; .id) as $index
            | .resources |= map(if $index[.id].workspace != null then .workspace = $index[.id].workspace else . end)
        ' "$stage/observations" > "$stage/live"
}

# A file-worker manifest and the tenant's visible grant must both agree with
# an independently observed and reprojected grant, for this exact incarnation.
function lemper_panel_migration_claim() {
    local tree="$1" stage="$2" subject="$3" resource="$4" uid gid login tenant_gid
    local current="$tree/run/lemper-panel-inventory/current" tenant worker
    IFS=$'\t' read -r login uid gid < <(jq -r --arg s "$subject" '
        .identities[] | select(.subject==$s and .gid!="") | [.login,.uid,.gid] | @tsv' "$stage/live") || return 1
    tenant="$current/tenant/$subject.json"
    worker="$current/workers/$uid.json"
    tenant_gid=$(lemper_panel_publication_gid tenant) &&
        lemper_directory_trusted "${tenant%/*}" && lemper_directory_trusted "${worker%/*}" &&
        lemper_panel_publication_root_file "$tenant" && lemper_panel_publication_root_file "$worker" &&
        [[ "$(stat -c '%g:%a' -- "$tenant")" == "$tenant_gid:640" && "$(stat -c '%g:%a' -- "$worker")" == "$gid:640" &&
            "$(stat -c %s -- "$tenant")" -le 2097152 && "$(stat -c %s -- "$worker")" -le 2097152 ]] || return 1
    lemper_panel_inventory "$stage/enrollments" "$stage/live" "$subject" > "$stage/expected" || return 1
    jq -nec --arg id "$resource" --arg subject "$subject" --arg login "$login" --argjson uid "$uid" --arg gid "$gid" \
        --slurpfile files "$stage/file-authority" --slurpfile expected "$stage/expected" \
        --slurpfile tenant "$tenant" --slurpfile worker "$worker" '
        def one: select(length==1) | .[0];
        def files: map(select(startswith("files."))) | sort;
        ($expected | one | .grants | map(select(.id==$id)) | one) as $grant
        | ($files | map(select(.id==$id)) | one) as $root
        | ($tenant | one | select(.version==1 and .subject==$subject and .role=="hosting")
           | .grants | map(select(.id==$id)) | one) as $public
        | ($worker | one | select(.version==1 and .subject==$subject and .uid==$uid)
           | .sites | map(select(.id==$id)) | one) as $manifest
        | ({id:$id,generation:$grant.generation,dev:$root.dev,ino:$root.ino,
            actions:($grant.actions | map(select(. == "site.read" or startswith("files."))) | sort)}
           + (if $grant.kind=="directory" then {kind:"directory"} else {} end)
           + (if ($grant.actions|index("files.write"))!=null then {workspace:$root.workspace} else {} end)) as $expected_worker
        | select(($grant.kind=="site" or $grant.kind=="directory") and
                 ($grant | {id,kind,name,generation})==($public | {id,kind,name,generation}) and
                 $grant.generation>0 and ($grant.actions | index("files.list")!=null) and
                 ($grant.actions|files)==($public.actions|files) and ($manifest|.actions|=sort)==$expected_worker)
        | {subject:$subject,login:$login,uid:$uid,gid:$gid,resource:$id,kind:$grant.kind,name:$grant.name,
           generation:$grant.generation,actions:($grant.actions|files),dev:$root.dev,ino:$root.ino,
           workspace:($manifest.workspace // null)}
    '
}

# Keep a tombstone for every previously reviewed login, even after both PHP
# rows disappear. A root operator must explicitly dispose each removed login.
function lemper_panel_migration_rows() {
    local tree="$1" stage="$2" state="$3" login subject resource claim literal path resolved
    local app="$1/usr/share/nginx/html/lcp/filemanager"
    : > "$stage/paths" || return 1
    while IFS=$'\t' read -r login literal; do
        case "$literal" in
            /*) path="$literal" ;;
            storage/?*)
                path="$app/$literal"
                [[ -d "$path" ]] && IFS= read -r -d '' resolved < <(realpath -ez -- "$path") &&
                    [[ "$resolved" == "$path" ]] || continue ;;
            *) continue ;;
        esac
        printf '%s\t%s\n' "$login" "$path" >> "$stage/paths" || return 1
    done < "$stage/dirs"
    jq -n --rawfile auth "$stage/auth" --rawfile dirs "$stage/dirs" \
        --rawfile paths "$stage/paths" \
        --rawfile readonly "$stage/readonly" --rawfile exclusions "$stage/exclude" \
        --slurpfile en "$stage/enrollments" --slurpfile old "$state" '
        def pairs: split("\n") | map(select(.!="") | split("\t") | {key:.[0], value:.[1]}) | from_entries;
        ($auth|pairs) as $a | ($dirs|pairs) as $d | ($paths|pairs) as $p
        | [($a|keys[]),($d|keys[]),$old[0].rows[].login] | unique
        | map(. as $key | {login:$key,auth:$a[$key],root:$d[$key],resolved:$p[$key],
            readonly:($readonly|split("\n")|index($key)!=null), excluded:($exclusions!=""),
            subject:([$en[0].subjects[] | select(.role=="hosting" and .legacy_login==$key) | .id]
                | if length==1 then first else null end)})
    ' > "$stage/rows-base" &&
        jq 'map(.root=(.resolved // ""))' "$stage/rows-base" > "$stage/map" &&
        lemper_panel_review_legacy "$stage/enrollments" "$stage/live" "$stage/map" > "$stage/matches" &&
        jq -r --slurpfile matches "$stage/matches" '
            INDEX($matches[0][]; .login) as $m | .[] | select(.auth!=null and $m[.login].status=="matched")
            | [.login,.subject,$m[.login].resource] | @tsv
        ' "$stage/rows-base" > "$stage/candidates" || return 1
    : > "$stage/claims" || return 1
    while IFS=$'\t' read -r login subject resource; do
        claim=$(lemper_panel_migration_claim "$tree" "$stage" "$subject" "$resource") || continue
        jq -nc --arg key "$login" --argjson value "$claim" '{key:$key,value:$value}' >> "$stage/claims" || return 1
    done < "$stage/candidates"
    jq --slurpfile claims "$stage/claims" '
        ($claims | from_entries) as $c | map($c[.login] as $claim
          | (if .excluded then "Panel file access cannot enforce the legacy exclude.php list."
             elif .readonly and ($claim.actions // [] | index("files.write")!=null)
             then "Remove the file write grant and republish for this legacy read-only login."
             elif (.root // "" | startswith("storage/")) and $claim.kind!="directory"
             then "Relative storage requires an independently verified directory grant."
             elif .auth!=null and .resolved==null then "No supported dedicated directory mapping."
             elif .auth!=null and $claim==null then "Verify the unique owner, live root and both published file grants."
             else null end) as $reason
          | del(.subject) + {claim:(if $reason then null else $claim end),reason:$reason})
    ' "$stage/rows-base" > "$stage/rows"
}

function lemper_panel_migration_revision() {
    local revision
    revision=$(lemper_panel_access_command active-revision tenant "$1" '') &&
        [[ "$revision" =~ ^[1-9][0-9]{0,18}$ ]] || return 1
    printf '%s\n' "$revision"
}

function lemper_panel_migration_status() {
    local state="$1" stage="$2" subject revision
    : > "$stage/active" || return 1
    jq -r '. as $s | .rows[] | select(.claim!=null and $s.receipts[.login]!=null) | .claim.subject' \
        "$state" > "$stage/actors" || return 1
    while IFS= read -r subject; do
        revision=$(lemper_panel_migration_revision "$subject") || continue
        printf '%s\t%s\n' "$subject" "$revision" >> "$stage/active" || return 1
    done < "$stage/actors"
    jq --rawfile revisions "$stage/active" '
        ($revisions | split("\n") | map(select(.!="") | split("\t") | {key:.[0],value:.[1]}) | from_entries) as $active
        | . as $s | [.rows[] | . as $r | .claim as $c
            | ($s.invites[$c.subject // ""] // {}) as $invite
            | {login,root,resolved,subject:$c.subject,resource:$c.resource,reason,
               status:(if .auth==null and $s.decommissioned[.login]=={root:.root} then "decommissioned"
                       elif .auth==null then "removed"
                       elif $c==null then "unresolved"
                       elif $invite.issued!=true or $invite.actor!=([$r.login,$c.login,$c.uid]) then "matched"
                       elif $s.receipts[.login]!=null and $s.receipts[.login]==$active[$c.subject] then "confirmed"
                       else "invited" end)}]
    ' "$state"
}

# The protected backup is content-addressed so a failed review or a later
# review of changed configuration cannot overwrite a previous backup.
function lemper_panel_migration_backup() {
    local source="$1" destination="$2" action="$3" name
    if [[ ! -e "$destination" && ! -L "$destination" ]]; then
        [[ "$action" == review ]] && lemper_exec mv -T -- "$source" "$destination" || return 1
    else
        lemper_directory_trusted "$destination" && [[ "$(stat -c '%u:%g:%a' -- "$destination")" == 0:0:700 ]] || return 1
        for name in auth.php directories.php readonly.php exclude.php entrypoint.sha256; do
            lemper_panel_publication_private_file "$destination/$name" &&
                cmp -s -- "$source/$name" "$destination/$name" || return 1
        done
    fi
}

function lemper_panel_migration_review() {
    local state="$1" ledger="$2" stage="$3" source="$4" remove="$5"
    jq -e --slurpfile rows "$stage/rows" --arg source "$source" --arg remove "$remove" '
        . as $old | .source=$source | .rows=$rows[0] | INDEX(.rows[]; .login) as $new
        | INDEX($old.rows[]; .login) as $prior
        | .receipts |= with_entries(select($new[.key].claim!=null and $new[.key]==$prior[.key]))
        | .decommissioned |= with_entries(select($new[.key].auth==null and .value=={root:$new[.key].root}))
        | if $remove!="" then
              if $new[$remove]==null or $new[$remove].auth!=null then error("legacy login is active or unknown")
              else .decommissioned[$remove]={root:$new[$remove].root} end
          else . end
    ' "$state" > "$stage/next" &&
        lemper_exec mv -Tf -- "$stage/next" "$ledger" &&
        lemper_panel_migration_status "$ledger" "$stage" || return 1
    printf '%s\n' 'Match each active login to its enrolled owner and published file resource.' \
        'After redemption, ask that owner to sign in, select the resource, browse Files and verify its contents.' \
        'After the owner verifies the contents, run lemperctl panel migration confirm SUBJECT RESOURCE.' >&2
}

# The durable intent is written after proving the account unused and before
# issuing. The store conditionally replaces a pending token on retry so a
# concurrent redemption or disablement cannot be undone.
function lemper_panel_migration_invite() {
    local state="$1" stage="$2" subject="$3" output="$4" operation=issue unused=0 invite
    invite=$(jq -ce --arg subject "$subject" '.invites[$subject] // {}' "$state") || return 1
    if ! jq -e --slurpfile row "$stage/selected" '
        .=={} or (.actor==([$row[0].login,$row[0].claim.login,$row[0].claim.uid]) and .issued==false)
    ' <<< "$invite" >/dev/null; then
        printf '%s\n' 'Invitation already recorded or reserved for another identity. Use panel recover for a lost token.' >&2
        return 1
    fi
    lemper_panel_access_command check-unused tenant "$subject" '' >/dev/null || unused=$?
    if [[ "$unused" == 4 ]] && jq -e '.issued==false' <<< "$invite" >/dev/null; then
        operation=reissue-pending
    elif [[ "$unused" != 0 ]]; then
        printf '%s\n' 'This subject could not be verified as unused for a new migration invitation.' >&2
        return 1
    fi
    jq --arg s "$subject" --slurpfile row "$stage/selected" '
        .invites[$s]={actor:[$row[0].login,$row[0].claim.login,$row[0].claim.uid],issued:false}
    ' "$state" > "$stage/next" &&
        lemper_exec mv -Tf -- "$stage/next" "$state" || return 1
    if ! lemper_panel_access_command "$operation" tenant "$subject" "$output"; then
        if [[ "$operation" == reissue-pending ]]; then
            printf '%s\n' 'Retry requires a pending account and a new private output file.' \
                'For an interrupted handoff already redeemed or disabled, verify the owner before explicitly running panel recover.' >&2
        fi
        return 1
    fi
    jq --arg s "$subject" '.invites[$s].issued=true' "$state" > "$stage/next" &&
        lemper_exec mv -Tf -- "$stage/next" "$state" || return 1
    printf '%s\n' 'Give the private invitation to this owner. Have them redeem it, sign in and inspect the reviewed Files resource.'
}

function lemper_panel_migration_confirm() {
    local state="$1" stage="$2" subject="$3" resource="$4" revision
    if ! jq -e --arg s "$subject" --arg r "$resource" --slurpfile row "$stage/selected" '
        $row[0] as $r0 | $r0.claim.resource==$r and
            .invites[$s]=={actor:[$r0.login,$r0.claim.login,$r0.claim.uid],issued:true}
    ' "$state" >/dev/null || ! revision=$(lemper_panel_migration_revision "$subject"); then
        printf '%s\n' 'Confirm requires the named resource, its migration invitation and a redeemed active tenant account.' >&2
        return 1
    fi
    jq --slurpfile row "$stage/selected" --arg revision "$revision" '
        .receipts[$row[0].login]=$revision
    ' "$state" > "$stage/next" &&
        lemper_exec mv -Tf -- "$stage/next" "$state" &&
        printf 'Recorded successful browser inspection of %s by owner %s.\n' "$resource" "$subject"
}

# The caller holds the same core operation lock used by lifecycle, issuance
# and account jobs. The inventory directory lock also fences withdrawal during
# refresh, which legitimately begins before its own attempt at the core lock.
function lemper_panel_migration_run() (
    set +x
    set -o pipefail
    umask 077
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 1
    local tree="$1" action="$2" subject="${3:-}" argument="${4:-}" stage source installation ledger state store backup
    local config="$tree/usr/share/nginx/html/lcp/filemanager/config" inventory="$tree/run/lemper-panel-inventory"
    lemper_directory_trusted "$inventory" || return 1
    if [[ -z "${migration_inventory_fd:-}" ]]; then
        local migration_inventory_fd
        exec {migration_inventory_fd}<"$inventory" || return 1
    else
        [[ "$migration_inventory_fd" =~ ^[0-9]+$ && "/proc/self/fd/$migration_inventory_fd" -ef "$inventory" ]] || return 1
    fi
    flock -n "$migration_inventory_fd" || return 1
    # shellcheck disable=SC2034 # Closed in the access helper before it drops privileges.
    local panel_accounts_store_fd="$migration_inventory_fd"
    lemper_panel_publication_installed "$tree" && installation=$(lemper_panel_site_installation "$tree") || return 1
    store="$tree/var/lib/lemper-panel-migration"
    local directory
    for directory in "$store" "$store/$installation"; do
        lemper_directory_trusted "$directory" || return 1
        if [[ ! -d "$directory" ]]; then
            [[ "$action" == review ]] && lemper_exec mkdir -m 0700 -- "$directory" || return 1
        fi
        [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
    done
    store="$store/$installation"
    ledger="$store/state.json"
    stage=$(lemper_exec mktemp -d -- "$store/.work.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf --one-file-system -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    state="$ledger"
    if [[ -e "$ledger" || -L "$ledger" ]]; then
        lemper_panel_publication_private_file "$ledger" &&
            jq -es --arg i "$installation" 'length==1 and
                (.[0] | .version==1 and .installation==$i and (.source|type=="string") and (.rows|type=="array")
                 and ([.invites,.decommissioned,.receipts]|all(type=="object")))' "$ledger" >/dev/null || return 1
    else
        [[ "$action" == review ]] || return 1
        state="$stage/initial"
        jq -n --arg i "$installation" '{version:1,installation:$i,rows:[],invites:{},decommissioned:{},receipts:{}}' \
            > "$state" || return 1
    fi
    if ! lemper_exec mkdir -m 0700 -- "$stage/config" ||
        ! lemper_panel_migration_source "$config" "$stage/config" copy || ! lemper_panel_migration_parse "$stage"; then
        printf '%s\n' 'Legacy configuration is missing, unsafe, too large or outside the supported literal PHP map format.' >&2
        return 1
    fi
    if [[ ! -s "$stage/auth" ]] && ! lemper_legacy_entrypoint_verified "${config%/*}/index.php" hardened; then
        printf '%s\n' 'An empty stock account map enables anonymous access. Install the fail-closed pinned entrypoint.' >&2
        return 1
    fi
    source=$(cd -- "$stage/config" && sha256sum -- ./*.php ./entrypoint.sha256 | sha256sum) || return 1
    source="${source%% *}"
    backup="$store/config-$source"
    if [[ "$state" != "$ledger" ]]; then
        local previous
        for previous in "$store"/config-*; do
            [[ ! -e "$previous" || "$previous" == "$backup" ]] || {
                printf 'Restore the missing migration journal before reviewing a changed source.\n' >&2
                return 1
            }
        done
    fi
    if [[ "$action" != review ]]; then
        jq -e --arg s "$source" '.source==$s' "$state" >/dev/null || {
            printf '%s\n' 'The legacy configuration has changed. Run migration review.' >&2
            return 1
        }
    fi
    lemper_panel_migration_observe "$tree" "$stage" &&
        lemper_panel_migration_rows "$tree" "$stage" "$state" &&
        lemper_panel_migration_source "$config" "$stage/config" verify &&
        lemper_panel_migration_backup "$stage/config" "$backup" "$action" || return 1
    case "$action" in
        review) lemper_panel_migration_review "$state" "$ledger" "$stage" "$source" "$subject" ;;
        invite|confirm)
            jq -e --slurpfile live "$stage/rows" --arg s "$subject" '
                [.rows[] | select(.claim.subject==$s)] | select(length==1) | .[0] as $r
                | select(any($live[0][]; .==$r)) | $r
            ' "$state" > "$stage/selected" || {
                printf '%s\n' 'The subject needs a current, unambiguous reviewed and published file mapping.' >&2
                return 1
            }
            if [[ "$action" == invite ]]; then
                lemper_panel_migration_invite "$state" "$stage" "$subject" "$argument"
            else
                lemper_panel_migration_confirm "$state" "$stage" "$subject" "$argument"
            fi ;;
        ready|retire)
            if ! jq -e --slurpfile live "$stage/rows" '.rows==$live[0]' "$state" >/dev/null ||
                ! lemper_panel_migration_status "$state" "$stage" > "$stage/status" ||
                ! jq -e 'all(.[]; .status=="confirmed" or .status=="decommissioned")' "$stage/status" >/dev/null ||
                ! lemper_panel_migration_source "$config" "$backup" verify; then
                printf '%s\n' 'Cutover requires current reviewed mappings and owner confirmations for every legacy login.' >&2
                return 1
            fi
            if [[ "$action" == retire ]]; then lemper_panel_migration_retire_route "$tree"; fi ;;
        *) return 2 ;;
    esac
)

function lemper_panel_migration_ready() {
    [[ $# == 1 && "$EUID" == 0 && "${DRYRUN:-false}" != true ]] &&
        lemper_panel_migration_run "$1" ready
}

function lemper_panel_migration_command() {
    local action="${1:-}" subject="${2:-}" argument="${3:-}" id='^[a-z][a-z0-9_-]{0,63}$'
    case "$action" in
        review)
            if [[ $# == 3 && "$subject" == --decommission && "$argument" =~ ^[A-Za-z_][A-Za-z0-9_@.+-]{0,127}$ ]]; then
                subject="$argument"
            elif [[ $# != 1 ]]; then return 2; fi ;;
        invite)
            [[ $# == 4 && "$subject" =~ $id && "$argument" == --output && -n "$4" ]] || return 2
            argument="$4" ;;
        confirm) [[ $# == 3 && "$subject" =~ $id && "$argument" =~ $id ]] || return 2 ;;
        retire) [[ $# == 1 ]] || return 2 ;;
        *) return 2 ;;
    esac
    [[ "$EUID" == 0 ]] || { printf 'Panel migration requires root.\n' >&2; return 1; }
    if [[ "${DRYRUN:-false}" == true ]]; then printf 'Would run panel migration %s.\n' "$action"; return 0; fi
    lemper_panel_migration_run '' "$action" "$subject" "$argument"
}

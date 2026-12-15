#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Site Promotion                                             |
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

# Resolve the applied restore receipt and the binding that promotion will
# replace. A fresh request proves the current live-root inode and snapshot
# history. An existing promotion receipt is the authority for retries because
# the staged inode intentionally replaces the original live-root inode.
function lemper_panel_site_promotion_base() (
    set -o pipefail
    local tree="$1" site="$2" request_id="$3"
    local state="$tree/var/lib/lemper-panel-apps/backup" file receipt="" point claim stored
    local request saved binding installation subject generation snapshot domain root
    local staged promotion_receipt files bytes promotion_state="" stored='{}'
    local -a receipts=()
    [[ $# == 3 && "$site" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$request_id" =~ ^[0-9a-f]{32}$ ]] || return 3
    [[ "$EUID" == 0 ]] || return 3
    lemper_directory_trusted "$state" &&
        [[ -d "$state" && ! -L "$state" && "$(stat -c '%u:%g:%a' -- "$state")" == 0:0:700 ]] || return 1
    while IFS= read -r -d '' file; do
        receipts+=("$file")
    done < <(find "$state" -mindepth 2 -maxdepth 2 -type f -name "restore-$request_id.json" -print0)
    [[ ${#receipts[@]} == 1 ]] || return 4
    receipt="${receipts[0]}"
    installation="${receipt%/*}"
    installation="${installation##*/}"
    [[ "$installation" =~ ^[a-f0-9]{64}$ && "${receipt%/*}" == "$state/$installation" ]] || return 4
    request=$(jq -ces '
        def ident: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        select(length == 1) | .[0] | .request
        | select(type == "object" and keys == ["generation","request_id","site","snapshot","subject"]
            and (.subject | ident) and (.site | ident) and (.request_id | digest)
            and (.snapshot | snapshot)
            and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647))
    ' "$receipt") || return 4
    saved=$(lemper_panel_backup_receipt "$receipt" "$request") || return 4
    [[ "$(jq -er .state <<< "$saved")" == applied ]] || return 4
    [[ "$(jq -er .site <<< "$request")" == "$site" ]] || return 4
    subject=$(jq -er .subject <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        snapshot=$(jq -er .snapshot <<< "$request") || return 1
    [[ "$(jq -er .staging <<< "$saved")" == "$installation/$request_id" ]] || return 4
    files=$(jq -er .files <<< "$saved") && bytes=$(jq -er .bytes <<< "$saved") || return 1
    claim=$(lemper_panel_site_backup_claim "$tree" "$site") || return 4
    jq -e --arg subject "$subject" --argjson generation "$generation" '
        .subject == $subject and .generation == $generation
    ' <<< "$claim" >/dev/null || return 4

    promotion_receipt="$tree/var/lib/lemper-panel-promotions/$installation/promote-$request_id.json"
    if [[ -e "$promotion_receipt" || -L "$promotion_receipt" ]]; then
        stored=$(lemper_panel_site_promotion_document "$promotion_receipt") || return 4
        jq -e --argjson request "$request" '.request == $request' <<< "$stored" >/dev/null || return 4
        binding=$(jq -c .binding <<< "$stored")
        [[ "$(jq -er .installation <<< "$binding")" == "$installation" ]] || return 4
        jq -e --argjson claim "$claim" '
            . as $binding
            | ($claim.site == $binding.site and $claim.domain == $binding.domain
               and $claim.subject == $binding.subject and $claim.login == $binding.login
               and $claim.uid == $binding.uid and $claim.generation == $binding.generation
               and $claim.root == $binding.root)
        ' <<< "$binding" >/dev/null || return 4
        domain=$(jq -er .domain <<< "$binding") && root=$(jq -er .root <<< "$binding") || return 1
        files=$(jq -er .files <<< "$stored") && bytes=$(jq -er .bytes <<< "$stored") || return 1
        promotion_state=$(jq -er .state <<< "$stored") || return 1
    else
        binding=$(lemper_panel_site_backup_identity "$claim" "$installation") || return 4
        [[ "$(jq -er .subject <<< "$binding")" == "$subject" ]] || return 4
        jq -e --argjson generation "$generation" '.generation == $generation' <<< "$binding" >/dev/null || return 4
        domain=$(jq -er .domain <<< "$binding") && root=$(jq -er .root <<< "$binding") || return 1
        point=$(lemper_panel_site_backup_restore_point "$tree" "$binding" "$installation" "$snapshot") || return 4
        [[ "$(jq -er .snapshot <<< "$point")" == "$snapshot" ]] || return 4
    fi

    [[ "$root" == /* && "$root" != / && "${root%/}" == "$root" && "${root%/*}" == /* ]] || return 4
    staged="$tree/var/lib/lemper-panel-restores/$installation/$request_id/tree$root"
    jq -nc --arg tree "$tree" --arg site "$site" --arg domain "$domain" --arg request_id "$request_id" \
        --arg snapshot "$snapshot" --arg installation "$installation" --arg site_root "$root" \
        --arg staged "$staged" --arg previous "$root.lemper-rollback-$request_id" \
        --arg receipt "$receipt" --arg promotion_receipt "$promotion_receipt" \
        --arg promotion_state "$promotion_state" --argjson stored "$stored" \
        --argjson request "$request" --argjson binding "$binding" \
        --argjson files "$files" --argjson bytes "$bytes" '
        {tree:$tree, site:$site, domain:$domain, request_id:$request_id, snapshot:$snapshot,
         installation:$installation, site_root:$site_root, staged:$staged, previous:$previous,
         files:$files, bytes:$bytes, request:$request, binding:$binding,
         restore_receipt:$receipt, promotion_receipt:$promotion_receipt}
        + (if $promotion_state == "" then {} else
               {state:$promotion_state, promoted_at:$stored.promoted_at,
                live:$stored.live, staged_meta:$stored.staged_meta}
           end)
    '
)

# Prove that a fresh staging tree can replace the live site root. The checks
# run after the current binding and receipt history are accepted above.
function lemper_panel_site_promotion_fresh() (
    set -o pipefail
    local base="$1" tree staged_root staged_parent root parent previous facts
    local live_dev live_ino staged_dev staged_ino parent_dev files bytes staged_files staged_bytes
    tree=$(jq -er .tree <<< "$base")
    staged=$(jq -er .staged <<< "$base") && root=$(jq -er .site_root <<< "$base") &&
        previous=$(jq -er .previous <<< "$base") && files=$(jq -er .files <<< "$base") &&
        bytes=$(jq -er .bytes <<< "$base") || return 1
    staged_root="$tree/var/lib/lemper-panel-restores"
    staged_parent="${staged%/*}"
    parent="${root%/*}"
    lemper_directory_trusted "$staged_root" && lemper_directory_trusted "$staged_parent" &&
        [[ -d "$staged" && ! -L "$staged" && "$(realpath -e -- "$staged")" == "$staged" ]] || return 4
    facts=$(find "$staged" -type f -printf '%s\n' | awk '
        { files++; bytes += $1 } END { printf "%d %d\n", files + 0, bytes + 0 }') || return 4
    [[ "$facts" =~ ^[0-9]{1,16}\ [0-9]{1,16}$ ]] || return 4
    read -r staged_files staged_bytes <<< "$facts"
    [[ "$staged_files" == "$files" && "$staged_bytes" == "$bytes" ]] || return 4
    lemper_panel_backup_verify_restore "$(jq -er .snapshot <<< "$base")" "$root" "$staged" || return 4

    [[ -d "$root" && ! -L "$root" && "$(realpath -e -- "$root")" == "$root" ]] || return 4
    [[ ! -e "$previous" && ! -L "$previous" ]] || return 4
    read -r live_dev live_ino < <(stat -c '%d %i' -- "$root") || return 4
    read -r staged_dev staged_ino < <(stat -c '%d %i' -- "$staged") || return 4
    read -r parent_dev _ < <(stat -c '%d %i' -- "$parent") || return 4
    [[ -n "$live_dev" && -n "$live_ino" && -n "$staged_dev" && -n "$staged_ino" ]] || return 4
    [[ "$live_dev" == "$parent_dev" && "$staged_dev" == "$parent_dev" ]] || return 4
    [[ "$(stat -c %d -- "$staged_parent")" == "$parent_dev" ]] || return 4
    [[ "$(stat -c '%u:%g' -- "$staged")" == "$(stat -c '%u:%g' -- "$root")" ]] || return 4
    jq -c --arg live_dev "$live_dev" --arg live_ino "$live_ino" \
        --arg staged_dev "$staged_dev" --arg staged_ino "$staged_ino" '
        . + {state:"review", live:{dev:$live_dev, ino:$live_ino},
             staged_meta:{dev:$staged_dev, ino:$staged_ino}}
    ' <<< "$base"
)

# Validate a promotion receipt without comparing the live root inode, which
# intentionally changes after the staged tree is moved into place.
function lemper_panel_site_promotion_document() {
    local file="$1" saved
    [[ -f "$file" && ! -L "$file" ]] && lemper_directory_trusted "${file%/*}" &&
        [[ "$(stat -c '%u:%a:%h' -- "$file")" == 0:600:1 && "$(stat -c %s -- "$file")" -le 65536 ]] || return 1
    jq --stream -es '
        (map(select(length == 2) | .[0]) | length == (unique | length)) and
        ([.[] | select(length == 1) | .[0][:-1]] | all(. == [] or . == ["request"] or
            . == ["binding"] or . == ["live"] or . == ["staged_meta"]))
    ' "$file" >/dev/null || return 1
    saved=$(jq -ces '
        def ident: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def count: type == "number" and . >= 0 and floor == . and . <= 9007199254740991;
        def timestamp: type == "number" and . > 0 and floor == . and . <= now;
        def path: type == "string" and startswith("/") and . != "/"
            and (split("/")[1:] | all(.[]; length > 0 and . != "." and . != ".."));
        def inode: type == "object" and keys == ["dev","ino"]
            and (.dev | type == "string" and test("\\A[0-9]{1,20}\\z"))
            and (.ino | type == "string" and test("\\A[1-9][0-9]{0,19}\\z"));
        select(length == 1) | .[0] | select(type == "object"
            and keys == ["binding","bytes","files","live","previous","promoted_at","request",
                "site_root","snapshot","staged","staged_meta","state","version"]
            and .version == 1
            and (.state | . == "pending" or . == "applied")
            and (.request | type == "object" and keys == ["generation","request_id","site","snapshot","subject"]
                and (.subject | ident) and (.site | ident)
                and (.request_id | digest) and (.snapshot | snapshot)
                and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647))
            and (.binding | type == "object"
                and keys == ["dev","domain","generation","ino","installation","login","root","site","subject","uid"]
                and (.site | ident) and (.subject | ident) and (.login | ident)
                and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                and (.uid | type == "number" and floor == . and . > 0 and . < 4294967295)
                and (.domain | type == "string" and length > 0)
                and (.installation | type == "string" and test("\\A[a-f0-9]{64}\\z"))
                and (.root | path)
                and (.dev | type == "string" and test("\\A[0-9]{1,20}\\z"))
                and (.ino | type == "string" and test("\\A[1-9][0-9]{0,19}\\z")))
            and .request.site == .binding.site
            and .request.subject == .binding.subject
            and .request.generation == .binding.generation
            and .request.snapshot == .snapshot
            and (.snapshot | snapshot)
            and .site_root == .binding.root
            and (. as $document
                | ($document.staged | path and endswith("/var/lib/lemper-panel-restores/"
                    + $document.binding.installation + "/" + $document.request.request_id
                    + "/tree" + $document.site_root)))
            and .previous == (.site_root + ".lemper-rollback-" + .request.request_id)
            and (.live | inode) and (.staged_meta | inode)
            and (.files | count) and (.bytes | count)
            and (if .state == "applied" then (.promoted_at | timestamp) else .promoted_at == 0 end))
    ' "$file") || return 1
    printf '%s\n' "$saved"
}

# Require an existing receipt to describe the same immutable review inputs.
function lemper_panel_site_promotion_receipt() {
    local file="$1" base="$2" saved
    saved=$(lemper_panel_site_promotion_document "$file") || return 1
    jq -e --argjson base "$base" '
        .request == $base.request and .binding == $base.binding
        and .snapshot == $base.snapshot and .site_root == $base.site_root
        and .staged == $base.staged and .previous == $base.previous
        and .files == $base.files and .bytes == $base.bytes
    ' <<< "$saved" >/dev/null || return 4
    printf '%s\n' "$saved"
}

# Review the recovery point, or return a previously applied or pending
# promotion without requiring the staging tree after it has been renamed.
function lemper_panel_site_promotion_target() {
    local base
    base=$(lemper_panel_site_promotion_base "$@") || return $?
    if jq -e 'has("state")' <<< "$base" >/dev/null; then
        printf '%s\n' "$base"
    else
        lemper_panel_site_promotion_fresh "$base"
    fi
}

# Create the private promotion state directory. Only an applying command calls
# this, so a review never creates host state.
function lemper_panel_site_promotion_state() {
    local tree="$1" installation="$2" root directory
    root="$tree/var/lib/lemper-panel-promotions"
    [[ "$installation" =~ ^[a-f0-9]{64}$ ]] || return 1
    for directory in "$root" "$root/$installation"; do
        if [[ ! -e "$directory" && ! -L "$directory" ]]; then
            lemper_exec install -d -m 0700 -o 0 -g 0 -- "$directory" || return 1
        fi
        lemper_directory_trusted "$directory" &&
            [[ -d "$directory" && ! -L "$directory" &&
                "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
    done
    printf '%s\n' "$root/$installation"
}

# Atomically record pending or applied promotion state. The review object fixes
# every path and inode used by the rename-based swap.
function lemper_panel_site_promotion_note() (
    local file="$1" target="$2" state="$3" promoted_at="$4" scratch
    [[ -d "${file%/*}" && ! -L "${file%/*}" && ! -L "$file" ]] || return 1
    scratch=$(mktemp "${file%/*}/.promote.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson target "$target" --arg state "$state" --argjson promoted_at "$promoted_at" '
        {version:1, request:$target.request, binding:$target.binding, snapshot:$target.snapshot,
         site_root:$target.site_root, staged:$target.staged, previous:$target.previous,
         live:$target.live, staged_meta:$target.staged_meta,
         files:$target.files, bytes:$target.bytes, state:$state, promoted_at:$promoted_at}
    ' > "$scratch" && chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

# Replace the reviewed live tree with the verified staging tree. The caller
# holds the shared operation lock. Renames keep the previous tree as the
# recovery copy and refuse cross-filesystem or mount-point targets.
function lemper_panel_site_promote() (
    set -o pipefail
    local tree="$1" site="$2" request_id="$3"
    local base target installation directory receipt saved state
    local site_root staged previous parent live_dev live_ino staged_dev staged_ino
    local live_now previous_now staged_now fresh=false resume_staged=false resume_applied=false
    [[ $# == 3 && "${DRYRUN:-false}" != true && "$EUID" == 0 ]] || return 3
    base=$(lemper_panel_site_promotion_base "$tree" "$site" "$request_id") || return $?
    installation=$(jq -er .installation <<< "$base") || return 1
    directory=$(lemper_panel_site_promotion_state "$tree" "$installation") || return 1
    receipt="$directory/promote-$request_id.json"
    site_root=$(jq -er .site_root <<< "$base") && staged=$(jq -er .staged <<< "$base") &&
        previous=$(jq -er .previous <<< "$base") && parent="${site_root%/*}" || return 1
    if jq -e 'has("state")' <<< "$base" >/dev/null; then
        saved=$(jq -c '{state,promoted_at,live,staged_meta,files,bytes}' <<< "$base")
    else
        target=$(lemper_panel_site_promotion_fresh "$base") || return $?
        lemper_panel_site_promotion_note "$receipt" "$target" pending 0 || return 1
        saved=$(lemper_panel_site_promotion_receipt "$receipt" "$base") || return 4
    fi
    state=$(jq -er .state <<< "$saved") || return 1
    live_dev=$(jq -er '.live.dev' <<< "$saved") && live_ino=$(jq -er '.live.ino' <<< "$saved") &&
        staged_dev=$(jq -er '.staged_meta.dev' <<< "$saved") &&
        staged_ino=$(jq -er '.staged_meta.ino' <<< "$saved") || return 1
    live_now=$(stat -c '%d %i' -- "$site_root" 2>/dev/null) || live_now=""
    previous_now=$(stat -c '%d %i' -- "$previous" 2>/dev/null) || previous_now=""
    staged_now=$(stat -c '%d %i' -- "$staged" 2>/dev/null) || staged_now=""

    if [[ "$state" == applied ]]; then
        [[ "$live_now" == "$staged_dev $staged_ino" && -z "$staged_now" &&
            "$previous_now" == "$live_dev $live_ino" ]] || return 4
        jq -nc --argjson base "$base" --argjson saved "$saved" '
            $base + {state:"applied", promoted_at:$saved.promoted_at,
                     live:$saved.live, staged_meta:$saved.staged_meta,
                     files:$saved.files, bytes:$saved.bytes}
            | {state,site,domain,request_id,snapshot,site_root,previous,files,bytes}
        '
        return 0
    fi

    if [[ "$live_now" == "$live_dev $live_ino" && "$staged_now" == "$staged_dev $staged_ino" &&
        -z "$previous_now" ]]; then
        fresh=true
    elif [[ -z "$live_now" && "$staged_now" == "$staged_dev $staged_ino" &&
        "$previous_now" == "$live_dev $live_ino" ]]; then
        resume_staged=true
    elif [[ "$live_now" == "$staged_dev $staged_ino" && -z "$staged_now" &&
        "$previous_now" == "$live_dev $live_ino" ]]; then
        resume_applied=true
    else
        error "Promotion state is ambiguous for $site_root. Inspect the receipt and both trees before retrying."
        return 4
    fi

    if [[ "$fresh" == true ]]; then
        lemper_exec mv -T -- "$site_root" "$previous" || return 1
        resume_staged=true
    fi
    if [[ "$resume_staged" == true ]]; then
        if ! lemper_exec mv -T -- "$staged" "$site_root"; then
            if ! lemper_exec mv -T -- "$previous" "$site_root"; then
                error "Promotion failed and the previous tree could not be restored from $previous."
                return 1
            fi
            return 1
        fi
        resume_applied=true
    fi
    [[ "$resume_applied" == true ]] || return 4
    lemper_exec sync -- "$parent" || return 1
    lemper_exec sync -- "${staged%/*}" || return 1
    target=$(jq -nc --argjson base "$base" --argjson saved "$saved" '
        $base + {state:"applied", promoted_at:$saved.promoted_at,
                 live:$saved.live, staged_meta:$saved.staged_meta,
                 files:$saved.files, bytes:$saved.bytes}
    ')
    lemper_panel_site_promotion_note "$receipt" "$target" applied "$(date +%s)" || return 1
    lemper_panel_site_promotion_receipt "$receipt" "$base" >/dev/null || return 1
    jq -c --arg state applied '. + {state:$state} |
        {state,site,domain,request_id,snapshot,site_root,previous,files,bytes}' <<< "$target"
)

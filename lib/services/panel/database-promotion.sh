#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Database Promotion                                         |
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

# Resolve an applied database export receipt and the current site and managed
# database claims that promotion will replace. An existing promotion receipt is
# the authority for retries because the live schema has already been replaced.
function lemper_panel_database_promotion_base() (
    set -o pipefail
    local tree="$1" site="$2" request_id="$3"
    local state="$tree/var/lib/lemper-panel-apps/database" file receipt="" request saved claims claim
    local installation subject generation database domain root owner uid hosting_root
    local claim_file claim_row claims_rows archive staging digest bytes binding archive_json
    local promotion_receipt previous_rel previous_path promotion_state="" stored='{}'
    local -a receipts=()
    local -A live=()
    [[ $# == 3 && "$site" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$request_id" =~ ^[0-9a-f]{32}$ ]] || return 3
    [[ "$EUID" == 0 ]] || return 3
    lemper_directory_trusted "$state" &&
        [[ -d "$state" && ! -L "$state" && "$(stat -c '%u:%g:%a' -- "$state")" == 0:0:700 ]] || return 1
    while IFS= read -r -d '' file; do
        receipts+=("$file")
    done < <(find "$state" -mindepth 2 -maxdepth 2 -type f -name "export-$request_id.json" -print0)
    [[ ${#receipts[@]} == 1 ]] || return 4
    receipt="${receipts[0]}"
    installation="${receipt%/*}"
    installation="${installation##*/}"
    [[ "$installation" =~ ^[a-f0-9]{64}$ && "${receipt%/*}" == "$state/$installation" ]] || return 4
    request=$(jq -ces '
        def ident: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def schema: type == "string" and test("\\A[a-z_][a-z0-9_]{0,63}\\z");
        select(length == 1) | .[0] | .request
        | select(type == "object" and keys == ["database","generation","request_id","site","subject"]
            and (.subject | ident) and (.site | ident) and (.request_id | digest)
            and (.database | schema)
            and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647))
    ' "$receipt") || return 4
    saved=$(lemper_panel_db_export_receipt "$receipt" "$request") || return 4
    [[ "$(jq -er .state <<< "$saved")" == applied ]] || return 4
    [[ "$(jq -er .site <<< "$request")" == "$site" ]] || return 4
    subject=$(jq -er .subject <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        database=$(jq -er .database <<< "$request") || return 1
    staging=$(jq -er .staging <<< "$saved") && digest=$(jq -er .sha256 <<< "$saved") &&
        bytes=$(jq -er .bytes <<< "$saved") || return 1
    [[ "$staging" == "$installation/$request_id/database.sql.gz" ]] || return 4
    archive="$tree/var/lib/lemper-panel-exports/$staging"
    lemper_panel_db_export_artifact "$archive" "$digest" "$bytes" || return 4

    claims=$(lemper_panel_db_authority "$tree" "$subject") || return 4
    claim=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation) |
        {domain:.key, root}
    ' <<< "$claims") || return 4
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") &&
        domain=$(jq -er .domain <<< "$claim") && root=$(jq -er .root <<< "$claim") || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$root" "$tree" >/dev/null || return 4

    hosting_root=$(lemper_hosting_root) || return 1
    lemper_directory_trusted "$hosting_root/database-claims" || return 1
    claim_file="$hosting_root/database-claims/database.$database.conf"
    claim_row=$(lemper_hosting_database_record "$claim_file") || return 4
    [[ "$claim_row" == "database $database $owner $uid active" ]] || return 4
    claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
    [[ "$(grep -Fxc "database $database active" <<< "$claims_rows" || true)" == 1 ]] || return 4
    lemper_hosting_database_catalog live || return 1
    [[ -n "${live[database $database]:-}" ]] || return 4

    binding=$(jq -nc --arg site "$site" --arg domain "$domain" --arg root "$root" --arg login "$owner" \
        --argjson uid "$uid" --argjson generation "$generation" --arg subject "$subject" \
        --arg installation "$installation" '
        {site:$site, domain:$domain, root:$root, login:$login, uid:$uid, generation:$generation,
         subject:$subject, installation:$installation}
    ')
    archive_json=$(jq -nc --arg staging "$staging" --arg sha256 "$digest" --argjson bytes "$bytes" \
        '{staging:$staging, sha256:$sha256, bytes:$bytes}')
    promotion_receipt="$tree/var/lib/lemper-panel-promotions/database/$installation/promote-$request_id.json"
    previous_rel="database/$installation/$request_id/previous/database.sql.gz"
    previous_path="$tree/var/lib/lemper-panel-promotions/$previous_rel"
    if [[ -e "$promotion_receipt" || -L "$promotion_receipt" ]]; then
        stored=$(lemper_panel_database_promotion_document "$promotion_receipt") || return 4
        jq -e --argjson request "$request" --argjson binding "$binding" --argjson archive "$archive_json" '
            .request == $request and .binding == $binding and .archive == $archive
        ' <<< "$stored" >/dev/null || return 4
        promotion_state=$(jq -er .state <<< "$stored") || return 1
    fi
    jq -nc --arg tree "$tree" --arg site "$site" --arg domain "$domain" --arg database "$database" \
        --arg request_id "$request_id" --arg installation "$installation" --arg owner "$owner" \
        --arg root "$root" --arg staging "$staging" --arg digest "$digest" --arg archive "$archive" \
        --arg receipt "$receipt" --arg promotion_receipt "$promotion_receipt" \
        --arg previous "$previous_rel" --arg previous_path "$previous_path" \
        --arg promotion_state "$promotion_state" --argjson uid "$uid" --argjson bytes "$bytes" \
        --argjson generation "$generation" --argjson request "$request" --argjson binding "$binding" \
        --argjson archive_json "$archive_json" --argjson stored "$stored" '
        {tree:$tree, site:$site, domain:$domain, database:$database, request_id:$request_id,
         installation:$installation, owner:$owner, uid:$uid, root:$root, generation:$generation,
         archive:$archive_json, archive_path:$archive, previous:$previous, previous_path:$previous_path,
         request:$request, binding:$binding, export_receipt:$receipt,
         promotion_receipt:$promotion_receipt}
        + (if $promotion_state == "" then {} else
               {state:$promotion_state, promoted_at:$stored.promoted_at,
                tables:$stored.tables, previous_tables:$stored.previous_tables}
           end)
    '
)

# Validate a promotion receipt without reading the current live schema. The
# receipt binds the export request, claim, archive and rollback archive.
function lemper_panel_database_promotion_document() {
    local file="$1" saved
    [[ -f "$file" && ! -L "$file" ]] && lemper_directory_trusted "${file%/*}" &&
        [[ "$(stat -c '%u:%a:%h' -- "$file")" == 0:600:1 && "$(stat -c %s -- "$file")" -le 4096 ]] || return 1
    jq --stream -es '
        (map(select(length == 2) | .[0]) | length == (unique | length)) and
        ([.[] | select(length == 1) | .[0][:-1]] | all(. == [] or . == ["request"] or
            . == ["binding"] or . == ["archive"] or . == ["previous"]))
    ' "$file" >/dev/null || return 1
    saved=$(jq -ces '
        def ident: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def sha256: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def schema: type == "string" and test("\\A[a-z_][a-z0-9_]{0,63}\\z");
        def count: type == "number" and . >= 0 and floor == . and . <= 9007199254740991;
        def timestamp: type == "number" and . > 0 and floor == . and . <= now;
        def path: type == "string" and startswith("/") and . != "/"
            and (split("/")[1:] | all(.[]; length > 0 and . != "." and . != ".."));
        select(length == 1) | .[0] | select(type == "object"
            and keys == ["archive","binding","database","previous","previous_tables","promoted_at",
                "request","state","tables","version"]
            and .version == 1
            and (.state | . == "pending" or . == "applied")
            and (.request | type == "object"
                and keys == ["database","generation","request_id","site","subject"]
                and (.subject | ident) and (.site | ident) and (.request_id | digest)
                and (.database | schema)
                and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647))
            and (.binding | type == "object"
                and keys == ["domain","generation","installation","login","root","site","subject","uid"]
                and (.site | ident) and (.subject | ident) and (.login | ident)
                and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                and (.uid | type == "number" and floor == . and . > 0 and . < 4294967295)
                and (.domain | type == "string" and length > 0)
                and (.installation | type == "string" and test("\\A[a-f0-9]{64}\\z"))
                and (.root | path))
            and .request.site == .binding.site
            and .request.subject == .binding.subject
            and .request.generation == .binding.generation
            and .database == .request.database
            and (.archive | type == "object" and keys == ["bytes","sha256","staging"]
                and (.staging | type == "string"
                    and test("\\A[a-f0-9]{64}/[0-9a-f]{32}/database[.]sql[.]gz\\z"))
                and (.sha256 | sha256) and (.bytes | count))
            and .archive.staging == (.binding.installation + "/" + .request.request_id + "/database.sql.gz")
            and (.previous | type == "object" and keys == ["bytes","path","sha256"]
                and (.path | type == "string" and test("\\Adatabase/[a-f0-9]{64}/[0-9a-f]{32}/previous/database[.]sql[.]gz\\z"))
                and (.sha256 | sha256) and (.bytes | type == "number" and . > 0 and floor == . and . <= 9007199254740991))
            and .previous.path == ("database/" + .binding.installation + "/" + .request.request_id
                + "/previous/database.sql.gz")
            and (.tables | count) and (.previous_tables | count)
            and (if .state == "applied" then
                (.promoted_at | timestamp) and .tables >= 0
             else .promoted_at == 0 and .tables == 0 end))
    ' "$file") || return 1
    printf '%s\n' "$saved"
}

# Require an existing receipt to describe the same immutable review inputs.
function lemper_panel_database_promotion_receipt() {
    local file="$1" base="$2" saved
    saved=$(lemper_panel_database_promotion_document "$file") || return 1
    jq -e --argjson base "$base" '
        .request == $base.request and .binding == $base.binding and .database == $base.database
        and .archive == $base.archive and .previous.path == $base.previous
    ' <<< "$saved" >/dev/null || return 4
    printf '%s\n' "$saved"
}

# Create the root-private promotion directory and return its receipt path.
function lemper_panel_database_promotion_state() {
    local tree="$1" installation="$2" request_id="$3" root directory
    local directories=()
    [[ "$installation" =~ ^[a-f0-9]{64}$ && "$request_id" =~ ^[0-9a-f]{32}$ ]] || return 1
    root="$tree/var/lib/lemper-panel-promotions/database"
    directories=("$root" "$root/$installation" "$root/$installation/$request_id"
        "$root/$installation/$request_id/previous")
    for directory in "${directories[@]}"; do
        if [[ ! -e "$directory" && ! -L "$directory" ]]; then
            lemper_exec install -d -m 0700 -o 0 -g 0 -- "$directory" || return 1
        fi
        lemper_directory_trusted "$directory" &&
            [[ -d "$directory" && ! -L "$directory" &&
                "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
    done
    printf '%s\n' "$root/$installation/promote-$request_id.json"
}

# Build the immutable promotion payload shared by pending and applied states.
function lemper_panel_database_promotion_payload() {
    local base="$1" previous_sha="$2" previous_bytes="$3" previous_tables="$4"
    local tables="$5" state="$6" promoted_at="$7"
    jq -nc --argjson base "$base" --arg previous_sha "$previous_sha" \
        --argjson previous_bytes "$previous_bytes" --argjson previous_tables "$previous_tables" \
        --argjson tables "$tables" --arg state "$state" --argjson promoted_at "$promoted_at" '
        {version:1, request:$base.request, binding:$base.binding, database:$base.database,
         archive:$base.archive,
         previous:{path:$base.previous, sha256:$previous_sha, bytes:$previous_bytes},
         previous_tables:$previous_tables, tables:$tables, state:$state, promoted_at:$promoted_at}
    '
}

# Atomically record pending or applied promotion state.
function lemper_panel_database_promotion_note() (
    local file="$1" target="$2" state="$3" promoted_at="$4" scratch
    [[ -d "${file%/*}" && ! -L "${file%/*}" && ! -L "$file" ]] || return 1
    scratch=$(mktemp "${file%/*}/.promote.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson target "$target" --arg state "$state" --argjson promoted_at "$promoted_at" '
        {version:1, request:$target.request, binding:$target.binding, database:$target.database,
         archive:$target.archive, previous:$target.previous, previous_tables:$target.previous_tables,
         tables:$target.tables, state:$state, promoted_at:$promoted_at}
    ' > "$scratch" && chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_database_table_count() {
    local database="$1" count
    lemper_hosting_database_key database "$database" || return 1
    count=$(lemper_hosting_database_sql -e \
        "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$database';") || return 1
    [[ "$count" =~ ^[0-9]{1,7}$ ]] || return 1
    printf '%s\n' "$count"
}

# Review the applied export and current claim without changing live data.
function lemper_panel_database_promotion_target() {
    local base
    base=$(lemper_panel_database_promotion_base "$@") || return $?
    if jq -e 'has("state")' <<< "$base" >/dev/null; then
        printf '%s\n' "$base"
    else
        jq -c '. + {state:"review"}' <<< "$base"
    fi
}

# Replace one live managed schema with the reviewed archive. The caller holds
# the shared operation lock. A root-private dump of the previous schema is
# retained for recovery, and a pending receipt makes an interrupted import
# deterministic: retry restores the previous schema before importing again.
function lemper_panel_database_promote() (
    set -o pipefail
    local tree="$1" site="$2" request_id="$3"
    local base installation database owner archive digest bytes previous_path receipt saved
    local state tables promoted_at previous_tables previous_sha previous_bytes target target_tables
    local live_tables facts
    [[ $# == 3 && "${DRYRUN:-false}" != true && "$EUID" == 0 ]] || return 3
    base=$(lemper_panel_database_promotion_base "$tree" "$site" "$request_id") || return $?
    installation=$(jq -er .installation <<< "$base") || return 1
    database=$(jq -er .database <<< "$base") && owner=$(jq -er .owner <<< "$base") || return 1
    archive=$(jq -er .archive_path <<< "$base") && digest=$(jq -er .archive.sha256 <<< "$base") &&
        bytes=$(jq -er .archive.bytes <<< "$base") || return 1
    previous_path=$(jq -er .previous_path <<< "$base") || return 1
    receipt=$(lemper_panel_database_promotion_state "$tree" "$installation" "$request_id") || return 1

    if jq -e 'has("state")' <<< "$base" >/dev/null; then
        saved=$(lemper_panel_database_promotion_receipt "$receipt" "$base") || return 4
        state=$(jq -er .state <<< "$saved") && tables=$(jq -er .tables <<< "$saved") &&
            promoted_at=$(jq -er .promoted_at <<< "$saved") &&
            previous_tables=$(jq -er .previous_tables <<< "$saved") &&
            previous_sha=$(jq -er .previous.sha256 <<< "$saved") &&
            previous_bytes=$(jq -er .previous.bytes <<< "$saved") || return 1
    else
        previous_tables=$(lemper_panel_database_table_count "$database") || return 1
        [[ ! -e "$previous_path" && ! -L "$previous_path" ]] || return 4
        facts=$(lemper_hosting_database_export "$owner" "$database" "$previous_path") || return 4
        IFS=$'\t' read -r previous_sha previous_bytes <<< "$facts" || return 1
        lemper_panel_db_export_artifact "$previous_path" "$previous_sha" "$previous_bytes" || return 4
        target=$(lemper_panel_database_promotion_payload "$base" "$previous_sha" "$previous_bytes" \
            "$previous_tables" 0 pending 0) || return 1
        lemper_panel_database_promotion_note "$receipt" "$target" pending 0 || return 1
        saved=$(lemper_panel_database_promotion_receipt "$receipt" "$base") || return 4
        state=pending && tables=0 && promoted_at=0
    fi

    if [[ "$state" == applied ]]; then
        live_tables=$(lemper_panel_database_table_count "$database") || return 1
        [[ "$live_tables" == "$tables" ]] || {
            error "The live database table count no longer matches the applied promotion receipt."
            return 4
        }
        jq -nc --argjson base "$base" --argjson tables "$tables" --argjson promoted_at "$promoted_at" '
            {state:"applied", site:$base.site, domain:$base.domain, database:$base.database,
             request_id:$base.request_id, archive:$base.archive, previous:$base.previous,
             previous_path:$base.previous_path, tables:$tables, promoted_at:$promoted_at}'
        return 0
    fi

    lemper_panel_db_export_artifact "$previous_path" "$previous_sha" "$previous_bytes" || return 4
    target_tables=$(lemper_hosting_database_replace "$owner" "$database" "$database" \
        "$archive" "$digest" "$bytes") || {
        if ! lemper_hosting_database_replace "$owner" "$database" "$database" \
            "$previous_path" "$previous_sha" "$previous_bytes" >/dev/null; then
            error "Promotion failed and the previous schema could not be restored from $previous_path."
            return 1
        fi
        error "Promotion import failed; the previous schema was restored. Review the pending receipt."
        return 1
    }
    [[ "$target_tables" =~ ^[0-9]{1,7}$ ]] || return 1
    target=$(lemper_panel_database_promotion_payload "$base" "$previous_sha" "$previous_bytes" \
        "$previous_tables" "$target_tables" applied "$(date +%s)") || return 1
    lemper_panel_database_promotion_note "$receipt" "$target" applied "$(jq -er .promoted_at <<< "$target")" ||
        return 1
    lemper_panel_database_promotion_receipt "$receipt" "$base" >/dev/null || return 1
    jq -nc --argjson base "$base" --argjson tables "$target_tables" \
        --argjson promoted_at "$(jq -er .promoted_at <<< "$target")" '
        {state:"applied", site:$base.site, domain:$base.domain, database:$base.database,
         request_id:$base.request_id, archive:$base.archive, previous:$base.previous,
         previous_path:$base.previous_path, tables:$tables, promoted_at:$promoted_at}'
)

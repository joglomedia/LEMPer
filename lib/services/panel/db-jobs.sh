#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Managed Database Jobs                                     |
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

# Reject duplicate JSON members and non-decimal numbers before jq normalizes
# the request. Credentials are generated on this host and never accepted from
# the browser.
function lemper_panel_db_request() (
    set -o pipefail
    local verb="$1" raw
    raw=$(timeout -k 1s 2s head -c 4097 | jq -Rers 'select(utf8bytelength <= 4096 and index("\u0000") == null)') || return 3
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\[\\]\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null || return 3
    jq --stream -es --arg verb "$verb" '
        [.[] | select(length == 2)] | length == (if $verb == "database-catalog" then 1
            elif $verb == "database-create" or $verb == "database-restore" then 6 else 5 end)
    ' <<< "$raw" >/dev/null || return 3
    jq -cesS --arg verb "$verb" '
        def digest: type == "string" and test("\\A[0-9a-f]{32}\\z");
        def schema: type == "string" and test("\\A[a-z_][a-z0-9_]{0,63}\\z");
        def login: type == "string" and test("\\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}\\z")
            and . != "root" and . != "lemper";
        select(length == 1) | .[0]
        | select(type == "object" and (.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z")))
        | select(if $verb == "database-catalog" then keys == ["subject"]
                 elif $verb == "database-rotate" then
                    keys == ["generation","login","request_id","site","subject"]
                    and (.site | test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and (.login | login)
                    and (.request_id | digest)
                    and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                 elif $verb == "database-delete" or $verb == "database-export" or $verb == "database-download" then
                    keys == ["database","generation","request_id","site","subject"]
                    and (.site | test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and (.database | schema)
                    and (.request_id | digest)
                    and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                 elif $verb == "database-restore" then
                    keys == ["database","generation","request_id","site","source_request_id","subject"]
                    and (.site | test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and (.database | schema)
                    and (.request_id | digest) and (.source_request_id | digest)
                    and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                 elif $verb == "database-login-delete" then
                    keys == ["generation","login","request_id","site","subject"]
                    and (.site | test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and (.login | login)
                    and (.request_id | digest)
                    and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                 else keys == ["database","generation","login","request_id","site","subject"]
                    and (.site | test("\\A[a-z][a-z0-9_-]{0,63}\\z")) and (.database | schema)
                    and (.login | login) and (.request_id | digest)
                    and (.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
                 end)
    ' <<< "$raw" || return 3
)

function lemper_panel_db_authority() {
    local tree="$1" subject="$2" claims
    claims=$(lemper_panel_apps_authorized "$tree" "$subject") || return "$?"
    lemper_hosting_root >/dev/null || return 1
    jq -e '(.login | type == "string") and (.uid | type == "number" and . > 0) and
        (.resources | type == "array")' <<< "$claims" >/dev/null || return 1
    printf '%s\n' "$claims"
}

function lemper_panel_db_managed() {
    local root="$1" kind="$2" name="$3" owner="$4" uid="$5" file row
    lemper_load_module services/hosting/sites || return 1
    file="$root/database-claims/$kind.$name.conf"
    [[ -e "$file" && ! -L "$file" ]] || return 1
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "$row" == "$kind $name $owner $uid active" ]]
}

function lemper_panel_db_resources() {
    local login="$1" uid="$2" root rows kind name state managed
    root=$(lemper_hosting_root) || return 1
    if [[ ! -d "$root/database-claims" ]] ||
        [[ ! -d "${LEMPER_SITE_STATE_DIR:-/etc/lemper/sites}" ]] ||
        [[ ! -d "${LEMPER_HOSTING_TREE:-}/etc/lemper/vhost.d" ]]; then
        printf '[]\n'
        return 0
    fi
    rows=$(lemper_hosting_database_claims "$login" "$uid" "$root") || return 1
    while read -r kind name state; do
        if [[ "$kind" != database && "$kind" != login ]] ||
            [[ "$state" != active && "$state" != pending ]]; then
            continue
        fi
        managed=false
        if lemper_panel_db_managed "$root" "$kind" "$name" "$login" "$uid"; then managed=true; fi
        printf '%s\t%s\t%s\t%s\n' "$kind" "$name" "$state" "$managed"
    done <<< "$rows" | jq -Rse 'split("\n") | map(select(length > 0) | split("\t") |
        {kind:.[0], name:.[1], state:.[2], managed:(.[3] == "true")}) | sort_by(.kind, .name)'
}

# Read live schema bytes for the local catalog. Sizes are optional metadata:
# a stopped or unavailable MariaDB service leaves them unknown without hiding
# the resource list or accepting a malformed row.
function lemper_panel_db_sizes() (
    set -o pipefail
    local rows
    declare -F lemper_hosting_database_sql >/dev/null ||
        lemper_load_module services/hosting/database || return 1
    rows=$(lemper_hosting_database_sql -e "
        SELECT s.SCHEMA_NAME, CAST(COALESCE(SUM(t.DATA_LENGTH + t.INDEX_LENGTH), 0) AS UNSIGNED)
        FROM information_schema.SCHEMATA s
        LEFT JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = s.SCHEMA_NAME
        WHERE s.SCHEMA_NAME NOT IN ('mysql','information_schema','performance_schema','sys')
          AND s.SCHEMA_NAME REGEXP BINARY '^[A-Za-z_][A-Za-z0-9_]{0,63}$'
        GROUP BY s.SCHEMA_NAME;") || return 1
    [[ -n "$rows" ]] || { printf '{}\n'; return 0; }
    jq -nRc '
        reduce inputs as $line ({};
            ($line | split("\t")) as $row
            | if ($row | length) == 2 and
                 ($row[0] | test("\\A[A-Za-z_][A-Za-z0-9_]{0,63}\\z")) and
                 ($row[1] | test("\\A[0-9]{1,16}\\z")) and (($row[1] | tonumber) <= 9007199254740991)
              then .[$row[0]] = ($row[1] | tonumber)
              else error("invalid database size row") end)
    ' <<< "$rows"
)

function lemper_panel_db_catalog() {
    local tree="$1" subject="$2" state_dir="$3" installation="$4"
    local claims sites rotate_sites delete_sites login_delete_sites export_sites restore_sites recovery_points
    local login uid resources sizes
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.create") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    rotate_sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.rotate") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    delete_sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.delete") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    login_delete_sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.login.delete") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    export_sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.export") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    restore_sites=$(jq -c '[.resources[] | select(.kind == "site" and
        (.actions | index("site.database.restore") != null)) |
        {id, name:.key, generation}] | sort_by(.id)' <<< "$claims") || return 1
    login=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    resources=$(lemper_panel_db_resources "$login" "$uid") || return 1
    sizes=$(lemper_panel_db_sizes 2>/dev/null) || sizes='{}'
    resources=$(jq -c --argjson sizes "$sizes" '
        map(if .kind == "database" and ($sizes[.name] | type == "number")
            then . + {bytes:$sizes[.name]} else . end)
    ' <<< "$resources") || return 1
    recovery_points=$(lemper_panel_db_recovery_points "$tree" "$claims" "$subject" "$state_dir" \
        "$installation") || return 1
    jq -nc --argjson sites "$sites" --argjson rotate_sites "$rotate_sites" \
        --argjson delete_sites "$delete_sites" --argjson login_delete_sites "$login_delete_sites" \
        --argjson export_sites "$export_sites" --argjson restore_sites "$restore_sites" \
        --argjson recovery_points "$recovery_points" --argjson resources "$resources" \
        '{sites:$sites, rotate_sites:$rotate_sites, delete_sites:$delete_sites,
          login_delete_sites:$login_delete_sites, export_sites:$export_sites,
          restore_sites:$restore_sites, recovery_points:$recovery_points, resources:$resources}'
}

function lemper_panel_db_password() {
    local password
    password=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-32) &&
        [[ ${#password} -eq 32 ]] || return 1
    printf '%s\n' "$password"
}

function lemper_panel_db_note() (
    local file="$1" request="$2" password="$3" state="$4" scratch
    scratch=$(mktemp "${file%/*}/.receipt.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson request "$request" --arg password "$password" --arg state "$state" \
        '{request:$request, password:$password, state:$state}' > "$scratch" &&
        sync -- "$scratch" && mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_db_receipt() {
    local file="$1" request="$2" saved state password
    [[ -e "$file" || -L "$file" ]] || return 2
    lemper_panel_publication_private_file "$file" && [[ "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    saved=$(jq -ces 'select(length == 1) | .[0] | select(type == "object" and
        (.state == "pending" or .state == "applied") and
        (.request | type == "object") and (.password | type == "string"))' "$file") || return 1
    jq -e --argjson request "$request" '.request == $request' <<< "$saved" >/dev/null || return 4
    state=$(jq -er .state <<< "$saved") && password=$(jq -er .password <<< "$saved") || return 1
    printf '%s\n%s\n' "$state" "$password"
}

function lemper_panel_db_created() {
    local owner="$1" uid="$2" database="$3" login="$4" root rows
    root=$(lemper_hosting_root) || return 1
    rows=$(lemper_hosting_database_claims "$owner" "$uid" "$root") || return 1
    grep -Fxq "database $database active" <<< "$rows" && grep -Fxq "login $login active" <<< "$rows"
}

function lemper_panel_db_create() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id database login claims grant owner uid domain site_root hosting_root password directory receipt saved state rc
    local claims_rows
    local -A live=()
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && database=$(jq -er .database <<< "$request") &&
        login=$(jq -er .login <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.create") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key database "$database" && [[ "$database" == "${database,,}" ]] &&
        lemper_hosting_database_key login "$login" || return 3
    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/$request_id.json"
    rc=0
    saved=$(lemper_panel_db_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state="${saved%%$'\n'*}" && password="${saved#*$'\n'}" || return 1
    else
        state=""
    fi
    if [[ -z "$state" ]]; then
        # A new request reserves both capacity slots before any mutation.
        # A matching pending claim from an interrupted earlier attempt is
        # already accounted for, so let the driver reconcile it.
        claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || claims_rows=''
        if ! grep -Fxq "database $database pending" <<< "$claims_rows" ||
            ! grep -Fxq "login $login pending" <<< "$claims_rows"; then
            if lemper_hosting_database_capacity "$owner" "$uid" 1 1 "$hosting_root"; then :; else
                rc=$?
                [[ "$rc" != 4 ]] || return 6
                return "$rc"
            fi
        fi
        password=$(lemper_panel_db_password) || return 1
        lemper_panel_db_note "$receipt" "$request" "$password" pending || return 1
        state=pending
    fi
    if [[ "$state" == pending ]]; then
        if ! lemper_panel_db_created "$owner" "$uid" "$database" "$login"; then
            lemper_hosting_database_catalog live || return 1
            if [[ -n "${live[database $database]:-}" || -n "${live[login $login]:-}" ]]; then
                return 4
            fi
            LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_provision "$owner" "$database" "$login" "$password" pair || return 4
        fi
        lemper_panel_db_note "$receipt" "$request" "$password" applied || return 1
    fi
    jq -nc --arg database "$database" --arg login "$login" --arg request_id "$request_id" \
        --arg password "$password" '{database:$database,login:$login,request_id:$request_id,state:"applied",password:$password}'
}

function lemper_panel_db_rotate() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id login claims grant owner uid domain site_root hosting_root password directory receipt saved state rc claims_rows
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && login=$(jq -er .login <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.rotate") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key login "$login" || return 3
    claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
    grep -Fxq "login $login active" <<< "$claims_rows" || return 4
    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/rotate-$request_id.json"
    rc=0
    saved=$(lemper_panel_db_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state="${saved%%$'\n'*}" && password="${saved#*$'\n'}" || return 1
    else
        state=""
    fi
    if [[ -z "$state" ]]; then
        password=$(lemper_panel_db_password) || return 1
        lemper_panel_db_note "$receipt" "$request" "$password" pending || return 1
        state=pending
    fi
    if [[ "$state" == pending ]]; then
        LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_password "$owner" "$login" "$password" || return 4
        lemper_panel_db_note "$receipt" "$request" "$password" applied || return 1
    fi
    jq -nc --arg login "$login" --arg request_id "$request_id" \
        --arg password "$password" '{login:$login,request_id:$request_id,state:"applied",password:$password}'
}

function lemper_panel_db_delete_note() (
    local file="$1" request="$2" state="$3" scratch
    scratch=$(mktemp "${file%/*}/.receipt.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson request "$request" --arg state "$state" '{request:$request,state:$state}' > "$scratch" &&
        chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_db_delete_receipt() {
    local file="$1" request="$2" saved state
    [[ -e "$file" || -L "$file" ]] || return 2
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
        [[ "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    saved=$(jq -ces 'select(length == 1) | .[0] | select(type == "object" and
        (.state == "pending" or .state == "applied") and (.request | type == "object"))' "$file") || return 1
    jq -e --argjson request "$request" '.request == $request' <<< "$saved" >/dev/null || return 4
    jq -er .state <<< "$saved"
}

# Delete exactly one panel-managed schema. The claim file is removed only after
# the live catalog confirms the schema is gone, so an interrupted drop can be
# resumed without applying the request to a different database.
function lemper_panel_db_delete() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id database claims grant owner uid domain site_root hosting_root
    local directory receipt saved state rc claims_rows count
    local -A live=()
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && database=$(jq -er .database <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.delete") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key database "$database" && [[ "$database" == "${database,,}" ]] || return 3

    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/delete-$request_id.json"
    rc=0
    saved=$(lemper_panel_db_delete_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state="$saved"
    else
        state=""
    fi

    if [[ -z "$state" ]]; then
        lemper_panel_db_managed "$hosting_root" database "$database" "$owner" "$uid" || return 4
        claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
        count=$(grep -Fxc "database $database active" <<< "$claims_rows" || true)
        # A registered site's DATABASE and its legacy vhost add another claim.
        # Refuse those bindings instead of deleting data the site still owns.
        [[ "$count" == 1 ]] || return 4
        lemper_hosting_database_catalog live || return 1
        [[ -n "${live[database $database]:-}" ]] || return 4
        lemper_panel_db_delete_note "$receipt" "$request" pending || return 1
        state=pending
    fi

    if [[ "$state" == pending ]]; then
        lemper_hosting_database_drop "$owner" "$database" || return 4
        lemper_panel_db_delete_note "$receipt" "$request" applied || return 1
    fi
    jq -nc --arg database "$database" --arg request_id "$request_id" \
        '{database:$database,request_id:$request_id,state:"applied"}'
}

# Delete exactly one active panel-managed login. The host driver refuses a
# login with privilege on a live schema, so the action cannot strand a site.
function lemper_panel_db_login_delete() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id login claims grant owner uid domain site_root hosting_root
    local directory receipt saved state rc claims_rows count
    local -A live=()
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && login=$(jq -er .login <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.login.delete") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key login "$login" && [[ "$login" != root && "$login" != lemper ]] || return 3

    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/login-delete-$request_id.json"
    rc=0
    saved=$(lemper_panel_db_delete_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state="$saved"
    else
        state=""
    fi

    if [[ -z "$state" ]]; then
        lemper_panel_db_managed "$hosting_root" login "$login" "$owner" "$uid" || return 4
        claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
        count=$(grep -Fxc "login $login active" <<< "$claims_rows" || true)
        # A registered site's legacy vhost login adds another claim.
        [[ "$count" == 1 ]] || return 4
        lemper_hosting_database_catalog live || return 1
        [[ -n "${live[login $login]:-}" ]] || return 4
        lemper_panel_db_delete_note "$receipt" "$request" pending || return 1
        state=pending
    fi

    if [[ "$state" == pending ]]; then
        lemper_hosting_database_login_drop "$owner" "$login" || return 4
        lemper_panel_db_delete_note "$receipt" "$request" applied || return 1
    fi
    jq -nc --arg login "$login" --arg request_id "$request_id" \
        '{login:$login,request_id:$request_id,state:"applied"}'
}

function lemper_panel_db_export_note() (
    local file="$1" request="$2" state="$3" staging="$4" digest="$5" bytes="$6" scratch
    scratch=$(mktemp "${file%/*}/.receipt.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson request "$request" --arg state "$state" --arg staging "$staging" \
        --arg digest "$digest" --argjson bytes "$bytes" \
        '{request:$request, state:$state, staging:$staging, sha256:$digest, bytes:$bytes}' > "$scratch" &&
        chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_db_export_receipt() {
    local file="$1" request="$2" saved
    [[ -e "$file" || -L "$file" ]] || return 2
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
        [[ "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    saved=$(jq -ces '
        select(length == 1) | .[0]
        | select(type == "object" and
            (.state == "pending" or .state == "applied") and
            (.request | type == "object") and
            (.staging | type == "string" and
                test("\\A[0-9a-f]{64}/[0-9a-f]{32}/database[.]sql[.]gz\\z")) and
            (.sha256 | type == "string" and test("\\A(?:[0-9a-f]{64})?\\z")) and
            (.bytes | type == "number" and floor == . and . >= 0 and . <= 9007199254740991) and
            (if .state == "applied" then
                (.sha256 | test("\\A[0-9a-f]{64}\\z")) and .bytes > 0
             else .sha256 == "" and .bytes == 0 end))
    ' "$file") || return 1
    jq -e --argjson request "$request" '.request == $request' <<< "$saved" >/dev/null || return 4
    jq -cS . <<< "$saved"
}

function lemper_panel_db_export_present() {
    local file="$1" digest="$2" bytes="$3"
    [[ "$digest" =~ ^[0-9a-f]{64}$ && "$bytes" =~ ^[1-9][0-9]{0,15}$ ]] || return 1
    [[ -f "$file" && ! -L "$file" ]] || return 1
    [[ "$(stat -c '%u:%g:%a:%s' -- "$file")" == "0:0:600:$bytes" ]]
}

function lemper_panel_db_export_artifact() {
    local file="$1" digest="$2" bytes="$3" actual
    lemper_panel_db_export_present "$file" "$digest" "$bytes" || return 1
    actual=$(sha256sum -- "$file") || return 1
    [[ "${actual%% *}" == "$digest" ]]
}

# List applied exports that still have a private archive and a current site
# grant. Only the newest bounded set is inspected so a catalog request cannot
# grow without limit. Actions verify the digest again before use.
function lemper_panel_db_recovery_points() (
    set -o pipefail
    local tree="$1" claims="$2" subject="$3" state_dir="$4" installation="$5"
    local directory="$state_dir/database/$installation" file request saved point request_id site generation database
    local state staging digest bytes download restore site_name
    [[ -d "$directory" && ! -L "$directory" ]] || { printf '[]\n'; return 0; }
    lemper_directory_trusted "$directory" || return 1
    {
        while IFS=$'\t' read -r file; do
            [[ "${file##*/}" =~ ^export-([0-9a-f]{32})[.]json$ ]] || continue
            request=$(jq -ces --arg subject "$subject" '
                select(length == 1) | .[0] | select(type == "object" and (.request | type == "object") and
                    .request.subject == $subject) | .request
            ' "$file") || continue
            request_id=$(jq -er .request_id <<< "$request") || continue
            [[ "${file##*/}" == "export-$request_id.json" ]] || continue
            saved=$(lemper_panel_db_export_receipt "$file" "$request") || continue
            state=$(jq -er .state <<< "$saved") && [[ "$state" == applied ]] || continue
            site=$(jq -er .site <<< "$request") || continue
            generation=$(jq -er .generation <<< "$request") || continue
            database=$(jq -er .database <<< "$request") || continue
            staging=$(jq -er .staging <<< "$saved") || continue
            digest=$(jq -er .sha256 <<< "$saved") || continue
            bytes=$(jq -er .bytes <<< "$saved") || continue
            [[ "$staging" == "$installation/$request_id/database.sql.gz" ]] || continue
            lemper_panel_db_export_present "$tree/var/lib/lemper-panel-exports/$staging" "$digest" "$bytes" || continue
            point=$(jq -c --arg site "$site" --argjson generation "$generation" '
                .resources[] | select(.kind == "site" and .id == $site and .generation == $generation) |
                {site_name:.key, download:(.actions | index("site.database.download") != null),
                 restore:(.actions | index("site.database.restore") != null)} |
                select(.download or .restore)
            ' <<< "$claims") || continue
            [[ -n "$point" ]] || continue
            IFS=$'\t' read -r site_name download restore < \
                <(jq -er '[.site_name, .download, .restore] | @tsv' <<< "$point") || continue
            jq -nc --arg site "$site" --arg site_name "$site_name" --argjson generation "$generation" \
                --arg request_id "$request_id" \
                --arg database "$database" --arg sha256 "$digest" --argjson bytes "$bytes" \
                --argjson download "$download" --argjson restore "$restore" \
                '{site:$site, site_name:$site_name, generation:$generation, request_id:$request_id, database:$database,
                  sha256:$sha256, bytes:$bytes, download:$download, restore:$restore}'
        done < <(find "$directory" -maxdepth 1 -type f -name 'export-*.json' -printf '%T@\t%p\n' |
            sort -t $'\t' -k1,1nr -k2,2r | awk -F '\t' 'NR <= 32 { print $2 }')
    } | jq -s '.'
)

# Export exactly one active panel-managed schema to a root-only staging tree.
# No browser response contains the archive or a host path; a later reviewed
# handoff can consume the private receipt and staged digest.
function lemper_panel_db_export() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id database claims grant owner uid domain site_root hosting_root
    local directory receipt saved state staging digest bytes rc export_root target facts download restore
    local -A live=()
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && database=$(jq -er .database <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.export") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    download=$(jq -r --arg site "$site" --argjson generation "$generation" '
        [.resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.download") != null))] | length > 0
    ' <<< "$claims") || return 1
    restore=$(jq -r --arg site "$site" --argjson generation "$generation" '
        [.resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.restore") != null))] | length > 0
    ' <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key database "$database" && [[ "$database" == "${database,,}" ]] || return 3

    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/export-$request_id.json"
    rc=0
    saved=$(lemper_panel_db_export_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state=$(jq -er .state <<< "$saved") && staging=$(jq -er .staging <<< "$saved") &&
            digest=$(jq -er .sha256 <<< "$saved") && bytes=$(jq -er .bytes <<< "$saved") || return 1
        [[ "$staging" == "$installation/$request_id/database.sql.gz" ]] || return 4
        target="$tree/var/lib/lemper-panel-exports/$staging"
        if [[ "$state" == applied ]] && lemper_panel_db_export_artifact "$target" "$digest" "$bytes"; then
            jq -nc --arg database "$database" --arg request_id "$request_id" --arg staging "$staging" \
                --arg sha256 "$digest" --argjson bytes "$bytes" --argjson download "$download" \
                --argjson restore "$restore" \
                '{database:$database, request_id:$request_id, state:"applied", staging:$staging,
                  sha256:$sha256, bytes:$bytes, download:$download, restore:$restore}'
            return 0
        fi
        state=""
    else
        state=""
    fi

    if [[ -z "$state" ]]; then
        lemper_panel_db_managed "$hosting_root" database "$database" "$owner" "$uid" || return 4
        lemper_hosting_database_catalog live || return 1
        [[ -n "${live[database $database]:-}" ]] || return 4
        staging="$installation/$request_id/database.sql.gz"
        lemper_panel_db_export_note "$receipt" "$request" pending "$staging" "" 0 || return 1
        state=pending
    fi

    export_root="$tree/var/lib/lemper-panel-exports"
    [[ -d "$export_root" ]] || lemper_exec install -d -m 0700 -o 0 -g 0 -- "$export_root" || return 1
    lemper_directory_trusted "$export_root" &&
        [[ "$(stat -c '%u:%g:%a' -- "$export_root")" == 0:0:700 ]] || return 1
    target="$export_root/$staging"
    if [[ -e "$target" || -L "$target" ]]; then
        lemper_directory_trusted "${target%/*}" &&
            lemper_exec rm -rf --one-file-system -- "${target%/*}" || return 1
    fi
    lemper_exec install -d -m 0700 -o 0 -g 0 -- "${target%/*}" || return 1
    rc=0
    facts=$(LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_export "$owner" "$database" "$target") || rc=$?
    [[ "$rc" == 0 ]] || return "$rc"
    IFS=$'\t' read -r digest bytes <<< "$facts" || return 1
    lemper_panel_db_export_artifact "$target" "$digest" "$bytes" || return 4
    lemper_panel_db_export_note "$receipt" "$request" applied "$staging" "$digest" "$bytes" || return 1
    jq -nc --arg database "$database" --arg request_id "$request_id" --arg staging "$staging" \
        --arg sha256 "$digest" --argjson bytes "$bytes" --argjson download "$download" \
        --argjson restore "$restore" \
        '{database:$database, request_id:$request_id, state:"applied", staging:$staging,
          sha256:$sha256, bytes:$bytes, download:$download, restore:$restore}'
}

# Resolve an applied export receipt for a current site grant. This only returns
# metadata; the root gateway opens and verifies the archive before streaming.
function lemper_panel_db_download() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id database claims grant owner uid domain site_root
    local directory receipt saved state staging digest bytes rc
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && database=$(jq -er .database <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.download") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key database "$database" && [[ "$database" == "${database,,}" ]] || return 3

    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && [[ -d "$directory" ]] &&
        lemper_directory_trusted "$directory" || return 4
    receipt="$directory/export-$request_id.json"
    rc=0
    saved=$(lemper_panel_db_export_receipt "$receipt" "$request") || rc=$?
    [[ "$rc" == 0 ]] || return 4
    state=$(jq -er .state <<< "$saved") && staging=$(jq -er .staging <<< "$saved") &&
        digest=$(jq -er .sha256 <<< "$saved") && bytes=$(jq -er .bytes <<< "$saved") || return 1
    [[ "$state" == applied && "$staging" == "$installation/$request_id/database.sql.gz" ]] || return 4
    lemper_panel_db_export_artifact "$tree/var/lib/lemper-panel-exports/$staging" "$digest" "$bytes" || return 4
    jq -nc --arg database "$database" --arg request_id "$request_id" --arg staging "$staging" \
        --arg sha256 "$digest" --argjson bytes "$bytes" \
        '{database:$database, request_id:$request_id, state:"applied", staging:$staging,
          sha256:$sha256, bytes:$bytes}'
}

function lemper_panel_db_restore_note() (
    local file="$1" request="$2" target="$3" state="$4" tables="$5" scratch
    scratch=$(mktemp "${file%/*}/.receipt.XXXXXXXX") || return 1
    trap 'rm -f -- "$scratch"' EXIT
    jq -nc --argjson request "$request" --arg target "$target" --arg state "$state" \
        --argjson tables "$tables" '{request:$request, target:$target, state:$state, tables:$tables}' > "$scratch" &&
        chmod 0600 -- "$scratch" && sync -- "$scratch" &&
        mv -Tf -- "$scratch" "$file" && sync -- "${file%/*}"
)

function lemper_panel_db_restore_receipt() {
    local file="$1" request="$2" saved
    [[ -e "$file" || -L "$file" ]] || return 2
    lemper_directory_trusted "${file%/*}" && lemper_panel_publication_private_file "$file" &&
        [[ "$(stat -c %s -- "$file")" -le 2048 ]] || return 1
    saved=$(jq -ces 'select(length == 1) | .[0] | select(type == "object" and
        (.state == "pending" or .state == "applied") and (.request | type == "object") and
        (.target | type == "string") and (.tables | type == "number" and . >= 0 and floor == .))' "$file") || return 1
    jq -e --argjson request "$request" '.request == $request' <<< "$saved" >/dev/null || return 4
    jq -cS . <<< "$saved"
}

# Restore one applied export receipt into a new isolated managed schema. The
# target is derived from the restore request, carries no login and consumes one
# database slot. The source archive is verified again on every replay.
function lemper_panel_db_restore() {
    local tree="$1" subject="$2" request="$3" state_dir="$4" installation="$5"
    local site generation request_id source_request_id database claims grant owner uid domain site_root hosting_root
    local directory receipt saved state target source_receipt export_request export_state staging digest bytes rc
    local claims_rows tables live_tables
    local -A live=()
    site=$(jq -er .site <<< "$request") && generation=$(jq -er .generation <<< "$request") &&
        request_id=$(jq -er .request_id <<< "$request") && database=$(jq -er .database <<< "$request") &&
        source_request_id=$(jq -er .source_request_id <<< "$request") || return 3
    claims=$(lemper_panel_db_authority "$tree" "$subject") || return "$?"
    grant=$(jq -ce --arg site "$site" --argjson generation "$generation" '
        .resources[] | select(.kind == "site" and .id == $site and .generation == $generation and
            (.actions | index("site.database.restore") != null)) |
        {domain:.key, root}
    ' <<< "$claims") || return 3
    IFS=$'\t' read -r domain site_root < <(jq -er '[.domain,.root] | @tsv' <<< "$grant") || return 1
    owner=$(jq -er .login <<< "$claims") && uid=$(jq -er .uid <<< "$claims") || return 1
    hosting_root=$(lemper_hosting_root) || return 1
    lemper_panel_publication_account "$owner" "$uid" >/dev/null &&
        lemper_panel_publication_site "$domain" "$owner" "$uid" "$site_root" "$tree" >/dev/null || return 3
    lemper_hosting_database_key database "$database" && [[ "$database" == "${database,,}" ]] || return 3
    target="lemper_restore_$request_id"
    lemper_hosting_database_key database "$target" || return 1

    directory="$state_dir/database/$installation"
    lemper_directory_trusted "$state_dir" && install -d -m 0700 -- "$directory" &&
        lemper_directory_trusted "$directory" || return 1
    receipt="$directory/restore-$request_id.json"

    source_receipt="$directory/export-$source_request_id.json"
    export_request=$(jq -nc --arg subject "$subject" --arg site "$site" --argjson generation "$generation" \
        --arg request_id "$source_request_id" --arg database "$database" \
        '{subject:$subject, site:$site, generation:$generation, request_id:$request_id, database:$database}')
    rc=0
    saved=$(lemper_panel_db_export_receipt "$source_receipt" "$export_request") || rc=$?
    [[ "$rc" == 0 ]] || return 4
    export_state=$(jq -er .state <<< "$saved") && staging=$(jq -er .staging <<< "$saved") &&
        digest=$(jq -er .sha256 <<< "$saved") && bytes=$(jq -er .bytes <<< "$saved") || return 1
    [[ "$export_state" == applied && "$staging" == "$installation/$source_request_id/database.sql.gz" ]] || return 4
    lemper_panel_db_export_artifact "$tree/var/lib/lemper-panel-exports/$staging" "$digest" "$bytes" || return 4

    rc=0
    saved=$(lemper_panel_db_restore_receipt "$receipt" "$request") || rc=$?
    if [[ "$rc" != 2 ]]; then
        [[ "$rc" == 0 ]] || return "$rc"
        state=$(jq -er .state <<< "$saved") && target=$(jq -er .target <<< "$saved") &&
            tables=$(jq -er .tables <<< "$saved") || return 1
        [[ "$target" == "lemper_restore_$request_id" ]] || return 4
        if [[ "$state" == applied ]]; then
            lemper_panel_db_managed "$hosting_root" database "$target" "$owner" "$uid" || return 4
            live_tables=$(LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_sql -e \
                "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$target';") || return 4
            [[ "$live_tables" == "$tables" ]] || return 4
            jq -nc --arg database "$database" --arg request_id "$request_id" \
                --arg source_request_id "$source_request_id" --arg target "$target" \
                --argjson tables "$tables" --argjson bytes "$bytes" \
                '{database:$database, request_id:$request_id, source_request_id:$source_request_id,
                  target:$target, state:"applied", tables:$tables, bytes:$bytes}'
            return 0
        fi
    else
        state=""
    fi

    if [[ -z "$state" ]]; then
        claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
        if ! grep -Fxq "database $target active" <<< "$claims_rows" &&
            ! grep -Fxq "database $target pending" <<< "$claims_rows"; then
            if LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_capacity "$owner" "$uid" 1 0 "$hosting_root"; then :; else
                rc=$?
                [[ "$rc" != 4 ]] || return 6
                return "$rc"
            fi
        fi
        lemper_panel_db_restore_note "$receipt" "$request" "$target" pending 0 || return 1
        state=pending
    fi

    if [[ "$state" == pending ]]; then
        if ! lemper_panel_db_managed "$hosting_root" database "$target" "$owner" "$uid"; then
            claims_rows=$(lemper_hosting_database_claims "$owner" "$uid" "$hosting_root") || return 1
            if grep -Fxq "database $target pending" <<< "$claims_rows"; then
                if LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_catalog live &&
                    [[ -n "${live[database $target]:-}" ]]; then
                    LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_reconcile "$owner" database "$target" confirm-db || return 4
                else
                    LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_provision "$owner" "$target" "" "" database || return 4
                fi
            else
                LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_catalog live || return 1
                [[ -z "${live[database $target]:-}" ]] || return 4
                LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_provision "$owner" "$target" "" "" database || return 4
            fi
        fi
        rc=0
        tables=$(LEMPER_HOSTING_DB_PANEL=true lemper_hosting_database_restore \
            "$owner" "$target" "$database" "$tree/var/lib/lemper-panel-exports/$staging" "$digest" "$bytes") || rc=$?
        [[ "$rc" == 0 ]] || return "$rc"
        [[ "$tables" =~ ^[0-9]{1,7}$ ]] || return 1
        lemper_panel_db_restore_note "$receipt" "$request" "$target" applied "$tables" || return 1
    fi
    jq -nc --arg database "$database" --arg request_id "$request_id" \
        --arg source_request_id "$source_request_id" --arg target "$target" \
        --argjson tables "$tables" --argjson bytes "$bytes" \
        '{database:$database, request_id:$request_id, source_request_id:$source_request_id,
          target:$target, state:"applied", tables:$tables, bytes:$bytes}'
}

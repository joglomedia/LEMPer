#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Hosting Database Limits                                       |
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


function lemper_hosting_database_key() {
    local LC_ALL=C
    case "$1" in
        database) [[ "$2" =~ ^[A-Za-z_][A-Za-z0-9_]{0,63}$ ]] ;;
        login) [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$ && "$2" != root && "$2" != lemper ]] ;;
        *) return 1 ;;
    esac
}

# Always address the local catalog. CLI and panel use the same root credential
# without reading password hashes or including credentials in arguments.
function lemper_hosting_database_sql() (
    set +x
    local password="${MYSQL_ROOT_PASSWORD:-}" client tree="${LEMPER_HOSTING_TREE:-}"
    if [[ "${LEMPER_HOSTING_DB_PANEL:-false}" == true ]]; then
        password=$(lemper_panel_host_profile_value "$tree" MYSQL_ROOT_PASSWORD '') || return 1
    fi
    client=$(command -v mariadb || command -v mysql) || {
        error "Local MariaDB is required to verify managed database capacity."; return 1;
    }
    MYSQL_PWD="$password" "$client" --no-defaults --protocol=socket -u root --batch --skip-column-names --raw "$@" 2>/dev/null || {
        error "The local MariaDB operation could not be verified."; return 1;
    }
)

function lemper_hosting_database_catalog() {
    local -n catalog_result="$1"
    local rows kind name
    rows=$(lemper_hosting_database_sql -e "
        SELECT 'database', SCHEMA_NAME FROM information_schema.SCHEMATA
          WHERE SCHEMA_NAME REGEXP BINARY '^[A-Za-z_][A-Za-z0-9_]{0,63}$'
        UNION ALL SELECT 'login', User FROM mysql.user
          WHERE Host='localhost' AND User REGEXP BINARY '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$';") || return 1
    [[ -n "$rows" ]] || return 1
    while IFS=$'\t' read -r kind name; do
        if [[ "$kind" == login && ( "$name" == root || "$name" == lemper ) ]]; then continue; fi
        lemper_hosting_database_key "$kind" "$name" || return 1
        # shellcheck disable=SC2034 # Writes to the caller's associative array.
        catalog_result["$kind $name"]=1
    done <<< "$rows"
}

function lemper_hosting_database_record() {
    local file="$1" row kind name owner uid phase
    lemper_hosting_site_file "$file" || return 1
    row=$(< "$file") || return 1
    read -r kind name owner uid phase <<< "$row" || return 1
    lemper_hosting_database_key "$kind" "$name" && is_valid_username "$owner" &&
        [[ "$owner" != root && "$uid" =~ ^[1-9][0-9]{0,9}$ && "$phase" =~ ^(active|pending)$ &&
           "$row" == "$kind $name $owner $uid $phase" && "${file##*/}" == "$kind.$name.conf" ]] || return 1
    printf '%s\n' "$row"
}

function lemper_hosting_database_claims() {
    local user="$1" uid="$2" root="$3" adopting="${4:-}" tree="${LEMPER_HOSTING_TREE:-}"
    local states="${LEMPER_SITE_STATE_DIR:-${LEMPER_HOSTING_TREE:-}/etc/lemper/sites}"
    local legacy="$tree/etc/lemper/vhost.d" file row kind name owner recorded_uid phase domain db login claimed
    local -a site_files=("$states"/*.conf)
    lemper_load_module services/hosting/sites &&
        lemper_directory_trusted "$root/database-claims" && lemper_directory_trusted "$states" &&
        lemper_directory_trusted "$legacy" || return 1
    for file in "$root/database-claims"/*.conf; do
        [[ -e "$file" || -L "$file" ]] || continue
        row=$(lemper_hosting_database_record "$file") || return 1
        read -r kind name owner recorded_uid phase <<< "$row"
        [[ "$owner" == "$user" ]] || continue
        [[ "$recorded_uid" == "$uid" ]] || return 1
        printf '%s %s %s\n' "$kind" "$name" "$phase"
    done
    # Retained sites still own their database objects after vhost removal.
    if [[ -n "$adopting" ]]; then site_files+=("$states/$adopting.conf"); fi
    for file in "${site_files[@]}"; do
        domain="${file##*/}" domain="${domain%.conf}"
        db=''
        if [[ "$domain" != "$adopting" ]]; then
            [[ -e "$file" || -L "$file" ]] || continue
            core_is_valid_fqdn "$domain" && owner=$(lemper_hosting_site_owner "$domain") || return 1
            [[ "$owner" == "$user" ]] || continue
            db=$(awk -F= '$1 == "DATABASE" {print $2}' "$file") || return 1
        fi
        [[ -n "$db" || "$domain" == "$adopting" ]] || continue
        file="$legacy/$domain.conf"
        if [[ -e "$file" || -L "$file" ]]; then
            lemper_hosting_site_file "$file" || return 1
            row=$(safe_parse_dotenv "$file" | awk -F '\t' '
                $1 == "APP_DB_USER" { login=$2; u++ }
                $1 == "APP_DB_NAME" { name=$2; n++ }
                END { if (u != 1 || n != 1) exit 1; print name "|" login }
            ') || return 1
            IFS='|' read -r claimed login <<< "$row" || return 1
            if [[ "$domain" == "$adopting" ]]; then db="$claimed"; fi
            [[ "$claimed" == "$db" ]] || return 1
            if [[ -n "$db" && -n "$login" ]]; then
                lemper_hosting_database_key login "$login" || return 1
                printf 'login %s active\n' "$login"
            fi
        fi
        if [[ -n "$db" ]]; then
            lemper_hosting_database_key database "$db" || return 1
            printf 'database %s active\n' "$db"
        fi
    done
}

function lemper_hosting_database_usage() {
    local user="$1" uid="$2" detail="${3:-false}" adopting="${4:-}" root claims kind name phase key
    local databases=0 pending_databases=0 users=0 pending_users=0
    local -A live=() owned=()
    local -a pending=()
    is_valid_username "$user" && [[ "$user" != root && "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    root=$(lemper_hosting_root) && lemper_load_module services/hosting/sites &&
        claims=$(lemper_hosting_database_claims "$user" "$uid" "$root" "$adopting") || return 1
    if [[ -n "$claims" ]]; then
        lemper_hosting_database_catalog live || return 1
        while read -r kind name phase; do
            key="$kind $name"
            if [[ -n "${live[$key]:-}" || "$phase" == pending ]]; then
                if [[ "${owned[$key]:-}" != pending ]]; then owned["$key"]="$phase"; fi
            fi
        done <<< "$claims"
    fi
    for key in "${!owned[@]}"; do
        case "${key%% *}:${owned[$key]}" in
            database:active) databases=$((databases + 1)) ;;
            database:pending) pending_databases=$((pending_databases + 1)) ;;
            login:active) users=$((users + 1)) ;;
            login:pending) pending_users=$((pending_users + 1)) ;;
        esac
        if [[ "${owned[$key]}" == pending ]]; then pending+=("$key"); fi
    done
    printf '%s %s %s %s\n' "$databases" "$pending_databases" "$users" "$pending_users"
    if [[ "$detail" == true && ${#pending[@]} -gt 0 ]]; then
        printf 'Reserved %s\n' "${pending[@]}" | LC_ALL=C sort
    fi
}

function lemper_hosting_database_capacity() {
    local user="$1" uid="$2" new_databases="$3" new_users="$4" root="$5"
    local adopting="${6:-}"
    local assignment="$root/assignments/$user.conf" row max_databases=0 max_users=0 used held users users_held
    local LEMPER_HOSTING_STATE=()
    lemper_load_module services/hosting/sites &&
        lemper_directory_trusted "$root/assignments" && lemper_directory_trusted "$root/plans" || return 1
    [[ -e "$assignment" || -L "$assignment" ]] || return 0
    lemper_hosting_site_file "$assignment" && lemper_hosting_state_read "$user" &&
        [[ "${LEMPER_HOSTING_STATE[2]}" == "$uid" && "${LEMPER_HOSTING_STATE[17]}" == active ]] || return 1
    lemper_hosting_site_file "$root/plans/${LEMPER_HOSTING_STATE[1]}.conf" &&
        row=$(lemper_hosting_plan_read "${LEMPER_HOSTING_STATE[1]}" resources) || return 1
    read -r _ _ _ _ _ _ max_databases max_users _ <<< "$row"
    if [[ -z "$adopting" ]]; then
        (( (new_databases && max_databases) || (new_users && max_users) )) || return 0
    else
        (( max_databases || max_users )) || return 0
    fi
    row=$(lemper_hosting_database_usage "$user" "$uid" false "$adopting") &&
        read -r used held users users_held <<< "$row" || return 1
    if (( max_databases && used + held + new_databases > max_databases )) &&
        [[ "$new_databases" != 0 || -n "$adopting" ]]; then
        error "Managed database limit reached for $user."
        return 4
    fi
    if (( max_users && users + users_held + new_users > max_users )) &&
        [[ "$new_users" != 0 || -n "$adopting" ]]; then
        error "Managed database user limit reached for $user."
        return 4
    fi
}

function lemper_hosting_database_write() {
    lemper_hosting_write "$1" "$2" && lemper_exec sync -- "$1" "${1%/*}"
}

# MariaDB may keep object grants after a database is dropped. Refuse to create
# a managed schema whose name would activate a pre-existing grant.
function lemper_hosting_database_unused_grants() {
    local schema="$1" grants
    lemper_hosting_database_key database "$schema" || return 1
    grants=$(lemper_hosting_database_sql -e "
        SELECT EXISTS (
            SELECT 1 FROM mysql.db WHERE '$schema' LIKE LOWER(Db)
            UNION ALL SELECT 1 FROM mysql.tables_priv WHERE LOWER(Db)='$schema'
            UNION ALL SELECT 1 FROM mysql.columns_priv WHERE LOWER(Db)='$schema'
            UNION ALL SELECT 1 FROM mysql.procs_priv WHERE LOWER(Db)='$schema'
        );") || return 1
    [[ "$grants" == 0 ]] || {
        error "Review existing grants for $schema before creating the managed database."; return 4;
    }
}

# The CLI and installers hold the core lock. Reserve both objects before the
# first DDL statement, then verify exact catalog entries before committing.
function lemper_hosting_database_provision() {
    local owner="$1" schema="$2" login="$3" password="$4" operation="$5"
    local uid root key kind name file row database_slots=0 login_slots=0 grant claims
    local -a targets=()
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites && lemper_load_module services/mariadb/database || return 1
    if [[ "$operation" == pair || "$operation" == login ]]; then targets+=("login $login"); fi
    if [[ "$operation" == pair || "$operation" == database ]]; then targets+=("database $schema"); fi
    [[ ${#targets[@]} -gt 0 ]] || return 1
    lemper_hosting_database_catalog live || return 1
    for key in "${targets[@]}"; do
        read -r kind name <<< "$key"
        lemper_hosting_database_key "$kind" "$name" || return 1
        if [[ "$kind" == database && "$name" != "${name,,}" ]]; then
            error "Use a lowercase name for a managed database."; return 1
        fi
        file="$root/database-claims/$kind.$name.conf"
        if [[ -n "${live[$key]:-}" ]]; then
            error "$kind $name already exists. Verify its ownership before reconciling a reservation."; return 4
        fi
        if [[ -e "$file" || -L "$file" ]]; then
            row=$(lemper_hosting_database_record "$file") &&
                [[ "$row" == "$key $owner $uid pending" ]] || return 4
        elif [[ "$kind" == database ]]; then
            database_slots=1
        else
            login_slots=1
        fi
    done
    if [[ "$operation" == database && -n "$login" ]]; then
        lemper_hosting_database_key login "$login" && [[ -n "${live[login $login]:-}" ]] || return 4
        file="$root/database-claims/login.$login.conf"
        if [[ -e "$file" || -L "$file" ]]; then
            row=$(lemper_hosting_database_record "$file") && [[ "$row" == "login $login $owner $uid active" ]] || return 4
        else
            claims=$(lemper_hosting_database_claims "$owner" "$uid" "$root") || return 1
            if ! grep -Fxq "login $login active" <<< "$claims"; then
                error "Create or reconcile that database user for this hosting account first."
                return 4
            fi
        fi
    fi
    lemper_hosting_database_capacity "$owner" "$uid" "$database_slots" "$login_slots" "$root" || return "$?"
    if [[ "$operation" != login ]]; then lemper_hosting_database_unused_grants "$schema" || return "$?"; fi
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would provision managed database resources for $owner."; return 0; fi
    if [[ "$operation" != database ]]; then
        [[ -n "$password" && "$password" != *$'\n'* && "$password" != *$'\r'* ]] || return 1
    fi
    for key in "${targets[@]}"; do
        lemper_hosting_database_write "$root/database-claims/${key/ /.}.conf" "$key $owner $uid pending" || return 1
    done
    if [[ "$operation" != database ]]; then
        printf '%s\n' "SET SESSION sql_mode='NO_BACKSLASH_ESCAPES';
            CREATE USER '$login'@'localhost' IDENTIFIED BY $(lemper_db_password_sql "$password");" |
            lemper_hosting_database_sql || return 1
    fi
    if [[ "$operation" != login ]]; then
        lemper_hosting_database_sql -e "CREATE DATABASE \`$schema\`;" || return 1
        if [[ -n "$login" ]]; then
            grant=$(lemper_db_grant_schema "$schema") &&
                lemper_hosting_database_sql -e "GRANT ALL PRIVILEGES ON \`$grant\`.* TO '$login'@'localhost';" || return 1
        fi
    fi
    live=()
    lemper_hosting_database_catalog live || return 1
    for key in "${targets[@]}"; do [[ -n "${live[$key]:-}" ]] || return 1; done
    for key in "${targets[@]}"; do
        lemper_hosting_database_write "$root/database-claims/${key/ /.}.conf" "$key $owner $uid active" || return 1
    done
    success "Managed database resources provisioned for $owner."
}

# Drop one active managed schema and release its claim. The caller records
# intent separately; this driver is safe to replay after an interrupted drop.
function lemper_hosting_database_drop() {
    local owner="$1" schema="$2" uid root file="" row
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] && lemper_hosting_database_key database "$schema" &&
        [[ "$schema" == "${schema,,}" ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites || return 1
    file="$root/database-claims/database.$schema.conf"
    if [[ -e "$file" || -L "$file" ]]; then
        row=$(lemper_hosting_database_record "$file") || return 1
        [[ "$row" == "database $schema $owner $uid active" ]] || return 4
    fi
    lemper_hosting_database_catalog live || return 1
    if [[ -n "${live[database $schema]:-}" ]]; then
        [[ -e "$file" && ! -L "$file" ]] || return 4
        if [[ "${DRYRUN:-false}" == true ]]; then info "Would delete managed database $schema."; return 0; fi
        lemper_hosting_database_sql -e "DROP DATABASE \`$schema\`;" || return 1
        live=()
        lemper_hosting_database_catalog live || return 1
        [[ -z "${live[database $schema]:-}" ]] || return 4
    elif [[ "${DRYRUN:-false}" == true ]]; then
        info "Would release the managed database claim for $schema."
        return 0
    fi
    if [[ -e "$file" || -L "$file" ]]; then
        lemper_exec rm -- "$file" && lemper_exec sync -- "${file%/*}" || return 1
    fi
}

# Export one active managed schema to an explicit root-private staging file.
# The caller has already resolved the site grant and owns the request receipt.
function lemper_hosting_database_export() (
    set +x
    local owner="$1" schema="$2" target="$3" uid root file row password="${MYSQL_ROOT_PASSWORD:-}"
    local client tool temporary digest bytes
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] && lemper_hosting_database_key database "$schema" &&
        [[ "$schema" == "${schema,,}" ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites || return 1
    file="$root/database-claims/database.$schema.conf"
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "$row" == "database $schema $owner $uid active" ]] || return 4
    lemper_hosting_database_catalog live || return 1
    [[ -n "${live[database $schema]:-}" ]] || return 4
    [[ "$target" == /* && "${target##*/}" == database.sql.gz && ! -e "$target" && ! -L "$target" ]] || return 1
    lemper_directory_trusted "${target%/*}" &&
        [[ "$(stat -c '%u:%g:%a' -- "${target%/*}")" == 0:0:700 ]] || return 1
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would export managed database $schema to private staging."
        return 0
    fi
    if [[ "${LEMPER_HOSTING_DB_PANEL:-false}" == true ]]; then
        password=$(lemper_panel_host_profile_value "${LEMPER_HOSTING_TREE:-}" MYSQL_ROOT_PASSWORD '') || return 1
    fi
    client=$(command -v mariadb || command -v mysql) || {
        error "The local MariaDB client is required to export a managed database."; return 1;
    }
    tool=$(command -v mariadb-dump || command -v mysqldump) || {
        error "mysqldump/mariadb-dump is required to export a managed database."; return 1;
    }
    # Fail before the dump when the local socket credential cannot be used.
    MYSQL_PWD="$password" "$client" --no-defaults --protocol=socket -u root \
        --batch --skip-column-names --raw -e 'SELECT 1' >/dev/null 2>&1 || {
        error "The local MariaDB export credential could not be verified."; return 1;
    }
    umask 077
    temporary=$(mktemp "${target%/*}/.database.XXXXXXXX") || return 1
    trap 'rm -f -- "$temporary"' EXIT
    set -o pipefail
    MYSQL_PWD="$password" "$tool" --no-defaults --protocol=socket -u root \
        --single-transaction --databases "$schema" | gzip > "$temporary" || {
        error "The managed database export failed; no archive was published."; return 1;
    }
    [[ -s "$temporary" ]] || { error "The managed database export was empty."; return 1; }
    chmod 0600 -- "$temporary" && sync -- "$temporary" &&
        lemper_exec mv -T -- "$temporary" "$target" && sync -- "${target%/*}" || return 1
    digest=$(sha256sum -- "$target") || return 1
    bytes=$(stat -c %s -- "$target") || return 1
    printf '%s\t%s\n' "${digest%% *}" "$bytes"
)

# Import one verified SQL gzip archive into an existing managed schema. The
# target is isolated: this driver creates no login or grant. The dump's
# source CREATE DATABASE and USE statements are rewritten to the target so a
# retry can replace the isolated copy without touching the live source.
function lemper_hosting_database_restore() (
    set +x
    local owner="$1" target="$2" source="$3" archive="$4" digest="$5" bytes="$6"
    local uid root file row claims count password client tables actual
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] &&
        lemper_hosting_database_key database "$target" && [[ "$target" == "${target,,}" ]] &&
        lemper_hosting_database_key database "$source" && [[ "$source" == "${source,,}" ]] &&
        [[ "$target" != "$source" ]] || return 1
    [[ "$archive" == /* && "${archive##*/}" == database.sql.gz && -f "$archive" && ! -L "$archive" ]] || return 1
    [[ "$digest" =~ ^[0-9a-f]{64}$ && "$bytes" =~ ^[1-9][0-9]{0,15}$ ]] || return 1
    [[ "$(stat -c '%u:%g:%a:%s' -- "$archive")" == "0:0:600:$bytes" ]] || return 1
    actual=$(sha256sum -- "$archive") || return 1
    [[ "${actual%% *}" == "$digest" ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites && lemper_load_module services/mariadb/database || return 1
    file="$root/database-claims/database.$target.conf"
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "$row" == "database $target $owner $uid active" ]] || return 4
    claims=$(lemper_hosting_database_claims "$owner" "$uid" "$root") || return 1
    count=$(grep -Fxc "database $target active" <<< "$claims" || true)
    [[ "$count" == 1 ]] || return 4
    lemper_hosting_database_catalog live || return 1
    [[ -n "${live[database $target]:-}" ]] || return 4
    password="${MYSQL_ROOT_PASSWORD:-}"
    if [[ "${LEMPER_HOSTING_DB_PANEL:-false}" == true ]]; then
        password=$(lemper_panel_host_profile_value "${LEMPER_HOSTING_TREE:-}" MYSQL_ROOT_PASSWORD '') || return 1
    fi
    client=$(command -v mariadb || command -v mysql) || {
        error "The local MariaDB client is required to restore a managed database."; return 1;
    }
    command -v gzip >/dev/null && command -v awk >/dev/null || return 1
    gzip -t -- "$archive" || { error "The staged database archive is not valid gzip."; return 1; }
    MYSQL_PWD="$password" "$client" --no-defaults --protocol=socket -u root \
        --batch --skip-column-names --raw -e 'SELECT 1' >/dev/null 2>&1 || {
        error "The local MariaDB restore credential could not be verified."; return 1;
    }
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would restore managed database $source into isolated schema $target."
        return 0
    fi
    MYSQL_PWD="$password" lemper_exec "$client" --no-defaults --protocol=socket -u root \
        --batch --skip-column-names --raw -e "DROP DATABASE IF EXISTS \`$target\`; CREATE DATABASE \`$target\`;" || return 1
    set -o pipefail
    gzip -dc -- "$archive" | awk -v src="\`$source\`" -v dst="\`$target\`" '
        index($0, "CREATE DATABASE ") == 1 { sub(src, dst); print; next }
        $0 == "USE " src ";" { print "USE " dst ";"; next }
        { print }
    ' | MYSQL_PWD="$password" lemper_exec "$client" --no-defaults --protocol=socket -u root \
        --binary-mode=1 --local-infile=0 --database="$target" --one-database="$target" || {
        error "The isolated database restore failed."; return 1;
    }
    tables=$(lemper_hosting_database_sql -e \
        "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$target';") || return 1
    [[ "$tables" =~ ^[0-9]{1,7}$ ]] || return 1
    printf '%s\n' "$tables"
)

# Replace one active managed schema with a verified archive. The caller has
# already retained a root-private rollback dump and holds the shared operation
# lock. The schema is dropped and recreated, so applications may see a brief
# interruption; the caller restores the rollback dump when the import fails.
function lemper_hosting_database_replace() (
    set +x
    local owner="$1" target="$2" source="$3" archive="$4" digest="$5" bytes="$6"
    local uid root file row claims count password client tables actual
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] &&
        lemper_hosting_database_key database "$target" && [[ "$target" == "${target,,}" ]] &&
        lemper_hosting_database_key database "$source" && [[ "$source" == "${source,,}" ]] || return 1
    [[ "$archive" == /* && "${archive##*/}" == database.sql.gz && -f "$archive" && ! -L "$archive" ]] || return 1
    [[ "$digest" =~ ^[0-9a-f]{64}$ && "$bytes" =~ ^[1-9][0-9]{0,15}$ ]] || return 1
    [[ "$(stat -c '%u:%g:%a:%s' -- "$archive")" == "0:0:600:$bytes" ]] || return 1
    actual=$(sha256sum -- "$archive") || return 1
    [[ "${actual%% *}" == "$digest" ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites && lemper_load_module services/mariadb/database || return 1
    file="$root/database-claims/database.$target.conf"
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "$row" == "database $target $owner $uid active" ]] || return 4
    claims=$(lemper_hosting_database_claims "$owner" "$uid" "$root") || return 1
    count=$(grep -Fxc "database $target active" <<< "$claims" || true)
    [[ "$count" == 1 ]] || return 4
    lemper_hosting_database_catalog live || return 1
    [[ -n "${live[database $target]:-}" ]] || return 4
    password="${MYSQL_ROOT_PASSWORD:-}"
    if [[ "${LEMPER_HOSTING_DB_PANEL:-false}" == true ]]; then
        password=$(lemper_panel_host_profile_value "${LEMPER_HOSTING_TREE:-}" MYSQL_ROOT_PASSWORD '') || return 1
    fi
    client=$(command -v mariadb || command -v mysql) || {
        error "The local MariaDB client is required to promote a managed database archive."; return 1;
    }
    command -v gzip >/dev/null && command -v awk >/dev/null || return 1
    gzip -t -- "$archive" || { error "The database promotion archive is not valid gzip."; return 1; }
    MYSQL_PWD="$password" "$client" --no-defaults --protocol=socket -u root \
        --batch --skip-column-names --raw -e 'SELECT 1' >/dev/null 2>&1 || {
        error "The local MariaDB promotion credential could not be verified."; return 1;
    }
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would replace managed database $target from the verified archive."
        return 0
    fi
    MYSQL_PWD="$password" lemper_exec "$client" --no-defaults --protocol=socket -u root \
        --batch --skip-column-names --raw -e "DROP DATABASE IF EXISTS \`$target\`; CREATE DATABASE \`$target\`;" || return 1
    set -o pipefail
    gzip -dc -- "$archive" | awk -v src="\`$source\`" -v dst="\`$target\`" '
        index($0, "CREATE DATABASE ") == 1 { sub(src, dst); print; next }
        $0 == "USE " src ";" { print "USE " dst ";"; next }
        { print }
    ' | MYSQL_PWD="$password" lemper_exec "$client" --no-defaults --protocol=socket -u root \
        --binary-mode=1 --local-infile=0 --database="$target" --one-database="$target" || {
        error "The managed database promotion failed."; return 1;
    }
    tables=$(lemper_hosting_database_sql -e \
        "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$target';") || return 1
    [[ "$tables" =~ ^[0-9]{1,7}$ ]] || return 1
    printf '%s\n' "$tables"
)

# Drop one active managed login only when it has no privilege on a live schema.
# Stale grants on dropped schemas are removed together with the account. The
# caller records intent separately, so an interrupted drop can be replayed.
function lemper_hosting_database_login_drop() {
    local owner="$1" login="$2" uid root file="" row grants line existing
    local usage_re='^GRANT USAGE ON [*][.]\* TO '
    # shellcheck disable=SC2016 # Literal regular expression; backticks quote MariaDB identifiers.
    local schema_re='^GRANT .* ON `[^`]+`[.][*] TO '
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] && lemper_hosting_database_key login "$login" || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites || return 1
    file="$root/database-claims/login.$login.conf"
    if [[ -e "$file" || -L "$file" ]]; then
        row=$(lemper_hosting_database_record "$file") || return 1
        [[ "$row" == "login $login $owner $uid active" ]] || return 4
    fi
    lemper_hosting_database_catalog live || return 1
    if [[ -n "${live[login $login]:-}" ]]; then
        [[ -e "$file" && ! -L "$file" ]] || return 4
        existing=$(lemper_hosting_database_sql -e "
            SELECT COUNT(*) FROM (
                SELECT Db FROM mysql.db WHERE User='$login' AND Host='localhost'
                UNION ALL SELECT Db FROM mysql.tables_priv WHERE User='$login' AND Host='localhost'
                UNION ALL SELECT Db FROM mysql.columns_priv WHERE User='$login' AND Host='localhost'
                UNION ALL SELECT Db FROM mysql.procs_priv WHERE User='$login' AND Host='localhost'
            ) granted JOIN information_schema.SCHEMATA live ON live.SCHEMA_NAME LIKE granted.Db;") || return 1
        [[ "$existing" == 0 ]] || {
            error "The database login still grants access to $existing live schema(s)."; return 4;
        }
        grants=$(lemper_hosting_database_sql -e "SHOW GRANTS FOR '$login'@'localhost';") || return 1
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            [[ "$line" =~ $usage_re || "$line" =~ $schema_re ]] && continue
            error "Review the database login grants before deleting $login."; return 4
        done <<< "$grants"
        if [[ "${DRYRUN:-false}" == true ]]; then info "Would delete managed database login $login."; return 0; fi
        lemper_hosting_database_sql -e "DROP USER '$login'@'localhost';" || return 1
        live=()
        lemper_hosting_database_catalog live || return 1
        [[ -z "${live[login $login]:-}" ]] || return 4
    elif [[ "${DRYRUN:-false}" == true ]]; then
        info "Would release the managed database login claim for $login."
        return 0
    fi
    if [[ -e "$file" || -L "$file" ]]; then
        lemper_exec rm -- "$file" && lemper_exec sync -- "${file%/*}" || return 1
    fi
}

# Verify the rotated login through the local socket without exposing the
# password in process arguments. A missing grant still permits SELECT 1.
function lemper_hosting_database_login_probe() (
    set +x
    local login="$1" password="$2" client
    [[ -n "$login" && -n "$password" && "$password" != *$'\n'* && "$password" != *$'\r'* ]] || return 1
    client=$(command -v mariadb || command -v mysql) || return 1
    MYSQL_PWD="$password" "$client" --no-defaults --protocol=socket -u "$login" \
        --batch --skip-column-names --raw -e 'SELECT 1' >/dev/null 2>&1
)

# Rotate one active login claimed by the hosting account. The panel records a
# pending receipt before calling this driver so a failed probe can be retried.
function lemper_hosting_database_password() {
    local owner="$1" login="$2" password="$3" uid root file row
    local -A live=()
    is_valid_username "$owner" && [[ "$owner" != root ]] && uid=$(id -u -- "$owner") &&
        [[ "$uid" =~ ^[1-9][0-9]{0,9}$ ]] && lemper_hosting_database_key login "$login" || return 1
    [[ -n "$password" && "$password" != *$'\n'* && "$password" != *$'\r'* ]] || return 1
    root=$(lemper_hosting_root) && lemper_directory_trusted "$root/database-claims" &&
        lemper_load_module services/hosting/sites && lemper_load_module services/mariadb/database || return 1
    file="$root/database-claims/login.$login.conf"
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "$row" == "login $login $owner $uid active" ]] || return 4
    lemper_hosting_database_catalog live || return 1
    [[ -n "${live[login $login]:-}" ]] || {
        error "The managed database login does not exist."; return 4;
    }
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would rotate the password for managed login $login."; return 0; fi
    printf '%s\n' "SET SESSION sql_mode='NO_BACKSLASH_ESCAPES';
        ALTER USER '$login'@'localhost' IDENTIFIED BY $(lemper_db_password_sql "$password");" |
        lemper_hosting_database_sql || return 1
    lemper_hosting_database_login_probe "$login" "$password" || return 4
}

function lemper_hosting_database_reconcile() {
    local user="$1" kind="$2" name="$3" action="$4" root file row uid
    local -A live=()
    is_valid_username "$user" && lemper_hosting_database_key "$kind" "$name" &&
        uid=$(id -u -- "$user") && root=$(lemper_hosting_root) &&
        lemper_directory_trusted "$root/database-claims" && lemper_load_module services/hosting/sites || return 1
    file="$root/database-claims/$kind.$name.conf"
    row=$(lemper_hosting_database_record "$file") || return 1
    [[ "${row% *}" == "$kind $name $user $uid" ]] || return 4
    lemper_hosting_database_catalog live || return 1
    if [[ "$action" == confirm-db ]]; then
        [[ -n "${live[$kind $name]:-}" ]] || { error "The database resource does not exist."; return 4; }
        [[ "${DRYRUN:-false}" != true ]] || return 0
        lemper_hosting_database_write "$file" "$kind $name $user $uid active"
    else
        [[ -z "${live[$kind $name]:-}" ]] || { error "Remove the database resource before releasing its record."; return 4; }
        lemper_exec rm -- "$file" && lemper_exec sync -- "${file%/*}"
    fi
}

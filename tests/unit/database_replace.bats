#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] ||
        skip 'requires root and Bash 5 in disposable Linux'
    base="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/hosting/database.sh"

    fx_tree="$BATS_TEST_TMPDIR/tree"
    fx_bin="$BATS_TEST_TMPDIR/bin"
    fx_log="$BATS_TEST_TMPDIR/db.log"
    fx_database=app_db
    fx_uid=$(id -u daemon)
    install -d -m 0755 "$fx_tree" "$fx_bin"
    install -d -m 0700 "$fx_tree/hosting" "$fx_tree/hosting/database-claims"
    fx_archive="$BATS_TEST_TMPDIR/database.sql.gz"
    printf 'CREATE DATABASE `app_db`;\nUSE `app_db`;\nCREATE TABLE t (id int);\n' | gzip > "$fx_archive"
    chmod 0600 "$fx_archive"
    fx_digest=$(sha256sum -- "$fx_archive")
    fx_digest=${fx_digest%% *}
    fx_bytes=$(stat -c %s -- "$fx_archive")
    cat > "$fx_bin/mariadb" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"SELECT COUNT(*) FROM information_schema.TABLES"* ]]; then
    printf '3\n'
    exit 0
fi
if [[ "$*" == *"SELECT 1"* ]]; then
    printf '1\n'
    exit 0
fi
if [[ -n "${MOCK_DB_LOG:-}" ]]; then
    printf 'ARGS: %s\n' "$*" >> "$MOCK_DB_LOG"
    if [[ "$*" == *"--database=app_db"* ]]; then
        cat >> "$MOCK_DB_LOG"
    fi
fi
if [[ "${MOCK_DB_FAIL_IMPORT:-false}" == true && "$*" == *"--database=app_db"* ]]; then
    exit 9
fi
exit 0
EOF
    chmod +x "$fx_bin/mariadb"
    export PATH="$fx_bin:$PATH" MOCK_DB_LOG="$fx_log"

    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_load_module() { :; }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_hosting_root() { printf '%s\n' "$fx_tree/hosting"; }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_hosting_database_record() {
        printf 'database %s daemon %s active\n' "$fx_database" "$fx_uid"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_hosting_database_claims() { printf 'database %s active\n' "$fx_database"; }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_hosting_database_catalog() {
        local -n catalog="$1"
        catalog["database $fx_database"]=1
    }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    error() { printf 'ERROR: %s\n' "$*" >&2; }
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    info() { printf '%s\n' "$*" >&2; }
}

@test "database replace drops, recreates and imports the verified archive" {
    run lemper_hosting_database_replace daemon "$fx_database" "$fx_database" \
        "$fx_archive" "$fx_digest" "$fx_bytes"
    [ "$status" -eq 0 ]
    [ "$output" == 3 ]
    grep -Fq 'DROP DATABASE IF EXISTS `app_db`; CREATE DATABASE `app_db`;' "$fx_log"
    grep -Fq -- '--database=app_db' "$fx_log"
    grep -Fq 'CREATE TABLE t (id int);' "$fx_log"
}

@test "database replace rejects a digest mismatch before contacting the server" {
    run lemper_hosting_database_replace daemon "$fx_database" "$fx_database" \
        "$fx_archive" "$(printf '%064d' 0)" "$fx_bytes"
    [ "$status" -eq 1 ]
    [ ! -e "$fx_log" ]
}

@test "database replace refuses a foreign or inactive managed claim before mutation" {
    # shellcheck disable=SC2329 # Invoked by the sourced database driver.
    lemper_hosting_database_record() { printf 'database %s other 1 active\n' "$fx_database"; }
    run lemper_hosting_database_replace daemon "$fx_database" "$fx_database" \
        "$fx_archive" "$fx_digest" "$fx_bytes"
    [ "$status" -eq 4 ]
    [ ! -e "$fx_log" ]
}

@test "database replace reports an import failure after the schema is recreated" {
    export MOCK_DB_FAIL_IMPORT=true
    run lemper_hosting_database_replace daemon "$fx_database" "$fx_database" \
        "$fx_archive" "$fx_digest" "$fx_bytes"
    [ "$status" -eq 1 ]
    grep -Fq 'DROP DATABASE IF EXISTS `app_db`; CREATE DATABASE `app_db`;' "$fx_log"
    grep -Fq -- '--database=app_db' "$fx_log"
}

@test "database replace in dry-run mode validates without mutating" {
    export DRYRUN=true
    run lemper_hosting_database_replace daemon "$fx_database" "$fx_database" \
        "$fx_archive" "$fx_digest" "$fx_bytes"
    [ "$status" -eq 0 ]
    [[ "$output" == *'Would replace managed database app_db'* ]]
    [ ! -e "$fx_log" ]
}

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
    . "$base/lib/services/panel/publication.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/hosting/database.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/db-jobs.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/database-promotion.sh"

    fx_tree="$BATS_TEST_TMPDIR/tree"
    fx_state="$fx_tree/var/lib/lemper-panel-apps"
    fx_db_state="$fx_state/database"
    fx_promotions="$fx_tree/var/lib/lemper-panel-promotions/database"
    fx_exports="$fx_tree/var/lib/lemper-panel-exports"
    fx_domain=site.example
    fx_site=site-one
    fx_database=app_db
    fx_installation=$(printf '%064d' 7)
    fx_request=0123456789abcdef0123456789abcdef
    fx_uid=$(id -u daemon)
    fx_generation=2
    fx_calls="$BATS_TEST_TMPDIR/calls"
    fx_live="$BATS_TEST_TMPDIR/live"
    fx_tables="$BATS_TEST_TMPDIR/tables"
    fx_fail_import=false
    : > "$fx_calls"
    printf 'old\n' > "$fx_live"
    printf '3\n' > "$fx_tables"
    install -d -m 0755 "$fx_tree" "$fx_tree/var" "$fx_tree/var/lib" "$fx_tree/webroots"
    install -d -m 0700 "$fx_state" "$fx_db_state" "$fx_db_state/$fx_installation"
    install -d -m 0700 "$fx_exports" "$fx_exports/$fx_installation" \
        "$fx_exports/$fx_installation/$fx_request"
    install -d -m 0700 "$fx_tree/hosting" "$fx_tree/hosting/database-claims"
    fx_archive="$fx_exports/$fx_installation/$fx_request/database.sql.gz"
    printf 'archive\n' > "$fx_archive"
    chmod 0600 "$fx_archive"
    fx_digest=$(sha256sum -- "$fx_archive")
    fx_digest=${fx_digest%% *}
    fx_bytes=$(stat -c %s -- "$fx_archive")
    jq -n --arg subject tenant-one --arg site "$fx_site" --arg request_id "$fx_request" \
        --arg database "$fx_database" --arg staging "$fx_installation/$fx_request/database.sql.gz" \
        --arg sha256 "$fx_digest" --argjson bytes "$fx_bytes" --argjson generation "$fx_generation" '
        {request:{subject:$subject, site:$site, generation:$generation, request_id:$request_id,
                  database:$database},
         state:"applied", staging:$staging, sha256:$sha256, bytes:$bytes}
    ' > "$fx_db_state/$fx_installation/export-$fx_request.json"
    chmod 0600 "$fx_db_state/$fx_installation/export-$fx_request.json"

    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_db_authority() {
        jq -nc --arg site "$fx_site" --arg domain "$fx_domain" \
            --arg root "$fx_tree/webroots/site" --argjson uid "$fx_uid" \
            --argjson generation "$fx_generation" '
            {login:"daemon", uid:$uid,
             resources:[{kind:"site", id:$site, key:$domain, root:$root, generation:$generation,
                         actions:["site.database.export","site.database.restore"]}]}
        '
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_publication_account() { :; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_publication_site() { :; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_root() { printf '%s\n' "$fx_tree/hosting"; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_record() {
        printf 'database %s daemon %s active\n' "$fx_database" "$fx_uid"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_claims() { printf 'database %s active\n' "$fx_database"; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_catalog() {
        local -n catalog="$1"
        catalog["database $fx_database"]=1
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_sql() { cat "$fx_tables"; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_export() {
        printf 'export %s\n' "$3" >> "$fx_calls"
        printf 'previous\n' > "$3"
        chmod 0600 -- "$3"
        local digest bytes
        digest=$(sha256sum -- "$3")
        digest=${digest%% *}
        bytes=$(stat -c %s -- "$3")
        printf '%s\t%s\n' "$digest" "$bytes"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_hosting_database_replace() {
        local archive="$4"
        printf 'replace %s %s\n' "$archive" "$2" >> "$fx_calls"
        if [[ "$archive" == *"/previous/"* ]]; then
            printf 'old\n' > "$fx_live"
        else
            [[ "$fx_fail_import" != true ]] || return 1
            printf 'new\n' > "$fx_live"
        fi
        cat "$fx_tables"
    }
}

@test "database promotion review resolves the applied export and current claim without host state" {
    run lemper_panel_database_promotion_target "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e --arg staging "$fx_installation/$fx_request/database.sql.gz" '
        .state == "review" and .site == "site-one" and .domain == "site.example"
        and .database == "app_db" and .archive.staging == $staging
        and .archive.sha256 != null and (.previous_path | endswith("previous/database.sql.gz"))
    ' <<< "$output"
    [ ! -e "$fx_promotions" ]
    [ ! -s "$fx_calls" ]
}

@test "database promotion backs up, replaces the live schema, retains the previous archive and replays" {
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e '.state == "applied" and .tables == 3' <<< "$output"
    grep -Fxq new "$fx_live"
    receipt="$fx_promotions/$fx_installation/promote-$fx_request.json"
    [ -f "$receipt" ] && [ "$(stat -c '%u:%a' -- "$receipt")" == 0:600 ]
    jq -e '.state == "applied" and .tables == 3 and .previous_tables == 3 and .promoted_at > 0' "$receipt"
    previous="$fx_tree/var/lib/lemper-panel-promotions/database/$fx_installation/$fx_request/previous/database.sql.gz"
    grep -Fxq previous "$previous"
    [ "$(grep -c '^export ' "$fx_calls")" -eq 1 ]
    [ "$(grep -c '^replace ' "$fx_calls")" -eq 1 ]

    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e '.state == "applied" and .tables == 3' <<< "$output"
    [ "$(grep -c '^export ' "$fx_calls")" -eq 1 ]
    [ "$(grep -c '^replace ' "$fx_calls")" -eq 1 ]
}

@test "database promotion refuses a changed site generation before retaining host state" {
    fx_generation=3
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq old "$fx_live"
    [ ! -e "$fx_promotions" ]
    [ ! -s "$fx_calls" ]
}

@test "database promotion refuses a tampered archive before retaining host state" {
    printf 'tampered\n' > "$fx_archive"
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq old "$fx_live"
    [ ! -e "$fx_promotions" ]
    [ ! -s "$fx_calls" ]
}

@test "a failed database import restores the previous schema and a retry applies the receipt" {
    fx_fail_import=true
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 1 ]
    grep -Fxq old "$fx_live"
    receipt="$fx_promotions/$fx_installation/promote-$fx_request.json"
    jq -e '.state == "pending" and .tables == 0 and .promoted_at == 0' "$receipt"

    fx_fail_import=false
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e '.state == "applied" and .tables == 3' <<< "$output"
    grep -Fxq new "$fx_live"
    jq -e '.state == "applied" and .tables == 3 and .promoted_at > 0' "$receipt"
}

@test "an applied database promotion refuses a changed live table count" {
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    printf '4\n' > "$fx_tables"
    run lemper_panel_database_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq new "$fx_live"
}

@test "database promotion rejects malformed identifiers before reading receipts" {
    run lemper_panel_database_promotion_target "$fx_tree" '../site' "$fx_request"
    [ "$status" -eq 3 ]
    run lemper_panel_database_promotion_target "$fx_tree" "$fx_site" short
    [ "$status" -eq 3 ]
    [ ! -s "$fx_calls" ]
}

@test "panel promote-database previews by default and applies only with --confirm" {
    [[ -x "$(command -v jq)" ]] || skip "jq is required"
    export REAL_BASE_DIR="$base"
    run bash -c '
        . "$REAL_BASE_DIR/lib/core/loader.sh"
        lemper_load_module runtime/panel/commands
        lemper_load_module() { :; }
        lemper_with_lock() { local callback="$1"; shift; "$callback" "$@"; }
        lemper_panel_database_promotion_target() {
            jq -nc --arg request "$3" "{state:\"review\", site:\"site-one\", domain:\"site.example\",
                database:\"app_db\", request_id:\$request, archive:{staging:\"s\",sha256:\"a\",bytes:1},
                archive_path:\"/archive\", previous_path:\"/previous\"}"
        }
        lemper_panel_database_promote() {
            jq -nc --arg request "$3" "{state:\"applied\", site:\"site-one\", domain:\"site.example\",
                database:\"app_db\", request_id:\$request, archive:{staging:\"s\",sha256:\"a\",bytes:1},
                archive_path:\"/archive\", previous_path:\"/previous\", tables:3}"
        }
        export DRYRUN=false
        lemper_panel_command promote-database site-one 0123456789abcdef0123456789abcdef || exit 1
        lemper_panel_command promote-database site-one 0123456789abcdef0123456789abcdef --confirm || exit 1
        lemper_panel_command promote-database ../site 0123456789abcdef0123456789abcdef >/dev/null 2>&1
        [[ $? == 2 ]] || exit 2
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *'Review the archive, then repeat with --confirm'* ]]
    [[ "$output" == *'Promoted database app_db for site-one (site.example)'* ]]
}

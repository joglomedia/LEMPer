#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_publication_helper.bash
. "$BATS_TEST_DIRNAME/panel_publication_helper.bash"

migration_fixture() {
    lemper_load_module services/panel/migration
    lemper_load_module services/panel/site-status
    lemper_load_module services/tools/legacy-filemanager
    lemper_panel_migration_retire_route() {
        lemper_panel_migration_ready "$1" && [[ -z "${fail_route:-}" ]] && touch "$1/retired"
    }
    config="$tree/usr/share/nginx/html/lcp/filemanager/config"
    installation=$(printf '%064d' 31)
    store="$tree/var/lib/lemper-panel-migration/$installation"
    mkdir -p "$config" "$tree/var/lib" "$tree/account"
    tar -xOzf "$base/share/tools/tinyfilemanager-3f0435dfe4463a7d025bf53726ef6096031ca807.tar.gz" index.php \
        > "${config%/*}/index.php"
    printf '%s\n' "$installation" > "$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    printf '<?php\r\n// Readonly users (username array)\r\nreturn [\r\n];\r\n' > "$config/readonly.php"
    printf '<?php\n// Array of files and folders excluded from listing\nreturn [];\n' > "$config/exclude.php"
    printf '%s\r\n' '<?php' '// Users: Username => Password' 'return [' \
        "    // 'admin' => 'commented-out'," "    'legacy-alice' => 'synthetic-verifier'," '];' > "$config/auth.php"
    local owned="$tree/srv/lemper-panel-files/daemon/site-alice"
    mkdir -p "$owned"
    chmod 0700 "$tree/srv/lemper-panel-files"
    record_site alice.example daemon "$owned"
    # shellcheck disable=SC2016 # jq expands its named parameters.
    edit_json "$enrollment" --arg root "$owned" '.resources[0].root=$root | .subjects[0].legacy_login="legacy-alice"'
    # shellcheck disable=SC2016
    edit_json "$bindings" --arg root "$owned" '.resources[0].root=$root'
    printf "<?php\n// User specific directories\nreturn [\n    'legacy-alice' => '%s',\n];\n" "$owned" > "$config/directories.php"
    lemper_panel_publish_inventory "$tree"
}

migration() {
    LEMPER_OPERATION_LOCK="$lock" lemper_with_lock lemper_panel_migration_run "$tree" "$@"
}

denied() {
    run migration "$@"
    [[ "$status" != 0 ]]
}

lemper_panel_access_command() {
    local operation="$1" role="$2" file="$tree/account/$3"
    [[ "$role" == tenant ]] && ! flock -n "$lock" true && ! flock -n "$current/.." true || return 1
    case "$operation" in
        check-unused) [[ ! -e "$file" ]] || return 4 ;;
        issue|reissue-pending)
            if [[ "$operation" == reissue-pending ]]; then [[ "$(cat "$file")" == pending ]] || return 1; fi
            [[ ! -e "$4" ]] || return 1
            printf 'pending\n' > "$file"
            [[ -z "${fail_after_auth_commit:-}" ]] || return 1
            printf 'private test token\n' > "$4" ;;
        active-revision) [[ -f "$file" ]] && cat "$file" ;;
        *) return 1 ;;
    esac
}

migration_confirm_alice() {
    migration review >/dev/null
    migration invite person-alice "$tree/account/invite"
    printf '2\n' > "$tree/account/person-alice"
    migration confirm person-alice site-alice
}

@test "every auth key and orphan mapping is visible, while verified owners migrate independently" {
    migration_fixture
    edit_json "$enrollment" '.resources[0].actions += ["site.app.deploy"]'
    lemper_panel_publish_inventory "$tree"
    sed -i "/^];/i\\    'waiting' => '/unmapped'," "$config/directories.php"
    sed -i "/^];/i\\    'unmapped' => 'second-private-hash'," "$config/auth.php"
    run migration review
    [[ "$status" == 0 && "$output" == *'"matched"'* && "$output" == *'"unresolved"'* && "$output" == *'"removed"'* ]]
    [[ "$output" != *synthetic-verifier* && "$output" != *second-private-hash* && "$output" != *commented-out* ]]
    local backup
    backup=$(find "$store" -maxdepth 1 -type d -name 'config-*')
    [[ "$(stat -c '%u:%a' -- "$backup")" == 0:700 && "$(stat -c '%u:%a' -- "$backup/auth.php")" == 0:600 ]]
    cmp "$backup/auth.php" "$config/auth.php"
    cmp "$backup/readonly.php" "$config/readonly.php"
    denied review unmapped
    migration invite person-alice "$tree/account/invitation"
    denied confirm person-alice site-alice
    printf '2\n' > "$tree/account/person-alice"
    denied confirm person-bob site-alice
    denied confirm person-alice site-bob
    migration confirm person-alice site-alice
    denied retire
    sed -i "/'unmapped'/d" "$config/auth.php"
    denied retire
    migration review waiting
    denied retire
    migration review unmapped
    run migration review
    [[ "$status" == 0 && "$output" == *'"confirmed"'* && "$output" == *'"decommissioned"'* ]]
    fail_route=true
    denied retire
    [[ ! -e "$tree/retired" ]]
    unset fail_route
    migration retire
    migration retire
    [[ -f "$tree/retired" && -f "$config/auth.php" ]]
    sed -i "/^];/i\\    'unmapped' => 'reactivated'," "$config/auth.php"
    denied retire
    migration review
    denied retire
}

@test "generation, authoritative root inode, published grants and credential revisions fence receipts" {
    migration_fixture
    migration_confirm_alice
    migration ready
    printf 'disabled\n' > "$tree/account/person-alice"
    denied ready
    printf '4\n' > "$tree/account/person-alice"
    denied ready
    migration confirm person-alice site-alice
    migration ready
    edit_json "$enrollment" '.resources[0].generation+=1'
    denied ready
    lemper_panel_publish_inventory "$tree"
    denied confirm person-alice site-alice
    migration review >/dev/null
    denied ready
    migration confirm person-alice site-alice
    local worker="$current/workers/$alice_uid.json" root
    cp -p "$worker" "$tree/worker-copy"
    jq '.sites[0].actions -= ["files.download"]' "$tree/worker-copy" > "$worker"
    denied ready
    cp -p "$tree/worker-copy" "$worker"
    migration ready
    root=$(jq -r '.resources[0].root' "$enrollment")
    mv "$root" "$root.previous"
    mkdir "$root"
    chown daemon "$root"
    denied ready
    lemper_panel_publish_inventory "$tree"
    denied ready
    migration review >/dev/null
    migration confirm person-alice site-alice
    migration ready
    sed -i 's/synthetic-verifier/rotated/' "$config/auth.php"
    denied ready
    migration review >/dev/null
    denied ready
    migration confirm person-alice site-alice
    printf '%064d\n' 32 > "$tree/var/lib/lemper-panel-installation"
    denied ready
}

@test "incomplete invitation issuance can retry while an existing unrelated account cannot be adopted" {
    migration_fixture
    migration review >/dev/null
    printf '2\n' > "$tree/account/person-alice"
    denied invite person-alice "$tree/account/invite"
    denied confirm person-alice site-alice
    rm "$tree/account/person-alice"
    fail_after_auth_commit=true
    denied invite person-alice "$tree/account/invite"
    [[ "$(cat "$tree/account/person-alice")" == pending ]]
    denied confirm person-alice site-alice
    unset fail_after_auth_commit
    migration invite person-alice "$tree/account/invite"
    denied invite person-alice "$tree/account/another"
    printf '3\n' > "$tree/account/person-alice"
    migration confirm person-alice site-alice
    migration ready
    chmod 0644 "$store/state.json"
    denied ready
}

@test "malformed, duplicated, unsafe or oversized source never replaces a reviewed snapshot" {
    migration_fixture
    migration review >/dev/null
    cp "$store/state.json" "$tree/expected"
    local program
    for program in "return ['a'=>'secret','a'=>'other'];" \
        "return ['a'=>'x']; file_put_contents('$tree/executed','1');" \
        "// ?><?php return ['hidden'=>'x'];" "return ['a'=>'x'.'y'];" \
        "return ['a'=>'x' 'b'=>'y'];" "return ['a'=>getenv('SECRET')];"; do
        printf '<?php\n%s\n' "$program" > "$config/auth.php"
        run migration review
        [[ "$status" != 0 && "$output" != *secret* && ! -e "$tree/executed" ]]
        cmp "$tree/expected" "$store/state.json"
    done
    printf "<?php\nreturn ['a'=>'b'];\\0\n" > "$config/auth.php"
    denied review
    truncate -s 262145 "$config/auth.php"
    denied review
    rm "$config/auth.php"
    denied review
    ln -s "$tree/expected" "$config/auth.php"
    denied review
    cmp "$tree/expected" "$store/state.json"
}

@test "nonempty exclusions block invitations and readiness even after republication" {
    migration_fixture
    migration_confirm_alice
    printf "<?php\nreturn ['private-files'];\n" > "$config/exclude.php"
    denied ready
    run migration review
    [[ "$status" == 0 && "$output" == *'cannot enforce the legacy exclude.php list'* ]]
    denied confirm person-alice site-alice
    denied ready
    rm "$config/readonly.php"
    denied review
}

@test "a read-only legacy account must keep a published read-only file grant" {
    migration_fixture
    printf "<?php\nreturn ['legacy-alice'];\n" > "$config/readonly.php"
    migration_confirm_alice
    migration ready
    # The publication suite covers obtaining a writable workspace. Present
    # that effective grant here to exercise the legacy per-login restriction.
    claim=$(jq -c '.rows[0].claim | .actions+=["files.write"]' "$store/state.json")
    lemper_panel_migration_claim() { printf '%s\n' "$claim_fixture"; }
    claim_fixture="$claim"
    denied ready
    run migration review
    [[ "$status" == 0 && "$output" == *'Remove the file write grant'* ]]
    denied confirm person-alice site-alice
}

@test "a missing or altered protected backup blocks retirement" {
    migration_fixture
    migration_confirm_alice
    local digest
    digest=$(jq -er '.source' "$store/state.json")
    local saved="$store/config-$digest/exclude.php"
    printf 'altered\n' > "$saved"
    denied ready
    denied review
    rm "$saved"
    denied retire
    [[ ! -e "$tree/retired" ]]
}


@test "storage below the literal application storage path requires a canonical independently bound directory" {
    migration_fixture
    local storage="${config%/*}/storage" path="${config%/*}/storage/daemon/customer files" dev ino literal
    mkdir -p "$path"
    chown daemon "$storage/daemon" "$path"
    dev=$(stat -c %d "$path")
    ino=$(stat -c %i "$path")
    # shellcheck disable=SC2016 # jq expands its named parameters.
    edit_json "$bindings" --arg root "$path" --arg dev "$dev" --arg ino "$ino" '
        .resources += [{id:"media",kind:"directory",key:"Media",owner:"person-alice",$root,$dev,$ino}]'
    # shellcheck disable=SC2016
    edit_json "$enrollment" --arg root "$path" '
        .resources += [{id:"media",kind:"directory",key:"Media",owner:"person-alice",$root,generation:3,actions:["files.list"]}]'
    # Model only the independent read-only export. The package tests use actual bind mounts.
    lemper_panel_publication_export() {
        [[ "$8" == directory && "$7" == "$path" ]] && printf '%s\n' "$9"
    }
    lemper_panel_publish_inventory "$tree"
    printf "<?php\nreturn ['legacy-alice' => 'storage/daemon/customer files'];\n" > "$config/directories.php"
    migration review > "$tree/report"
    jq -e --arg p "$path" '.[] | .root=="storage/daemon/customer files" and .resolved==$p and
        .subject=="person-alice" and .resource=="media" and .status=="matched"' "$tree/report"
    ln -s "$path" "$storage/link"
    for literal in 'storage/daemon/../daemon/customer files' 'storage/link' 'storage/missing' 'elsewhere' .; do
        printf "<?php\nreturn ['legacy-alice' => '%s'];\n" "$literal" > "$config/directories.php"
        migration review > "$tree/report"
        jq -e '.[0].status=="unresolved" and .[0].resolved==null' "$tree/report"
    done
}

@test "a customized entrypoint and anonymous stock account map cannot authorize a cutover" {
    migration_fixture
    printf '<?php\nreturn [];\n' > "$config/auth.php"
    denied review
    [[ "$output" == *'anonymous access'* ]]
    LEMPER_OPERATION_LOCK="$lock" lemper_with_lock lemper_legacy_filemanager_install "$tree"
    denied ready
    migration review > "$tree/report"
    jq -e '.[0].status=="removed"' "$tree/report"
    denied ready
    migration review legacy-alice >/dev/null
    migration ready
    printf '<?php\nreturn [];\n' > "${config%/*}/index.php"
    denied review
    [[ "$output" == *'customized login sources'* ]]
}

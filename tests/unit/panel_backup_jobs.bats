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
    . "$base/lib/services/panel/backup-jobs.sh"

    fx_tree="$BATS_TEST_TMPDIR/tree"
    fx_state="$fx_tree/var/lib/lemper-panel-apps"
    fx_hosting_root="$fx_tree/etc/lemper/hosting"
    fx_domain=site.example
    fx_root="$fx_tree/webroots/site"
    fx_installation=$(printf '%064d' 7)
    fx_request_id=0123456789abcdef0123456789abcdef
    fx_snapshot=$(printf '%064d' 3)
    fx_snapshot_alt=$(printf '%064d' 4)
    fx_uid=$(id -u daemon)
    fx_calls="$BATS_TEST_TMPDIR/calls"
    : > "$fx_calls"
    install -d -m 0755 "$fx_tree" "$fx_root" "$fx_hosting_root"
    install -d -m 0700 "$fx_state"

    fx_actions='["site.read","site.backup.read","site.backup.restore"]'
    fx_quota='0 0 0 4096 0 4096'
    fx_facts_files=3
    fx_facts_inodes=4
    fx_facts_bytes=2048
    fx_restore_point_fail=false
    fx_restore_fail=false
    fx_verify_fail=false

    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_hosting_root() { printf '%s\n' "$fx_hosting_root"; }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_apps_authorized() {
        [[ "$2" == tenant-one ]] || return 3
        jq -nc --arg domain "$fx_domain" --arg root "$fx_root" --argjson uid "$fx_uid" \
            --argjson actions "$fx_actions" '
            {login:"daemon", uid:$uid, resources:[{kind:"site", id:"site-one", key:$domain,
                root:$root, generation:2, actions:$actions}]}'
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_publication_account() { [[ "$1" == daemon && "$2" == "$fx_uid" ]]; }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_publication_site() {
        [[ "$1" == "$fx_domain" && "$2" == daemon && "$3" == "$fx_uid" && "$4" == "$fx_root" && "$5" == "$fx_tree" ]]
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_site_backup_binding() {
        jq -ncS --arg domain "$fx_domain" --arg root "$fx_root" --argjson uid "$fx_uid" '
            {site:"site-one", domain:$domain, subject:"tenant-one", login:"daemon", uid:$uid, generation:2,
             root:$root, dev:"1", ino:"2", installation:"fixture"}'
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_site_backup_restore_point() {
        printf 'restore-point\n' >> "$fx_calls"
        [[ "$fx_restore_point_fail" != true ]] || return 4
        [[ $# == 4 && ( "$4" == "$fx_snapshot" || "$4" == "$fx_snapshot_alt" ) ]] || return 4
        jq -nc --arg snapshot "$4" '{snapshot:$snapshot, backed_up_at:1700000000, verified_at:1700000010}'
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_restic_site_archive_facts() {
        printf 'facts\n' >> "$fx_calls"
        [[ ( "$1" == "$fx_snapshot" || "$1" == "$fx_snapshot_alt" ) && "$2" == "$fx_root" ]] || return 1
        printf '%s\t%s\t%s\n' "$fx_facts_files" "$fx_facts_inodes" "$fx_facts_bytes"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_hosting_state_read() {
        [[ "$1" == daemon ]] || return 1
        LEMPER_HOSTING_STATE=(1 starter "$fx_uid" "$fx_tree/home" 00000000-0000-0000-0000-000000000000 \
            0 0 0 0 0 0 0 0 0 0 0 0 active)
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_quota_read() { printf '%s\n' "$fx_quota"; }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_restic_restore_site() {
        printf 'restore\n' >> "$fx_calls"
        [[ ( "$1" == "$fx_snapshot" || "$1" == "$fx_snapshot_alt" ) && "$2" == "$fx_root" ]] || return 1
        [[ "$fx_restore_fail" != true ]] || return 1
        install -d -m 0700 "$3$fx_root" && printf 'restored\n' > "$3$fx_root/index.html"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced restore module.
    lemper_panel_backup_verify_restore() {
        printf 'verify\n' >> "$fx_calls"
        [[ ( "$1" == "$fx_snapshot" || "$1" == "$fx_snapshot_alt" ) && "$2" == "$fx_root" && -d "$3" ]] || return 1
        [[ "$fx_verify_fail" != true ]]
    }
}

backup_request() {
    jq -nc --arg subject "${1:-tenant-one}" --arg site "${2:-site-one}" \
        --arg request_id "${3:-$fx_request_id}" --argjson generation "${4:-2}" \
        --arg snapshot "${5:-$fx_snapshot}" \
        '{subject:$subject, site:$site, generation:$generation, request_id:$request_id, snapshot:$snapshot}'
}

parse_request() { printf '%s' "$1" | lemper_panel_backup_request; }

restore() { lemper_panel_backup_restore "$fx_tree" tenant-one "${1:-$(backup_request)}" "$fx_state" "$fx_installation"; }

staging_tree() { printf '%s\n' "$fx_tree/var/lib/lemper-panel-restores/$fx_installation/$fx_request_id/tree$fx_root"; }

@test "backup request accepts one canonical unique-member document and rejects ambiguous input" {
    local valid
    valid=$(backup_request)
    run parse_request "$valid"
    [ "$status" -eq 0 ]
    [ "$output" = "$(jq -cS . <<< "$valid")" ]
    for invalid in \
        "$(backup_request tenant-one site-one "$fx_request_id" 0)" \
        "$(backup_request Tenant-one site-one "$fx_request_id" 2)" \
        "$(backup_request tenant-one site-one "${fx_request_id^^}" 2)" \
        "$(jq -c '.extra="x"' <<< "$valid")" \
        "$(jq -c '.generation=2.5' <<< "$valid")" \
        "${valid/\"site\":/\"site\":\"dup\",\"site\":}" \
        "${valid/\"snapshot\":/\"snapshot\":\"dup\",\"snapshot\":}" \
        "$(jq -c 'del(.snapshot)' <<< "$valid")" \
        "$(jq -c --arg snapshot "$(printf 'A%.0s' {1..64})" '.snapshot = $snapshot' <<< "$valid")" \
        "$(jq -c '.snapshot = "short"' <<< "$valid")" \
        "$valid $valid" \
        "$(printf '%4096s' '' | tr ' ' x)"; do
        run parse_request "$invalid"
        [ "$status" -ne 0 ]
    done
}

@test "restore selects the reviewed snapshot and refuses an unlisted one" {
    run restore "$(backup_request tenant-one site-one "$fx_request_id" 2 "$fx_snapshot_alt")"
    [ "$status" -eq 0 ]
    jq -e --arg snapshot "$fx_snapshot_alt" '.state == "applied" and .snapshot == $snapshot' <<< "$output"
    [ "$(grep -c '^restore-point$' "$fx_calls")" = 1 ]

    fx_request_id=11111111111111111111111111111111
    run restore "$(backup_request tenant-one site-one "$fx_request_id" 2 "$(printf '%064d' 9)")"
    [ "$status" -eq 4 ]
    [ ! -e "$fx_state/backup/$fx_installation/restore-$fx_request_id.json" ]
    [ "$(grep -c '^restore$' "$fx_calls")" = 1 ]
}

@test "restore stages and verifies one exact snapshot then retries the applied receipt" {
    run restore
    [ "$status" -eq 0 ]
    jq -e --arg request "$fx_request_id" --arg snapshot "$fx_snapshot" --arg staging "$fx_installation/$fx_request_id" '
        . == {site:"site-one", domain:"site.example", request_id:$request, state:"applied", snapshot:$snapshot,
              backed_up_at:1700000000, verified_at:1700000010, files:3, bytes:2048, staging:$staging}' <<< "$output"
    [ -f "$(staging_tree)/index.html" ]
    [ "$(stat -c '%u:%g:%a' -- "$fx_tree/var/lib/lemper-panel-restores")" = 0:0:700 ]
    local receipt="$fx_state/backup/$fx_installation/restore-$fx_request_id.json"
    [ "$(stat -c '%u:%g:%a' -- "$receipt")" = 0:0:600 ]
    jq -e --arg snapshot "$fx_snapshot" '.state == "applied" and .snapshot == $snapshot and .files == 3' "$receipt"
    [ "$(grep -c '^restore-point$' "$fx_calls")" = 1 ]
    [ "$(grep -c '^restore$' "$fx_calls")" = 1 ]
    [ "$(grep -c '^verify$' "$fx_calls")" = 1 ]

    run restore
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' <<< "$output"
    [ "$(grep -c '^restore-point$' "$fx_calls")" = 1 ]
    [ "$(grep -c '^restore$' "$fx_calls")" = 1 ]
    [ "$(grep -c '^verify$' "$fx_calls")" = 1 ]
}

@test "restore refuses a staging copy that cannot fit the live hard quota" {
    fx_quota='0 0 0 1 0 4096'
    run restore
    [ "$status" -eq 6 ]
    [ ! -e "$fx_state/backup/$fx_installation/restore-$fx_request_id.json" ]
    [ ! -e "$fx_tree/var/lib/lemper-panel-restores/$fx_installation/$fx_request_id" ]
    ! grep -qx '^restore$' "$fx_calls"
    fx_quota='0 0 0 4096 0 4'
    run restore
    [ "$status" -eq 6 ]
}

@test "restore fails closed without a version 2 restore point or the restore grant" {
    fx_restore_point_fail=true
    run restore
    [ "$status" -eq 4 ]
    [ ! -e "$fx_state/backup/$fx_installation/restore-$fx_request_id.json" ]
    ! grep -qx '^restore$' "$fx_calls"

    fx_restore_point_fail=false
    fx_actions='["site.read","site.backup.read"]'
    run restore
    [ "$status" -eq 3 ]
    [ ! -e "$fx_state/backup/$fx_installation/restore-$fx_request_id.json" ]
    ! grep -qx '^restore$' "$fx_calls"
}

@test "restore rejects a conflicting or insecure receipt before touching staging" {
    run restore
    [ "$status" -eq 0 ]
    local receipt="$fx_state/backup/$fx_installation/restore-$fx_request_id.json"
    jq '.request.site = "other-site"' "$receipt" > "$receipt.next"
    chmod 0600 "$receipt.next"
    mv -T "$receipt.next" "$receipt"
    run restore
    [ "$status" -eq 4 ]

    chmod 0644 "$receipt"
    run restore
    [ "$status" -eq 1 ]
    [ "$(grep -c '^restore$' "$fx_calls")" = 1 ]
}

@test "restore keeps a pending receipt after verification failure and retries safely" {
    fx_verify_fail=true
    run restore
    [ "$status" -eq 4 ]
    local receipt="$fx_state/backup/$fx_installation/restore-$fx_request_id.json"
    jq -e '.state == "pending"' "$receipt"
    [ -f "$(staging_tree)/index.html" ]
    [ "$(grep -c '^verify$' "$fx_calls")" = 1 ]

    fx_verify_fail=false
    run restore
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' "$receipt"
    [ "$(grep -c '^restore-point$' "$fx_calls")" = 1 ]
    [ "$(grep -c '^restore$' "$fx_calls")" = 2 ]
    [ "$(grep -c '^verify$' "$fx_calls")" = 2 ]
}

@test "apps gateway service grants a root-only restore staging directory" {
    grep -Fqx 'StateDirectory=lemper-panel-apps lemper-panel-restores lemper-panel-exports' "$base/etc/systemd/lemper-panel-apps.service"
    grep -Fqx 'StateDirectoryMode=0700' "$base/etc/systemd/lemper-panel-apps.service"
    grep -Fqx 'ProtectSystem=strict' "$base/etc/systemd/lemper-panel-apps.service"
    grep -Fqx 'ReadWritePaths=/etc/lemper/hosting -/run/mysqld' "$base/etc/systemd/lemper-panel-apps.service"
}

#!/usr/bin/env bats

load env_helper

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'requires disposable Linux root'
    unit_setup
    fixture="$TEST_TMPDIR/host"
    alpha="$fixture/sites/customer a/public"
    beta="$fixture/sites/customer-b/public"
    receipts="$fixture/var/lib/lemper-panel-site-backups"
    mkdir -p -- "$alpha" "$beta" "$fixture/var/lib"
    chown daemon -- "$alpha"
    chown bin -- "$beta"
    export RESTIC_REPOSITORY="$fixture/repository" RESTIC_PASSWORD_FILE="$fixture/password"
    (umask 077; printf 'fixture-only\n' > "$RESTIC_PASSWORD_FILE")
    # Load only the needed core functions to keep Bats' own run helper.
    # shellcheck source=lib/core/args.sh
    . "$REAL_BASE_DIR/lib/core/args.sh"
    # shellcheck source=lib/core/security.sh
    . "$REAL_BASE_DIR/lib/core/security.sh"
    # shellcheck source=lib/core/execution.sh
    . "$REAL_BASE_DIR/lib/core/execution.sh"
    lemper_load_module runtime/data/commands
    lemper_load_module services/restic/backup
    lemper_load_module services/panel/publication
    # shellcheck source=lib/services/restic/site-backups.sh
    . "$REAL_BASE_DIR/lib/services/restic/site-backups.sh"
    fixture_id=$(printf '%064d' 1)
    installation_id="$fixture_id"
    scenario=ok
}

# Supply the publisher's verified binding contract. Use actual source dev/ino
# and exercise both the regular shared operation lock and the dry-run path.
lemper_panel_site_backup_binding() {
    local source_path login generation=5
    [[ "$1" == "$fixture" ]] || return 1
    if [[ "$DRYRUN" != true ]] && flock -n "$LEMPER_OPERATION_LOCK" true; then return 1; fi
    case "$2" in
        site-a) source_path="$alpha"; login=daemon ;;
        site-b) source_path="${alternate_beta:-$beta}"; login=bin ;;
        *) return 1 ;;
    esac
    if [[ "$2" == site-b && "$scenario" == reassign && -e "$fixture/read-back" ]]; then generation=6; fi
    jq -cnS --arg site "$2" --arg root "$source_path" --arg login "$login" --arg installation "$installation_id" \
        --argjson generation "$generation" --argjson uid "$(id -u "$login")" \
        --arg dev "$(stat -c %d -- "$source_path")" --arg ino "$(stat -c %i -- "$source_path")" \
        '{site:$site,domain:($site + ".example"),subject:$login,$login,$uid,$generation,$root,$dev,$ino,$installation}'
}

backup_sites() { lemper_with_lock lemper_restic_backup_sites "$fixture" "$@"; }
info() { printf '%s\n' "$1"; }
error() { printf '%s\n' "$1" >&2; }

# shellcheck disable=SC2317,SC2329 # Invoked by the service through lemper_exec.
restic() {
    local action="$1" listed="$beta" listed_id="$fixture_id"
    printf '%s\n' "$action" >> "$fixture/calls"
    case "$action" in
        backup)
            [[ "$scenario" != missing-summary ]] || return 0
            printf '{"message_type":"summary","snapshot_id":"%s"}\n' "${fixture_id:0:8}"
            [[ "$scenario" != backup-error ]] ;;
        ls)
            [[ "$4" == "${fixture_id:0:8}" || "$4" == "$fixture_id" ]] || return 1
            if [[ "$scenario" == wrong-snapshot ]]; then listed_id="f${fixture_id:1}"; fi
            jq -cn --arg id "$listed_id" --arg a "$alpha" --arg b "$beta" \
                '{struct_type:"snapshot",$id,time:"2025-01-01T12:00:00Z",tags:["lemper-data"],paths:[$a,$b]}'
            if [[ "$scenario" == missing ]]; then listed="/absent/public"; fi
            jq -cn --arg a "$alpha" --arg b "$listed" '[$a,$b][] | {struct_type:"node",type:"dir",path:.}'
            local file
            for file in data empty; do
                [[ -f "$alpha/$file" ]] || continue
                jq -cn --arg path "$alpha/$file" --argjson size "$(stat -c %s -- "$alpha/$file")" \
                    '{struct_type:"node",type:"file",path:$path,size:$size}'
            done
            [[ "$scenario" != ls-error ]] ;;
        dump)
            [[ "$2" == --archive && "$3" == tar && "$4" == --no-cache && "$5" == "$fixture_id" ]] || return 1
            case "$6" in "$alpha"|"$beta") ;; *) return 1 ;; esac
            if [[ "$6" == "$beta" ]]; then
                touch "$fixture/read-back"
                case "$scenario" in bad-archive) return 0 ;; dump-error) return 1 ;; esac
            fi
            tar -cf - --files-from /dev/null ;;
        *) return 1 ;;
    esac
}

@test "archive-facts counts regular files below the exact verified snapshot root" {
    printf 'alpha data\n' > "$alpha/data"
    : > "$alpha/empty"
    run lemper_restic_site_archive_facts "$fixture_id" "$alpha"
    [ "$status" -eq 0 ]
    [[ "$output" == $'2\t3\t11' ]]
    run lemper_restic_site_archive_facts "$fixture_id" "$fixture/sites/absent"
    [ "$status" -ne 0 ]
    run lemper_restic_site_archive_facts "${fixture_id:0:8}" "$alpha"
    [ "$status" -ne 0 ]
    scenario=wrong-snapshot run lemper_restic_site_archive_facts "$fixture_id" "$alpha"
    [ "$status" -ne 0 ]
}

@test "backup-sites rejects invalid or ambiguous batches and unsafe sources before repository access" {
    local ids=() i
    for ((i=0; i<65; i++)); do ids+=("site-$i"); done
    run backup_sites "${ids[@]}"
    [ "$status" -ne 0 ]
    run backup_sites
    [ "$status" -ne 0 ]
    for invalid in site-missing site-a ../site-b "$beta" -snapshot; do
        run backup_sites site-a "$invalid"
        [ "$status" -ne 0 ]
    done
    alternate_beta="$alpha" run backup_sites site-a site-b
    [ "$status" -ne 0 ]
    ln -s -- "${beta%/*}" "$fixture/shortcut"
    alternate_beta="$fixture/shortcut/public" run backup_sites site-a site-b
    [ "$status" -ne 0 ]
    chown bin -- "${beta%/*}"
    run backup_sites site-a site-b
    [ "$status" -ne 0 ]
    [[ ! -e "$fixture/calls" && ! -e "$receipts" ]]
}

@test "backup-sites dry-run validates the batch without a repository, receipt directory or lock file" {
    DRYRUN=true run backup_sites site-a site-b
    [ "$status" -eq 0 ]
    [[ ! -e "$fixture/calls" && ! -e "$receipts" && ! -e "$LEMPER_OPERATION_LOCK" ]]
}

@test "backup-sites keeps prior receipts on backup, membership, readback and binding failures" {
    mkdir -m0700 -- "$receipts"
    printf 'previous site-a proof\n' > "$receipts/site-a.json"
    chmod 0600 -- "$receipts/site-a.json"
    for scenario in backup-error missing-summary ls-error wrong-snapshot missing dump-error bad-archive reassign; do
        rm -f -- "$fixture/read-back" "$fixture/calls"
        run backup_sites site-a site-b
        [ "$status" -ne 0 ]
        [[ "$(cat "$receipts/site-a.json")" == 'previous site-a proof' ]]
        [[ "$(ls -A -- "$receipts")" == site-a.json ]]
        case "$scenario" in
            dump-error|bad-archive|reassign) [ -f "$fixture/read-back" ] ;;
            *) ! grep -qx dump "$fixture/calls" ;;
        esac
    done
}

@test "backup-sites fails preflight on insecure receipt directories and symlinked destinations" {
    mkdir -m0755 -- "$receipts"
    run backup_sites site-a
    [ "$status" -ne 0 ]
    chmod 0700 -- "$receipts"
    ln -s -- "$fixture/unchanged" "$receipts/site-a.json"
    run backup_sites site-a
    [ "$status" -ne 0 ]
    [[ ! -e "$fixture/calls" && ! -e "$fixture/unchanged" && -L "$receipts/site-a.json" ]]
}

@test "data backup-sites loads its authority dependencies and accepts only site backup options" {
    for option in --keep=1 --target=/staging --repo=private-sentinel; do
        run lemper_data_command backup-sites site-a "$option"
        [[ "$status" -ne 0 && "$output" != *private-sentinel* ]]
    done
    # Check the public command's loader and lock selection before fixture dispatch.
    lemper_with_lock() {
        [[ "$LEMPER_OPERATION_LOCK" == /run/lemper/operation.lock && "$DRYRUN" == true &&
            "$1" == lemper_restic_backup_sites && "$2" == '' && "$3" == site-b && $# == 3 ]] || return 1
        local dependency
        for dependency in lemper_panel_site_backup_identity lemper_panel_publication_site lemper_panel_receipt \
            lemper_panel_inventory lemper_nginx_site_webroots lemper_site_read_state; do
            declare -F "$dependency" >/dev/null || return 1
        done
    }
    run lemper_data_command backup-sites --dry-run site-b
    [[ "$status" == 0 && "$output" == *preflight* ]]
}

@test "real Restic verifies two same-basename site directories including an empty one in a single snapshot" {
    unset -f restic
    command -v restic >/dev/null || skip 'requires the distro Restic package'
    printf 'private customer data\n' > "$alpha/data"
    : > "$alpha/empty"
    restic init >/dev/null
    run backup_sites site-a site-b
    [[ "$status" == 0 && -z "$output" ]]
    local snapshot site path login
    snapshot=$(restic snapshots --json | jq -er --arg a "$alpha" --arg b "$beta" \
        'select(length == 1) | .[0] | select((.paths|sort) == ([$a,$b]|sort) and .tags == ["lemper-data"]) | .id')
    restic dump "$snapshot" "$alpha/data" | cmp - "$alpha/data"
    [ "$(stat -c '%u:%g:%a' -- "$receipts")" = 0:0:700 ]
    for site in site-a site-b; do
        if [[ "$site" == site-a ]]; then path="$alpha"; login=daemon; else path="$beta"; login=bin; fi
        [ "$(stat -c '%u:%g:%a:%h' -- "$receipts/$site.json")" = 0:0:600:1 ]
        jq -e --arg site "$site" --arg root "$path" --arg login "$login" --arg installation "$fixture_id" --arg snapshot "$snapshot" \
            --argjson uid "$(id -u "$login")" --arg dev "$(stat -c %d -- "$path")" --arg ino "$(stat -c %i -- "$path")" '
            keys == ["backed_up_at","binding","recovery_points","snapshot","verified_at","version"] and .version == 3
            and .snapshot == $snapshot
            and .binding == {$site,domain:($site + ".example"),subject:$login,$login,$uid,generation:5,$root,$dev,$ino,$installation}
            and .recovery_points == [{snapshot:$snapshot,backed_up_at:.backed_up_at,verified_at:.verified_at}]
            and (.backed_up_at | floor == . and . > 0) and .verified_at >= .backed_up_at and .verified_at <= now' \
            "$receipts/$site.json"
    done

    # A second snapshot may reuse data from a parent. Uncached verification
    # must still read those bytes and preserve both existing receipts on damage.
    sha256sum "$receipts"/*.json > "$fixture/prior-proofs"
    local index pack
    index=$(restic list index)
    pack=$(restic cat index "$index" | jq -er '.packs[] | select(any(.blobs[]; .type == "data")) | .id')
    [[ "$pack" =~ ^[0-9a-f]{64}$ ]]
    dd if=/dev/zero of="$RESTIC_REPOSITORY/data/${pack:0:2}/$pack" bs=1 count=32 conv=notrunc status=none
    run backup_sites site-a site-b
    [ "$status" -ne 0 ]
    sha256sum --check --status "$fixture/prior-proofs"
}

@test "backup-sites keeps a bounded deduplicated recovery history and upgrades a version 2 receipt" {
    mkdir -m0700 -- "$receipts"
    fixture_id=$(printf '%064d' 1)
    run backup_sites site-a site-b
    [ "$status" -eq 0 ]
    local old_snapshot="$fixture_id" old_binding i
    old_binding=$(lemper_with_lock lemper_panel_site_backup_binding "$fixture" site-a) || return 1
    (umask 077; jq -n --argjson binding "$old_binding" --arg snapshot "$old_snapshot" \
        '{version:2,$binding,$snapshot,backed_up_at:1600000000,verified_at:1600000010}' > "$receipts/site-a.json")
    for i in 2 3 4 5 6 7 8 9; do
        fixture_id=$(printf '%064d' "$i")
        run backup_sites site-a site-b
        [ "$status" -eq 0 ]
        if [[ "$i" == 2 ]]; then
            jq -e --arg old "$old_snapshot" '
                .version == 3 and (.recovery_points | length == 2)
                and .recovery_points[0].snapshot == ("0" * 63 + "2")
                and .recovery_points[1].snapshot == $old
            ' "$receipts/site-a.json"
        fi
    done
    jq -e --arg old "$old_snapshot" '
        .version == 3 and (.recovery_points | length == 8)
        and .recovery_points[0].snapshot == ("0" * 63 + "9")
        and .recovery_points[-1].snapshot == ("0" * 63 + "2")
        and any(.recovery_points[]; .snapshot == $old) == false
        and (.recovery_points | map(.snapshot) | length == (unique | length))
    ' "$receipts/site-a.json"

    fixture_id=$(printf '%064d' 9)
    run backup_sites site-a site-b
    [ "$status" -eq 0 ]
    jq -e '.recovery_points | length == 8 and (map(.snapshot) | length == (unique | length))' "$receipts/site-a.json"
}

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
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/site-promotion.sh"

    fx_tree="$BATS_TEST_TMPDIR/tree"
    fx_state="$fx_tree/var/lib/lemper-panel-apps/backup"
    fx_restores="$fx_tree/var/lib/lemper-panel-restores"
    fx_domain=site.example
    fx_site=site-one
    fx_root="$fx_tree/webroots/site"
    fx_installation=$(printf '%064d' 7)
    fx_request=0123456789abcdef0123456789abcdef
    fx_request_alt=11111111111111111111111111111111
    fx_snapshot=$(printf '%064d' 3)
    fx_snapshot_alt=$(printf '%064d' 4)
    fx_uid=$(id -u daemon)
    fx_calls="$BATS_TEST_TMPDIR/calls"
    fx_verify_fail=false
    fx_fail_stage=false
    : > "$fx_calls"
    install -d -m 0755 "$fx_tree" "$fx_tree/var" "$fx_tree/var/lib" "$fx_tree/webroots" "$fx_root"
    install -d -m 0700 "$fx_tree/var/lib/lemper-panel-apps" "$fx_state"
    install -d -m 0700 "$fx_state/$fx_installation"
    install -d -m 0700 "$fx_restores" "$fx_restores/$fx_installation" \
        "$fx_restores/$fx_installation/$fx_request" "$fx_restores/$fx_installation/$fx_request/tree$fx_tree/webroots/site"
    fx_staged="$fx_restores/$fx_installation/$fx_request/tree$fx_root"
    printf 'old\n' > "$fx_root/index.html"
    printf 'new\n' > "$fx_staged/index.html"
    printf 'asset\n' > "$fx_staged/app.js"
    jq -n --arg subject tenant-one --arg site "$fx_site" --arg request_id "$fx_request" \
        --arg snapshot "$fx_snapshot" --arg installation "$fx_installation" '
        {request:{subject:$subject, site:$site, generation:2, request_id:$request_id, snapshot:$snapshot},
         snapshot:$snapshot, backed_up_at:1700000000, verified_at:1700000010,
         state:"applied", staging:($installation + "/" + $request_id), files:2, bytes:10}
    ' > "$fx_state/$fx_installation/restore-$fx_request.json"
    chmod 0600 "$fx_state/$fx_installation/restore-$fx_request.json"

    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_site_backup_claim() {
        [[ "$2" == "$fx_site" ]] || return 4
        jq -nc --arg domain "$fx_domain" --arg root "$fx_root" --argjson uid "$fx_uid" '
            {site:"site-one", domain:$domain, subject:"tenant-one", login:"daemon", uid:$uid,
             generation:2, root:$root}'
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_site_backup_identity() {
        jq -c --arg installation "$fx_installation" '. + {dev:"1", ino:"2", installation:$installation}' <<< "$1"
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_site_backup_restore_point() {
        [[ "$4" == "$fx_snapshot" ]] || return 4
        jq -nc --arg snapshot "$fx_snapshot" \
            '{snapshot:$snapshot, backed_up_at:1700000000, verified_at:1700000010}'
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_backup_receipt() { jq -c . "$1"; }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_panel_backup_verify_restore() {
        printf 'verify\n' >> "$fx_calls"
        [[ "$fx_verify_fail" != true && "$1" == "$fx_snapshot" && "$2" == "$fx_root" && -d "$3" ]]
    }
    # shellcheck disable=SC2329 # Invoked by the sourced promotion module.
    lemper_exec() {
        if [[ "$fx_fail_stage" == true && "$1" == mv && "$4" == "$fx_staged" ]]; then
            printf 'fail-stage\n' >> "$fx_calls"
            return 1
        fi
        "$@"
    }
}

@test "promotion review accepts the current binding and staged recovery point without changing live files" {
    run lemper_panel_site_promotion_target "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e --arg root "$fx_root" --arg staged "$fx_staged" '
        .state == "review" and .site == "site-one" and .domain == "site.example"
        and .site_root == $root and .staged == $staged and .files == 2 and .bytes == 10
    ' <<< "$output"
    grep -Fxq old "$fx_root/index.html"
    grep -Fxq new "$fx_staged/index.html"
    [ ! -e "$fx_root.lemper-rollback-$fx_request" ]
    [ ! -e "$fx_tree/var/lib/lemper-panel-promotions" ]
}

@test "promotion swaps the verified tree, keeps the previous tree and replays without staging" {
    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e --arg root "$fx_root" --arg previous "$fx_root.lemper-rollback-$fx_request" '
        .state == "applied" and .site_root == $root and .previous == $previous
    ' <<< "$output"
    grep -Fxq new "$fx_root/index.html"
    grep -Fxq old "$fx_root.lemper-rollback-$fx_request/index.html"
    [ ! -e "$fx_staged" ]
    receipt="$fx_tree/var/lib/lemper-panel-promotions/$fx_installation/promote-$fx_request.json"
    [ -f "$receipt" ] && [ "$(stat -c '%u:%a' -- "$receipt")" == 0:600 ]
    jq -e '.state == "applied" and .promoted_at > 0 and .files == 2 and .bytes == 10' "$receipt"

    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' <<< "$output"
    grep -Fxq new "$fx_root/index.html"
    [ "$(grep -c '^verify$' "$fx_calls")" = 1 ]
}

@test "promotion refuses a snapshot outside the current verified receipt history" {
    jq --arg snapshot "$fx_snapshot_alt" '.request.snapshot = $snapshot | .snapshot = $snapshot' \
        "$fx_state/$fx_installation/restore-$fx_request.json" > "$fx_state/$fx_installation/next"
    mv -T -- "$fx_state/$fx_installation/next" "$fx_state/$fx_installation/restore-$fx_request.json"
    run lemper_panel_site_promotion_target "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq old "$fx_root/index.html"
    grep -Fxq new "$fx_staged/index.html"
    [ ! -e "$fx_tree/var/lib/lemper-panel-promotions" ]
}

@test "promotion refuses staged content that no longer matches the receipt counts" {
    printf 'extra\n' > "$fx_staged/extra.txt"
    run lemper_panel_site_promotion_target "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq old "$fx_root/index.html"
    [ -e "$fx_staged/extra.txt" ]
    [ ! -e "$fx_root.lemper-rollback-$fx_request" ]
}

@test "a failed second rename restores the live tree and a retry resumes the receipt" {
    fx_fail_stage=true
    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 1 ]
    grep -Fxq old "$fx_root/index.html"
    [ -e "$fx_staged/index.html" ]
    [ ! -e "$fx_root.lemper-rollback-$fx_request" ]
    receipt="$fx_tree/var/lib/lemper-panel-promotions/$fx_installation/promote-$fx_request.json"
    jq -e '.state == "pending" and .promoted_at == 0' "$receipt"

    fx_fail_stage=false
    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 0 ]
    jq -e '.state == "applied"' <<< "$output"
    grep -Fxq new "$fx_root/index.html"
    grep -Fxq old "$fx_root.lemper-rollback-$fx_request/index.html"
    jq -e '.state == "applied" and .promoted_at > 0' "$receipt"
}

@test "an interrupted promotion with an ambiguous tree state fails closed" {
    fx_fail_stage=true
    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 1 ]
    rm -rf -- "$fx_staged"
    fx_fail_stage=false
    run lemper_panel_site_promote "$fx_tree" "$fx_site" "$fx_request"
    [ "$status" -eq 4 ]
    grep -Fxq old "$fx_root/index.html"
    [ ! -e "$fx_root.lemper-rollback-$fx_request" ]
}

@test "promotion rejects malformed identifiers before reading receipts" {
    run lemper_panel_site_promotion_target "$fx_tree" '../site' "$fx_request"
    [ "$status" -eq 3 ]
    run lemper_panel_site_promotion_target "$fx_tree" "$fx_site" short
    [ "$status" -eq 3 ]
    [ ! -s "$fx_calls" ]
}

@test "panel promote-site previews by default and applies only with --confirm" {
    [[ -x "$(command -v jq)" ]] || skip "jq is required"
    export REAL_BASE_DIR="$base"
    run bash -c '
        . "$REAL_BASE_DIR/lib/core/loader.sh"
        lemper_load_module runtime/panel/commands
        lemper_load_module() { :; }
        lemper_with_lock() { local callback="$1"; shift; "$callback" "$@"; }
        lemper_panel_site_promotion_target() {
            jq -nc --arg request "$2" "{state:\"review\", site:\"site-one\", domain:\"site.example\",
                snapshot:\"s\", staged:\"/stage\", site_root:\"/live\", files:2, bytes:10,
                previous:\"/previous\", request_id:\$request}"
        }
        lemper_panel_site_promote() {
            jq -nc --arg request "$3" "{state:\"applied\", site:\"site-one\", domain:\"site.example\",
                snapshot:\"s\", site_root:\"/live\", previous:\"/previous\", files:2, bytes:10,
                request_id:\$request}"
        }
        export DRYRUN=false
        lemper_panel_command promote-site site-one 0123456789abcdef0123456789abcdef || exit 1
        lemper_panel_command promote-site site-one 0123456789abcdef0123456789abcdef --confirm || exit 1
        lemper_panel_command promote-site ../site 0123456789abcdef0123456789abcdef >/dev/null 2>&1
        [[ $? == 2 ]] || exit 2
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *'Review the staged tree, then repeat with --confirm'* ]]
    [[ "$output" == *'Promoted site-one (site.example)'* ]]
}

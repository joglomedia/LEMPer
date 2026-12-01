#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The guarded signed-package rehearsal supplies both enrolled subjects and origins.

panel_recovery_before_update() {
    local base=/var/lib/lemper-panel-checkpoints name=before-panel-update role
    [[ $("$binary" version) == 'lemper-panel 0.14.0 inventory-v1' ]]
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_account_home "$admin_host" admin-session "$admin_subject"
    panel_account_issue_credentials tenant "$second_subject" dr-pending invite
    cp -- "$work/tenant-session.cookies" "$work/tenant-before-checkpoint.cookies"
    cp -- "$work/admin-session.cookies" "$work/admin-before-checkpoint.cookies"
    sha256sum -- "$pin" /var/lib/lemper-panel-installation /etc/lemper/installed/panel \
        "$panel_inputs/enrollments.json" "$panel_inputs/current-bindings.json" >"$work/dr-preserved.sha256"
    lemperctl panel checkpoint "$name"
    if lemperctl panel checkpoint "$name" || lemperctl panel restore-checkpoint ../before-panel-update; then return 1; fi
    [[ $(stat -c '%u:%g:%a' -- "$base") == 0:0:700 && $(stat -c '%u:%g:%a' -- "$base/$name") == 0:0:700 ]]
    for role in tenant admin; do
        [[ $(stat -c '%u:%g:%a:%h' -- "$base/$name/$role.db") == 0:0:600:1 ]]
        if runuser -u "lemper-panel-$role" -- test -r "$base/$name/$role.db"; then return 1; fi
    done
    # Sessions issued after capture must also be revoked. This fresh admin
    # login advances the persisted one-time-code counter beyond the snapshot.
    rm -- "$work/tenant-session.cookies" "$work/admin-session.cookies"
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-initial
    panel_otp_fresh "$work" admin-initial
    panel_account_login accept "$admin_host" admin-session "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
    site_survives
}

panel_recovery_partial_failure() (
    local txn=/var/lib/lemper-panel-checkpoints/.transaction db=/var/lib/lemper-panel-admin/access.db ready writer
    # Hold a reserved lock in the second destination. SQLite still permits a
    # consistent backup and preparation of both databases and the first write.
    coproc DR_LOCK { exec runuser -u lemper-panel-admin -- stdbuf -oL sqlite3 -batch -bail -init /dev/null "$db"; }
    writer=$DR_LOCK_PID
    trap 'kill "$writer" 2>/dev/null || :' EXIT
    printf 'BEGIN IMMEDIATE;\nSELECT 1;\n' >&"${DR_LOCK[1]}"
    read -r -t 10 ready <&"${DR_LOCK[0]}"
    [[ "$ready" == 1 ]]
    if lemperctl panel restore-checkpoint before-panel-update >"$work/dr-locked" 2>&1; then return 1; fi
    # Rollback of the locked second role is deliberately deferred. The web
    # sockets and the account-writing gateway stay fenced until reconciliation.
    [[ -f "$txn/undo" && -f "$txn/dirty-tenant" && -f "$txn/dirty-admin" && -f "$txn/closed" ]]
    local unit
    for unit in lemper-panel@tenant.socket lemper-panel@admin.socket lemper-panel-accounts.socket; do
        [[ $(systemctl show -p ActiveState --value "$unit") == inactive ]]
    done
    site_survives
    printf 'ROLLBACK;\n.quit\n' >&"${DR_LOCK[1]}"
    wait "$writer"
    trap - EXIT
    # The first retry finishes the interrupted attempt and reports rollback.
    if lemperctl panel restore-checkpoint before-panel-update >"$work/dr-undo" 2>&1; then return 1; fi
    [[ ! -e "$txn" ]]
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_account_home "$admin_host" admin-session "$admin_subject"
)

panel_recovery_after_failed_update() {
    [[ $("$binary" version) == 'lemper-panel 0.14.0 inventory-v1' ]]
    panel_recovery_partial_failure
    lemperctl panel restore-checkpoint before-panel-update
    panel_account_home "$tenant_host" tenant-before-checkpoint
    panel_account_home "$admin_host" admin-before-checkpoint
    panel_account_home "$tenant_host" tenant-session
    panel_account_home "$admin_host" admin-session
    panel_account_redeem deny "$tenant_host" dr-spent-invite "$second_subject" dr-pending rejected
    panel_account_login accept "$tenant_host" tenant-session "$tenant_subject" tenant-initial
    panel_otp_fresh "$work" admin-initial
    panel_account_login accept "$admin_host" admin-session "$admin_subject" admin-initial \
        --data-urlencode "otp@$work/admin-initial.otp"
    panel_account_home "$tenant_host" tenant-session "$tenant_subject"
    panel_account_home "$admin_host" admin-session "$admin_subject"
    sha256sum --strict --check "$work/dr-preserved.sha256"
    site_survives
}

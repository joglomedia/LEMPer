#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Recovery                                                   |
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

# The SQLite operations below run as the corresponding role identity. The
# backup API reads SQLite's committed view, including outstanding WAL pages.
function lemper_panel_recovery_sql() {
    /usr/bin/sqlite3 -batch -bail -init /dev/null -cmd 'PRAGMA trusted_schema=OFF' "$@"
}

function lemper_panel_recovery_verify_db() {
    local db="$1" role="$2" installation="$3" fingerprint
    # Both supported binaries use the exact schema from internal/auth/{store,installation}.go.
    # Include index definitions, constraints, triggers and views in the fingerprint.
    fingerprint=$(lemper_panel_recovery_sql -readonly "$db" \
        "SELECT hex(type),hex(name),hex(tbl_name),hex(coalesce(sql,'')) FROM sqlite_schema ORDER BY type,name;" |
        sha256sum) || return 1
    [[ "${fingerprint%% *}" == a697c5b41c02d5b525e2ba2ebbda3ddf2bbc609975a70a507583498de9f1b947 ]] || return 1
    local result
    result=$(lemper_panel_recovery_sql -readonly "$db" 'PRAGMA integrity_check; PRAGMA foreign_key_check;
        PRAGMA user_version; PRAGMA application_id;
        SELECT id,role FROM store_role; SELECT singleton,id FROM installation;') || return 1
    [[ "$result" == $'ok\n0\n0\n1|'"$role"$'\n1|'"$installation" ]]
}

function lemper_panel_recovery_role() (
    set -o pipefail
    local action="$1" role="$2" lifetime_id="$3" dir="/var/lib/lemper-panel-$2" tmp suffix metadata identity
    [[ "$role" =~ ^(tenant|admin)$ && "$lifetime_id" =~ ^[a-f0-9]{64}$ && "$EUID" != 0 &&
        "$(id -un)" == "lemper-panel-$role" ]] || return 1
    identity=$(id -g) || return 1
    identity="$EUID:$identity"
    [[ ! -L "$dir" && "$(stat -c '%u:%g:%a' -- "$dir")" == "$identity:700" && -f "$dir/access.db" ]] || return 1
    for suffix in '' -wal -shm -journal; do
        local file="$dir/access.db$suffix"
        [[ -e "$file" || -L "$file" ]] || continue
        metadata=$(stat -c '%u:%g:%a:%h' -- "$file") || return 1
        [[ -f "$file" && ! -L "$file" && "$metadata" == "$identity:600:1" ]] || return 1
    done
    umask 077
    tmp=$(mktemp -d -- "$dir/.recovery.XXXXXXXX") || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    cd "$tmp" || return 1
    lemper_panel_recovery_snapshot "$action" "$role" "$lifetime_id"
)

# The caller creates an empty private working directory immediately beneath
# the verified role's state directory. No path or SQL comes from CLI input.
function lemper_panel_recovery_snapshot() {
    local action="$1" role="$2" lifetime_id="$3"
    case "$action" in
        save)
            lemper_panel_recovery_sql -readonly ../access.db '.backup snapshot.db' &&
                lemper_panel_recovery_verify_db snapshot.db "$role" "$lifetime_id" &&
                cat -- snapshot.db ;;
        prepare)
            cat >snapshot.db && lemper_panel_recovery_verify_db snapshot.db "$role" "$lifetime_id" || return 1
            lemper_panel_recovery_verify_db ../access.db "$role" "$lifetime_id" || return 1
            # Symmetric set equality covers deletions, new accounts, rotations,
            # disable/recovery and enrollment. Preserve current replay/lockout
            # counters even if only logins occurred since the checkpoint.
            local credentials='subject,state,revision,invite_digest,invite_expires,password_salt,password_hash,totp_secret'
            lemper_panel_recovery_sql snapshot.db "PRAGMA journal_mode=DELETE;
                PRAGMA secure_delete=ON;
                ATTACH 'file:../access.db?mode=ro' AS live;
                BEGIN;
                CREATE TEMP TABLE compatible(ok INTEGER NOT NULL CHECK(ok=1));
                INSERT INTO compatible SELECT NOT EXISTS(
                    SELECT $credentials FROM main.accounts EXCEPT SELECT $credentials FROM live.accounts)
                    AND NOT EXISTS(
                    SELECT $credentials FROM live.accounts EXCEPT SELECT $credentials FROM main.accounts);
                UPDATE main.accounts AS a SET (totp_step,attempt_count,attempt_until) =
                    (SELECT max(a.totp_step,b.totp_step),b.attempt_count,b.attempt_until
                     FROM live.accounts AS b WHERE b.subject=a.subject);
                DELETE FROM main.sessions;
                UPDATE main.accounts SET invite_digest=NULL, invite_expires=0,
                    revision=revision+1, state='disabled', password_salt=NULL, password_hash=NULL,
                    totp_secret=NULL, totp_step=-1 WHERE state='pending';
                UPDATE main.accounts SET invite_digest=NULL,invite_expires=0
                    WHERE invite_digest IS NOT NULL OR invite_expires!=0;
                COMMIT;" >/dev/null &&
                lemper_panel_recovery_verify_db snapshot.db "$role" "$lifetime_id" && cat -- snapshot.db ;;
        write)
            cat >snapshot.db && lemper_panel_recovery_verify_db snapshot.db "$role" "$lifetime_id" &&
                lemper_panel_recovery_sql ../access.db '.restore snapshot.db' &&
                lemper_panel_recovery_verify_db ../access.db "$role" "$lifetime_id" ;;
        *) return 1 ;;
    esac
}

function lemper_panel_recovery_run_role() (
    local action="$1" role="$2" record="${identities[$2]}"
    # The trusted timeout supervisor retains the core lock until its worker
    # exits, including when the invoking CLI is killed in the middle of a write.
    # Drop the descriptor before any process changes to an unprivileged UID.
    cd / || return 1
    # shellcheck disable=SC2154 # lemper_with_lock dynamically scopes the descriptor.
    # shellcheck disable=SC2016 # The fixed child script takes only positional parameters.
    lemper_exec /usr/bin/timeout --kill-after=2s 120s /usr/bin/env -i PATH=/usr/bin:/bin LC_ALL=C \
        /usr/bin/bash -c 'lockfd=$1; shift; exec {lockfd}>&- || exit 1; exec "$@"' _ "$fd" \
        /usr/bin/setpriv --reuid "${record%:*}" --regid "${record#*:}" --clear-groups --no-new-privs \
        --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
        /usr/bin/bash -c '. "$1" && lemper_panel_recovery_role "$2" "$3" "$4"' _ \
        "$module" "$action" "$role" "$installation" 2>/dev/null
)

function lemper_panel_recovery_context() {
    local lifetime=/var/lib/lemper-panel-installation receipt=/etc/lemper/panel/identities role record
    local binary=/usr/local/lib/lemper-panel/lemper-panel
    lemper_panel_publication_installed '' && lemper_panel_root_file "$lifetime" &&
        [[ "$(stat -c '%g:%a:%s' "$lifetime")" == 0:644:65 ]] && read -r installation <"$lifetime" &&
        [[ "$installation" =~ ^[a-f0-9]{64}$ ]] && lemper_panel_root_file "$receipt" 07177 || return 1
    local records=()
    for role in tenant admin; do
        record=$(lemper_panel_account "lemper-panel-$role") || return 1
        records+=("$record")
        identities[$role]="${record#* }"
        [[ "${identities[$role]}" =~ ^[1-9][0-9]{0,9}:[1-9][0-9]{0,9}$ ]] || return 1
    done
    [[ "${identities[tenant]%:*}" != "${identities[admin]%:*}" && "${identities[tenant]#*:}" != "${identities[admin]#*:}" ]] &&
        cmp -s -- "$receipt" <(printf '%s\n' "${records[@]}") || return 1
    release=$(exec {fd}>&-; lemper_panel_version "$binary") || return 1
    [[ "$release" == 'lemper-panel 0.14.0 inventory-v1' || "$release" == 'lemper-panel 0.15.0 inventory-v1' ]] || return 1
    digest=$(sha256sum -- "$binary") || return 1
    digest="${digest%% *}"
}

function lemper_panel_recovery_manifest() {
    printf '%s\n' 'lemper-panel-account-checkpoint-v1' "$installation" "$release" "$digest" \
        "tenant ${identities[tenant]}" "admin ${identities[admin]}"
}

function lemper_panel_recovery_pair() (
    local pair="$1" role
    [[ ! -L "$pair" && -d "$pair" && "$(stat -c '%u:%g:%a' -- "$pair")" == 0:0:700 ]] || return 1
    cd "$pair" || return 1
    for role in tenant admin; do lemper_panel_publication_private_file "$role.db" || return 1; done
    lemper_panel_publication_private_file manifest && lemper_panel_publication_private_file hashes &&
        cmp -s -- manifest <(lemper_panel_recovery_manifest) || return 1
    local hashes
    hashes=$(sha256sum -- tenant.db admin.db) && cmp -s -- hashes <(printf '%s\n' "$hashes")
)

function lemper_panel_recovery_save() {
    local pair="$1" role
    lemper_exec mkdir -m 0700 -- "$pair" || return 1
    for role in tenant admin; do
        lemper_panel_recovery_run_role save "$role" </dev/null >"$pair/$role.db" || return 1
    done
    lemper_panel_recovery_manifest >"$pair/manifest" &&
        (cd "$pair" && sha256sum -- tenant.db admin.db >hashes) && lemper_panel_recovery_pair "$pair"
}

# Persistent unit conditions prevent socket activation and reboot from serving
# either half of an interrupted restore. All drop-ins belong to this one
# operation and gate only the web endpoints and the account-writing gateway.
function lemper_panel_recovery_guard_text() {
    printf '[Unit]\nConditionPathExists=!%s/closed\n' "$txn"
}

function lemper_panel_recovery_units() {
    local operation="$1" unit dir drop fragment overrides state expected
    for unit in "${units[@]}"; do
        dir="/etc/systemd/system/$unit.d"
        drop="$dir/90-lemper-account-recovery.conf"
        lemper_directory_trusted "$dir" || return 1
        if [[ -e "$drop" || -L "$drop" ]]; then
            lemper_panel_root_file "$drop" && cmp -s -- "$drop" <(lemper_panel_recovery_guard_text) || return 1
        fi
        case "$operation" in
            inspect)
                [[ ! -e "$drop" ]] || return 1
                expected="$unit"
                if [[ "$unit" == *@* ]]; then expected="lemper-panel@.${unit##*.}"; fi
                fragment=$(systemctl show -p FragmentPath --value "$unit") &&
                    overrides=$(systemctl show -p DropInPaths --value "$unit") &&
                    [[ "$fragment" == "/etc/systemd/system/$expected" && -z "$overrides" ]] || return 1
                state=$(systemctl show -p ActiveState --value "$unit") || return 1
                case "$state" in
                    active) printf '%s\n' "$unit" ;;
                    inactive | failed) ;;
                    *) return 1 ;;
                esac ;;
            guard)
                if [[ ! -f "$drop" ]]; then
                    [[ -d "$dir" ]] || lemper_exec mkdir -m 0755 -- "$dir" || return 1
                    lemper_panel_replace "$txn/condition" "$drop" 0644 || return 1
                fi ;;
            release)
                if [[ -f "$drop" ]]; then
                    lemper_exec rm -- "$drop" || return 1
                    # Preserve any other contents, including local operator overrides.
                    lemper_exec rmdir --ignore-fail-on-non-empty -- "$dir" || return 1
                fi ;;
            *) return 1 ;;
        esac
    done
}

function lemper_panel_recovery_stop() {
    local unit state
    lemper_panel_recovery_units guard && lemper_exec sync -f /etc/systemd/system &&
        lemper_exec systemctl daemon-reload && lemper_panel_stop "${units[@]}" || return 1
    for unit in "${units[@]}"; do
        state=$(systemctl show -p ActiveState --value "$unit") && [[ "$state" == inactive ]] || return 1
    done
}

function lemper_panel_recovery_finish() {
    local role unit retired
    local active=()
    if [[ -f "$txn/undo" ]]; then
        lemper_panel_recovery_stop && lemper_panel_recovery_pair "$txn/original" || return 1
        for role in tenant admin; do
            [[ -f "$txn/dirty-$role" ]] || continue
            lemper_panel_recovery_run_role write "$role" <"$txn/original/$role.db" >/dev/null || return 1
        done
        lemper_exec rm -- "$txn/undo" && lemper_exec sync -f "$txn" || return 1
    fi
    # No writes can follow this point. A failure to restart is retryable
    # without rolling accounts back over requests served after this point.
    lemper_exec rm -f -- "$txn/closed" && lemper_exec sync -f "$txn" &&
        lemper_panel_recovery_units release && lemper_exec sync -f /etc/systemd/system &&
        lemper_exec systemctl daemon-reload || return 1
    for unit in "${units[@]}"; do
        if grep -Fxq -- "$unit" "$txn/active"; then active+=("$unit"); fi
    done
    if ((${#active[@]})); then lemper_exec systemctl start "${active[@]}" || return 1; fi
    # Rename first so an interruption during garbage collection cannot leave a
    # partially removed journal in the path used by the next invocation.
    retired=$(lemper_exec mktemp -d -- "$base/.finished.XXXXXXXX") || return 1
    lemper_exec mv -Tf -- "$txn" "$retired" && lemper_exec sync -f "$base" &&
        lemper_exec rm -rf -- "$retired"
}

function lemper_panel_recovery_cleanup() {
    local status="$1"
    trap - EXIT
    trap '' HUP TERM INT
    if ! lemper_panel_recovery_finish; then
        error "Panel account maintenance needs attention. Correct the failure and repeat the same command."
        return 1
    fi
    return "$status"
}

function lemper_panel_recovery_command() (
    set +x
    set -o pipefail
    local LC_ALL=C action="${1:-}" name="${2:-}" base=/var/lib/lemper-panel-checkpoints
    local txn="$base/.transaction" role installation release digest module stage interrupted=true
    local -A identities=()
    local units=(lemper-panel@tenant.socket lemper-panel@admin.socket lemper-panel-accounts.socket
        lemper-panel@tenant.service lemper-panel@admin.service lemper-panel-accounts.service)
    [[ $# == 2 && "$name" =~ ^[a-z][a-z0-9_-]{0,47}$ && "$action" =~ ^(checkpoint|restore-checkpoint)$ ]] || return 2
    [[ "$EUID" == 0 ]] || return 1
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would $action panel accounts."; return 0; fi
    umask 077
    ulimit -c 0 || return 1
    module=$(realpath -e -- "${BASH_SOURCE[0]}") || return 1
    if ! lemper_panel_root_file "$module" || ! lemper_panel_root_file /usr/bin/sqlite3 ||
        ! lemper_directory_trusted "$base" || ! lemper_panel_recovery_context; then
        error "Verify the installed panel receipt, binary, service identities and sqlite3 package before recovery."
        return 1
    fi
    if [[ ! -d "$base" ]]; then lemper_exec mkdir -m 0700 -- "$base" || return 1; fi
    [[ "$(stat -c '%u:%g:%a' -- "$base")" == 0:0:700 ]] || return 1
    if [[ -e "$txn" || -L "$txn" ]]; then
        if ! lemper_directory_trusted "$txn" || ! cmp -s -- "$txn/request" <(printf '%s %s\n' "$action" "$name") ||
            ! cmp -s -- "$txn/context" <(lemper_panel_recovery_manifest); then
            error "A different panel maintenance request or installation is pending."
            return 1
        fi
        if [[ -f "$txn/applied" ]] || { [[ "$action" == checkpoint ]] && lemper_panel_recovery_pair "$base/$name"; }; then
            interrupted=false
        fi
        lemper_panel_recovery_finish || { error "Panel maintenance remains pending. Repeat the same command."; return 1; }
        if [[ "$interrupted" == true ]]; then
            error "The interrupted operation was rolled back. Repeat the command to perform it."
            return 1
        fi
        info "Panel account maintenance completed."
        return 0
    fi
    if [[ "$action" == checkpoint ]]; then
        [[ ! -e "$base/$name" && ! -L "$base/$name" ]] || { error "Checkpoint name already exists."; return 1; }
    elif ! lemper_panel_recovery_pair "$base/$name"; then
        error "Checkpoint verification failed. Verify the name, original installation and exact signed panel binary."
        return 1
    fi
    stage=$(lemper_exec mktemp -d -- "$base/.preparing.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf -- "$stage"' EXIT
    lemper_panel_recovery_units inspect >"$stage/active" && lemper_panel_recovery_guard_text >"$stage/condition" &&
        lemper_panel_recovery_manifest >"$stage/context" && printf '%s %s\n' "$action" "$name" >"$stage/request" &&
        lemper_exec touch "$stage/closed" && lemper_exec sync -f "$stage" &&
        lemper_exec mv -T -- "$stage" "$txn" || return 1
    trap 'lemper_panel_recovery_cleanup "$?" || exit 1' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! lemper_exec sync -f "$base" || ! lemper_panel_recovery_stop || ! lemper_panel_recovery_save "$txn/original"; then
        error "Could not quiesce the panel and verify both existing account databases."
        return 1
    fi
    if [[ "$action" == checkpoint ]]; then
        lemper_exec sync -f "$txn" && lemper_exec mv -T -- "$txn/original" "$base/$name" &&
            lemper_exec sync -f "$base" || return 1
    else
        for role in tenant admin; do
            lemper_panel_recovery_run_role prepare "$role" <"$base/$name/$role.db" >"$txn/new-$role.db" || {
                error "Cannot restore $role accounts. Check for changed credentials, account history or incompatible data."
                return 1
            }
        done
        lemper_exec touch "$txn/undo" && lemper_exec sync -f "$txn" || return 1
        for role in tenant admin; do
            if ! lemper_exec touch "$txn/dirty-$role" || ! lemper_exec sync -f "$txn" ||
                ! lemper_panel_recovery_run_role write "$role" <"$txn/new-$role.db" >/dev/null; then
                error "Could not restore both account databases. Rolling back the pair."
                return 1
            fi
        done
        lemper_exec mv -T -- "$txn/undo" "$txn/applied" && lemper_exec sync -f "$txn" || return 1
    fi
    lemper_panel_recovery_cleanup 0 || return 1
    info "Panel account $action completed for $name."
)

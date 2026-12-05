#!/usr/bin/env bats

setup() {
    root="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=lib/services/panel/recovery.sh
    source "$root/lib/services/panel/recovery.sh"
    [[ -x /usr/bin/sqlite3 ]] || skip 'requires the sqlite3 package'
    umask 077
    state="$BATS_TEST_TMPDIR/state"
    mkdir -p "$state/work"
    cd "$state/work"
    lifetime=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    # Build the fixture from the actual Go schema so changes to constraints
    # and indexes require an explicit recovery-format compatibility decision.
    {
        sed -n '/^const schema = `$/,/;`$/p' "$root/panel/internal/auth/store.go" | sed '1d;s/`$//'
        sed -n '/tx.Exec(`CREATE TABLE IF NOT EXISTS installation/,/^)`/p' "$root/panel/internal/auth/installation.go" |
            sed '1s/^.*`CREATE/CREATE/; $s/^).*/);/'
        printf "INSERT INTO store_role VALUES (1,'admin'); INSERT INTO installation VALUES (1,'%s');\n" "$lifetime"
        printf '%s\n' "INSERT INTO accounts(subject,state,revision,password_hash,totp_step)
                VALUES ('alice','active',3,randomblob(32),45);
            INSERT INTO accounts(subject,state,invite_digest,totp_secret)
                VALUES ('pending','pending',randomblob(32),randomblob(20));
            INSERT INTO sessions VALUES (randomblob(32),'alice',2000000000);"
    } | sqlite3 -batch -bail ../access.db
    image="$BATS_TEST_TMPDIR/checkpoint.db"
    prepared="$BATS_TEST_TMPDIR/prepared.db"
}

@test "role snapshots include committed WAL pages and exclude open transactions" {
    coproc WAL { exec stdbuf -oL sqlite3 -batch -bail ../access.db; }
    local pid="$WAL_PID" reply
    printf '%s\n' "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
        INSERT INTO accounts(subject,state) VALUES ('committed','disabled');
        BEGIN; INSERT INTO accounts(subject,state) VALUES ('uncommitted','disabled'); SELECT 7;" >&"${WAL[1]}"
    read -rt 5 reply <&"${WAL[0]}"
    [ "$reply" = wal ]
    read -rt 5 reply <&"${WAL[0]}"
    [ "$reply" = 0 ]
    read -rt 5 reply <&"${WAL[0]}"
    [ "$reply" = 7 ]
    [ -s ../access.db-wal ]
    lemper_panel_recovery_snapshot save admin "$lifetime" >"$image"
    printf 'ROLLBACK;\n.quit\n' >&"${WAL[1]}"
    wait "$pid"
    [ "$(sqlite3 -readonly "$image" "SELECT count(*) FROM accounts WHERE subject='committed';")" -eq 1 ]
    [ "$(sqlite3 -readonly "$image" "SELECT count(*) FROM accounts WHERE subject='uncommitted';")" -eq 0 ]
}

@test "restore retains accounts and latest TOTP/lockout state, invalidating sessions and invitations" {
    lemper_panel_recovery_snapshot save admin "$lifetime" >"$image"
    sqlite3 ../access.db "UPDATE accounts SET totp_step=52,attempt_count=7,attempt_until=1900000000 WHERE subject='alice';
        INSERT INTO sessions VALUES (randomblob(32),'alice',2000000000);"
    lemper_panel_recovery_snapshot prepare admin "$lifetime" <"$image" >"$prepared"
    [ "$(sqlite3 ../access.db 'SELECT count(*) FROM sessions')" -eq 2 ]
    lemper_panel_recovery_snapshot write admin "$lifetime" <"$prepared"
    [ "$(sqlite3 ../access.db 'SELECT count(*) FROM sessions')" -eq 0 ]
    [ "$(sqlite3 ../access.db "SELECT state,revision,totp_step,attempt_count,attempt_until
        FROM accounts WHERE subject='alice'")" = 'active|3|52|7|1900000000' ]
    [ "$(sqlite3 ../access.db "SELECT state,revision,invite_digest,totp_secret FROM accounts WHERE subject='pending'")" = 'disabled|2||' ]
}

@test "an account checkpoint cannot resurrect credentials, cancel newer accounts or reverse offboarding" {
    lemper_panel_recovery_snapshot save admin "$lifetime" >"$image"
    local change
    for change in "UPDATE accounts SET state='disabled' WHERE subject='alice'" \
        "UPDATE accounts SET revision=4 WHERE subject='alice'" \
        "UPDATE accounts SET password_hash=randomblob(32) WHERE subject='alice'" \
        "UPDATE accounts SET invite_digest=randomblob(32) WHERE subject='pending'" \
        "INSERT INTO accounts(subject,state) VALUES('new','pending')" \
        "DELETE FROM accounts WHERE subject='pending'"; do
        cp -- "$image" ../access.db
        sqlite3 ../access.db "$change"
        run lemper_panel_recovery_snapshot prepare admin "$lifetime" <"$image"
        [ "$status" -ne 0 ]
    done
}

@test "foreign, swapped, corrupt and extended databases fail closed" {
    lemper_panel_recovery_snapshot save admin "$lifetime" >"$image"
    run lemper_panel_recovery_snapshot prepare tenant "$lifetime" <"$image"
    [ "$status" -ne 0 ]
    run lemper_panel_recovery_snapshot prepare admin "${lifetime//0/1}" <"$image"
    [ "$status" -ne 0 ]
    sqlite3 "$image" 'CREATE TABLE deployed_history(id INTEGER PRIMARY KEY)'
    run lemper_panel_recovery_snapshot prepare admin "$lifetime" <"$image"
    [ "$status" -ne 0 ]
    printf 'broken' >"$image"
    run lemper_panel_recovery_snapshot prepare admin "$lifetime" <"$image"
    [ "$status" -ne 0 ]
    [ "$(sqlite3 ../access.db 'SELECT count(*) FROM sessions')" -eq 1 ]
}

@test "a protected pair is bound to the installation, exact binary, identities and both file digests" {
    [[ "$EUID" == 0 ]] || skip 'requires root-owned fixture metadata'
    source "$root/lib/services/panel/publication.sh"
    local installation="$lifetime" release='lemper-panel 0.14.0 inventory-v1' digest role
    local -A identities=([tenant]=202:202 [admin]=203:203)
    local pair="$state/checkpoint"
    digest=$(printf 'previous binary' | sha256sum)
    digest="${digest%% *}"
    mkdir -m 0700 "$pair"
    for role in tenant admin; do cp ../access.db "$pair/$role.db"; done
    (cd "$pair" && sha256sum -- tenant.db admin.db >hashes)
    lemper_panel_recovery_manifest >"$pair/manifest"
    lemper_panel_recovery_pair "$pair"
    if (release='lemper-panel 0.15.0 inventory-v1'; lemper_panel_recovery_pair "$pair"); then return 1; fi
    if (digest="${digest}0"; lemper_panel_recovery_pair "$pair"); then return 1; fi
    if (installation="${installation//0/1}"; lemper_panel_recovery_pair "$pair"); then return 1; fi
    if (identities[admin]=204:204; lemper_panel_recovery_pair "$pair"); then return 1; fi
    printf 'damage' >>"$pair/tenant.db"
    run lemper_panel_recovery_pair "$pair"
    [ "$status" -ne 0 ]
}

@test "checkpoint commands reject paths, external inputs and extra arguments before reading system state" {
    local name
    for name in ../other /tmp/example https://example.com/request request.sql .transaction "bad name" ''; do
        run lemper_panel_recovery_command restore-checkpoint "$name"
        [ "$status" -eq 2 ]
    done
    run lemper_panel_recovery_command checkpoint valid ignored
    [ "$status" -eq 2 ]
}

recovery_journal_fixture() {
    base="$BATS_TEST_TMPDIR/checkpoints"
    txn="$base/.transaction"
    units=(lemper-panel@tenant.socket lemper-panel@admin.socket lemper-panel-accounts.socket)
    mkdir -p "$txn/original" "$state/tenant" "$state/admin"
    printf '%s\n' "${units[@]}" >"$txn/active"
    touch "$txn/closed"
    local role
    for role in tenant admin; do
        printf 'original-%s\n' "$role" >"$txn/original/$role.db"
        printf 'live-%s\n' "$role" >"$state/$role/access.db"
    done
    # The transaction state machine runs in the temporary tree. Stub only
    # the system units, snapshot validation and role write boundary.
    lemper_panel_recovery_stop() { [[ -e "$txn/closed" ]]; }
    lemper_panel_recovery_pair() { [[ "$1" == "$txn/original" ]]; }
    lemper_panel_recovery_run_role() {
        [[ "$1" == write && ! -f "$state/deny-$2" && -f "$txn/closed" ]] || return 1
        cat >"$state/$2/access.db"
    }
    lemper_panel_recovery_units() { [[ "$1" == release && ! -e "$txn/closed" ]]; }
    lemper_exec() {
        case "$1" in
            sync) return 0 ;;
            systemctl)
                [[ "$2" == daemon-reload ]] || { [[ "$2" == start && ! -e "$state/deny-start" ]] &&
                    printf '%s\n' "${@:3}" >"$state/started"; } ;;
            mktemp|rm|mv) "$@" ;;
            *) return 1 ;;
        esac
    }
}

@test "interrupted pair writes remain fenced until both original roles have been restored" {
    recovery_journal_fixture
    touch "$txn/undo" "$txn/dirty-tenant" "$txn/dirty-admin" "$state/deny-admin"
    run lemper_panel_recovery_finish
    [ "$status" -ne 0 ]
    [ -f "$txn/undo" ] && [ -f "$txn/closed" ] && [ ! -e "$state/started" ]
    cmp "$state/tenant/access.db" "$txn/original/tenant.db"
    [ "$(cat "$state/admin/access.db")" = live-admin ]
    rm "$state/deny-admin"
    lemper_panel_recovery_finish
    [ "$(cat "$state/admin/access.db")" = original-admin ]
    [ "$(cat "$state/tenant/access.db")" = original-tenant ]
    [ ! -e "$txn" ]
    cmp "$state/started" <(printf '%s\n' "${units[@]}")
}

@test "interruption after committing the pair retries service startup without undoing later credentials" {
    recovery_journal_fixture
    touch "$txn/applied" "$txn/dirty-tenant" "$txn/dirty-admin" "$state/deny-start"
    run lemper_panel_recovery_finish
    [ "$status" -ne 0 ]
    [ -e "$txn/applied" ] && [ ! -e "$txn/closed" ]
    printf 'after-commit\n' >"$state/admin/access.db"
    rm "$state/deny-start"
    lemper_panel_recovery_finish
    [ ! -e "$txn" ]
    [ "$(cat "$state/admin/access.db")" = after-commit ]
    [ "$(cat "$state/tenant/access.db")" = live-tenant ]
}

@test "a surviving role worker keeps its trusted supervisor locked without inheriting the core lock" {
    [[ "$EUID" == 0 && -x /usr/bin/setpriv && -d /proc/self/fd ]] || skip 'requires Linux setpriv'
    local module role_uid role_gid ready worker writer installation
    local -A identities
    role_uid=$(id -u nobody)
    role_gid=$(id -g nobody)
    identities[admin]="$role_uid:$role_gid"
    # The child needs to be able to read this synthetic module after dropping
    # privileges. The normal Bats fixture parent is private.
    module=$(mktemp /tmp/lemper-role-probe.XXXXXXXX)
    # shellcheck disable=SC2016 # This is the fixed probe executed as nobody.
    printf '%s\n' 'function lemper_panel_recovery_role() {
        [[ $EUID != 0 && ! -e /proc/self/fd/$3 ]] || return 1
        printf "ready\n"
        read -r -t 10 release
    }' >"$module"
    chmod 0644 "$module"
    lemper_exec() { "$@"; }
    coproc SUPERVISED {
        exec {fd}>"$state/operation.lock"
        flock -n "$fd" || exit 1
        installation="$fd"
        lemper_panel_recovery_run_role write admin
    }
    worker=$SUPERVISED_PID
    exec {writer}>&"${SUPERVISED[1]}"
    local status=0
    read -rt 5 ready <&"${SUPERVISED[0]}" || status=$?
    rm -f -- "$module"
    [ "$status:$ready" = 0:ready ]
    kill -KILL "$worker"
    wait "$worker" 2>/dev/null || :
    if flock -n "$state/operation.lock" true; then return 1; fi
    printf 'done\n' >&"$writer"
    exec {writer}>&-
    flock -w 5 "$state/operation.lock" true
}

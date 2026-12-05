#!/usr/bin/env bats
load env_helper
setup() { unit_setup; export LEMPER_HOSTING_ROOT="$TEST_TMPDIR/hosting"; }

hosting_child='
    . "$REAL_BASE_DIR/lib/core/loader.sh"
    lemper_load_module services/hosting/quota
    lemper_load_module services/hosting/plans
    error() { echo "$*" >&2; }
    info() { :; }
    DRYRUN=false
    HOSTING_QUOTA_MOUNT=/home
    lemper_quota_mount() { echo 11111111-1111-1111-1111-111111111111; }
    lemper_hosting_user() { echo 1001; }
    lemper_quota_read() { cat "$TEST_TMPDIR/quota"; }
    setquota() { printf "20 4 %s %s %s %s\n" "$3" "$4" "$5" "$6" > "$TEST_TMPDIR/quota"; }
    printf "20 4 100 200 10 20\n" > "$TEST_TMPDIR/quota"
'
@test "hosting sizes validate binary units and reject malformed/inverted/unlimited limits" {
    run bash -c "$hosting_child"'
        [[ $(lemper_hosting_size 2G) == 2097152 ]] || exit 1
        ! lemper_hosting_size "1G;touch unsafe" || exit 1
        ! lemper_hosting_size -1 || exit 1
        ! lemper_hosting_limits 200 100 10 20 || exit 1
        ! lemper_hosting_limits 0 0 0 0 || exit 1
        ! lemper_hosting_limits 01 200 10 20
    '
    [ "$status" -eq 0 ]
}
@test "hosting assignment upgrade repeat and detach preserve original quotas and data" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        lemper_hosting_plan_put large 256 512 60 80 || exit 1
        lemper_hosting_assign alice small || exit 1
        lemper_hosting_assign alice small || exit 1
        lemper_hosting_assign alice large || exit 1
        lemper_hosting_detach alice || exit 1
        [[ $(cat "$TEST_TMPDIR/quota") == "20 4 100 200 10 20" ]] || exit 1
        [[ ! -e "$LEMPER_HOSTING_ROOT/assignments/alice.conf" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting active plans are immutable and cannot be deleted" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        lemper_hosting_assign alice small || exit 1
        ! lemper_hosting_plan_put small 128 512 30 40 || exit 1
        ! lemper_hosting_plan_delete small || exit 1
        [[ $(lemper_hosting_plan_read small) == "128 256 30 40" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting downgrade below live usage makes no quota change" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put tiny 1 10 1 2 || exit 1
        ! lemper_hosting_assign alice tiny || exit 1
        [[ $(cat "$TEST_TMPDIR/quota") == "20 4 100 200 10 20" ]]
    '
    [ "$status" -eq 0 ]
}

@test "site ceilings count paused registrations and durable reservations once" {
    run bash -c "$hosting_child"'
        [[ $EUID == 0 ]] || exit 77
        lemper_load_module services/hosting/sites || exit 1
        LEMPER_NGINX_DIR="$TEST_TMPDIR/nginx"
        LEMPER_SITE_STATE_DIR="$TEST_TMPDIR/sites"
        mkdir -m 0700 -p "$LEMPER_NGINX_DIR/sites-available" "$LEMPER_SITE_STATE_DIR" || exit 1
        id() { if [[ "$*" == "-u -- alice" ]]; then echo 1001; else command id "$@"; fi; }
        lemper_hosting_plan_put small 128 256 30 40 2 || exit 1
        lemper_hosting_plan_put tiny 128 256 30 40 1 || exit 1
        lemper_hosting_assign alice small || exit 1
        lemper_hosting_plan_retire small || exit 1
        [[ $(lemper_hosting_plan_read small policy) == "128 256 30 40 2 retired" ]] || exit 1
        lemper_hosting_site_admit alice first.test create || exit 1
        lemper_hosting_site_admit alice first.test create || exit 1
        [[ $(lemper_hosting_site_usage alice 1001) == "0 1" ]] || exit 1
        printf "OWNER_MARKER=lemper-site-v1\nDOMAIN=first.test\nOWNER=alice\n" > "$LEMPER_SITE_STATE_DIR/first.test.conf"
        chmod 0600 "$LEMPER_SITE_STATE_DIR/first.test.conf"
        touch "$LEMPER_NGINX_DIR/sites-available/first.test.conf"
        [[ $(lemper_hosting_site_usage alice 1001) == "1 0" ]] || exit 1
        ! lemper_hosting_site_finish alice first.test release || exit 1
        lemper_hosting_site_finish alice first.test committed || exit 1
        lemper_hosting_site_admit alice second.test create || exit 1
        ! lemper_hosting_site_admit alice third.test create || exit 1
        ! lemper_hosting_assign alice tiny || exit 1
        ! lemper_hosting_site_admit nobody second.test create || exit 1
        lemper_hosting_site_finish alice second.test release || exit 1
        DRYRUN=true lemper_hosting_site_admit alice third.test create || exit 1
        [[ $(lemper_hosting_site_usage alice 1001) == "1 0" ]] || exit 1
        lemper_hosting_assign alice tiny || exit 1
        ! lemper_hosting_site_admit alice third.test adopt || exit 1
        [[ $(lemper_hosting_site_usage alice 1001) == "1 0" ]]
    '
    if [[ "$status" == 77 ]]; then skip "needs root in disposable Linux"; fi
    [ "$status" -eq 0 ]
}
@test "app ceilings count CLI reservations, registered mounts and legacy apps on adoption" {
    run bash -c "$hosting_child"'
        [[ $EUID == 0 ]] || exit 77
        lemper_load_module services/hosting/sites && lemper_load_module services/hosting/apps || exit 1
        LEMPER_HOSTING_TREE="$TEST_TMPDIR"
        LEMPER_NGINX_DIR="$TEST_TMPDIR/etc/nginx"
        LEMPER_SITE_STATE_DIR="$TEST_TMPDIR/etc/lemper/sites"
        local_apps="$TEST_TMPDIR/etc/lemper/site-apps/live.test"
        mkdir -p "$LEMPER_NGINX_DIR/sites-available" "$LEMPER_NGINX_DIR/site-apps/live.test" \
            "$LEMPER_SITE_STATE_DIR" "$TEST_TMPDIR/etc/lemper/vhost.d" "$local_apps" || exit 1
        id() { if [[ "$*" == "-u -- alice" ]]; then echo 1001; else command id "$@"; fi; }
        lemper_hosting_plan_put small 128 256 30 40 0 2 || exit 1
        lemper_hosting_plan_put tiny 128 256 30 40 0 1 || exit 1
        lemper_hosting_plan_put legacy 128 256 30 40 || exit 1
        [[ $(lemper_hosting_plan_read legacy entitlements) == "128 256 30 40 0 0 active" ]] || exit 1
        lemper_hosting_assign alice small || exit 1
        touch "$LEMPER_NGINX_DIR/sites-available/"{live,adopt}.test.conf
        (umask 077
            printf "OWNER_MARKER=lemper-site-v1\nDOMAIN=live.test\nOWNER=alice\n" > "$LEMPER_SITE_STATE_DIR/live.test.conf"
            touch "$TEST_TMPDIR/etc/lemper/vhost.d/adopt.test.conf"
        )
        lemper_hosting_app_admit alice live.test /shop cli || exit 1
        lemper_hosting_app_admit alice live.test /shop cli || exit 1
        ! lemper_hosting_app_admit alice live.test /shop panel || exit 1
        [[ $(lemper_hosting_app_usage alice 1001) == "0 1" ]] || exit 1
        (umask 077; printf "OWNER=another-runtime-user\n" > "$local_apps/shop.conf")
        touch "$LEMPER_NGINX_DIR/site-apps/live.test/shop.conf"
        [[ $(lemper_hosting_app_usage alice 1001) == "1 0" ]] || exit 1
        ! lemper_hosting_app_finish alice live.test /shop release || exit 1
        lemper_hosting_app_finish alice live.test /shop committed || exit 1
        lemper_hosting_app_admit alice live.test /next cli || exit 1
        ! lemper_hosting_assign alice tiny || exit 1
        ! lemper_hosting_app_check_adoption alice adopt.test || exit 1
        lemper_hosting_app_finish alice live.test /next release || exit 1
        lemper_hosting_app_check_adoption alice adopt.test || exit 1
        rm -- "$local_apps/shop.conf" "$LEMPER_NGINX_DIR/site-apps/live.test/shop.conf"
        [[ $(lemper_hosting_app_usage alice 1001) == "0 0" ]] || exit 1
        lemper_hosting_assign alice tiny
    '
    if [[ "$status" == 77 ]]; then skip "needs root in disposable Linux"; fi
    [ "$status" -eq 0 ]
}

@test "database and login limits count the local catalog and retain interrupted reservations" {
    run bash -c "$hosting_child"'
        [[ $EUID == 0 ]] || exit 77
        lemper_load_module services/hosting/database || exit 1
        LEMPER_HOSTING_TREE="$TEST_TMPDIR"
        LEMPER_SITE_STATE_DIR="$TEST_TMPDIR/etc/lemper/sites"
        mkdir -p "$LEMPER_SITE_STATE_DIR" "$TEST_TMPDIR/etc/lemper/vhost.d" || exit 1
        id() { if [[ "$*" == "-u -- alice" ]]; then echo 1001; else command id "$@"; fi; }
        mariadb() {
            case "$*" in
                *information_schema*) cat "$TEST_TMPDIR/catalog" ;;
                *mysql.db*) echo 0 ;;
                *) return 1 ;;
            esac
        }
        printf "database\tmysql\ndatabase\tapp_legacy\nlogin\tlegacy_user\n" > "$TEST_TMPDIR/catalog"
        (umask 077
            printf "OWNER_MARKER=lemper-site-v1\nDOMAIN=legacy.test\nOWNER=alice\nDATABASE=app_legacy\n" \
                > "$LEMPER_SITE_STATE_DIR/legacy.test.conf"
            printf "APP_DB_NAME=app_legacy\nAPP_DB_USER=legacy_user\n" > "$TEST_TMPDIR/etc/lemper/vhost.d/legacy.test.conf"
        )
        lemper_hosting_plan_put normal 128 256 30 40 "" "" 2 1 || exit 1
        lemper_hosting_plan_put smaller 128 256 30 40 "" "" 1 1 || exit 1
        lemper_hosting_assign alice normal || exit 1
        [[ $(lemper_hosting_database_usage alice 1001) == "1 0 1 0" ]] || exit 1
        ! lemper_hosting_database_provision alice "" extra_login secret login || exit 1
        ! lemper_hosting_database_provision alice pending_db "" "" database || exit 1
        [[ $(lemper_hosting_database_usage alice 1001) == "1 1 1 0" ]] || exit 1
        ! lemper_hosting_assign alice smaller || exit 1
        printf "database\tpending_db\n" >> "$TEST_TMPDIR/catalog"
        ! lemper_hosting_database_reconcile alice database pending_db release-db || exit 1
        lemper_hosting_database_reconcile alice database pending_db confirm-db || exit 1
        [[ $(lemper_hosting_database_usage alice 1001) == "2 0 1 0" ]] || exit 1
        sed -i "/pending_db/d" "$TEST_TMPDIR/catalog"
        lemper_hosting_database_reconcile alice database pending_db release-db || exit 1
        lemper_hosting_assign alice smaller
    '
    if [[ "$status" == 77 ]]; then skip "needs root in disposable Linux"; fi
    [ "$status" -eq 0 ]
}

@test "hosting dry-run neither creates plans nor changes live quotas" {
    run bash -c "$hosting_child"'
        DRYRUN=true lemper_hosting_plan_put tiny 1 100 1 10 || exit 1
        [[ ! -e "$LEMPER_HOSTING_ROOT" ]] || exit 1
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        DRYRUN=true lemper_hosting_assign alice small || exit 1
        [[ ! -e "$LEMPER_HOSTING_ROOT/assignments/alice.conf" ]] || exit 1
        [[ $(cat "$TEST_TMPDIR/quota") == "20 4 100 200 10 20" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting failed quota application restores prior limits and metadata" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        setquota() {
            [[ "$4" != 256 ]] || return 1
            printf "20 4 %s %s %s %s\n" "$3" "$4" "$5" "$6" > "$TEST_TMPDIR/quota"
        }
        ! lemper_hosting_assign alice small || exit 1
        [[ ! -e "$LEMPER_HOSTING_ROOT/assignments/alice.conf" ]] || exit 1
        [[ $(cat "$TEST_TMPDIR/quota") == "20 4 100 200 10 20" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting failed rollback retains pending recovery and blocks plan deletion" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        setquota() { return 1; }
        ! lemper_hosting_assign alice small || exit 1
        lemper_hosting_state_read alice || exit 1
        [[ ${LEMPER_HOSTING_STATE[17]} == pending ]] || exit 1
        ! lemper_hosting_plan_delete small || exit 1
        setquota() { printf "20 4 %s %s %s %s\n" "$3" "$4" "$5" "$6" > "$TEST_TMPDIR/quota"; }
        lemper_hosting_detach alice true || exit 1
        [[ ! -e "$LEMPER_HOSTING_ROOT/assignments/alice.conf" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting UID drift and externally changed limits cannot be overwritten" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        lemper_hosting_assign alice small || exit 1
        lemper_hosting_user() { echo 1002; }
        ! lemper_hosting_detach alice || exit 1
        lemper_hosting_user() { echo 1001; }
        echo "20 4 128 999 30 40" > "$TEST_TMPDIR/quota"
        ! lemper_hosting_assign alice small || exit 1
        ! lemper_hosting_detach alice
    '
    [ "$status" -eq 0 ]
}
@test "hosting symlink state and executable/malformed plans are rejected without evaluation" {
    run bash -c "$hosting_child"'
        mkdir -p "$TEST_TMPDIR/target"
        ln -s "$TEST_TMPDIR/target" "$LEMPER_HOSTING_ROOT"
        ! lemper_hosting_plan_put small 128 256 30 40 || exit 1
        rm "$LEMPER_HOSTING_ROOT"
        mkdir -p "$LEMPER_HOSTING_ROOT/plans"
        printf "$(printf '\''$'\'')(touch %s/pwned)\n" "$TEST_TMPDIR" > "$LEMPER_HOSTING_ROOT/plans/small.conf"
        ! lemper_hosting_plan_read small || exit 1
        [[ ! -e "$TEST_TMPDIR/pwned" ]]
    '
    [ "$status" -eq 0 ]
}
@test "quota capability checks reject overlay and inactive ext4 without mutations" {
    run bash -c "$hosting_child"'
        lemper_load_module services/hosting/quota
        realpath() { echo /home; }
        findmnt() { echo "/home overlay -"; }
        ! lemper_quota_mount /home || exit 1
        findmnt() { echo "/home ext4 11111111-1111-1111-1111-111111111111"; }
        quotaon() { echo "user quota on /home is off"; }
        ! lemper_quota_mount /home
    '
    [ "$status" -eq 0 ]
}
@test "quota numeric CSV parser extracts limits and rejects unknown formats" {
    run bash -c "$hosting_child"'
        lemper_load_module services/hosting/quota
        repquota() {
            echo "User,BlockStatus,FileStatus,BlockUsed,BlockSoftLimit,BlockHardLimit,BlockGrace,FileUsed,FileSoftLimit,FileHardLimit,FileGrace"
            echo "#1001,ok,ok,20,100,200,0,4,10,20,0"
        }
        [[ $(lemper_quota_read 1001 /home) == "20 4 100 200 10 20" ]] || exit 1
        [[ $(lemper_quota_read 1002 /home) == "0 0 0 0 0 0" ]] || exit 1
        repquota() { echo unknown; }
        ! lemper_quota_read 1001 /home
    '
    [ "$status" -eq 0 ]
}
@test "hosting commands require explicit teardown and help never reads host state" {
    run bash -c "$hosting_child"'
        lemper_load_module runtime/hosting/commands
        lemper_hosting_command detach alice && exit 1
        lemper_quota_mount() { echo UNEXPECTED; return 1; }
        lemper_hosting_command --help
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *UNEXPECTED* ]]
}
@test "hosting refuses unowned accounts system UIDs and homes on another filesystem" {
    run bash -c "$hosting_child"'
        lemper_load_module services/hosting/plans
        export LEMPER_HOSTING_ACCOUNT_ROOT="$TEST_TMPDIR/accounts"
        ! lemper_hosting_user alice /home || exit 1
        mkdir -p "$LEMPER_HOSTING_ACCOUNT_ROOT"
        touch "$LEMPER_HOSTING_ACCOUNT_ROOT/alice.conf"
        id() { echo 33; }
        ! lemper_hosting_user alice /home || exit 1
        id() { echo 1001; }
        getent() { echo "alice:x:1001:1001::/home/alice:/bin/bash"; }
        realpath() { echo /home/alice; }
        findmnt() { echo /; }
        ! lemper_hosting_user alice /home || exit 1
        findmnt() { echo /home; }
        [[ $(lemper_hosting_user alice /home) == 1001 ]]
    '
    [ "$status" -eq 0 ]
}
@test "quota commands that report success without applying limits fail verification" {
    run bash -c "$hosting_child"'
        setquota() { :; }
        ! lemper_quota_set 1001 /home 200 300 20 30
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"verification failed"* ]]
}
@test "quota capability accepts enabled quotaon status 1 but rejects a noncanonical target" {
    run bash -c "$hosting_child"'
        lemper_load_module services/hosting/quota
        realpath() { echo /home; }
        findmnt() { echo "/home ext4 11111111-1111-1111-1111-111111111111"; }
        quotaon() { echo "user quota on /home (/dev/test) is on"; return 1; }
        [[ $(lemper_quota_mount /home) == 11111111-1111-1111-1111-111111111111 ]] || exit 1
        ! lemper_quota_mount /home/link
    '
    [ "$status" -eq 0 ]
}
@test "account quota preflight fails before account creation on an unsupported filesystem" {
    run bash -c "$hosting_child"'
        lemper_load_module runtime/account/commands
        lemper_quota_mount() { return 1; }
        create_account() { echo UNEXPECTED-CREATION; }
        ! lemper_account_with_plan alice missing
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *UNEXPECTED-CREATION* ]]
}
@test "pending transaction after successful application recovers the original baseline" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        lemper_hosting_assign alice small || exit 1
        sed -i "s/ active$/ pending/" "$LEMPER_HOSTING_ROOT/assignments/alice.conf"
        lemper_hosting_detach alice true || exit 1
        [[ $(cat "$TEST_TMPDIR/quota") == "20 4 100 200 10 20" ]]
    '
    [ "$status" -eq 0 ]
}
@test "hosting strict configuration accepts public options and forbids state-path overrides" {
    run bash -c "$hosting_child"'
        validate_config_value HOSTING_QUOTA_MOUNT /home strict || exit 1
        validate_config_value HOSTING_QUOTA_MOUNT / strict || exit 1
        ! validate_config_value HOSTING_QUOTA_MOUNT "/home;rm" strict || exit 1
        ! validate_config_value LEMPER_HOSTING_ROOT /tmp/attacker || exit 1
        ! validate_config_value INSTALL_QUOTA yes strict || exit 1
        validate_config_file "$REAL_BASE_DIR/.env.dist" strict
    '
    [ "$status" -eq 0 ]
}
@test "active assignments block quota and full-stack removal even in dry-run or force mode" {
    run bash -c "$hosting_child"'
        lemper_hosting_plan_put small 128 256 30 40 || exit 1
        lemper_hosting_assign alice small || exit 1
        lemper_load_module services/optional
        ! DRYRUN=true lemper_optional_lifecycle remove quota || exit 1
        . "$REAL_BASE_DIR/lib/runtime/stack/recipe.sh"
        lemper_recipe_components() { echo UNEXPECTED-REMOVAL; }
        ! DRYRUN=true FORCE_REMOVE=true lemper_remove
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *UNEXPECTED-REMOVAL* ]]
}

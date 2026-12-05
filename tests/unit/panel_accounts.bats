#!/usr/bin/env bats

load env_helper
setup() { unit_setup; }

@test "panel help is available through the canonical dispatcher without private configuration" {
    run env LEMPER_CONFIG_FILE="$TEST_TMPDIR/missing" bash "$REAL_BASE_DIR/bin/lemper-cli.sh" panel --help
    [ "$status" -eq 0 ]
    [[ "$output" == *'lemperctl panel {bootstrap-admin|invite} SUBJECT --output /protected/credentials'* ]]
    [[ "$output" == *'lemperctl panel recover {admin|tenant} SUBJECT --output /protected/credentials'* ]]
    [[ "$output" == *'lemperctl panel disable {admin|tenant} SUBJECT'* ]]
    [[ ! -e "$LEMPER_OPERATION_LOCK" ]]
}

@test "panel rejects invalid roles, subjects, output flags and extra arguments before opening state" {
    run bash -c '
        . "$REAL_BASE_DIR/lib/core/loader.sh"
        lemper_load_module runtime/panel/commands
        lemper_with_lock() { echo LOCK_REACHED; return 99; }
        lemper_panel_command bootstrap-admin "../operator" --output /root/token
        [[ $? == 2 ]] || exit 1
        lemper_panel_command invite customer --output=/root/token
        [[ $? == 2 ]] || exit 1
        lemper_panel_command recover operator subject --output /root/token
        [[ $? == 2 ]] || exit 1
        lemper_panel_command disable tenant subject --output /root/token
        [[ $? == 2 ]] || exit 1
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *LOCK_REACHED* && ! -e "$LEMPER_OPERATION_LOCK" ]]
}

@test "panel passes a new private descriptor and preserves any existing output" {
    [[ "$(uname -s):$EUID" == Linux:0 ]] || skip "requires a disposable root Linux test environment"
    local private="$TEST_TMPDIR/private"
    install -d -m 0700 "$private"
    printf 'existing\n' >"$private/existing"
    ln -s "$private/existing" "$private/link"
    run bash -c '
        . "$REAL_BASE_DIR/lib/core/loader.sh"
        lemper_load_module runtime/panel/commands
        lemper_load_module() { :; }
        lemper_with_lock() {
            local callback="$1" fd
            shift
            exec {fd}>"$TEST_TMPDIR/fixture.lock" || return 1
            "$callback" "$@"
        }
        lemper_panel_publication_installed() { :; }
        lemper_panel_publication_private_file() { :; }
        lemper_panel_account() {
            if [[ "$1" == lemper-panel-tenant ]]; then printf "%s 1001:1001\n" "$1"
            else printf "%s 1002:1002\n" "$1"; fi
        }
        cmp() { :; }
        lemper_exec() {
            if [[ "$1" == /usr/bin/timeout ]]; then
                [[ ! -e "/proc/$BASHPID/fd/$fd" ]] || return 1
                printf "subject=customer\ntoken=synthetic-token\n" >&3
                [[ "${*: -1}" == customer ]]
            else
                "$@"
            fi
        }
        dir="$1"
        ! lemper_panel_command invite customer --output "$dir/existing" || exit 1
        ! lemper_panel_command invite customer --output "$dir/link" || exit 1
        ! lemper_panel_command invite failed --output "$dir/failed" || exit 1
        lemper_panel_command invite customer --output "$dir/created"
    ' _ "$private"
    [ "$status" -eq 0 ]
    [[ "$output" != *synthetic-token* ]]
    [[ "$(cat "$private/existing")" == existing && -L "$private/link" ]]
    [[ ! -e "$private/failed" ]]
    [[ "$(stat -c '%u:%a:%h' -- "$private/created")" == 0:600:1 ]]
    [[ "$(cat "$private/created")" == $'subject=customer\ntoken=synthetic-token' ]]
}

#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    # shellcheck source=lib/core/execution.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/execution.sh"
    # shellcheck source=lib/core/registry.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/registry.sh"
    lemper_load_module services/apt/component-package
    lemper_load_module services/security/fail2ban_package
}

@test "Fail2ban review delegates the managed binaries and removal safety check" {
    local arguments="$BATS_TEST_TMPDIR/arguments" actual
    lemper_load_module() { return 0; }
    lemper_apt_component_plan() { printf '%s\n' "$*" > "$arguments"; printf '%s\n' '{"reason":"ready"}'; }
    run lemper_fail2ban_package_plan /srv/tree update
    [[ "$status" == 0 ]]
    actual=$(<"$arguments")
    [[ "$actual" == "/srv/tree update fail2ban lemper_fail2ban_package_unused /usr/bin/fail2ban-server /usr/bin/fail2ban-client" ]]
}

@test "A running Fail2ban daemon blocks removal but not install or update" {
    local running="$BATS_TEST_TMPDIR/running"
    timeout() { shift 3; "$@"; }
    pgrep() { [[ -e "$running" ]]; }
    run lemper_fail2ban_package_unused /srv/tree update
    [[ "$status" == 0 ]]
    run lemper_fail2ban_package_unused /srv/tree remove
    [[ "$status" == 0 ]]
    touch "$running"
    run lemper_fail2ban_package_unused /srv/tree remove
    [[ "$status" != 0 ]]
}

@test "Fail2ban apply delegates the reviewed transaction and post-install probe" {
    local arguments="$BATS_TEST_TMPDIR/arguments" actual
    lemper_load_module() { return 0; }
    lemper_apt_component_apply() { printf '%s\n' "$*" > "$arguments"; }
    run lemper_fail2ban_package_apply update '{"reason":"ready"}' /tmp/scratch
    [[ "$status" == 0 ]]
    actual=$(<"$arguments")
    [[ "$actual" == "update {\"reason\":\"ready\"} /tmp/scratch fail2ban lemper_fail2ban_package_plan lemper_fail2ban_package_probe /usr/bin/fail2ban-server /usr/bin/fail2ban-client" ]]
}

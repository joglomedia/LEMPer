#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    # shellcheck source=lib/core/execution.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/execution.sh"
    # shellcheck source=lib/core/registry.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/registry.sh"
    lemper_load_module services/apt/component-package
    lemper_load_module services/monitoring/monit_package
    lemper_load_module services/panel/service-package
}

@test "Package job parsing keeps the component and action for Fail2ban and Monit" {
    local output
    output=$(lemper_panel_package_operation monit-review-install)
    [[ "$output" == "monit install review" ]]
    output=$(lemper_panel_package_operation fail2ban-update-status)
    [[ "$output" == "fail2ban update status" ]]
    run lemper_panel_package_operation monit-remove
    [[ "$status" != 0 ]]
    run lemper_panel_package_operation modsec-update-crs
    [[ "$status" == 0 && "$output" == "modsec update-crs submit" ]]
}

@test "Monit review delegates the managed binary and configuration checks" {
    local arguments="$BATS_TEST_TMPDIR/arguments" actual
    lemper_load_module() { return 0; }
    lemper_apt_component_plan() { printf '%s\n' "$*" > "$arguments"; printf '%s\n' '{"reason":"ready"}'; }
    run lemper_monit_package_plan /srv/tree update
    [[ "$status" == 0 ]]
    actual=$(<"$arguments")
    [[ "$actual" == "/srv/tree update monit lemper_monit_package_unused /usr/bin/monit" ]]
}

@test "Monit install refuses to replace an unmanaged monitoring configuration" {
    local tree="$BATS_TEST_TMPDIR/tree" root
    root="$tree/etc/lemper/monitoring"
    mkdir -p "$root"
    printf 'set daemon 60\n' > "$root/monitrc"
    run lemper_monit_package_unused "$tree" install
    [[ "$status" != 0 ]]
    touch "$root/managed"
    run lemper_monit_package_unused "$tree" install
    [[ "$status" == 0 ]]
}

@test "Monit update requires the LEMPer-managed configuration" {
    local tree="$BATS_TEST_TMPDIR/tree" root
    root="$tree/etc/lemper/monitoring"
    mkdir -p "$root"
    run lemper_monit_package_unused "$tree" update
    [[ "$status" != 0 ]]
    printf 'set daemon 60\n' > "$root/monitrc"
    touch "$root/managed"
    run lemper_monit_package_unused "$tree" update
    [[ "$status" == 0 ]]
}

@test "Monit apply configures a reviewed install and restarts a reviewed update" {
    local actions="$BATS_TEST_TMPDIR/actions" actual
    lemper_load_module() { return 0; }
    lemper_apt_component_apply() { printf 'apt %s\n' "$1" >> "$actions"; }
    lemper_monit_configure() { printf 'configure\n' >> "$actions"; }
    lemper_monit_package_restart() { printf 'restart\n' >> "$actions"; }
    run lemper_monit_package_apply install '{"reason":"ready"}' /tmp/scratch
    [[ "$status" == 0 ]]
    run lemper_monit_package_apply update '{"reason":"ready"}' /tmp/scratch
    [[ "$status" == 0 ]]
    actual=$(<"$actions")
    [[ "$actual" == $'apt install\nconfigure\napt update\nrestart' ]]
}

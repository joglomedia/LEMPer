#!/usr/bin/env bats
# Fixture functions replace host observations inside each isolated Bats test.
# shellcheck disable=SC2030,SC2031,SC2317,SC2329

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    # shellcheck source=lib/core/execution.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/execution.sh"
    # shellcheck source=lib/core/registry.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/registry.sh"
    # shellcheck source=lib/core/security.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/security.sh"
    lemper_load_module services/panel/lifecycle
    lemper_load_module services/panel/service-jobs
    lemper_load_module services/panel/service-package
    lemper_load_module services/security/crowdsec_package
    lemper_crowdsec_package_modules
    tree="$BATS_TEST_TMPDIR/host"
    mkdir -p "$tree"
    lemper_load_module() { return 0; }
    lemper_apt_component_platform() { echo 'debian 12 arm64'; }
    lemper_apt_component_installed() { printf '%s' "${fixture_version:-}"; }
    lemper_apt_component_ownership() { echo "${fixture_owner:-managed}"; }
    lemper_apt_component_candidate() { printf '2.0 %064d\n' 1; }
    lemper_apt_component_simulate() { [[ "$1" == crowdsec ]]; }
    timeout() { [[ "$4" == pgrep ]] || return 2; return 1; }
    lemper_panel_runtime_service_unit() {
        printf '%s\n' Id=crowdsec.service LoadState=loaded NeedDaemonReload=no DropInPaths= FragmentPath=/lib/systemd/system/crowdsec.service
        printf 'ActiveState=%s\nSubState=%s\nUnitFileState=%s\nMainPID=%s\nInvocationID=%032d\n' \
            "${health:-active}" "${sub:-running}" "${boot:-enabled}" "${pid:-95}" "${invocation:-1}"
    }
    lemper_panel_crowdsec_proof() { [[ "$2" == /lib/systemd/system/crowdsec.service && -z "$3" ]]; }
    lemper_panel_crowdsec_config() { [[ ! -e "$BATS_TEST_TMPDIR/invalid" ]] && printf '%064d\n' "${config:-1}"; }
}

@test "CrowdSec package parser isolates package receipts from runtime actions" {
    local action
    for action in install update remove; do
        [[ "$(lemper_panel_package_operation "crowdsec-review-$action")" == "crowdsec $action review" ]]
        [[ "$(lemper_panel_package_operation "crowdsec-$action-status")" == "crowdsec $action status" ]]
    done
    run lemper_panel_package_operation crowdsec-restart
    [[ "$status" != 0 ]]
    run lemper_panel_package_operation crowdsec-update-crs
    [[ "$status" != 0 ]]
    [[ "$(lemper_panel_package_unit "$(printf '%064d' 1)" crowdsec)" == lemper-panel-package-crowdsec-*.service ]]
}

@test "CrowdSec install rejects leftover files and dry run cannot change packages" {
    local plan
    fixture_owner=unmarked
    plan=$(lemper_crowdsec_package_plan "$tree" install)
    jq -e '.reason == "ready"' <<< "$plan"
    mkdir -p "$tree/etc/crowdsec"
    lemper_crowdsec_package_plan "$tree" install | jq -e '.reason == "in-use"'
    DRYRUN=true
    lemper_apt_component_apply() { touch "$tree/mutated"; }
    run lemper_crowdsec_package_apply install "$plan" "$tree"
    [[ "$status" != 0 && ! -e "$tree/mutated" ]]
}

@test "CrowdSec update pins configuration and invocation and rejects unmanaged state" {
    local first second
    fixture_version=1.0
    first=$(lemper_crowdsec_package_plan "$tree" update)
    jq -e '.reason == "ready" and (.dependency_revision | length == 64)' <<< "$first"
    invocation=2
    second=$(lemper_crowdsec_package_plan "$tree" update)
    [[ "$first" != "$second" ]]
    config=2
    [[ "$(lemper_crowdsec_package_plan "$tree" update)" != "$second" ]]
    touch "$BATS_TEST_TMPDIR/invalid"
    lemper_crowdsec_package_plan "$tree" update | jq -e '.reason == "blocked"'
    fixture_owner=unmarked
    lemper_crowdsec_package_plan "$tree" update | jq -e '.reason == "unmanaged"'
}

@test "CrowdSec removal requires a retired engine without configured bouncers" {
    fixture_version=1.0
    lemper_crowdsec_package_plan "$tree" remove | jq -e '.reason == "blocked"'
    health=inactive sub=dead pid=0
    lemper_crowdsec_package_plan "$tree" remove | jq -e '.reason == "blocked"'
    boot=disabled
    lemper_crowdsec_package_plan "$tree" remove | jq -e '.reason == "ready"'
    mkdir -p "$tree/etc/crowdsec/bouncers"
    touch "$tree/etc/crowdsec/bouncers/.local.yaml"
    lemper_crowdsec_package_plan "$tree" remove | jq -e '.reason == "in-use"'
}

@test "CrowdSec restricts package credentials without following links" {
    local root="$tree/etc/crowdsec"
    mkdir -p "$root"
    install -m 0644 /dev/null "$root/local_api_credentials.yaml"
    lemper_crowdsec_package_private_files "$tree"
    [[ "$(stat -c %a "$root/local_api_credentials.yaml")" == 600 ]]
    ln -s local_api_credentials.yaml "$root/online_api_credentials.yaml"
    run lemper_crowdsec_package_private_files "$tree"
    [[ "$status" != 0 ]]
}

@test "CrowdSec validates before activation and confirms a replacement only once" {
    lemper_crowdsec_package_private_files() { return 0; }
    # shellcheck disable=SC2034 # Dynamic inputs to the probe callback.
    local crowdsec_previous crowdsec_pid=95 crowdsec_scratch="$tree"
    # shellcheck disable=SC2034 # Previous systemd invocation for the callback.
    crowdsec_previous=$(printf '%032d' 1)
    lemper_panel_runtime_service_change() {
        [[ "$2:$3" == crowdsec:restart ]] || return 1
        echo restart >> "$tree/signals"
        invocation=2 pid=96
    }
    lemper_panel_crowdsec_ready() { [[ ! -e "$tree/unavailable" ]]; }
    touch "$BATS_TEST_TMPDIR/invalid"
    run lemper_crowdsec_package_probe
    [[ "$status" != 0 && ! -e "$tree/signals" ]]
    rm "$BATS_TEST_TMPDIR/invalid"
    lemper_crowdsec_package_probe
    lemper_crowdsec_package_probe
    [[ "$(cat "$tree/signals")" == restart ]]
    touch "$tree/unavailable"
    run lemper_crowdsec_package_probe
    [[ "$status" != 0 ]]
}

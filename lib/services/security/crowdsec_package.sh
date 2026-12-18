#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed CrowdSec Package Lifecycle                              |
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

function lemper_crowdsec_package_modules() {
    local module
    for module in apt/component-package panel/service-config panel/service-crowdsec panel/service-runtime; do
        lemper_load_module "services/$module" || return 1
    done
}

function lemper_crowdsec_package_idle() {
    local tree="$1" action="$2" path rc=0
    case "$action" in
        install)
            for path in etc/crowdsec var/lib/crowdsec etc/systemd/system/crowdsec.service{,.d} \
                run/systemd/system/crowdsec.service{,.d} usr/lib/systemd/system/crowdsec.service lib/systemd/system/crowdsec.service; do
                [[ ! -e "$tree/$path" && ! -L "$tree/$path" ]] || return 1
            done ;;
        update) return 0 ;;
        remove)
            path="$tree/etc/crowdsec/bouncers"
            if [[ -e "$path" || -L "$path" ]]; then
                [[ -d "$path" && ! -L "$path" ]] &&
                    path=$(find "$path" -mindepth 1 -printf x -quit) && [[ -z "$path" ]] || return 1
            fi ;;
        *) return 1 ;;
    esac
    timeout -k 1s 3s pgrep -x crowdsec >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

function lemper_crowdsec_package_unit() {
    local tree="$1" data
    data=$(lemper_panel_runtime_service_unit crowdsec.service) &&
        lemper_panel_service_props "$2" "$data" || return 1
    local -n props="$2"
    [[ "${props[Id]:-}:${props[LoadState]:-}:${props[NeedDaemonReload]:-}" == crowdsec.service:loaded:no ]] &&
        lemper_panel_crowdsec_proof "$tree" "${props[FragmentPath]:-}" "${props[DropInPaths]-missing}"
}

# Bind the private configuration and exact service invocation to the APT review.
function lemper_crowdsec_package_evidence() (
    set -o pipefail
    umask 077
    local tree="$1" action="$2" scratch stamp mode
    local -A unit=()
    lemper_crowdsec_package_unit "$tree" unit || return 1
    case "$action" in
        update)
            [[ "${unit[ActiveState]:-}:${unit[SubState]:-}" == active:running &&
                "${unit[InvocationID]:-}" =~ ^[a-f0-9]{32}$ && "${unit[MainPID]:-}" =~ ^[1-9][0-9]*$ ]] || return 1
            mode=active ;;
        remove)
            [[ "${unit[ActiveState]:-}:${unit[SubState]:-}:${unit[UnitFileState]:-}:${unit[MainPID]:-}" == inactive:dead:disabled:0 ]] || return 1
            mode=start ;;
        *) return 1 ;;
    esac
    scratch=$(mktemp -d /tmp/.lemper-crowdsec.XXXXXXXX) || return 1
    trap 'rm -rf -- "$scratch"' EXIT
    stamp=$(lemper_panel_crowdsec_config "$tree" "$mode" "$scratch") &&
        [[ "$stamp" =~ ^[a-f0-9]{64}$ ]] || return 1
    printf '%s\0' "$stamp" "${unit[InvocationID]:-}" "${unit[MainPID]}" "${unit[UnitFileState]:-}" |
        sha256sum | cut -d' ' -f1
)

function lemper_crowdsec_package_plan() {
    local tree="$1" action="$2" plan evidence
    lemper_crowdsec_package_modules &&
        plan=$(lemper_apt_component_plan "$tree" "$action" crowdsec lemper_crowdsec_package_idle /usr/bin/crowdsec /usr/bin/cscli) || return 1
    if [[ "$action" == install ]] || ! jq -e '.reason == "ready"' <<< "$plan" >/dev/null; then
        printf '%s\n' "$plan"
    elif evidence=$(lemper_crowdsec_package_evidence "$tree" "$action"); then
        jq -cS --arg evidence "$evidence" '.dependency_revision = $evidence' <<< "$plan"
    else
        jq -cS '.reason = "blocked"' <<< "$plan"
    fi
}

# Distribution postinst can create API credentials with mode 0644.
function lemper_crowdsec_package_private_files() {
    local root="$1/etc/crowdsec" file
    for file in "$root"/{local,online}_api_credentials.yaml; do
        if [[ ! -e "$file" && ! -L "$file" ]]; then continue; fi
        lemper_panel_root_file "$file" &&
            lemper_exec chmod 0600 -- "$file" || return 1
    done
}

# dpkg may already have started a replacement. Validate before requesting
# activation and require a new invocation with an authenticated local API.
function lemper_crowdsec_package_probe() {
    lemper_crowdsec_package_private_files '' || return 1
    local -A unit=()
    local change
    lemper_crowdsec_package_unit '' unit || return 1
    case "${unit[ActiveState]:-}:${unit[SubState]:-}" in
        inactive:dead) change=start ;;
        active:running) change=restart ;;
        *) return 1 ;;
    esac
    lemper_panel_crowdsec_config '' "$change" "$crowdsec_scratch" >/dev/null || return 1
    if [[ "$change" == start || "${unit[InvocationID]:-}" == "$crowdsec_previous" ]]; then
        lemper_panel_runtime_service_change '' crowdsec "$change" || return 1
    fi
    lemper_panel_runtime_service_confirm crowdsec crowdsec.service "$crowdsec_previous" '' '' "$crowdsec_pid" "$crowdsec_scratch" "$change"
}

function lemper_crowdsec_package_apply() {
    local crowdsec_scratch="$3" crowdsec_previous='' crowdsec_pid=''
    local -A before=()
    [[ "${DRYRUN:-false}" != true ]] && lemper_crowdsec_package_modules || return 1
    if [[ "$1" == update ]]; then
        lemper_crowdsec_package_unit '' before || return 1
        crowdsec_previous="${before[InvocationID]:-}" crowdsec_pid="${before[MainPID]:-}"
    fi
    lemper_apt_component_apply "$@" crowdsec lemper_crowdsec_package_plan lemper_crowdsec_package_probe /usr/bin/crowdsec /usr/bin/cscli
}

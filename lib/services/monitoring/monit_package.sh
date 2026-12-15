#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Monit Package Lifecycle                                 |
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

# Removal stays on the core removal path because it stops monitoring and
# must disable the dedicated unit before the package is removed.
function lemper_monit_package_unused() {
    local action="$2" config="$1/etc/lemper/monitoring/monitrc" marker="$1/etc/lemper/monitoring/managed" rc=0
    case "$action" in
        install)
            if [[ -e "$config" || -L "$config" ]]; then
                [[ ! -L "$config" && -f "$config" && -f "$marker" && ! -L "$marker" && ! -s "$marker" ]] || return 1
            fi
            return 0 ;;
        update)
            [[ -f "$config" && ! -L "$config" && -f "$marker" && ! -L "$marker" && ! -s "$marker" ]] || return 1
            return 0 ;;
    esac
    timeout -k 1s 3s pgrep -x monit >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

function lemper_monit_package_plan() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_plan "$1" "$2" monit lemper_monit_package_unused /usr/bin/monit
}

function lemper_monit_package_probe() {
    timeout -k 1s 5s /usr/bin/env -i /usr/bin/monit -V >/dev/null
}

function lemper_monit_package_restart() {
    timeout -k 1s 5s /usr/bin/monit -t -c /etc/lemper/monitoring/monitrc >/dev/null || return 1
    systemctl is-active --quiet lemper-monit.service || return 0
    lemper_exec systemctl restart lemper-monit.service
}

function lemper_monit_package_apply() {
    local action="$1"
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_apply "$@" monit lemper_monit_package_plan lemper_monit_package_probe /usr/bin/monit || return 1
    [[ "$action" == install || "$action" == update ]] || return 0
    lemper_load_module services/monitoring/monit || return 1
    if [[ "$action" == install ]]; then
        lemper_monit_configure
        return
    fi
    lemper_monit_package_restart
}

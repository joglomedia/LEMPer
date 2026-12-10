#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Restic Package Lifecycle                                |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.           |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

function lemper_restic_package_unused() {
    local tree="$1" action="$2" unit load rc=0
    if [[ "$action" == remove ]]; then
        lemper_directory_trusted "$tree/etc/lemper/data-backup" &&
            [[ ! -e "$tree/etc/lemper/data-backup/managed" && ! -L "$tree/etc/lemper/data-backup/managed" &&
            ! -e "$tree/etc/lemper/data-backup/paths" && ! -L "$tree/etc/lemper/data-backup/paths" ]] || return 1
        for unit in lemper-data-backup.timer lemper-data-backup.service; do
            load=$(timeout -k 1s 3s systemctl show --value -p LoadState "$unit" 2>/dev/null) &&
                [[ "$load" == not-found ]] || return 1
        done
    fi
    if [[ "$action" == install ]]; then return 0; fi
    timeout -k 1s 3s pgrep -x restic >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

function lemper_restic_package_plan() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_plan "$1" "$2" restic lemper_restic_package_unused /usr/bin/restic
}

function lemper_restic_package_probe() {
    timeout -k 1s 5s /usr/bin/env -i /usr/bin/restic version >/dev/null
}

function lemper_restic_package_apply() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_apply "$@" restic lemper_restic_package_plan lemper_restic_package_probe /usr/bin/restic
}

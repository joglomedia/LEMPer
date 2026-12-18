#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Fail2ban Package Lifecycle                              |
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

# Removal stays on the core removal path because it stops SSH protection and
# discards managed jails. A running daemon must be stopped deliberately first.
function lemper_fail2ban_package_unused() {
    local action="$2"
    [[ "$action" == remove ]] || return 0
    timeout -k 1s 3s pgrep -x fail2ban-server >/dev/null 2>&1 || return 0
    return 1
}

function lemper_fail2ban_package_plan() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_plan "$1" "$2" fail2ban lemper_fail2ban_package_unused \
            /usr/bin/fail2ban-server /usr/bin/fail2ban-client
}

function lemper_fail2ban_package_probe() {
    timeout -k 1s 5s /usr/bin/env -i /usr/bin/fail2ban-client -V >/dev/null
}

function lemper_fail2ban_package_apply() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_apply "$@" fail2ban lemper_fail2ban_package_plan \
            lemper_fail2ban_package_probe /usr/bin/fail2ban-server /usr/bin/fail2ban-client
}

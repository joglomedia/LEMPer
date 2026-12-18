#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Quota Package Lifecycle                                 |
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

# Debian and Ubuntu package scripts can run quota checks or stop quota tools.
# Inspect PID 1's mount options so sandbox bind mounts cannot hide usage.
function lemper_quota_package_unused() {
    local tree="$1" assignments="$1/etc/lemper/hosting/assignments" fstab="$1/etc/fstab"
    local usage rc=0
    lemper_directory_trusted "$assignments" && lemper_directory_trusted "${fstab%/*}" &&
        [[ -f "$fstab" && ! -L "$fstab" ]] || return 1
    if [[ -d "$assignments" ]]; then
        usage=$(timeout -k 1s 3s find "$assignments" -maxdepth 1 -mindepth 1 -printf x -quit) &&
            [[ -z "$usage" ]] || return 1
    fi
    # shellcheck disable=SC2016 # awk expands the mount and fstab fields.
    timeout -k 1s 3s awk '
        function quota(options) {
            return options ~ /(^|,)(quota|usrquota|grpquota|prjquota|projectquota|usrjquota|grpjquota|uquota|gquota|pquota|uqnoenforce|gqnoenforce|pqnoenforce|qnoenforce|jqfmt)(=|,|$)/
        }
        FILENAME == ARGV[1] {
            if (NF && $1 !~ /^#/ && (NF < 4 || quota($4))) busy=1
            next
        }
        {
            mounts++
            if (NF < 10 || $(NF-3) != "-" || quota($6) || quota($NF)) busy=1
        }
        END { exit (!mounts || busy) }
    ' "$fstab" "$tree/proc/1/mountinfo" || return 1
    # quotarpc.service from the package can pull in an installed rpcbind.
    [[ ! -x "$tree/sbin/rpcbind" && ! -x "$tree/usr/sbin/rpcbind" ]] || return 1
    timeout -k 1s 3s pgrep -x 'rpc[.]rquotad' >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

function lemper_quota_package_plan() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_plan "$1" "$2" quota lemper_quota_package_unused \
            /usr/bin/quota /sbin/quotaon /usr/sbin/repquota /usr/sbin/setquota
}

function lemper_quota_package_probe() {
    local tool
    for tool in /usr/bin/quota /sbin/quotaon /usr/sbin/repquota /usr/sbin/setquota; do
        timeout -k 1s 5s /usr/bin/env -i "$tool" --version >/dev/null || return 1
    done
}

function lemper_quota_package_apply() {
    lemper_load_module services/apt/component-package &&
        lemper_apt_component_apply "$@" quota lemper_quota_package_plan lemper_quota_package_probe \
            /usr/bin/quota /sbin/quotaon /usr/sbin/repquota /usr/sbin/setquota
}

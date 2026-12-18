#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel MongoDB Service Evidence                                   |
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

function lemper_panel_mongodb_service_proof() {
    local tree="$1" fragment="$2" dropins="$3" unit
    local dropin=/etc/systemd/system/mongod.service.d/90-lemper-security.conf state="$1/var/lib/lemper/mongodb"
    [[ "$dropins" == "$dropin" ]] || return 1
    case "$fragment" in /lib/systemd/system/mongod.service|/usr/lib/systemd/system/mongod.service) ;; *) return 1 ;; esac
    unit=$(realpath -e -- "$tree$fragment") &&
        [[ "$unit" == "$tree/usr/lib/systemd/system/mongod.service" || "$unit" == "$tree/lib/systemd/system/mongod.service" ]] ||
        return 1
    lemper_directory_trusted "$state" && [[ "$(stat -c '%u:%g:%a' -- "$state")" == 0:0:700 &&
        "$(stat -c '%u:%g:%a' -- "$state/configured")" == 0:0:600 &&
        ! -e "$state/pending" && ! -L "$state/pending" ]] || return 1
    [[ -x "$tree/usr/bin/mongod" ]] && lemper_panel_root_file "$tree$dropin" &&
        lemper_load_module services/mongodb/install &&
        cmp -s -- "$tree$dropin" <(lemper_mongodb_security_unit_contents normal) &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/mongodb-org-server.md5sums" \
            "$unit" "$tree/usr/bin/mongod"
}

function lemper_panel_mongodb_service_conffiles() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format field.
    timeout -k 1s 3s dpkg-query -W -f='${Conffiles}\n' mongodb-org-server
}

function lemper_panel_mongodb_service_environment() {
    timeout -k 1s 3s /usr/bin/systemctl show-environment | awk '
        /^(MONGO(DB)?_[A-Z0-9_]+|LD_[A-Z0-9_]+)=./ {bad=1}
        END {exit bad}
    '
}

# The installer retains the package conffile and applies its local-only
# authorization policy in the verified drop-in. Use the package digest
# to recognize those defaults without interpreting YAML or reading secrets.
function lemper_panel_mongodb_service_config() (
    set -o pipefail
    local tree="$1" file="$1/etc/mongod.conf" storage="$1/var/lib/mongodb"
    local conffile mode identity stamp
    [[ -f "$tree/sys/fs/cgroup/cgroup.controllers" && -x "$tree/usr/bin/ss" &&
        ! -e "$tree/etc/default/mongod" && ! -L "$tree/etc/default/mongod" &&
        -d "$storage" && ! -L "$storage" ]] &&
        lemper_directory_trusted "${storage%/*}" && lemper_panel_root_file "$file" || return 1
    mode=$(stat -c '%U:%a' -- "$storage") && [[ "$mode" == mongodb:* ]] && (( (8#${mode#*:} & 0022) == 0 )) || return 1
    identity=$(stat -c '%d:%i:%u:%g:%a' -- "$storage") || return 1
    conffile=$(lemper_panel_mongodb_service_conffiles | awk '$1 == "/etc/mongod.conf" && NF == 2 {print $2}') &&
        [[ "$conffile" =~ ^[a-f0-9]{32}$ && "$(md5sum < "$file")" == "$conffile  -" ]] &&
        grep -Eq '^[[:blank:]]+dbPath:[[:blank:]]+/var/lib/mongodb[[:blank:]]*$' "$file" &&
        lemper_panel_mongodb_service_environment || return 1
    stamp=$({ printf '%s\n' "$identity" && sha256sum < "$file"; } | sha256sum) || return 1
    printf '%s\n' "${stamp%% *}"
)

function lemper_panel_mongodb_service_probe() {
    local binary=/usr/local/lib/lemper-panel/lemper-panel
    lemper_panel_root_file "$binary" && timeout -k 1s 8s "$binary" probe-mongodb-peer "$1"
}

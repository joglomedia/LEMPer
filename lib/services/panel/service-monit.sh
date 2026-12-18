#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Monit Service Evidence                                     |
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

function lemper_panel_monit_proof() {
    local tree="$1" fragment="$2" marker="$1/etc/lemper/monitoring/managed"
    [[ "$fragment" == /etc/systemd/system/lemper-monit.service && -z "$3" ]] &&
        lemper_panel_root_file "$marker" && [[ ! -s "$marker" ]] &&
        lemper_panel_root_file "$tree$fragment" && cmp -s -- "$tree$fragment" <(lemper_monit_render_unit) &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/monit.md5sums" "$tree/usr/bin/monit"
}

function lemper_panel_monit_native() {
    [[ -z "$1" ]] || return 1
    shift
    timeout -k 1s 4s /usr/bin/monit -B -c /etc/lemper/monitoring/monitrc "$@"
}

function lemper_panel_monit_config() {
    local tree="$1" action="$2" root="$1/etc/lemper/monitoring" file="$1/etc/lemper/monitoring/monitrc"
    local password port smtp email stamp web=false state="$1/var/lib/lemper-monit" pidfile="$1/run/lemper-monit.pid" path
    [[ -f "$tree/sys/fs/cgroup/cgroup.controllers" && -d "$state" ]] &&
        lemper_directory_trusted "$state" && lemper_directory_trusted "$tree/run" &&
        lemper_panel_root_file "$file" 07077 && [[ "$(stat -c %s -- "$file")" -le 4096 ]] &&
        lemper_panel_root_file "$root/password" 07077 && [[ "$(stat -c %s -- "$root/password")" == 49 ]] &&
        IFS= read -r password < "$root/password" && [[ "$password" =~ ^[a-f0-9]{48}$ ]] || return 1
    for path in "$state/id" "$state/state" "$pidfile"; do
        [[ ! -e "$path" && ! -L "$path" ]] || lemper_panel_root_file "$path" || return 1
    done
    if [[ "$action" == start && -e "$pidfile" ]]; then return 1; fi
    port=$(awk '/^set httpd port / {print $4}' "$file") &&
        smtp=$(awk '/^set mailserver / {print $3}' "$file") &&
        email=$(awk '/^set alert / {print $3}' "$file") || return 1
    if grep -Fxq 'check host lemper-web with address 127.0.0.1' "$file"; then web=true; fi
    lemper_monit_validate_settings "$port" "$email" "${smtp:-localhost}" &&
        cmp -s -- "$file" <(lemper_monit_render_config "$port" "$password" "$email" "${smtp:-localhost}" "$web") &&
        lemper_panel_service_loopback "$((10#$port))" lemper-monit.service "$action" &&
        lemper_panel_monit_native "$tree" -t >/dev/null &&
        stamp=$(sha256sum < "$file") || return 1
    printf '%s %s\n' "$((10#$port))" "${stamp%% *}"
}

function lemper_panel_monit_ready() (
    set -o pipefail
    local pid="$1" port="$2" pidfile=/run/lemper-monit.pid deadline=$((SECONDS + 6)) web=false
    if grep -Fxq 'check host lemper-web with address 127.0.0.1' /etc/lemper/monitoring/monitrc; then web=true; fi
    while (( SECONDS < deadline )); do
        if lemper_panel_root_file "$pidfile" && [[ "$(<"$pidfile")" == "$pid" ]] &&
            lemper_panel_service_loopback "$port" lemper-monit.service active &&
            lemper_panel_monit_native '' summary | awk -v web="$web" '
                $1 == "lemper-system" && $NF == "System" {host++}
                $1 == "lemper-root" && $NF == "Filesystem" {root++}
                $1 == "lemper-web" && $NF == "Host" {site++}
                END {if (host != 1 || root != 1 || (site + 0) != (web == "true")) exit 1}
            ' && lemper_panel_service_loopback "$port" lemper-monit.service active; then return 0; fi
        sleep 0.2
    done
    return 1
)

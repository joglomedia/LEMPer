#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Cache Service Controls                                       |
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


function lemper_panel_cache_service_proof() {
    local tree="$1" backend="$2" path="$3" service="$2-server" unit binary client config
    config="/etc/$backend/$backend.conf"
    case "$path" in /lib/systemd/system/"$service.service"|/usr/lib/systemd/system/"$service.service") ;; *) return 1 ;; esac
    unit=$(realpath -e -- "$tree$path") && [[ "$unit" == "$tree/usr/lib/systemd/system/$service.service" ||
        "$unit" == "$tree/lib/systemd/system/$service.service" ]] || return 1
    binary=$(realpath -e -- "$tree/usr/bin/$service") &&
        [[ "$binary" == "$tree/usr/bin/$service" || "$binary" == "$tree/usr/bin/$backend-check-rdb" ]] || return 1
    client="$tree/usr/bin/$backend-cli"
    [[ -x "$binary" && -x "$client" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/$service.md5sums" "$unit" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/$backend-tools.md5sums" "$binary" "$client" &&
        grep -Fxq "ExecStart=/usr/bin/$service $config --supervised systemd --daemonize no" "$unit"
}

# Read the installer-shaped listener and authentication policy in memory.
# Keep the password inside the adapter and feed it to the local client on stdin.
function lemper_panel_cache_service_password() {
    local config="$1" backend="$2"
    lemper_panel_root_file "$config" && [[ "$(stat -c '%G:%a' -- "$config")" == "$backend:640" &&
        "$(stat -c %s -- "$config")" -le 1048576 ]] || return 1
    awk '
        /^# BEGIN LEMPer cache configuration$/ {begins++; managed=1; next}
        /^# END LEMPer cache configuration$/ {ends++; managed=0; next}
        /^[[:blank:]]*(#|$)/ {next}
        {
            option=tolower($1)
            if (option !~ /^[a-z][a-z0-9-]*$/) {bad=1; exit}
            if (option ~ /^(include|aclfile|user|loadmodule|replicaof|slaveof|rename-command|sentinel|unixsocket)$/) {bad=1; exit}
            if (option == "tls-port" && (NF != 2 || $2 != "0")) {bad=1; exit}
            if (option == "cluster-enabled" && (NF != 2 || $2 != "no")) {bad=1; exit}
            if (option == "bind") {
                binds++
                if ($2 != "127.0.0.1" || NF > 3 || (NF == 3 && $3 != "::1" && $3 != "-::1")) {bad=1; exit}
            }
            if (option == "port") {ports++; if (NF != 2 || $2 != "6379") {bad=1; exit}}
            if (option == "protected-mode") {protection++; if (NF != 2 || $2 != "yes") {bad=1; exit}}
            if (option == "requirepass") {
                passwords++
                if (NF != 2 || $2 !~ /^[A-Za-z0-9_.+-]+$/ || length($2)<16 || length($2)>256) {bad=1; exit}
                password=$2
            }
        }
        END {
            if (bad || managed || begins != 1 || ends != 1 || binds != 1 || ports != 1 || protection != 1 || passwords > 1) exit 1
            print password
        }
    ' "$config"
}

function lemper_panel_cache_service_probe() {
    local backend="$1" pid="$2" password="$3" reply
    local -a client=(timeout -k 1s 4s env -u REDISCLI_AUTH -u VALKEYCLI_AUTH -u REDIS_PASSWORD
        REDISCLI_HISTFILE=/dev/null VALKEYCLI_HISTFILE=/dev/null "/usr/bin/$backend-cli" --raw -h 127.0.0.1 -p 6379)
    reply=$("${client[@]}" PING 2>/dev/null) || return 1
    if [[ -n "$password" ]]; then
        [[ "$reply" == 'NOAUTH '* ]] || return 1
        reply=$({ printf 'AUTH %s\n' "$password"; printf 'INFO server\n'; } | "${client[@]}" 2>/dev/null) || return 1
        [[ "$reply" == OK$'\n'* ]] || return 1
    else
        [[ "$reply" == PONG ]] || return 1
        reply=$("${client[@]}" INFO server 2>/dev/null) || return 1
    fi
    reply="${reply//$'\r'/}"
    grep -Fxq -- "process_id:$pid" <<< "$reply" && grep -Fxq 'redis_mode:standalone' <<< "$reply"
}

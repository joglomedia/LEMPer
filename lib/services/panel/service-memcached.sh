#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Memcached Service Evidence                                       |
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


function lemper_panel_memcached_service_proof() {
    local tree="$1" instance="$2" fragment="$3" drop="$4" release filename
    local -a release_paths=(
        etc/systemd/memcached@.service etc/systemd/memcached-runtime.conf
        share/memcached/scripts/systemd-memcached-wrapper share/memcached/scripts/config.bash
    )
    local -a installed=(
        /etc/systemd/system/memcached@.service "/etc/systemd/system/memcached@$instance.service.d/10-lemper-endpoints.conf"
        /usr/local/lib/lemper/memcached/systemd-memcached-wrapper /usr/local/lib/lemper/memcached/config.bash
    )
    [[ "$fragment" == "${installed[0]}" && "$drop" == "${installed[1]}" ]] || return 1
    release=$(cd -P -- "${BASH_SOURCE[0]%/*}/../../.." && pwd -P) || return 1
    for filename in "${!installed[@]}"; do
        lemper_panel_root_file "$tree${installed[$filename]}" &&
            cmp -s -- "$tree${installed[$filename]}" "$release/${release_paths[$filename]}" || return 1
    done
    lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/memcached.md5sums" "$tree/usr/bin/memcached"
}

function lemper_panel_memcached_service_config() (
    local file="$1" instance="$2" release flag value
    local -A seen=()
    # shellcheck disable=SC2034 # The shared parser populates these local outputs.
    local -a parameters=() words=()
    # shellcheck disable=SC2034 # The foreground wrapper and its parser share this output.
    local logfile
    lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 16384 ]] || return 1
    release=$(cd -P -- "${BASH_SOURCE[0]%/*}/../../.." && pwd -P) || return 1
    # shellcheck source=share/memcached/scripts/config.bash
    . "$release/share/memcached/scripts/config.bash" && memcached_config "$file" || return 1
    set -- "${parameters[@]}"
    while (($# >= 2)); do
        flag="$1" value="$2"
        shift 2
        case "$flag" in
            -m|-c|-t) [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] || return 1 ;;
            -p|-U) [[ "$value" == 0 ]] || return 1 ;;
            -a) [[ "$value" == 0700 ]] || return 1 ;;
            -s) [[ "$value" == "/run/lemper-memcached-$instance/memcached.sock" ]] || return 1 ;;
            -u) [[ "$value" == "$instance" ]] || return 1 ;;
            *) return 1 ;;
        esac
        [[ "${seen[$flag]:-}" != 1 ]] || return 1
        seen[$flag]=1
    done
    [[ $# == 0 && "${seen[-p]:-}${seen[-U]:-}${seen[-a]:-}${seen[-s]:-}${seen[-u]:-}" == 11111 ]]
)

function lemper_panel_memcached_service_probe() (
    set -o pipefail
    local instance="$1" pid="$2" socket="/run/lemper-memcached-$1/memcached.sock" reply
    local deadline=$((SECONDS + 4))
    # Type=simple can report a running unit before its foreground daemon binds.
    while [[ ! -S "$socket" ]] && (( SECONDS < deadline )); do sleep .1; done
    [[ -d "${socket%/*}" && ! -L "${socket%/*}" && -S "$socket" && ! -L "$socket" &&
        "$(stat -c '%U:%G:%a' -- "${socket%/*}")" == "$instance:$instance:700" &&
        "$(stat -c '%U:%G:%a' -- "$socket")" == "$instance:$instance:700" ]] || return 1
    reply=$(printf 'stats\r\nquit\r\n' | timeout -k 1s 4s /usr/bin/socat - "UNIX-CONNECT:$socket" | head -c 32769) ||
        return 1
    [[ "${#reply}" -le 32768 && "$reply" == *$'\nEND\r' ]] || return 1
    awk -v pid="$pid" '
        {sub(/\r$/, "")}
        /^STAT pid / {if (NF != 3 || $3 != pid) exit 1; matches++}
        END {if (matches != 1) exit 1}
    ' <<< "$reply"
)

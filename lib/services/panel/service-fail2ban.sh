#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Fail2ban Service Evidence                                  |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# +-------------------------------------------------------------------------+
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

function lemper_panel_fail2ban_proof() {
    local tree="$1" fragment="$2" unit
    [[ -z "$3" && ( "$fragment" == /lib/systemd/system/fail2ban.service ||
        "$fragment" == /usr/lib/systemd/system/fail2ban.service ) ]] &&
        unit=$(realpath -e -- "$tree$fragment") &&
        [[ "$unit" == "$tree/lib/systemd/system/fail2ban.service" || "$unit" == "$tree/usr/lib/systemd/system/fail2ban.service" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/fail2ban.md5sums" "$unit" \
            "$tree/usr/bin/fail2ban-server" "$tree/usr/bin/fail2ban-client"
}

function lemper_panel_fail2ban_config_inputs() {
    local root="$1" unsafe
    lemper_directory_trusted "$root" && [[ -d "$root" && -f "$root/fail2ban.conf" && -f "$root/jail.conf" ]] || return 1
    unsafe=$(find "$root" \( ! -uid 0 -o -perm /07022 -o \( -type f ! -links 1 \) -o \
        ! \( -type f -o -type d \) \) -print -quit) && [[ -z "$unsafe" ]] || return 1
    # Fail2ban loads before/after files relative to the current INI file. Keep
    # those inputs under the same inspected tree and use the package socket.
    find "$root" -type f \( -name '*.conf' -o -name '*.local' \) -exec awk -v root="$root/" '
        FNR == 1 {
            name = substr(FILENAME, length(root) + 1)
            global = name ~ /^fail2ban([.](conf|local)|[.]d\/[^/]+[.](conf|local))$/
            includes = 0
            include_indent = socket_indent = -1
        }
        {
            line = $0
            match(line, /^[[:blank:]]*/)
            indent = RLENGTH
            sub(/^[[:blank:]]+/, "", line)
            sub(/[[:blank:]]+;.*/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == "" || line ~ /^[#;]/) next
            if (socket_indent >= 0 && indent > socket_indent) exit 1
            socket_indent = -1
            if (include_indent >= 0 && indent > include_indent) {
                if (line !~ /^[[:alnum:]_][[:alnum:]_.-]*[.](conf|local)$/) exit 1
                next
            }
            include_indent = -1
            if (line ~ /^\[/) {
                includes = line ~ /^\[INCLUDES\]/
                if (includes && global) exit 1
                next
            }
            key = tolower(line)
            sub(/[[:blank:]:=].*$/, "", key)
            if (key ~ /^(before|after)$/) {
                include_indent = indent
                sub(/^[^:=]+[:=][[:blank:]]*/, "", line)
                if (line != "" && line !~ /^[[:alnum:]_][[:alnum:]_.-]*[.](conf|local)$/) exit 1
            } else if (global && key ~ /^(socket|pidfile)$/) {
                socket_indent = indent
                sub(/^[^:=]+[:=][[:blank:]]*/, "", line)
                if (key == "socket" && line !~ /^\/(var\/)?run\/fail2ban\/fail2ban[.]sock$/) exit 1
                if (key == "pidfile" && line !~ /^\/(var\/)?run\/fail2ban\/fail2ban[.]pid$/) exit 1
            } else if (includes) exit 1
        }
    ' {} +
}

function lemper_panel_fail2ban_native() {
    [[ -z "$1" ]] || return 1
    shift
    timeout -k 1s 5s /usr/bin/fail2ban-client -c /etc/fail2ban -s /run/fail2ban/fail2ban.sock "$@"
}

function lemper_panel_fail2ban_backend_tools() {
    local tree="$1" commands="$2" required tool binary
    required=$(awk -F "'" '
        $2 == "set" && $6 == "addaction" {
            if ($8 ~ /^nftables(-|$)/) needed["nft"] = 1
            if ($8 ~ /^iptables(-|$)/) needed["iptables"] = 1
        }
        END {for (tool in needed) print tool}
    ' "$commands") || return 1
    if [[ -z "$required" ]]; then return 0; fi
    while IFS= read -r tool; do
        binary=$(realpath -e -- "$tree/usr/sbin/$tool") &&
            [[ "$binary" == "$tree/usr/sbin/"* && -x "$binary" ]] && lemper_panel_root_file "$binary" || return 1
    done <<< "$required"
}

function lemper_panel_fail2ban_socket() {
    local socket="$1/run/fail2ban/fail2ban.sock" identity
    lemper_directory_trusted "${socket%/*}" && [[ -S "$socket" && ! -L "$socket" ]] &&
        identity=$(stat -c '%u:%g:%a:%d:%i' -- "$socket") && [[ "$identity" == 0:0:700:* ]] &&
        printf '%s\n' "$identity"
}

function lemper_panel_fail2ban_probe() (
    set -o pipefail
    local tree="$1" pid="$2" expected="$3" socket binary=/usr/local/lib/lemper-panel/lemper-panel
    socket=$(lemper_panel_fail2ban_socket "$tree") && [[ -z "$tree" && "$pid" =~ ^[1-9][0-9]{0,9}$ ]] &&
        lemper_panel_root_file "$binary" && timeout -k 1s 2s "$binary" probe-fail2ban-peer "$pid" &&
        [[ "$(lemper_panel_fail2ban_native "$tree" ping)" == 'Server replied: pong' ]] || return 1
    lemper_panel_fail2ban_native "$tree" status | awk '
        /^\|- Number of jail:[[:blank:]]*[0-9]+$/ {size = $NF; counts++}
        /^.- Jail list:[[:blank:]]*/ {
            lists++
            sub(/^.- Jail list:[[:blank:]]*/, "")
            n = split($0, jails, /,[[:blank:]]*/)
            for (i = 1; i <= n; i++) print jails[i]
        }
        END {if (counts != 1 || lists != 1 || n != size) exit 1}
    ' | sort | cmp -s -- "$expected" - &&
        [[ "$(lemper_panel_fail2ban_socket "$tree")" == "$socket" ]]
)

function lemper_panel_fail2ban_config() (
    set -o pipefail
    local tree="$1" action="$2" pid="$3" scratch="$4" root="$1/etc/fail2ban" stamp
    lemper_panel_fail2ban_config_inputs "$root" && lemper_directory_trusted "$tree/run/fail2ban" &&
        lemper_directory_trusted "$tree/var" && [[ "$(realpath -m -- "$tree/var/run")" == "$tree/run" ]] || return 1
    if [[ "$action" == start ]]; then
        [[ ! -e "$tree/run/fail2ban/fail2ban.sock" && ! -L "$tree/run/fail2ban/fail2ban.sock" ]] || return 1
    fi
    lemper_panel_fail2ban_native "$tree" -t >/dev/null &&
        lemper_panel_fail2ban_native "$tree" -d > "$scratch/fail2ban.commands" &&
        lemper_panel_fail2ban_backend_tools "$tree" "$scratch/fail2ban.commands" &&
        awk -F "'" '
            $2 == "start" {
                if (NF != 5 || $1 != "[" || $3 != ", " || $5 != "]" || length($4) > 253 ||
                    $4 !~ /^[[:alnum:]_][[:alnum:]_.-]*$/ || seen[$4]++) exit 1
                print $4
            }
        ' "$scratch/fail2ban.commands" | sort > "$scratch/fail2ban.jails" || return 1
    if [[ "$action" == reload || "$action" == stop ]]; then
        lemper_panel_fail2ban_probe "$tree" "$pid" "$scratch/fail2ban.jails" || return 1
    fi
    stamp=$({
        sha256sum -z < "$scratch/fail2ban.commands" &&
            find "$root" -type f -print0 | sort -z | xargs -0 -r sha256sum -z --
    } | sha256sum) || return 1
    printf '%s\n' "${stamp%% *}"
)

function lemper_panel_fail2ban_ready() {
    local pid="$1" expected="$2" deadline=$((SECONDS + 6))
    while (( SECONDS < deadline )); do
        if lemper_panel_fail2ban_probe '' "$pid" "$expected"; then return 0; fi
        sleep 0.2
    done
    return 1
}

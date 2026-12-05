#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Fixed Nginx Instance                                       |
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

# Debian, Ubuntu and the bundled unit share this Service section. Reject local
# reload programs, alternate namespaces/config paths and systemd overrides.
function lemper_panel_service_stanza() {
    awk '
        /^[[:space:]]*([#;]|$)/ {next}
        {sub(/^[[:space:]]+/,""); sub(/[[:space:]]+$/,"")}
        /\\$/ {exit 1}
        /^\[/ {
            if ($0 != "[Unit]" && $0 != "[Service]" && $0 != "[Install]") exit 1
            service=($0 == "[Service]"); if (service) count++; next
        }
        service {print}
        END {if (count != 1) exit 1}
    ' "$1"
}

function lemper_panel_service_show() {
    timeout -k 1s 3s /usr/bin/systemctl show --all --no-pager --timestamp=us \
        -p Id,LoadState,ActiveState,SubState,MainPID,PIDFile,FragmentPath,DropInPaths,NeedDaemonReload,InvocationID,ExecMainStartTimestamp \
        nginx.service
}

# Return a digest for the reviewed control inputs. The master title and PID
# file identify the running instance even with ptrace restricted in the gateway.
function lemper_panel_service_instance() {
    local tree="$1" marker="$1/etc/lemper/installed/nginx" binary="$1/usr/sbin/nginx" main="$1/etc/nginx/nginx.conf"
    local unit key value properties fragment profile reference title pid start binary_change version fingerprint
    local -A prop=()
    lemper_panel_root_file "$marker" && [[ ! -s "$marker" ]] || return 3
    lemper_panel_root_file "$binary" && [[ -x "$binary" ]] && lemper_panel_root_file "$main" || return 3
    properties=$(lemper_panel_service_show) || return 1
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Za-z]+$ && ! -v "prop[$key]" ]] || return 1
        prop[$key]="$value"
    done <<< "$properties"
    [[ "${prop[Id]}" == nginx.service && "${prop[LoadState]}" == loaded && "${prop[NeedDaemonReload]}" == no &&
        -v 'prop[DropInPaths]' && -z "${prop[DropInPaths]}" && "${prop[PIDFile]}" == /run/nginx.pid ]] || return 3
    unit="${prop[FragmentPath]}"
    case "$unit" in /lib/systemd/system/nginx.service|/usr/lib/systemd/system/nginx.service|/etc/systemd/system/nginx.service) ;;
        *) return 3 ;;
    esac
    fragment=$(realpath -e -- "$tree$unit") && [[ "$fragment" == "$tree$unit" ||
        ( "$unit" == /lib/systemd/system/nginx.service && "$fragment" == "$tree/usr/lib/systemd/system/nginx.service" ) ]] &&
        lemper_panel_root_file "$fragment" && [[ "$(stat -c %s -- "$fragment")" -le 32768 ]] || return 3
    profile=$(lemper_panel_service_stanza "$fragment") &&
        reference=$(lemper_panel_service_stanza "${BASH_SOURCE[0]%/*}/../../../etc/systemd/nginx.service") &&
        [[ "$profile" == "$reference" ]] || return 3
    case "${prop[ActiveState]}:${prop[SubState]}" in
        active:running) ;;
        inactive:*) printf 'stopped\n'; return ;;
        failed:*) printf 'failed\n'; return ;;
        *) printf 'unknown\n'; return ;;
    esac
    pid="${prop[MainPID]}"
    [[ "$pid" =~ ^[1-9][0-9]{0,8}$ && "${prop[InvocationID]}" =~ ^[a-f0-9]{32}$ ]] &&
        lemper_panel_root_file "$tree/run/nginx.pid" && cmp -s "$tree/run/nginx.pid" <(printf '%s\n' "$pid") &&
        IFS= read -r -d '' title < "/proc/$pid/cmdline" &&
        [[ "$title" == 'nginx: master process /usr/sbin/nginx -g daemon on; master_process on;' ]] || return 3
    # A replaced executable can validate different modules or defaults from the
    # old master. The unit's start time also works without /proc/PID/exe access.
    start=$(date -d "${prop[ExecMainStartTimestamp]}" +%s%6N) &&
        binary_change=$(date -d "$(stat -c %z -- "$binary")" +%s%6N) && ((binary_change <= start)) || return 3
    version=$(timeout -k 1s 2s "$binary" -V 2>&1) &&
        [[ " $version " == *' --conf-path=/etc/nginx/nginx.conf '* ]] || return 3
    fingerprint=$({
        stat -c '%d:%i:%z' -- "$marker" "$binary" "$fragment" &&
            printf '%s\n' "${prop[InvocationID]}" "$pid" "$start" "$version"
    } | sha256sum) || return 1
    printf 'active %s %s\n' "$pid" "${fingerprint%% *}"
}

function lemper_panel_service_workers() {
    local master="$1" children pid title ticks count=0
    [[ "$master" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
    children=$(head -c 8193 "/proc/$master/task/$master/children") && (("${#children}" <= 8192)) || return 1
    for pid in $children; do
        [[ "$pid" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
        if ! IFS= read -r -d '' title 2>/dev/null < "/proc/$pid/cmdline"; then
            [[ ! -d "/proc/$pid" ]] && continue
            return 1
        fi
        [[ "$title" == 'nginx: worker process' ]] || continue
        ticks=$(awk '$2 == "(nginx)" && $22 ~ /^[0-9]+$/ {print $22}' "/proc/$pid/stat") && [[ -n "$ticks" ]] || return 1
        ((++count <= 512)) || return 1
        printf '%s:%s\n' "$pid" "$ticks" || return 1
    done
    ((count > 0))
}

function lemper_panel_service_dump() (
    # The native validator has no client-supplied flags, paths or globals.
    ulimit -v 524288 || return 1
    exec timeout -k 1s 6s /usr/sbin/nginx -T -q -e stderr -c /etc/nginx/nginx.conf -g 'daemon on; master_process on;'
)

# The stock ExecReload uses nginx -s reload, which reads the candidate pid
# directive. Prove it is the fixed systemd PIDFile before allowing the signal.
# Both shipped profiles declare it in their simple, top-level preamble.
function lemper_panel_service_pid_target() {
    awk '
        NR > 128 {exit 1}
        /^[[:space:]]*(#|$)/ {next}
        /^[[:space:]]*(user|worker_processes)[[:space:]]+[a-zA-Z0-9_-]+([[:space:]]+[a-zA-Z0-9_-]+)?;[[:space:]]*(#.*)?$/ {next}
        /^[[:space:]]*pid[[:space:]]+\/(var\/)?run\/nginx\.pid;[[:space:]]*(#.*)?$/ {found=1}
        {exit}
        END {if (!found) exit 1}
    ' "$1"
}

# The dump is streamed directly into a bounded hash. A second read detects
# overflow even when the output size is exactly the limit plus one byte.
function lemper_panel_service_candidate() (
    set -o pipefail
    local tree="$1" scratch="$2" rc digest tail graph
    local -a statuses
    graph=$(lemper_panel_service_config_graph "$tree" "$scratch") || return "$?"
    lemper_panel_service_dump 2>/dev/null | (
        head -c 8388608 | sha256sum > "$scratch/digest" || exit 1
        tail=$(head -c 1 | od -An -tu1) && [[ -z "$tail" ]]
    )
    statuses=("${PIPESTATUS[@]}")
    [[ "${statuses[1]}" == 0 ]] || return 1
    rc="${statuses[0]}"
    [[ "$rc" != 1 ]] || return 4
    [[ "$rc" == 0 ]] && read -r digest _ < "$scratch/digest" && [[ "$digest" =~ ^[a-f0-9]{64}$ &&
        "$digest" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]] || return 1
    lemper_panel_service_pid_target "$tree/etc/nginx/nginx.conf" || return 3
    printf '%s\n' "$graph" "$digest" | sha256sum | cut -d ' ' -f 1
)

function lemper_panel_service_signal() {
    [[ -z "$1" ]] || return 1
    lemper_exec timeout -k 1s 8s /usr/bin/systemctl reload nginx.service
}

function lemper_panel_service_confirm() {
    local tree="$1" master="$2" original="$3" instance="$4" deadline=$((SECONDS + 6)) workers worker overlap previous=''
    while ((SECONDS < deadline)); do
        if workers=$(lemper_panel_service_workers "$master" | LC_ALL=C sort); then
            overlap=false
            while IFS= read -r worker; do
                if [[ $'\n'"$original"$'\n' == *$'\n'"$worker"$'\n'* ]]; then overlap=true; break; fi
            done <<< "$workers"
            if [[ -n "$workers" && "$overlap" == false && "$workers" == "$previous" ]]; then
                [[ "$(lemper_panel_service_instance "$tree")" == "$instance" ]] && return 0
                return 1
            fi
            previous="$workers"
        else
            previous=''
        fi
        sleep .1
    done
    return 1
}

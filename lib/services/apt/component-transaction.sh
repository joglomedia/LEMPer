#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed APT Transactions                                        |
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

# Keep APT's unpack/removal order. A configure-only row or an ambiguous
# transaction requires host reconciliation before the panel can apply it.
function lemper_apt_transaction_simulate() (
    set -o pipefail
    local native="$1"
    shift
    timeout -k 1s 10s apt-get --simulate --no-install-recommends \
        -o APT::Get::AutomaticRemove=false -o APT::Get::Purge=false "$@" |
        awk -v native="$native" '
            function version(value) {return value ~ /^[0-9][A-Za-z0-9.+:~_-]*$/ && length(value) <= 96}
            /^(Inst|Conf|Remv|Purg) / {
                split($2,id,":")
                name=id[1]
                if (name !~ /^[a-z0-9][a-z0-9.+-]+$/ || length(name)>80 ||
                    ($2 != name && $2 != name ":" native) || $1 == "Purg") {bad=1; next}
                old=target=arch=""
                field=3
                if ($field ~ /^\[.*\]$/) {
                    old=substr($field,2,length($field)-2)
                    if (!version(old)) bad=1
                    field++
                }
                if ($1 == "Remv") {
                    if (old == "" || name in changes) {bad=1; next}
                    changes[name]=1
                    order[++count]=name
                    rows[name]=name "|remove|" old "||"
                    next
                }
                target=substr($field,2)
                if ($field !~ /^\(/ || !version(target) ||
                    !match($0,/ \[(all|amd64|arm64)\]\)/)) {bad=1; next}
                arch=substr($0,RSTART+2,RLENGTH-4)
                if (arch != native && arch != "all") {bad=1; next}
                key=target "|" arch
                if ($1 == "Conf") {
                    if (name in configure) bad=1
                    configure[name]=key
                } else {
                    if (name in changes) bad=1
                    changes[name]=1
                    unpack[name]=key
                    order[++count]=name
                    rows[name]=name (old=="" ? "|install|" : "|update|") old "|" key
                }
            }
            END {
                if (bad || count>64) exit 1
                for (name in configure) if (unpack[name] != configure[name]) exit 1
                for (name in unpack) if (configure[name] != unpack[name]) exit 1
                for (i=1; i<=count; i++) print rows[order[i]]
            }
        ' | jq -Rsc '
            split("\n") | map(select(length>0) | split("|") |
                {name:.[0],action:.[1],installed:.[2],candidate:.[3],arch:.[4]})'
)

function lemper_apt_transaction_packages() {
    local rows rc=0
    # shellcheck disable=SC2016 # dpkg-query expands the field names.
    rows=$(timeout -k 1s 4s dpkg-query -W -f='${Package}|${Architecture}|${Status}|${Version}\n' "$@" 2>/dev/null) || rc=$?
    [[ "$rc" == 0 || "$rc" == 1 ]] || return 1
    jq -Rsc '
        split("\n") | map(select(length>0) | split("|") |
            if length == 4 then {name:.[0],arch:.[1],status:.[2],version:.[3]}
            else error("invalid dpkg status row") end)
    ' <<< "$rows"
}

# Resolve removal architectures from dpkg and compare every action against the
# actual installed state. Return the plan only when observations agree.
function lemper_apt_transaction_state() {
    local changes="$1" phase="$2" native="$3" rows
    local -a names=()
    mapfile -t names < <(jq -r '.[].name' <<< "$changes")
    if [[ "${#names[@]}" == 0 ]]; then printf '[]\n'; return 0; fi
    rows=$(lemper_apt_transaction_packages "${names[@]}") || return 1
    jq -ce --argjson rows "$rows" --arg phase "$phase" --arg native "$native" '
        map(. as $change |
            [$rows[] | select(.name == $change.name)] as $observed |
            (if $phase == "after" then .candidate else .installed end) as $expected |
            if $expected == "" then
                if all($observed[]; .status | IN("deinstall ok config-files","unknown ok not-installed","purge ok not-installed"))
                then . else error("unexpected installed package") end
            elif ($observed | length) == 1 and $observed[0].status == "install ok installed" and
                 $observed[0].version == $expected and ($observed[0].arch | IN($native,"all")) and
                 (.arch == "" or .arch == $observed[0].arch)
            then .arch = $observed[0].arch else error("package state changed") end)
    ' <<< "$changes"
}

function lemper_apt_transaction_digests() (
    set -o pipefail
    local changes="$1"
    local -a specs=()
    mapfile -t specs < <(jq -r '.[] | select(.candidate != "") | "\(.name)=\(.candidate)"' <<< "$changes")
    if [[ "${#specs[@]}" == 0 ]]; then printf '{}\n'; return 0; fi
    timeout -k 1s 8s apt-cache show "${specs[@]}" |
        awk '
            BEGIN {RS="";FS="\n"}
            {
                p=v=a=s=f=""
                for (i=1; i<=NF; i++) {
                    if ($i ~ /^Package: /) p=substr($i,10)
                    if ($i ~ /^Version: /) v=substr($i,10)
                    if ($i ~ /^Architecture: /) a=substr($i,15)
                    if ($i ~ /^SHA256: /) s=substr($i,9)
                    if ($i ~ /^Filename: /) f=substr($i,11)
                }
                if (f != "" && s ~ /^[a-f0-9]+$/ && length(s)==64) print p "|" v "|" a "|" s
            }
        ' | jq -Rnce --argjson changes "$changes" '
            [inputs | split("|")] as $metadata |
            reduce ($changes[] | select(.candidate != "")) as $c ({}; . + {
                ($c.name): ([$metadata[] | select(.[0] == $c.name and .[1] == $c.candidate and .[2] == $c.arch) | .[3]] |
                    unique | if length == 1 then .[0] else error("ambiguous package checksum") end)
            })'
)

function lemper_apt_transaction_download() (
    set -o pipefail
    shopt -s nullglob
    local directory="$1" changes="$2" digests="$3" archive details name version arch digest
    local -a specs=()
    local -A verified=()
    mapfile -t specs < <(jq -r '.[] | "\(.name)=\(.candidate)"' <<< "$changes")
    [[ "${#specs[@]}" != 0 ]] && cd "$directory" || return 1
    lemper_exec timeout -k 5s 5m apt-get -q -o APT::Get::AllowUnauthenticated=false \
        -o Acquire::AllowInsecureRepositories=false download "${specs[@]}" >&2 || return 1
    local -a archives=(./*.deb)
    [[ "${#archives[@]}" == "${#specs[@]}" ]] || return 1
    for archive in "${archives[@]}"; do
        [[ "$archive" =~ ^[.]/[A-Za-z0-9.+:%_~-]+[.]deb$ && -f "$archive" && ! -L "$archive" ]] || return 1
        # shellcheck disable=SC2016 # dpkg-deb expands the field names.
        details=$(dpkg-deb -W --showformat='${Package}|${Version}|${Architecture}\n' "$archive") &&
            IFS='|' read -r name version arch <<< "$details" &&
            [[ "$name" =~ ^[a-z0-9][a-z0-9.+-]{1,79}$ && ! "${verified[$name]+set}" ]] &&
            digest=$(sha256sum -- "$archive") &&
            jq -e --arg name "$name" --arg version "$version" --arg arch "$arch" --arg digests "${digest%% *}" \
                --argjson expected "$digests" '
                $expected[$name] == $digests and
                any(.[]; .name == $name and .candidate == $version and .arch == $arch)
            ' <<< "$changes" >/dev/null || return 1
        verified[$name]="$directory/${archive#./}"
    done
    # Use the unpack order from the approved simulation.
    while IFS= read -r name; do
        [[ -n "${verified[$name]:-}" ]] || return 1
        printf '%s\n' "${verified[$name]}"
    done < <(jq -r '.[].name' <<< "$changes")
)

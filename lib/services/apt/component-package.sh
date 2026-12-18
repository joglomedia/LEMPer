#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed APT Component Packages                                  |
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

function lemper_apt_component_version() {
    [[ "$1" =~ ^[0-9][A-Za-z0-9.+:~_-]{0,95}$ ]]
}

function lemper_apt_component_platform() {
    local platform arch
    platform=$(awk -F= '
        $1 == "ID" || $1 == "VERSION_ID" {
            if ($1 in values) exit 1
            value=substr($0,index($0,"=")+1)
            if (value ~ /^"[^"]*"$/) value=substr(value,2,length(value)-2)
            values[$1]=value
        }
        END {
            if (values["ID"] !~ /^(debian|ubuntu)$/ || values["VERSION_ID"] !~ /^[0-9]+([.][0-9]+)?$/) exit 1
            print values["ID"],values["VERSION_ID"]
        }
    ' "$1/etc/os-release") &&
        arch=$(timeout -k 1s 4s dpkg --print-architecture) &&
        [[ "$arch" == amd64 || "$arch" == arm64 ]] || return 1
    printf '%s %s\n' "$platform" "$arch"
}

# A package with a failed, partial or held dpkg state needs host reconciliation.
function lemper_apt_component_installed() {
    local package="$1" row status version
    # shellcheck disable=SC2016 # dpkg-query expands the format.
    row=$(timeout -k 1s 4s dpkg-query -W -f='${Status}\t${Version}\n' "$package" 2>/dev/null) || {
        [[ $? == 1 && -z "$row" ]] && return 0
        return 1
    }
    IFS=$'\t' read -r status version <<< "$row"
    case "$status" in
        'install ok installed') lemper_apt_component_version "$version" && printf '%s\n' "$version" ;;
        'deinstall ok config-files'|'unknown ok not-installed'|'purge ok not-installed') return 0 ;;
        *) return 1 ;;
    esac
}

function lemper_apt_component_ownership() {
    local root="$1/etc/lemper" package="$2" directory marker mode marker_stat result='' found=0
    shift 2
    if (( $# == 0 )); then set -- optional installed; fi
    for directory; do
        marker="$root/$directory/$package"
        lemper_directory_trusted "${marker%/*}" || return 1
        if [[ ! -e "$marker" && ! -L "$marker" ]]; then continue; fi
        [[ -f "$marker" && ! -L "$marker" && ! -s "$marker" ]] &&
            marker_stat=$(stat -c '%u:%g:%h:%a %d:%i:%y:%z' -- "$marker") &&
            [[ "$marker_stat" == 0:0:1:* ]] || return 1
        mode="${marker_stat%% *}"
        (( (8#${mode##*:} & 07022) == 0 )) || return 1
        result+="${marker_stat#* } "
        ((++found))
    done
    if (( found == 0 )); then printf 'unmarked\n'
    elif (( found == $# )); then printf 'managed %s\n' "$result"
    else return 1
    fi
}

function lemper_apt_component_candidate_version() (
    set -o pipefail
    local candidate
    candidate=$(timeout -k 1s 6s apt-cache policy "$1" | awk '$1 == "Candidate:" && NF == 2 {print $2}') &&
        lemper_apt_component_version "$candidate" && printf '%s\n' "$candidate"
)

function lemper_apt_component_candidate() (
    set -o pipefail
    local package="$1" arch="$2" candidate checksums
    candidate=$(lemper_apt_component_candidate_version "$package") || return 1
    checksums=$(timeout -k 1s 6s apt-cache show "$package=$candidate" | awk -v package="$package" -v version="$candidate" -v arch="$arch" '
        BEGIN {RS=""; FS="\n"}
        {
            p=v=a=sha=filename=""
            for (i=1; i<=NF; i++) {
                if ($i ~ /^Package: /) p=substr($i,10)
                if ($i ~ /^Version: /) v=substr($i,10)
                if ($i ~ /^Architecture: /) a=substr($i,15)
                if ($i ~ /^SHA256: /) sha=substr($i,9)
                if ($i ~ /^Filename: /) filename=substr($i,11)
            }
            if (p == package && v == version && a == arch && filename != "" && sha ~ /^[a-f0-9]+$/ && length(sha)==64) print sha
        }
    ' | sort -u) && [[ "$checksums" =~ ^[a-f0-9]{64}$ ]] || return 1
    printf '%s %s\n' "$candidate" "$checksums"
)

function lemper_apt_component_simulate() (
    set -o pipefail
    local package="$1" action="$2" version="$3" arch="$4"
    local -a arguments=(--simulate --no-install-recommends -o APT::Get::AutomaticRemove=false)
    case "$action" in
        install|update) arguments+=(--no-remove install "$package=$version") ;;
        remove) arguments+=(remove "$package") ;;
        *) return 1 ;;
    esac
    timeout -k 1s 8s apt-get "${arguments[@]}" | awk -v package="$package" -v action="$action" -v arch="$arch" '
        /^(Inst|Conf|Remv|Purg) / {
            if ($2 != package && $2 != package ":" arch) {bad=1; next}
            if (action == "remove") {if ($1 == "Remv") remove++; else bad=1}
            else if ($1 == "Inst") install++
            else if ($1 == "Conf") config++
            else bad=1
        }
        END {exit (bad || (action == "remove" ? remove != 1 : (install != 1 || config != 1)))}
    '
)

function lemper_apt_component_unmanaged_binaries() {
    local tree="$1" installed="$2" tool name
    shift 2
    for tool; do
        name="${tool##*/}"
        if [[ -e "$tree/usr/local/bin/$name" || -L "$tree/usr/local/bin/$name" ||
            -e "$tree/usr/local/sbin/$name" || -L "$tree/usr/local/sbin/$name" ||
            ( -z "$installed" && ( -e "$tree$tool" || -L "$tree$tool" ) ) ]]; then
            return 0
        fi
    done
    return 1
}

function lemper_apt_component_availability() {
    local tree="$1" action="$2" installed="$3" owner="$4" candidate="$5" arch="$6" package="$7" check_use="$8"
    shift 8
    if lemper_apt_component_unmanaged_binaries "$tree" "$installed" "$@"; then
        printf 'unmanaged\n'
    elif [[ "$action" == install && -n "$installed" ]]; then
        printf 'installed\n'
    elif [[ "$action" != install && -z "$installed" ]]; then
        printf 'absent\n'
    elif [[ "$action" != install && "$owner" != managed* ]]; then
        printf 'unmanaged\n'
    elif ! "$check_use" "$tree" "$action"; then
        printf 'in-use\n'
    elif [[ "$action" != remove && -z "$candidate" ]]; then
        printf 'no-candidate\n'
    elif [[ "$action" == update ]] && ! dpkg --compare-versions "$candidate" gt "$installed"; then
        if [[ "$candidate" == "$installed" ]]; then printf 'current\n'; else printf 'blocked\n'; fi
    elif lemper_apt_component_simulate "$package" "$action" "$candidate" "$arch" >/dev/null 2>&1; then
        printf 'ready\n'
    else
        printf 'blocked\n'
    fi
}

function lemper_apt_component_plan() {
    local tree="$1" action="$2" package="$3" check_use="$4"
    local data distro='' release='' arch='' installed='' owner='' candidate='' sha='' reason=unsupported
    shift 4
    lemper_component_driver package "$package" >/dev/null && [[ "$action" =~ ^(install|update|remove)$ ]] || return 1
    if data=$(lemper_apt_component_platform "$tree"); then
        read -r distro release arch <<< "$data"
        reason=blocked
        if installed=$(lemper_apt_component_installed "$package") && owner=$(lemper_apt_component_ownership "$tree" "$package"); then
            if [[ "$action" != remove ]] && data=$(lemper_apt_component_candidate "$package" "$arch"); then
                read -r candidate sha <<< "$data"
            fi
            reason=$(lemper_apt_component_availability "$tree" "$action" "$installed" "$owner" "$candidate" "$arch" \
                "$package" "$check_use" "$@") || return 1
        fi
    fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg reason "$reason" --arg owner "$owner" --arg sha "$sha" \
        '{$distro,$release,$arch,$installed,$candidate,$reason,$owner,$sha}'
}

function lemper_apt_component_download() (
    set -o pipefail
    shopt -s nullglob
    local package="$1" version="$2" sha="$3" arch="$4" directory="$5" digest fields
    cd "$directory" || return 1
    # APT applies the host's configured archive signature policy. The staged
    # archive must also match the exact digest and fields shown in the review.
    lemper_exec timeout -k 5s 5m apt-get -q -o APT::Get::AllowUnauthenticated=false \
        -o Acquire::AllowInsecureRepositories=false download "$package=$version" >&2 || return 1
    local -a archives=(./*.deb)
    [[ "${#archives[@]}" == 1 ]] && digest=$(sha256sum -- "${archives[0]}") && [[ "${digest%% *}" == "$sha" ]] &&
        fields=$(dpkg-deb -f "${archives[0]}" Package Version Architecture | sort) &&
        [[ "$fields" == "Architecture: $arch"$'\n'"Package: $package"$'\n'"Version: $version" ]] || return 1
    printf '%s\n' "$directory/${archives[0]#./}"
)

function lemper_apt_component_apply() (
    local action="$1" plan="$2" scratch="$3" package="$4" plan_component="$5" probe="$6"
    local version arch sha archive directory current observed tool
    shift 6
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 1
    lemper_component_driver package "$package" >/dev/null || return 1
    [[ "$action" =~ ^(install|update|remove)$ ]] && jq -e '.reason == "ready"' <<< "$plan" >/dev/null || return 1
    if [[ "$action" != remove ]]; then
        version=$(jq -er .candidate <<< "$plan") && lemper_apt_component_version "$version" &&
            arch=$(jq -er '.arch | select(. == "amd64" or . == "arm64")' <<< "$plan") &&
            sha=$(jq -er '.sha | select(test("^[a-f0-9]{64}$"))' <<< "$plan") &&
            directory=$(lemper_exec mktemp -d -- "$scratch/$package.XXXXXXXX") &&
            archive=$(lemper_apt_component_download "$package" "$version" "$sha" "$arch" "$directory") || return 1
    fi
    current=$("$plan_component" '' "$action") && [[ "$current" == "$plan" ]] || return 1
    if declare -F lemper_package_phase >/dev/null; then lemper_package_phase applying; fi
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$action" == remove ]]; then
        lemper_exec dpkg --remove "$package" && observed=$(lemper_apt_component_installed "$package") && [[ -z "$observed" ]] || return 1
        for tool; do [[ ! -e "$tool" && ! -L "$tool" ]] || return 1; done
        lemper_exec rm -- "/etc/lemper/optional/$package" "/etc/lemper/installed/$package" &&
            lemper_exec sync -- /etc/lemper/optional /etc/lemper/installed
        return
    fi
    lemper_exec dpkg --force-confold --install "$archive" &&
        [[ "$(lemper_apt_component_installed "$package")" == "$version" ]] || return 1
    if declare -F lemper_package_phase >/dev/null; then lemper_package_phase verifying; fi
    for tool; do [[ -x "$tool" && ! -L "$tool" ]] || return 1; done
    "$probe" || return 1
    if [[ "$action" == install ]]; then
        for directory in /etc/lemper/{optional,installed}; do
            if [[ ! -d "$directory" ]]; then lemper_exec install -d -m 0700 -- "$directory" || return 1; fi
            if [[ ! -e "$directory/$package" ]]; then
                (umask 077; lemper_exec touch -- "$directory/$package") || return 1
            fi
            lemper_exec sync -- "$directory/$package" "$directory" || return 1
        done
    fi
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Restic Package Lifecycle                                |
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

function lemper_restic_package_version() {
    [[ "$1" =~ ^[0-9][A-Za-z0-9.+:~_-]{0,95}$ ]]
}

function lemper_restic_package_platform() {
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
function lemper_restic_package_installed() {
    local row status version
    # shellcheck disable=SC2016 # dpkg-query expands the format.
    row=$(timeout -k 1s 4s dpkg-query -W -f='${Status}\t${Version}\n' restic 2>/dev/null) || {
        [[ $? == 1 && -z "$row" ]] && return 0
        return 1
    }
    IFS=$'\t' read -r status version <<< "$row"
    case "$status" in
        'install ok installed') lemper_restic_package_version "$version" && printf '%s\n' "$version" ;;
        'deinstall ok config-files'|'unknown ok not-installed'|'purge ok not-installed') return 0 ;;
        *) return 1 ;;
    esac
}

function lemper_restic_package_ownership() {
    local root="$1/etc/lemper" marker mode marker_stat result='' found=0
    for marker in "$root/optional/restic" "$root/installed/restic"; do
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
    case "$found" in
        0) printf 'unmarked\n' ;;
        2) printf 'managed %s\n' "$result" ;;
        *) return 1 ;;
    esac
}

function lemper_restic_package_idle() {
    local rc=0
    timeout -k 1s 3s pgrep -x restic >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

function lemper_restic_package_unscheduled() {
    local tree="$1" unit load
    lemper_directory_trusted "$tree/etc/lemper/data-backup" &&
        [[ ! -e "$tree/etc/lemper/data-backup/managed" && ! -L "$tree/etc/lemper/data-backup/managed" &&
        ! -e "$tree/etc/lemper/data-backup/paths" && ! -L "$tree/etc/lemper/data-backup/paths" ]] || return 1
    for unit in lemper-data-backup.timer lemper-data-backup.service; do
        load=$(timeout -k 1s 3s systemctl show --value -p LoadState "$unit" 2>/dev/null) &&
            [[ "$load" == not-found ]] || return 1
    done
}

function lemper_restic_apt_candidate() (
    set -o pipefail
    local arch="$1" candidate checksums
    candidate=$(timeout -k 1s 6s apt-cache policy restic | awk '$1 == "Candidate:" && NF == 2 {print $2}') &&
        lemper_restic_package_version "$candidate" || return 1
    checksums=$(timeout -k 1s 6s apt-cache show "restic=$candidate" | awk -v version="$candidate" -v arch="$arch" '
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
            if (p == "restic" && v == version && a == arch && filename != "" && sha ~ /^[a-f0-9]+$/ && length(sha)==64) print sha
        }
    ' | sort -u) && [[ "$checksums" =~ ^[a-f0-9]{64}$ ]] || return 1
    printf '%s %s\n' "$candidate" "$checksums"
)

function lemper_restic_package_simulate() (
    set -o pipefail
    local action="$1" version="$2" arch="$3"
    local -a arguments=(--simulate --no-install-recommends -o APT::Get::AutomaticRemove=false)
    case "$action" in
        install|update) arguments+=(--no-remove install "restic=$version") ;;
        remove) arguments+=(remove restic) ;;
        *) return 1 ;;
    esac
    timeout -k 1s 8s apt-get "${arguments[@]}" | awk -v action="$action" -v arch="$arch" '
        /^(Inst|Conf|Remv|Purg) / {
            if ($2 != "restic" && $2 != "restic:" arch) {bad=1; next}
            if (action == "remove") {if ($1 == "Remv") remove++; else bad=1}
            else if ($1 == "Inst") install++
            else if ($1 == "Conf") config++
            else bad=1
        }
        END {exit (bad || (action == "remove" ? remove != 1 : (install != 1 || config != 1)))}
    '
)

function lemper_restic_package_availability() {
    local tree="$1" action="$2" installed="$3" owner="$4" candidate="$5" arch="$6"
    if [[ -e "$tree/usr/local/bin/restic" || -L "$tree/usr/local/bin/restic" ||
          ( -z "$installed" && ( -e "$tree/usr/bin/restic" || -L "$tree/usr/bin/restic" ) ) ]]; then
        printf 'unmanaged\n'
    elif [[ "$action" == install && -n "$installed" ]]; then
        printf 'installed\n'
    elif [[ "$action" != install && -z "$installed" ]]; then
        printf 'absent\n'
    elif [[ "$action" != install && "$owner" != managed* ]]; then
        printf 'unmanaged\n'
    elif [[ "$action" == remove ]] && ! lemper_restic_package_unscheduled "$tree"; then
        printf 'in-use\n'
    elif [[ "$action" != install ]] && ! lemper_restic_package_idle; then
        printf 'in-use\n'
    elif [[ "$action" != remove && -z "$candidate" ]]; then
        printf 'no-candidate\n'
    elif [[ "$action" == update ]] && ! dpkg --compare-versions "$candidate" gt "$installed"; then
        if [[ "$candidate" == "$installed" ]]; then printf 'current\n'; else printf 'blocked\n'; fi
    elif lemper_restic_package_simulate "$action" "$candidate" "$arch" >/dev/null 2>&1; then
        printf 'ready\n'
    else
        printf 'blocked\n'
    fi
}

function lemper_restic_package_plan() {
    local tree="$1" action="$2" data distro='' release='' arch='' installed='' owner='' candidate='' sha='' reason=unsupported
    if data=$(lemper_restic_package_platform "$tree"); then
        read -r distro release arch <<< "$data"
        reason=blocked
        if installed=$(lemper_restic_package_installed) && owner=$(lemper_restic_package_ownership "$tree"); then
            if [[ "$action" != remove ]] && data=$(lemper_restic_apt_candidate "$arch"); then
                read -r candidate sha <<< "$data"
            fi
            reason=$(lemper_restic_package_availability "$tree" "$action" "$installed" "$owner" "$candidate" "$arch") || return 1
        fi
    fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg reason "$reason" --arg owner "$owner" --arg sha "$sha" \
        '{$distro,$release,$arch,$installed,$candidate,$reason,$owner,$sha}'
}

function lemper_restic_package_download() (
    set -o pipefail
    shopt -s nullglob
    local version="$1" sha="$2" arch="$3" directory="$4" digest fields
    cd "$directory" || return 1
    # APT applies the host's configured archive signature policy. The staged
    # archive must also match the exact digest and fields shown in the review.
    lemper_exec timeout -k 5s 5m apt-get -q -o APT::Get::AllowUnauthenticated=false \
        -o Acquire::AllowInsecureRepositories=false download "restic=$version" >&2 || return 1
    local -a archives=(./*.deb)
    [[ "${#archives[@]}" == 1 ]] && digest=$(sha256sum -- "${archives[0]}") && [[ "${digest%% *}" == "$sha" ]] &&
        fields=$(dpkg-deb -f "${archives[0]}" Package Version Architecture | sort) &&
        [[ "$fields" == "Architecture: $arch"$'\n'"Package: restic"$'\n'"Version: $version" ]] || return 1
    printf '%s\n' "$directory/${archives[0]#./}"
)

function lemper_restic_package_apply() (
    local action="$1" plan="$2" scratch="$3" version arch sha archive directory current observed
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] || return 1
    [[ "$action" =~ ^(install|update|remove)$ ]] && jq -e '.reason == "ready"' <<< "$plan" >/dev/null || return 1
    if [[ "$action" != remove ]]; then
        version=$(jq -er .candidate <<< "$plan") && lemper_restic_package_version "$version" &&
            arch=$(jq -er '.arch | select(. == "amd64" or . == "arm64")' <<< "$plan") &&
            sha=$(jq -er '.sha | select(test("^[a-f0-9]{64}$"))' <<< "$plan") &&
            directory=$(lemper_exec mktemp -d -- "$scratch/restic.XXXXXXXX") &&
            archive=$(lemper_restic_package_download "$version" "$sha" "$arch" "$directory") || return 1
    fi
    current=$(lemper_restic_package_plan '' "$action") && [[ "$current" == "$plan" ]] || return 1
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$action" == remove ]]; then
        lemper_exec dpkg --remove restic && observed=$(lemper_restic_package_installed) && [[ -z "$observed" ]] &&
            [[ ! -e /usr/bin/restic && ! -L /usr/bin/restic ]] &&
            lemper_exec rm -- /etc/lemper/{optional,installed}/restic &&
            lemper_exec sync -- /etc/lemper/optional /etc/lemper/installed
        return
    fi
    lemper_exec dpkg --install "$archive" && [[ "$(lemper_restic_package_installed)" == "$version" ]] &&
        [[ -x /usr/bin/restic && ! -L /usr/bin/restic ]] &&
        timeout -k 1s 5s /usr/bin/env -i /usr/bin/restic version >/dev/null || return 1
    if [[ "$action" == install ]]; then
        for directory in /etc/lemper/{optional,installed}; do
            if [[ ! -d "$directory" ]]; then lemper_exec install -d -m 0700 -- "$directory" || return 1; fi
            if [[ ! -e "$directory/restic" ]]; then
                (umask 077; lemper_exec touch -- "$directory/restic") || return 1
            fi
            lemper_exec sync -- "$directory/restic" "$directory" || return 1
        done
    fi
)

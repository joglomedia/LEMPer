#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed Bun Release Lifecycle                                  |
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

function lemper_bun_package_fingerprint() {
    local file="$1" stamp size digest
    [[ -f "$file" && ! -L "$file" && -x "$file" ]] &&
        stamp=$(stat -c '%u:%g:%h:%a:%s %d:%i:%y:%z' -- "$file") &&
        [[ "$stamp" =~ ^0:0:1:755:([1-9][0-9]{0,8})[[:space:]] ]] || return 1
    size="${BASH_REMATCH[1]}"
    ((size <= 268435456)) && digest=$(timeout -k 1s 4s sha256sum -- "$file") &&
        [[ "${digest%% *}" =~ ^[a-f0-9]{64}$ && "$(stat -c '%u:%g:%h:%a:%s %d:%i:%y:%z' -- "$file")" == "$stamp" ]] || return 1
    printf '%s %s\n' "$stamp" "${digest%% *}"
}

# Observe only the fixed system installation. User runtimes and legacy APT
# installs are outside the ownership of this driver.
function lemper_bun_package_state() {
    local tree="$1" destination="$1/opt/bun" selector="$1/usr/local/bin/bun" owner package binary previous='' version link path stamp
    lemper_directory_trusted "$destination" && lemper_directory_trusted "${selector%/*}" &&
        owner=$(lemper_apt_component_ownership "$tree" bun installed) &&
        package=$(lemper_apt_component_installed bun) || return 1
    for path in "$tree"/{usr/bin,usr/sbin,usr/local/sbin}/bun; do
        if [[ -e "$path" || -L "$path" ]]; then printf 'unmanaged||\n'; return; fi
    done
    if [[ -n "$package" ]]; then printf 'unmanaged||\n'; return; fi
    if [[ "$owner" == unmarked ]]; then
        if [[ ! -e "$selector" && ! -L "$selector" ]] && lemper_bun_directory_empty "$destination"; then
            printf 'absent||\n'
        else
            printf 'unmanaged||\n'
        fi
        return
    fi
    [[ -L "$selector" && "$(readlink -- "$selector")" == "$destination/bun" ]] &&
        link=$(stat -c '%u:%g:%h %d:%i:%y:%z' -- "$selector") && [[ "$link" == '0:0:1 '* ]] &&
        binary=$(lemper_bun_package_fingerprint "$destination/bun") &&
        version=$(lemper_bun_binary_version "$destination/bun") || return 1
    path="$destination/bun.previous"
    if [[ -e "$path" || -L "$path" ]]; then previous=$(lemper_bun_package_fingerprint "$path") || return 1; fi
    stamp=$(printf '%s\0' "$owner" "$link" "$binary" "$previous" | sha256sum) &&
        printf 'managed|%s|%s\n' "$version" "${stamp%% *}"
}

function lemper_bun_package_idle() {
    local rc=0
    timeout -k 1s 3s pgrep -x 'bun|bun[.]previous' >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]]
}

# Workers may pass the already verified archive after download. This second
# check pins the installed files and profile without resolving "latest" again.
function lemper_bun_package_plan() {
    local tree="$1" action="$2" approved_version="${3:-}" approved_checksum="${4:-}"
    local distro='' release='' arch='' installed='' candidate='' archive='' checksum='' owner='' selection=''
    local platform state reason=unsupported asset raw version digest
    [[ "$action" =~ ^(install|update|remove)$ ]] &&
        lemper_load_module services/bun/binary && lemper_load_module services/apt/component-package || return 1
    if platform=$(lemper_apt_component_platform "$tree"); then
        read -r distro release arch <<< "$platform"
        reason=blocked
        if raw=$(lemper_bun_package_state "$tree"); then
            IFS='|' read -r state installed owner <<< "$raw"
            case "$state:$action" in
                unmanaged:*) reason=unmanaged ;;
                absent:update|absent:remove) reason=absent ;;
                managed:install) reason=installed ;;
                managed:remove)
                    if lemper_bun_package_idle; then reason=ready; else reason=in-use; fi ;;
                absent:install|managed:update)
                    if raw=$(core_installed_profile_value "$tree" BUNJS_VERSION latest) &&
                        selection=$(lemper_bun_release_selection "$raw") && asset=$(lemper_bun_release_archive "$arch"); then
                        reason=no-candidate
                        if [[ -n "$approved_version" ]]; then
                            [[ "$selection" == latest || "$selection" == "$approved_version" ]] || return 1
                            version="$approved_version" digest="$approved_checksum"
                        else
                            version=$(lemper_bun_release_version "$selection") &&
                                digest=$(lemper_bun_release_checksum "$version" "$asset") || digest=''
                        fi
                        if lemper_bun_version "$version" && [[ "$digest" =~ ^[a-f0-9]{64}$ ]]; then
                            candidate="$version" checksum="$digest" archive="$asset"
                            if [[ "$action" == install ]] || dpkg --compare-versions "$candidate" gt "$installed"; then
                                reason=ready
                            elif [[ "$candidate" == "$installed" ]]; then reason=current
                            else reason=blocked
                            fi
                        fi
                    fi ;;
            esac
        fi
    fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg archive "$archive" --arg checksum "$checksum" --arg owner "$owner" \
        --arg selection "$selection" --arg reason "$reason" \
        '{$distro,$release,$arch,$installed,$candidate,$archive,$checksum,$owner,$selection,$reason}'
}

function lemper_bun_package_apply() (
    local action="$1" plan="$2" scratch="$3" version asset checksum current
    local destination=/opt/bun selector=/usr/local/bin/bun marker=/etc/lemper/installed/bun path
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true && "$action" =~ ^(install|update|remove)$ ]] &&
        jq -e '.reason == "ready"' <<< "$plan" >/dev/null && lemper_load_module services/bun/binary || return 1
    if [[ "$action" == remove ]]; then
        current=$(lemper_bun_package_plan '' remove) && [[ "$current" == "$plan" ]] || return 1
        if declare -F lemper_package_phase >/dev/null; then lemper_package_phase applying; fi
        lemper_exec rm -f -- "$selector" "$destination/bun" "$destination/bun.previous" &&
            lemper_exec rm -- "$marker" &&
            lemper_exec sync -- "${selector%/*}" "$destination" "${marker%/*}" || return 1
        for path in "$selector" "$destination/bun" "$destination/bun.previous" "$marker"; do
            [[ ! -e "$path" && ! -L "$path" ]] || return 1
        done
    else
        version=$(jq -er .candidate <<< "$plan") && asset=$(jq -er .archive <<< "$plan") && checksum=$(jq -er .checksum <<< "$plan") &&
            lemper_bun_prepare_binary "$version" "$asset" "$checksum" "$scratch" &&
            current=$(lemper_bun_package_plan '' "$action" "$version" "$checksum") && [[ "$current" == "$plan" ]] || return 1
        if declare -F lemper_package_phase >/dev/null; then lemper_package_phase applying; fi
        lemper_bun_activate_binary '' "$scratch/bun" &&
            [[ "$(lemper_bun_binary_version "$selector")" == "$version" ]]
    fi
)

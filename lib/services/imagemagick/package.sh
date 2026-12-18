#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed ImageMagick Package Lifecycle                           |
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

function lemper_imagemagick_package_binary() {
    case "$1" in
        imagemagick-6.q16) printf '/usr/bin/convert-im6.q16\n' ;;
        imagemagick-7.q16) printf '/usr/bin/magick-im7.q16\n' ;;
        *) return 1 ;;
    esac
}

function lemper_imagemagick_package_native() {
    local tree="$1" package="$2" arch="$3" binary owner metadata
    binary=$(lemper_imagemagick_package_binary "$package") &&
        lemper_directory_trusted "$tree/usr/bin" &&
        [[ -f "$tree$binary" && -x "$tree$binary" && ! -L "$tree$binary" ]] &&
        metadata=$(stat -c '%u:%g:%h:%a' -- "$tree$binary") && [[ "$metadata" == 0:0:1:755 ]] &&
        owner=$(timeout -k 1s 4s dpkg-query -S -- "$binary") &&
        [[ "$owner" == "$package: $binary" || "$owner" == "$package:$arch: $binary" ]]
}

function lemper_imagemagick_package_php() {
    local tree="$1" packages="$2" extension
    if jq -e 'any(.[]; (.name | test("^php([0-9]+[.][0-9]+)?-imagick$")) and
        (.status | endswith(" ok installed")))' <<< "$packages" >/dev/null; then
        printf 'present\n'
        return
    fi
    for extension in "$tree/usr/lib/php"/*/imagick.so; do
        if [[ -e "$extension" || -L "$extension" ]]; then printf 'present\n'; return; fi
    done
    printf 'absent\n'
}

function lemper_imagemagick_package_allowed() {
    local action="$1" changes="$2" cli="$3" candidate="$4" family="$5" old next
    jq -e --arg action "$action" --arg cli "$cli" --arg candidate "$candidate" --arg family "$family" '
        if $action == "remove" then
            length == 2 and (map(.name) | sort) == (["imagemagick",$cli] | sort) and all(.[]; .action == "remove")
        else
            all(.[]; .action == "install" or (.action == "update" and (.name | test($family)))) and
            all(.[] | select(.name == "imagemagick"); .candidate == $candidate) and
            (if $action == "install" then
                (any(.[]; .name == "imagemagick" and .action == "install")) and
                ([.[] | select(.name | test("^imagemagick-[67][.]q16(hdri)?$"))] |
                    length == 1 and .[0].name == $cli and .[0].action == "install")
            else
                length > 0 and
                all(.[] | select(.name | test("^imagemagick-[67][.]q16(hdri)?$")); .name == $cli and .action == "update")
            end)
        end
    ' <<< "$changes" >/dev/null || return 1
    while IFS='|' read -r old next; do
        dpkg --compare-versions "$next" gt "$old" || return 1
    done < <(jq -r '.[] | select(.action == "update") | "\(.installed)|\(.candidate)"' <<< "$changes")
}

function lemper_imagemagick_package_plan() {
    local tree="$1" action="$2" distro='' release='' arch='' installed='' candidate='' owner='' reason=unsupported
    local platform packages changes='[]' observed sha='{}' php='' cli='' result
    local family='^(imagemagick(-[67]([.]q16|-(common|doc)))?|libmagick(core|wand)-[67][.]q16-[0-9]+(t64)?(-extra)?)$'
    local -a targets=()
    [[ "$action" =~ ^(install|update|remove)$ ]] &&
        lemper_load_module services/apt/component-package && lemper_load_module services/apt/component-transaction || return 1
    if platform=$(lemper_apt_component_platform "$tree"); then
        read -r distro release arch <<< "$platform"
        reason=blocked php=unknown
        if installed=$(lemper_apt_component_installed imagemagick) &&
            owner=$(lemper_apt_component_ownership "$tree" imagemagick installed) &&
            packages=$(lemper_apt_transaction_packages 'imagemagick*' 'libmagickcore*' 'libmagickwand*' 'php*-imagick'); then
            php=$(lemper_imagemagick_package_php "$tree" "$packages") || return 1
            cli=$(jq -r '
                [.[] | select((.name | test("^imagemagick-[67][.]q16(hdri)?$")) and
                    (.status | endswith(" ok installed")))]
                | if length == 1 and .[0].status == "install ok installed" then .[0].name else "" end
            ' <<< "$packages") || return 1
            if [[ "$action" != remove ]]; then candidate=$(lemper_apt_component_candidate_version imagemagick) || candidate=''; fi
            if lemper_apt_component_unmanaged_binaries "$tree" "$installed" \
                /usr/bin/magick /usr/bin/convert /usr/bin/identify /usr/bin/convert-im6.q16 /usr/bin/magick-im7.q16 ||
                [[ -z "$installed" && ( "$owner" != unmarked || -n "$cli" ) ]]; then
                reason=unmanaged
            elif [[ "$action" == install && -n "$installed" ]]; then
                reason=installed
            elif [[ "$action" != install && -z "$installed" ]]; then
                reason=absent
            elif [[ "$action" != install ]] && { [[ "$owner" != managed* ]] ||
                ! lemper_imagemagick_package_native "$tree" "$cli" "$arch"; }; then
                reason=unmanaged
            elif [[ "$action" != remove && -z "$candidate" ]]; then
                reason=no-candidate
            else
                case "$action" in
                    install) targets=(install "imagemagick=$candidate") ;;
                    update)
                        mapfile -t targets < <(jq -r --arg family "$family" '
                            .[] | select(.status == "install ok installed" and .name != "imagemagick" and
                                (.name | test($family))) | .name
                        ' <<< "$packages" | sort -u)
                        targets=(install --only-upgrade "imagemagick=$candidate" "${targets[@]}") ;;
                    remove) targets=(remove imagemagick "$cli") ;;
                esac
                if result=$(lemper_apt_transaction_simulate "$arch" "${targets[@]}"); then
                    changes="$result"
                    if [[ "$action:$changes" == 'update:[]' && "$installed" == "$candidate" ]]; then
                        reason=current
                    else
                        if [[ "$action" == install ]]; then
                            cli=$(jq -r '[.[] | select(.name | test("^imagemagick-[67][.]q16$"))] |
                                if length == 1 then .[0].name else "" end' <<< "$changes") || return 1
                        fi
                        if observed=$(lemper_apt_transaction_state "$changes" before "$arch"); then
                            changes="$observed"
                            if [[ -n "$cli" ]] && lemper_imagemagick_package_allowed "$action" "$changes" "$cli" "$candidate" "$family" &&
                                result=$(lemper_apt_transaction_digests "$changes"); then
                                sha="$result" reason=ready
                            fi
                        fi
                    fi
                fi
            fi
        fi
    fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg owner "$owner" --arg reason "$reason" --arg cli "$cli" \
        --arg php_imagick "$php" --argjson changes "$changes" --argjson sha "$sha" \
        '{$distro,$release,$arch,$installed,$candidate,$owner,$reason,$cli,$php_imagick,$changes,$sha}'
}

function lemper_imagemagick_package_apply() (
    local action="$1" plan="$2" scratch="$3" changes arch cli binary current digests files
    local marker=/etc/lemper/installed/imagemagick
    local -a transaction=() automatic=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true && "$action" =~ ^(install|update|remove)$ ]] &&
        jq -e '.reason == "ready"' <<< "$plan" >/dev/null || return 1
    lemper_load_module services/apt/component-transaction &&
        changes=$(jq -ce '.changes | select(type == "array" and length > 0 and length <= 64)' <<< "$plan") &&
        arch=$(jq -er '.arch | select(IN("amd64","arm64"))' <<< "$plan") &&
        cli=$(jq -er .cli <<< "$plan") && binary=$(lemper_imagemagick_package_binary "$cli") || return 1
    if [[ "$action" == remove ]]; then
        mapfile -t transaction < <(jq -r '.[].name' <<< "$changes")
    else
        digests=$(jq -ce '.sha | select(type == "object")' <<< "$plan") &&
            files=$(lemper_apt_transaction_download "$scratch" "$changes" "$digests") || return 1
        mapfile -t transaction <<< "$files"
        mapfile -t automatic < <(jq -r '.[] | select(.action == "install" and .name != "imagemagick") | .name' <<< "$changes")
    fi
    current=$(lemper_imagemagick_package_plan '' "$action") && [[ "$current" == "$plan" ]] || return 1
    if declare -F lemper_package_phase >/dev/null; then lemper_package_phase applying; fi
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$action" == remove ]]; then
        lemper_exec dpkg --remove "${transaction[@]}" &&
            lemper_apt_transaction_state "$changes" after "$arch" >/dev/null &&
            [[ ! -e "$binary" && ! -L "$binary" ]] &&
            lemper_exec rm -- "$marker" && lemper_exec sync -- "${marker%/*}"
        return
    fi
    lemper_exec dpkg --force-confold --install "${transaction[@]}" &&
        lemper_apt_transaction_state "$changes" after "$arch" >/dev/null || return 1
    if declare -F lemper_package_phase >/dev/null; then lemper_package_phase verifying; fi
    lemper_imagemagick_package_native '' "$cli" "$arch" &&
        timeout -k 1s 5s /usr/bin/env -i "$binary" -version >/dev/null || return 1
    if (( ${#automatic[@]} )); then lemper_exec apt-mark auto "${automatic[@]}" || return 1; fi
    if [[ "$action" == install ]]; then
        if [[ ! -d "${marker%/*}" ]]; then lemper_exec install -d -m 0700 -- "${marker%/*}" || return 1; fi
        (umask 077; lemper_exec touch -- "$marker") && lemper_exec sync -- "$marker" "${marker%/*}"
    fi
)

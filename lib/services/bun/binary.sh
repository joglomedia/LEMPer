#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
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

# Official release binaries replace the unavailable historical APT endpoint.
function lemper_bun_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})$ ]]
}

function lemper_bun_release_archive() {
    case "$1" in
        aarch64 | arm64) printf 'bun-linux-aarch64.zip\n' ;;
        x86_64 | amd64) printf 'bun-linux-x64.zip\n' ;;
        *) return 1 ;;
    esac
}

function lemper_bun_release_fetch() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 4 --max-redirs 5 "$@"
}

function lemper_bun_release_selection() {
    local version="$1"
    if [[ "$version" != latest ]]; then
        case "$version" in bun-v*) version="${version#bun-v}" ;; v*) version="${version#v}" ;; esac
        lemper_bun_version "$version" || return 1
    fi
    printf '%s\n' "$version"
}

function lemper_bun_release_version() (
    set -o pipefail
    local version="$1" tag
    if [[ "$version" == latest ]]; then
        tag=$(lemper_bun_release_fetch --max-time 6 --retry 1 --retry-max-time 7 --max-filesize 2097152 \
            https://api.github.com/repos/oven-sh/bun/releases/latest \
            | jq -er 'select(.draft == false and .prerelease == false) | .tag_name | strings') \
            && [[ "$tag" == bun-v* ]] || return 1
        version="${tag#bun-v}"
    fi
    lemper_bun_version "$version" && printf '%s\n' "$version"
)

function lemper_bun_release_checksum() (
    set -o pipefail
    local version="$1" asset="$2" checksum
    lemper_bun_version "$version" && [[ "$asset" =~ ^bun-linux-(aarch64|x64)[.]zip$ ]] || return 1
    checksum=$(lemper_bun_release_fetch --max-time 6 --retry 1 --retry-max-time 7 --max-filesize 131072 \
        "https://github.com/oven-sh/bun/releases/download/bun-v$version/SHASUMS256.txt" \
        | awk -v asset="$asset" '$2 == asset || $2 == "*" asset {print tolower($1)}') \
        && [[ "$checksum" =~ ^[a-f0-9]{64}$ ]] && printf '%s\n' "$checksum"
)

function lemper_bun_binary_version() (
    cd / || return 1
    local version
    version=$(timeout -k 1s 5s /usr/bin/env -i LC_ALL=C "$1" --version) \
        && lemper_bun_version "$version" && printf '%s\n' "$version"
)

function lemper_bun_prepare_binary() (
    set -o pipefail
    local version="$1" asset="$2" checksum="$3" work="$4" digest member
    lemper_bun_version "$version" && [[ "$asset" =~ ^bun-linux-(aarch64|x64)[.]zip$ && "$checksum" =~ ^[a-f0-9]{64}$ ]] || return 1
    lemper_bun_release_fetch --max-time 180 --retry 2 --retry-max-time 200 --max-filesize 268435456 \
        -o "$work/$asset" "https://github.com/oven-sh/bun/releases/download/bun-v$version/$asset" || return 1
    digest=$(sha256sum -- "$work/$asset") && [[ "${digest%% *}" == "$checksum" ]] || {
        error "Bun release checksum mismatch."
        return 1
    }
    # Extract only the expected payload as bytes into the private staging directory.
    member="${asset%.zip}/bun"
    zipinfo -1 "$work/$asset" | awk -v name="$member" '$0 == name {n++} END {exit n != 1}' || return 1
    unzip -p "$work/$asset" "$member" | head -c 268435457 >"$work/bun" || return 1
    [[ -s "$work/bun" && "$(stat -c %s -- "$work/bun")" -le 268435456 ]] \
        && chmod 0700 -- "$work/bun" && [[ "$(lemper_bun_binary_version "$work/bun")" == "$version" ]]
)

function lemper_bun_activate_binary() (
    local binary="$2" destination="$1/opt/bun" selector="$1/usr/local/bin/bun"
    local marker="$1/etc/lemper/installed/bun" stage directory
    [[ "${DRYRUN:-false}" != true && -f "$binary" && ! -L "$binary" ]] || return 1
    for directory in "$destination" "${selector%/*}" "${marker%/*}"; do
        lemper_directory_trusted "$directory" || return 1
    done
    [[ ! -L "$marker" && (! -e "$marker" || -f "$marker") &&
        (! -d "$selector" || -L "$selector") && ! -d "$destination/bun.previous" ]] || return 1
    for directory in "$destination" "${selector%/*}"; do
        if [[ ! -d "$directory" ]]; then lemper_exec install -d -m 0755 -- "$directory" || return 1; fi
    done
    if [[ ! -d "${marker%/*}" ]]; then lemper_exec install -d -m 0700 -- "${marker%/*}" || return 1; fi
    stage=$(lemper_exec mktemp -d -- "$destination/.lemper-bun.XXXXXXXX") || return 1
    trap 'lemper_exec rm -rf -- "$stage"' EXIT
    lemper_exec install -m 0755 -- "$binary" "$stage/bun" && lemper_exec sync -- "$stage/bun" || return 1
    if [[ -e "$destination/bun" || -L "$destination/bun" ]]; then
        [[ -f "$destination/bun" && ! -L "$destination/bun" ]] \
            && lemper_exec cp -p -- "$destination/bun" "$stage/previous" \
            && lemper_exec sync -- "$stage/previous" \
            && lemper_exec mv -Tf -- "$stage/previous" "$destination/bun.previous" || return 1
    fi
    lemper_exec mv -Tf -- "$stage/bun" "$destination/bun" || return 1
    if [[ ! -L "$selector" || "$(readlink -- "$selector")" != "$destination/bun" ]]; then
        lemper_exec ln -sfnT -- "$destination/bun" "$selector" || return 1
    fi
    if [[ ! -e "$marker" ]]; then
        [[ ! -L "$marker" ]] && (
            umask 077
            lemper_exec touch -- "$marker"
        ) || return 1
    fi
    lemper_exec sync -- "$destination" "${selector%/*}" "$marker" "${marker%/*}"
)

function lemper_bun_directory_empty() {
    local contents
    if [[ ! -e "$1" && ! -L "$1" ]]; then return 0; fi
    contents=$(timeout -k 1s 3s find "$1" -mindepth 1 -maxdepth 1 -printf x -quit) && [[ -z "$contents" ]]
}

function lemper_bun_install_binary() (
    local selection="${BUNJS_VERSION:-latest}" prefix="${LEMPER_BUN_PREFIX:-}" asset work checksum version destination marker selector
    asset=$(lemper_bun_release_archive "$(uname -m)") || {
        error "Unsupported Bun binary architecture."
        return 1
    }
    selection=$(lemper_bun_release_selection "$selection") || {
        error "Invalid Bun release version."
        return 1
    }
    [[ -z "$prefix" || ("$prefix" == /* && "$prefix" != *..* && "$prefix" =~ ^/[A-Za-z0-9_/-]+$) ]] || return 1
    destination="$prefix/opt/bun" marker="$prefix/etc/lemper/installed/bun" selector="$prefix/usr/local/bin/bun"
    [[ ! -L "$marker" ]] && lemper_directory_trusted "$destination" \
        && lemper_directory_trusted "${selector%/*}" && lemper_directory_trusted "${marker%/*}" || return 1
    if [[ ! -f "$marker" ]] && { [[ -e "$selector" || -L "$selector" ]] || ! lemper_bun_directory_empty "$destination"; }; then
        error "Refusing to replace an unowned Bun installation."
        return 1
    fi
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would install a checksummed official Bun binary from $asset."
        return 0
    fi
    work=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work"' EXIT
    version=$(lemper_bun_release_version "$selection") && checksum=$(lemper_bun_release_checksum "$version" "$asset") \
        && lemper_bun_prepare_binary "$version" "$asset" "$checksum" "$work" \
        && lemper_bun_activate_binary "$prefix" "$work/bun" || return 1
    info "Installed official Bun bun-v$version from $asset."
)

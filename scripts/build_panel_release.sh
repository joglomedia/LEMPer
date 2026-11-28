#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Signed Panel Release Builder                                     |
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

set -euo pipefail
[[ $# == 2 ]] || { echo 'Usage: build_panel_release.sh OUTPUT_DIRECTORY PRIVATE_PEM_FILE' >&2; exit 1; }
output=$(realpath -m -- "$1")
key=$(realpath -e -- "$2")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../panel" && pwd -P)
version=$(<"$root/VERSION")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -f "$key" ]] || exit 1
openssl rsa -in "$key" -check -noout >/dev/null || { echo 'An RSA signing key is required.' >&2; exit 1; }
if [[ -e "$output" ]] && [[ ! -d "$output" || -n "$(ls -A -- "$output")" ]]; then
    echo 'Choose a new or empty output directory.' >&2
    exit 1
fi
mkdir -p -- "$(dirname -- "$output")"
stage=$(mktemp -d -- "$(dirname -- "$output")/.panel-build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
cd "$root"
export GOTOOLCHAIN=local GOWORK=off CGO_ENABLED=0
[[ "$(go env GOVERSION)" == "go$(awk '$1 == "go" { print $2 }' go.mod)" ]] || {
    echo 'Use the Go compiler declared in panel/go.mod.' >&2; exit 1
}
[[ "$(go run -mod=readonly ./cmd/lemper-panel version)" == "lemper-panel $version inventory-v1" ]] || {
    echo 'Panel binary and release versions disagree.' >&2; exit 1
}
for arch in amd64 arm64; do
    GOOS=linux GOARCH="$arch" go build -mod=readonly -trimpath -buildvcs=false \
        -o "$stage/lemper-panel-v$version-linux-$arch" ./cmd/lemper-panel
done
(
    cd "$stage"
    sha256sum "lemper-panel-v$version-linux-amd64" "lemper-panel-v$version-linux-arm64" > SHA256SUMS
    openssl dgst -sha256 -sign "$key" -out SHA256SUMS.sig SHA256SUMS
    sha256sum --check SHA256SUMS
)
mv -T -- "$stage" "$output"

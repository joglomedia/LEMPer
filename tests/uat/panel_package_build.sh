#!/usr/bin/env bash
# Build the public fixtures for panel package acceptance. Keep the signing key local.
set -euo pipefail

if [[ $# != 1 && ( $# != 2 || $2 != --working-tree ) ]]; then
    printf 'Usage: %s OUTPUT_DIRECTORY [--working-tree]\n' "$0" >&2
    exit 2
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
output=$(realpath -m -- "$1")
if [[ "$output/" == "$root/"* ]]; then
    printf 'Use an output directory outside the checkout.\n' >&2
    exit 2
fi
mkdir -p -- "$output"
if [[ -n $(find "$output" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    printf 'Use an empty output directory outside the checkout.\n' >&2
    exit 2
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
(umask 077; openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/signing.pem")
openssl pkey -in "$work/signing.pem" -pubout -out "$output/panel-release.pub"
bash "$root/scripts/build_panel_release.sh" "$output/panel-release" "$work/signing.pem"

(
    cd "$output/panel-release"
    for arch in amd64 arm64; do
        artifact="lemper-panel-v0.16.0-linux-$arch"
        test -s "$artifact"
        grep -Eq "^[[:xdigit:]]{64} [ *]$artifact$" SHA256SUMS
    done
    openssl dgst -sha256 -verify ../panel-release.pub -signature SHA256SUMS.sig SHA256SUMS
    sha256sum --strict --check SHA256SUMS
)

version=$(sed -n 's/.*PROG_VERSION="\([^"]*\)".*/\1/p' "$root/bin/lemper-cli.sh")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]]
printf '%s\n' "$version" >"$output/core-version"
if [[ ${2:-} == --working-tree ]]; then
    # Local acceptance may run before a commit. Package the same inputs used
    # by lemper_cli_snapshot and pass the archive through the real bootstrap.
    tree="$work/LEMPer-$version"
    mkdir "$tree"
    git -C "$root" -c safe.directory="$root" ls-files --cached --others --exclude-standard -z -- \
        bin lib scripts etc share sbin .env.dist install.sh remove.sh lemper.sh update.sh >"$work/members"
    tar -c -C "$root" --no-recursion --null -T "$work/members" | tar -x -C "$tree"
    tar -czf "$output/lemper-v$version.tar.gz" -C "$work" "LEMPer-$version"
    cp -- "$root/get-lemper" "$output/get-lemper"
    (cd "$output" && sha256sum "lemper-v$version.tar.gz" get-lemper >core.sha256)
else
    bash "$root/scripts/build_release.sh" "$version" "$output"
    cat "$output/lemper-v$version.tar.gz.sha256" "$output/get-lemper.sha256" >"$output/core.sha256"
fi

# Exercise the last compatible pilot using the same fixture signer as the candidate.
previous=7f6b07c9c7514fc2f98e22ead2c67c984418eded
previous_version=0.15.0
prior="$output/previous"
checkout="$work/prior"
mkdir -p -- "$checkout" "$prior"
git -C "$root" -c safe.directory="$root" archive --format=tar "$previous" | tar -x -C "$checkout"
[[ $(<"$checkout/panel/VERSION") == "$previous_version" ]]
bash "$checkout/scripts/build_panel_release.sh" "$prior/panel-release" "$work/signing.pem"
cp -- "$output/panel-release.pub" "$prior/"
cp -- "$checkout/get-lemper" "$prior/"
previous_core=$(sed -n 's/.*PROG_VERSION="\([^"]*\)".*/\1/p' "$checkout/bin/lemper-cli.sh")
[[ "$previous_core" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
printf '%s\n' "$previous_core" >"$prior/core-version"
git -C "$root" -c safe.directory="$root" archive --prefix="LEMPer-$previous_core/" "$previous" |
    gzip -n >"$prior/lemper-v$previous_core.tar.gz"
(cd "$prior" && sha256sum "lemper-v$previous_core.tar.gz" get-lemper >core.sha256)

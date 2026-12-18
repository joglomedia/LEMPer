#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    # shellcheck source=lib/core/security.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/security.sh"
    # shellcheck source=lib/core/config.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/config.sh"
    # shellcheck source=lib/core/execution.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/execution.sh"
    lemper_load_module services/bun/binary
    lemper_load_module services/bun/package
    tree="$BATS_TEST_TMPDIR/host"
    install -d -m 0700 "$tree/etc/lemper"
    printf 'ID=ubuntu\nVERSION_ID=24.04\n' > "$tree/etc/os-release"
    asset=$(lemper_bun_release_archive "$(uname -m)")
    digest=$(printf '%064d' 1)
    export DRYRUN=false
}

@test "Bun release review reads a protected version pin and rejects a changed pin after staging" {
    local profile="$tree/etc/lemper/lemper.conf" key="$tree/etc/lemper/.config_key"
    printf 'fixture-passphrase\n' > "$key"
    chmod 0600 "$key"
    (umask 077; openssl enc -aes-256-cbc -a -salt -md sha256 -pbkdf2 -pass "file:$key" \
        -out "$profile" <<< $'BUNJS_VERSION="bun-v1.4.5"\nREDIS_PASSWORD="fixture-retain-private"')
    local fixture_digest="$digest" fixture_asset="$asset"
    # shellcheck disable=SC2329 # The loaded release driver calls curl.
    curl() { [[ "${!#}" == */bun-v1.4.5/SHASUMS256.txt ]] && printf '%s  %s\n' "$fixture_digest" "$fixture_asset"; }
    run lemper_bun_package_plan "$tree" install
    [[ "$status" == 0 && "$output" != *fixture-retain-private* ]]
    jq -e --arg asset "$asset" '.reason == "ready" and .candidate == "1.4.5" and .archive == $asset' <<< "$output"

    printf 'BUNJS_VERSION="1.4.6"\n' > "$profile"
    run lemper_bun_package_plan "$tree" install 1.4.5 "$digest"
    [[ "$status" != 0 ]]
}

@test "Bun stages only the pinned official archive and checks the executable version" {
    local work="$BATS_TEST_TMPDIR/staged" archive="$BATS_TEST_TMPDIR/official.zip" output_path
    mkdir -p "$work" "$BATS_TEST_TMPDIR/${asset%.zip}"
    printf '#!/bin/sh\nprintf "1.4.5\\n"\n' > "$BATS_TEST_TMPDIR/${asset%.zip}/bun"
    (cd "$BATS_TEST_TMPDIR" && zip -q "$archive" "${asset%.zip}/bun")
    digest=$(sha256sum -- "$archive")
    digest="${digest%% *}"
    curl() {
        while [[ $# -gt 0 && "$1" != -o ]]; do shift; done
        output_path="$2"
        cp -- "$archive" "$output_path"
    }
    error() { printf '%s\n' "$*" >&2; }
    run lemper_bun_prepare_binary 1.4.5 "$asset" "$digest" "$work"
    [[ "$status" == 0 && "$("$work/bun" --version)" == 1.4.5 ]]
    run lemper_bun_prepare_binary 1.4.6 "$asset" "$digest" "$work"
    [[ "$status" != 0 ]]
    run lemper_bun_prepare_binary 1.4.5 "$asset" "$(printf '%064d' 2)" "$work"
    [[ "$status" != 0 ]]
}

@test "Bun update keeps the previous executable and leaves its system selector in place" {
    local candidate="$BATS_TEST_TMPDIR/bun" selector="$tree/usr/local/bin/bun" observation
    printf '#!/bin/sh\nprintf "1.4.4\\n"\n' > "$candidate"
    lemper_bun_activate_binary "$tree" "$candidate"
    observation=$(stat -c '%i' -- "$selector")
    printf '#!/bin/sh\nprintf "1.4.5\\n"\n' > "$candidate"
    lemper_bun_activate_binary "$tree" "$candidate"
    [[ "$("$selector" --version)" == 1.4.5 && "$("$tree/opt/bun/bun.previous" --version)" == 1.4.4 &&
       "$(stat -c '%i' -- "$selector")" == "$observation" ]]
    printf 'administrator configuration\n' > "$tree/opt/bun/keep"
    rm -- "$tree/etc/lemper/installed/bun"
    run lemper_bun_package_plan "$tree" update
    [[ "$status" == 0 ]]
    jq -e '.reason == "unmanaged"' <<< "$output"
}

#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    # shellcheck source=lib/core/execution.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/execution.sh"
    lemper_load_module services/apt/component-transaction
    lemper_load_module services/imagemagick/package
}

@test "APT preview retains unpack order and rejects a configure-only or changed architecture plan" {
    local output_file="$BATS_TEST_TMPDIR/apt-plan"
    timeout() { cat "$output_file"; }
    cat > "$output_file" <<'APT'
Reading package lists...
Inst libheif-plugin-aomdec (1.17.6-1 Ubuntu:24.04/noble [arm64]) []
Inst imagemagick-6-common [8:6.9.12-1] (8:6.9.12-2 Ubuntu:24.04/noble [all])
Conf imagemagick-6-common (8:6.9.12-2 Ubuntu:24.04/noble [all])
Conf libheif-plugin-aomdec (1.17.6-1 Ubuntu:24.04/noble [arm64])
APT
    run lemper_apt_transaction_simulate arm64 install imagemagick
    [[ "$status" == 0 ]]
    jq -e '.[0] == {"name":"libheif-plugin-aomdec","action":"install","installed":"","candidate":"1.17.6-1","arch":"arm64"}
        and .[1] == {"name":"imagemagick-6-common","action":"update","installed":"8:6.9.12-1","candidate":"8:6.9.12-2","arch":"all"}' <<< "$output"
    run lemper_apt_transaction_simulate amd64 install imagemagick
    [[ "$status" != 0 ]]
    printf 'Conf libssl3 (3.0.1-2 Ubuntu:24.04/noble [arm64])\n' >> "$output_file"
    run lemper_apt_transaction_simulate arm64 install imagemagick
    [[ "$status" != 0 ]]
}

@test "ImageMagick rejects downgrades, updates outside the package family and removal of PHP Imagick" {
    local family='^(imagemagick|imagemagick-6[.]q16|libmagickwand-6[.]q16-6)$' plan invalid
    plan='[{"name":"imagemagick","action":"update","installed":"1","candidate":"2"},{"name":"libcodec1","action":"install","installed":"","candidate":"1"}]'
    run lemper_imagemagick_package_allowed update "$plan" imagemagick-6.q16 2 "$family"
    [[ "$status" == 0 ]]
    invalid=$(jq -c '.[1] |= (.action="update" | .installed="0.9")' <<< "$plan")
    run lemper_imagemagick_package_allowed update "$invalid" imagemagick-6.q16 2 "$family"
    [[ "$status" != 0 ]]
    invalid=$(jq -c '.[0].installed = "3"' <<< "$plan")
    run lemper_imagemagick_package_allowed update "$invalid" imagemagick-6.q16 2 "$family"
    [[ "$status" != 0 ]]
    plan='[{"name":"imagemagick","action":"remove"},{"name":"imagemagick-6.q16","action":"remove"},{"name":"php8.3-imagick","action":"remove"}]'
    run lemper_imagemagick_package_allowed remove "$plan" imagemagick-6.q16 '' "$family"
    [[ "$status" != 0 ]]
}

@test "Staging checks every archive digest and returns files in the reviewed unpack order" {
    local source="$BATS_TEST_TMPDIR/source" destination="$BATS_TEST_TMPDIR/staged" package first second plan digests
    mkdir -p "$source/generate/DEBIAN" "$destination"
    for package in imagemagick imagemagick-6-common; do
        printf 'Package: %s\nVersion: 1.0\nArchitecture: all\nMaintainer: Fixture <fixture@example.test>\nDescription: synthetic fixture\n' \
            "$package" > "$source/generate/DEBIAN/control"
        dpkg-deb --build "$source/generate" "$source/$package.deb"
    done
    first=$(sha256sum "$source/imagemagick-6-common.deb")
    second=$(sha256sum "$source/imagemagick.deb")
    plan='[{"name":"imagemagick-6-common","candidate":"1.0","arch":"all"},{"name":"imagemagick","candidate":"1.0","arch":"all"}]'
    digests=$(jq -nc --arg first "${first%% *}" --arg second "${second%% *}" '{"imagemagick-6-common":$first,imagemagick:$second}')
    lemper_exec() { cp -- "$source/"*.deb .; }
    run lemper_apt_transaction_download "$destination" "$plan" "$digests"
    [[ "$status" == 0 && "$output" == "$destination/imagemagick-6-common.deb"$'\n'"$destination/imagemagick.deb" ]]
    printf 'modified bytes' >> "$source/imagemagick-6-common.deb"
    run lemper_apt_transaction_download "$destination" "$plan" "$digests"
    [[ "$status" != 0 ]]
}

@test "Retained ImageMagick policy packages do not show the CLI as installed" {
    # shellcheck source=lib/core/registry.sh
    . "$BATS_TEST_DIRNAME/../../lib/core/registry.sh"
    lemper_load_module services/inventory
    local packages="$BATS_TEST_TMPDIR/dpkg-query"
    command() {
        if [[ "$1" == -v && ( "$2" == magick || "$2" == convert ) ]]; then return 1; fi
        builtin command "$@"
    }
    dpkg-query() { cat "$packages"; }
    printf 'imagemagick-6-common\tinstall ok installed\nlibmagickwand-6.q16-6:arm64\tinstall ok installed\n' > "$packages"
    run lemper_component_present imagemagick
    [[ "$status" != 0 ]]
    printf 'imagemagick-6.q16:arm64\tinstall ok installed\n' >> "$packages"
    run lemper_component_present imagemagick
    [[ "$status" == 0 ]]
}

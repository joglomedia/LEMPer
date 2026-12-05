#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # Paths and package helpers belong to panel_package.sh.

panel_upgrade_stage() {
    local version source_tree
    read -r version </artifacts/core-version
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]]
    (cd /artifacts && sha256sum --strict --check core.sha256)
    cmp /artifacts/panel-release.pub "$pin"
    sha256sum "$binary" /etc/lemper/installed/panel /var/lib/lemper-panel-installation >"$work/prior.sha256"
    tar -xzf "/artifacts/lemper-v$version.tar.gz" -C "$work"
    source_tree="$work/LEMPer-$version"
    # Refresh the CLI as on an upgraded host, before updating the panel binary.
    (
        # shellcheck source=/dev/null
        . "$source_tree/lib/core/loader.sh"
        # shellcheck source=/dev/null
        . "$source_tree/lib/core/deployment.sh"
        lemper_cli_snapshot "$source_tree"
    )
    panel_version=0.16.0
    bundle=/artifacts/panel-release
    artifact="lemper-panel-v$panel_version-linux-$arch"
    install -m 0755 "$bundle/$artifact" "$cache/$artifact"
    install -m 0644 "$bundle/SHA256SUMS" "$bundle/SHA256SUMS.sig" "$cache/"
    site_survives
}

panel_upgrade_fail() {
    local duplicate=/etc/nginx/conf.d/uat-duplicate-panel.conf
    [[ ! -e "$duplicate" ]]
    # The conflict is discovered by nginx -T after the new files and receipt
    # have been installed. The running Nginx still has its valid configuration.
    cp -- /etc/nginx/conf.d/lemper-panel-tenant.conf "$duplicate"
    if install_panel >"$work/update-attempt" 2>&1; then return 1; fi
    rm -- "$duplicate"
    grep -Fq 'Nginx rejected the panel virtual hosts' "$work/update-attempt"
    sha256sum --strict --check "$work/prior.sha256"
    [[ $("$binary" version) == 'lemper-panel 0.15.0 inventory-v1' ]]
    wait_https "$tenant_host" /healthz '0:200'
    wait_https "$admin_host" /healthz '0:200'
    site_survives
}

#!/usr/bin/env bash
# Run panel package acceptance in a fresh Podman systemd container.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 || ( $1 != debian:12 && $1 != ubuntu:24.04 ) ]]; then
    printf 'Usage: %s {debian:12|ubuntu:24.04} ARTIFACT_DIRECTORY [FAILURE_LOG_DIRECTORY]\n' "$0" >&2
    exit 2
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
base="$1"
artifacts=$(cd "$2" && pwd -P)
cache_operator=${LEMPER_PANEL_UAT_CACHE_OPERATOR:-0}
[[ "$cache_operator" == 0 || "$cache_operator" == 1 ]] || exit 2
if [[ "$cache_operator" == 0 ]]; then test -s "$artifacts/core.sha256"; fi
test -s "$artifacts/panel-release/SHA256SUMS.sig"
image="lemper-panel-uat-${base/:/-}"
base_image="docker.io/library/$base"
platform="linux/$(podman info --format '{{.Host.Arch}}')"
selinux_enabled=$(podman info --format '{{.Host.Security.SELinuxEnabled}}')
# The disposable systemd fixture exercises nested mounts for the units'
# sandboxing directives. SYS_ADMIN alone leaves required mounts masked.
run_options=(--privileged)
if [[ "$cache_operator" == 1 ]]; then
    [[ ${LEMPER_PANEL_UAT_QUOTA:-0} == 0 && ${LEMPER_PANEL_UAT_ROLLBACK:-0} == 0 ]] || exit 2
    image+=":cache-operator"
    run_options+=(--network none)
fi
container='' quota_dir='' quota_device=''
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$container" ]]; then podman rm --force --time 10 "$container" >/dev/null || status=1; fi
    if [[ -n "$quota_device" ]]; then losetup --detach "$quota_device" || status=1; fi
    if [[ -n "$quota_dir" ]]; then rm -r -- "$quota_dir" || status=1; fi
    exit "$status"
}
trap 'cleanup' EXIT
if [[ ${LEMPER_PANEL_UAT_QUOTA:-0} == 1 ]]; then
    if [[ $(uname -s) != Linux || $EUID != 0 || $(findmnt -no FSTYPE --target /dev/shm) != tmpfs ]]; then
        printf 'The quota fixture requires rootful Podman on Linux with /dev/shm on tmpfs.\n' >&2
        exit 2
    fi
    quota_dir=$(mktemp -d /dev/shm/lemper-panel-quota.XXXXXXXX)
    truncate -s 128M "$quota_dir/ext4.img"
    quota_device=$(losetup --find --show --nooverlap "$quota_dir/ext4.img")
    [[ "$quota_device" =~ ^/dev/loop[0-9]+$ ]]
fi
# SELinux labeling on the disposable container blocks systemd from setting up
# the nested mounts required by the panel units' Protect* directives.
if [[ "$selinux_enabled" == true ]]; then
    run_options+=(--security-opt label=disable)
fi
pull=always
if [[ $(podman image inspect --format '{{.Os}}/{{.Architecture}}' "$base_image" 2>/dev/null) == "$platform" ]]; then
    pull=never
fi
podman build --platform "$platform" --pull="$pull" --layers --build-arg BASE_IMAGE="$base_image" \
    --build-arg INSTALL_CACHE_FIXTURE="$cache_operator" \
    -f "$root/tests/uat/Containerfile" -t "$image" "$root/tests/uat"
container=$(podman run -d "${run_options[@]}" --systemd=always --cgroupns=private \
    --cpus 2 --memory 2g --tmpfs /run --tmpfs /tmp \
    -v "$root:/source:ro" -v "$artifacts:/artifacts:ro" "$image")
ready=false
for ((attempt = 0; attempt < 30; attempt++)); do
    if podman exec "$container" systemctl show --property=Version --value >/dev/null 2>&1; then
        ready=true
        break
    fi
    [[ $(podman inspect --format '{{.State.Running}}' "$container") == true ]] || break
    sleep 1
done
if [[ "$ready" == false ]]; then
    printf 'The disposable panel systemd fixture did not start.\n' >&2
    podman logs "$container" >&2
    exit 1
fi
if [[ -n "$quota_device" ]]; then
    # Podman 4.9 in privileged mode exposes devices at their host paths.
    # Give the test's dedicated loop device a stable name inside this fixture.
    quota_numbers=$(stat -c '%t %T' -- "$quota_device")
    read -r quota_major quota_minor <<<"$quota_numbers"
    podman exec "$container" mknod -m 0600 /dev/lemper-panel-uat-quota b \
        "$((16#$quota_major))" "$((16#$quota_minor))"
fi
uat_args=(--disposable)
if [[ ${LEMPER_PANEL_UAT_ROLLBACK:-0} == 1 ]]; then uat_args+=(--rollback); fi
test_script=panel_package.sh
if [[ "$cache_operator" == 1 ]]; then test_script=nginx_cache_operator.sh; fi
if podman exec "$container" bash "/source/tests/uat/$test_script" "${uat_args[@]}"; then
    exit 0
fi
if [[ -n ${3:-} ]]; then
    mkdir -p -- "$3"
    if [[ "$cache_operator" == 0 ]]; then podman cp "$container:/var/log/lemper-panel-uat/." "$3/" || true; fi
    podman exec "$container" journalctl --no-pager -b -u 'lemper-panel@*' -u 'lemper-panel-worker@*' \
        -u 'lemper-panel-gateway.*' -u 'lemper-panel-tenant-tls.*' -u 'lemper-panel-accounts.*' -u 'lemper-panel-apps.*' \
        -u 'lemper-panel-mail.*' -u 'lemper-panel-dns.*' -u 'lemper-panel-dns-edit.*' \
        -u 'lemper-panel-services.*' -u 'lemper-panel-reconcile.*' -u 'lemper-cache-operator@*' >"$3/panel-journal.log" || true
fi
exit 1

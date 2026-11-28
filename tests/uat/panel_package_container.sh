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
test -s "$artifacts/core.sha256"
test -s "$artifacts/panel-release/SHA256SUMS.sig"
image="lemper-panel-uat-${base/:/-}"
base_image="docker.io/library/$base"
platform="linux/$(podman info --format '{{.Host.Arch}}')"
selinux_enabled=$(podman info --format '{{.Host.Security.SELinuxEnabled}}')
run_options=(--cap-add SYS_ADMIN)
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
    -f "$root/tests/uat/Containerfile" -t "$image" "$root/tests/uat"
container=$(podman run -d "${run_options[@]}" --systemd=always --cgroupns=private \
    --cpus 2 --memory 2g --tmpfs /run --tmpfs /tmp \
    -v "$root:/source:ro" -v "$artifacts:/artifacts:ro" "$image")
trap 'podman rm --force --time 10 "$container" >/dev/null' EXIT
if podman exec "$container" bash /source/tests/uat/panel_package.sh --disposable; then
    exit 0
fi
if [[ -n ${3:-} ]]; then
    mkdir -p -- "$3"
    podman cp "$container:/var/log/lemper-panel-uat/." "$3/" || true
    podman exec "$container" journalctl --no-pager -b -u 'lemper-panel@*' -u 'lemper-panel-worker@*' \
        >"$3/panel-journal.log" || true
fi
exit 1

# shellcheck shell=bash

# shellcheck source=tests/unit/panel_publication_identity.bash
. "$BATS_TEST_DIRNAME/panel_publication_identity.bash"

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Linux'
    base="${BATS_TEST_DIRNAME}/../.."
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/validation.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/config.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/registry.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    lemper_load_module services/panel/inventory
    lemper_load_module services/panel/lifecycle
    lemper_load_module services/hosting/plans
    lemper_load_module services/hosting/quota
    lemper_load_module runtime/site/state
    # shellcheck source=/dev/null
    . "$base/lib/services/nginx/site.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/publication.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/app-authority.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/stack-dashboard.sh"
    tree=$(mktemp -d /tmp/lemper-panel-test.XXXXXXXX)
    chmod 0711 "$tree"
    inputs="$tree/etc/lemper/panel"
    lock="$tree/run/lemper/operation.lock"
    # shellcheck disable=SC2034 # Publication tests read the installed snapshots from this path.
    current="$tree/run/lemper-panel-inventory/current"
    marker="$tree/etc/lemper/installed/panel"
    enrollment="$inputs/enrollments.json"
    bindings="$inputs/current-bindings.json"
    webroot="$tree/webroots/alice site"
    mkdir -p "$inputs" "${lock%/*}" "$tree/etc/nginx/sites-available" "$webroot/nested"
    chmod 0700 "$inputs" "${lock%/*}"
    install_panel_fixture
    alice_uid=$(id -u daemon)
    bob_uid=$(id -u bin)
    operator_uid=$(id -u nobody)
    record_site alice.example daemon "$webroot"
    record_site unlisted.example bin "$webroot/nested"
    (
        umask 077
        jq -n --arg root "$webroot" --argjson alice "$alice_uid" --argjson bob "$bob_uid" --argjson ops "$operator_uid" '
            {version:1, subjects:[{id:"person-alice", role:"hosting", login:"daemon", uid:$alice},
                                 {id:"person-bob", role:"hosting", login:"bin", uid:$bob},
                                 {id:"person-ops", role:"operator", login:"nobody", uid:$ops}],
             resources:[{id:"site-alice", kind:"site", key:"alice.example", owner:"person-alice", root:$root,
                         generation:5, actions:["site.read", "files.list", "files.download"]},
                        {id:"stack-host", kind:"stack", key:"localhost", owner:"person-ops",
                         generation:1, actions:["health.read"]},
                        {id:"mail-alice", kind:"mailbox", key:"hello@alice.example", owner:"person-alice",
                         generation:1, actions:["mailbox.read"]}]}
        ' > "$enrollment"
        jq '{version, identities:[.subjects[] | {subject:.id, login, uid, quota:"available"}],
             resources:[.resources[] | select(.kind != "stack") | del(.generation, .actions)]}' "$enrollment" > "$bindings"
    )
}

teardown() {
    if [[ -n "${tree:-}" ]]; then rm -rf -- "$tree"; fi
}

error() { printf '%s\n' "$1" >&2; }

install_panel_fixture() {
    local file digest
    mkdir -p "${marker%/*}"
    for file in usr/local/lib/lemper-panel/lemper-panel \
        etc/systemd/system/lemper-panel@.socket etc/systemd/system/lemper-panel@.service \
        etc/systemd/system/lemper-panel-worker@.socket etc/systemd/system/lemper-panel-worker@.service \
        etc/nginx/conf.d/lemper-panel-tenant.conf etc/nginx/conf.d/lemper-panel-admin.conf \
        etc/systemd/system/lemper-panel-gateway.socket etc/systemd/system/lemper-panel-gateway.service \
        etc/systemd/system/lemper-panel-accounts.socket etc/systemd/system/lemper-panel-accounts.service \
        etc/systemd/system/lemper-panel-apps.socket etc/systemd/system/lemper-panel-apps.service \
        etc/systemd/system/lemper-panel-tenant-tls.socket \
        etc/systemd/system/lemper-panel-mail.socket etc/systemd/system/lemper-panel-mail.service \
        etc/systemd/system/lemper-panel-dns.socket etc/systemd/system/lemper-panel-dns.service \
        etc/systemd/system/lemper-panel-dns-edit.socket etc/systemd/system/lemper-panel-dns-edit.service \
        etc/systemd/system/lemper-panel-services.socket etc/systemd/system/lemper-panel-services.service; do
        mkdir -p "$tree/${file%/*}"
        printf 'Fixture for %s\n' "$file" > "$tree/$file"
        chmod 0644 "$tree/$file"
        digest=$(sha256sum -- "$tree/$file")
        printf '%s  %s\n' "${digest%% *}" "${file##*/}"
    done > "$marker"
    chmod 0755 "$tree/usr/local/lib/lemper-panel/lemper-panel"
    chmod 0600 "$marker"
}

getent() {
    case "$1:${2:-}" in
        group:lemper-panel-tenant|group:24001) printf 'lemper-panel-tenant:x:24001:\n' ;;
        group:lemper-panel-admin|group:24002) printf 'lemper-panel-admin:x:24002:\n' ;;
        group:*) panel_fixture_getent "$@" ;;
        passwd:*)
            # All Linux identity checks must run inside the real operation lock.
            if flock -n "$lock" true; then return 1; fi
            panel_fixture_getent "$@" || return 1
            if [[ $# == 1 && ${shared_primary_group:-false} == true ]]; then
                printf 'shared:x:41000:%s::/nonexistent:/usr/sbin/nologin\n' "$(id -g daemon)"
            fi ;;
        *) return 2 ;;
    esac
}

record_site() {
    local domain="$1" owner="$2" root="$3"
    chown -- "$owner" "$root"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$domain" "$owner" "$root" php@8.4 false
    printf 'server {\n    root "%s";\n}\n' "$root" > "$tree/etc/nginx/sites-available/$domain.conf"
}

record_app() {
    local project="$1" owner="$2" state="$tree/etc/lemper/site-apps/other.example"
    mkdir -p "$project/public" "$state"
    chown -- "$owner" "$project"
    (
        umask 077
        printf 'OWNER_MARKER=lemper-app-v1\nDOMAIN=other.example\nMOUNT=/demo\nTYPE=laravel\nOWNER=%s\nWEBROOT=%s\nPUBLIC_ROOT=%s/public\nRUNTIME=php@8.4\n' \
            "$owner" "$project" "$project" > "$state/demo.conf"
    )
}

edit_json() {
    local file="$1"
    shift
    (umask 077; jq "$@" "$file" > "$file.next") && mv -T -- "$file.next" "$file"
}

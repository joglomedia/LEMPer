#!/usr/bin/env bats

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
    . "$base/lib/core/execution.sh"
    lemper_load_module services/panel/inventory
    lemper_load_module services/panel/lifecycle
    lemper_load_module runtime/site/state
    # shellcheck source=/dev/null
    . "$base/lib/services/nginx/site.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/publication.sh"
    tree=$(mktemp -d /tmp/lemper-panel-test.XXXXXXXX)
    chmod 0711 "$tree"
    inputs="$tree/etc/lemper/panel"
    lock="$tree/run/lemper/operation.lock"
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
             resources:[.resources[] | del(.generation, .actions)]}' "$enrollment" > "$bindings"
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
        etc/nginx/conf.d/lemper-panel-tenant.conf etc/nginx/conf.d/lemper-panel-admin.conf; do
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
    case "$1:$2" in
        group:lemper-panel-tenant|group:24001) printf 'lemper-panel-tenant:x:24001:\n' ;;
        group:lemper-panel-admin|group:24002) printf 'lemper-panel-admin:x:24002:\n' ;;
        passwd:*)
            # All Linux identity checks must run inside the real operation lock.
            if flock -n "$lock" true; then return 1; fi
            command getent "$@" ;;
        *) return 2 ;;
    esac
}

record_site() {
    local domain="$1" owner="$2" root="$3"
    chown -- "$owner" "$root"
    LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$domain" "$owner" "$root" php@8.4 false
    printf 'server {\n    root "%s";\n}\n' "$root" > "$tree/etc/nginx/sites-available/$domain.conf"
}

edit_json() {
    local file="$1"
    shift
    (umask 077; jq "$@" "$file" > "$file.next") && mv -T -- "$file.next" "$file"
}

@test "publisher exposes only live site metadata by subject and service role" {
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -eq 0 ]
    run jq -e '.version == 1 and .subject == "person-alice" and .role == "hosting" and .quota == "unavailable"
               and .grants == [{id:"site-alice", kind:"site", name:"alice.example", generation:5, actions:["site.read"]}]' \
        "$current/tenant/person-alice.json"
    [ "$status" -eq 0 ]
    jq -e '.subject == "person-bob" and .grants == []' "$current/tenant/person-bob.json"
    jq -e '.role == "operator" and .quota == "inapplicable" and .grants == []' "$current/admin/person-ops.json"
    [ "$(stat -c '%u:%g:%a' "$current/tenant/person-alice.json")" = 0:24001:640 ]
    [ "$(stat -c '%u:%g:%a' "$current/admin/person-ops.json")" = 0:24002:640 ]
    setpriv --reuid 24001 --regid 24001 --clear-groups test -r "$current/tenant/person-alice.json"
    run setpriv --reuid 24001 --regid 24001 --clear-groups cat "$current/admin/person-ops.json"
    [ "$status" -ne 0 ]
    run setpriv --reuid 24002 --regid 24002 --clear-groups cat "$current/tenant/person-alice.json"
    [ "$status" -ne 0 ]
}

@test "missing bindings and a reused Linux name and UID cannot authorize an old enrollment" {
    mv -- "$bindings" "$bindings.saved"
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current" ]
    mv -- "$bindings.saved" "$bindings"
    lemper_panel_publish_inventory "$tree"
    [ -f "$current/tenant/person-alice.json" ]
    edit_json "$bindings" '.identities[0].subject = "recreated-alice"'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
    edit_json "$bindings" '.identities[0].subject = "person-alice" | .identities[0].uid += 1000'
    edit_json "$enrollment" '.subjects[0].uid += 1000'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
}

@test "site reassignment requires current lifecycle ID, named owner, root and UID" {
    lemper_panel_publish_inventory "$tree"
    edit_json "$enrollment" '.resources[0].actions = []'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"

    edit_json "$enrollment" '.resources[0] |= (.owner = "person-bob" | .generation = 6 | .actions = ["site.read"])'
    record_site alice.example bin "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
    edit_json "$bindings" '.resources[0].owner = "person-bob"'
    chown -- daemon "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
    chown -- bin "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    jq -e '.grants[0].id == "site-alice" and .grants[0].generation == 6' "$current/tenant/person-bob.json"

    edit_json "$bindings" '.resources[0].id = "new-site"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-bob.json"
}

@test "marked metadata must match a registered site with the attested canonical root" {
    lemper_panel_publish_inventory "$tree"
    site="$tree/etc/lemper/sites/alice.example.conf"
    vhost="$tree/etc/nginx/sites-available/alice.example.conf"
    mv -- "$vhost" "$vhost.unregistered"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    mv -- "$vhost.unregistered" "$vhost"
    chmod 0660 "$site"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    chmod 0600 "$site"
    mv -- "$webroot" "$webroot.other"
    ln -s -- "$webroot.other" "$webroot"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    edit_json "$bindings" '.resources[0].key = "../../not-a-site"'
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
}

@test "registered vhosts can select only their own trusted TLS variants" {
    local vhost="$tree/etc/nginx/sites-available/alice.example"
    mv -- "$vhost.conf" "$vhost.ssl-conf"
    cp -- "$vhost.ssl-conf" "$vhost.nonssl-conf"
    ln -s -- alice.example.ssl-conf "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].id == "site-alice"' "$current/tenant/person-alice.json"

    ln -sfn -- "$vhost.nonssl-conf" "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants[0].id == "site-alice"' "$current/tenant/person-alice.json"

    chmod 0664 "$vhost.nonssl-conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
    rm -- "$vhost.nonssl-conf"
    ln -s -- alice.example.ssl-conf "$vhost.nonssl-conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"

    cp -- "$vhost.ssl-conf" "${vhost%/*}/other.example.ssl-conf"
    ln -sfn -- other.example.ssl-conf "$vhost.conf"
    lemper_panel_publish_inventory "$tree"
    jq -e '.grants == []' "$current/tenant/person-alice.json"
}

@test "role changes and subject removal leave no stale snapshots" {
    lemper_panel_publish_inventory "$tree"
    edit_json "$enrollment" '.subjects[0].role = "operator" | .subjects |= map(select(.id != "person-bob"))'
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/person-alice.json" ]
    [ ! -e "$current/tenant/person-bob.json" ]
    jq -e '.role == "operator" and .grants == []' "$current/admin/person-alice.json"
}

@test "publisher cannot re-create snapshots after panel removal with retained inputs" {
    lemper_panel_publish_inventory "$tree"
    [ -f "$current/tenant/person-alice.json" ]
    rm -- "$marker"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    [ -f "$enrollment" ]
    [ -f "$bindings" ]
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "publisher rejects linked receipts and receipts that differ from installed artifacts" {
    lemper_panel_publish_inventory "$tree"
    mv -- "$marker" "$marker.saved"
    ln -s -- "$marker.saved" "$marker"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    mv -Tf -- "$marker.saved" "$marker"
    lemper_panel_publish_inventory "$tree"
    printf 'A different configuration\n' > "$tree/etc/nginx/conf.d/lemper-panel-admin.conf"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "unsafe or malformed private input invalidates the entire snapshot set" {
    lemper_panel_publish_inventory "$tree"
    chmod 0640 "$enrollment"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    chmod 0600 "$enrollment"
    lemper_panel_publish_inventory "$tree"
    mv -- "$bindings" "$bindings.saved"
    ln -s -- "$bindings.saved" "$bindings"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    mv -Tf -- "$bindings.saved" "$bindings"
    lemper_panel_publish_inventory "$tree"
    printf '\n{}\n' >> "$bindings"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
}

@test "core lock contention and partial rendering failure invalidate old snapshots" {
    lemper_panel_publish_inventory "$tree"
    exec {locked}>"$lock"
    flock "$locked"
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    flock -u "$locked"
    exec {locked}>&-
    lemper_panel_publish_inventory "$tree"
    lemper_panel_inventory() {
        [[ "$3" != person-bob ]] && lemper_panel_project inventory "$@"
    }
    run lemper_panel_publish_inventory "$tree"
    [ "$status" -ne 0 ]
    [ ! -e "$current" ]
    run find "${current%/*}" -mindepth 1
    [ -z "$output" ]
}

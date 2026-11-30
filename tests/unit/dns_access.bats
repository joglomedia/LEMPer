#!/usr/bin/env bats

load env_helper

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip "requires a disposable Linux root fixture"
    unit_setup
    . "$REAL_BASE_DIR/lib/core/security.sh"
    . "$REAL_BASE_DIR/lib/core/validation.sh"
    . "$REAL_BASE_DIR/lib/core/execution.sh"
    lemper_load_module runtime/dns/commands
    lemper_load_module services/dns/access
    fixture=$(mktemp -d /tmp/lemper-dns-access.XXXXXXXX)
    # shellcheck disable=SC2317 # Called by the loaded CLI.
    lemper_dns_tree() { printf '%s\n' "$fixture"; }
    LEMPER_OPERATION_LOCK="$fixture/operation.lock"
    dir="$fixture/etc/lemper/dns-access"
    file="$dir/shop.example.json"
    core="$fixture/etc/knot/lemper"
    zone="$core/zones/shop.example"
    fixture_uid=31001
    identity=(--verified --subject=tenant --resource=zone-a)
    records=(--ipv4=192.0.2.10 --server=192.0.2.53 --server=2001:db8::53 --mail-host=MX.Example.)
}

teardown() { if [[ -n "${fixture:-}" ]]; then rm -rf -- "$fixture"; fi; }
reject() { run "$@"; [[ "$status" != 0 ]]; }
info() { echo "$*"; }
error() { echo "$*" >&2; }

# shellcheck disable=SC2317 # Called by the loaded service.
getent() {
    [[ "$1" == passwd ]] || return 1
    case "$2" in
        bakery|"$fixture_uid") echo "bakery:x:$fixture_uid:31001::/home/bakery:/usr/sbin/nologin" ;;
        operator|31002) echo 'operator:x:31002:31002::/home/operator:/bin/bash' ;;
        *) return 2 ;;
    esac
}

enroll() { lemper_dns_command access enroll SHOP.Example. bakery "${identity[@]}" "$@"; }
external() { enroll --provider=external "${records[@]}" "$@"; }
revoke() { lemper_dns_command access revoke shop.example "$@"; }
observe() { lemper_with_lock lemper_dns_access_read "$fixture" shop.example; }
core_enroll() { lemper_dns_command zone enroll shop.example "${1:-bakery}"; }

@test "external CLI enrollment exposes the grant pin and keeps identical enrollments stable" {
    run external
    [[ "$status" == 0 && "$output" =~ ^incarnation\ ([a-f0-9]{32})$ ]]
    local pin="${BASH_REMATCH[1]}" inode
    inode=$(stat -c %i -- "$file")
    [[ "$(stat -c '%u:%a:%h' "$file")" == 0:600:1 && "$(stat -c '%u:%a' "$dir")" == 0:700 ]]
    observe | jq -e --arg pin "$pin" '. == {version:1,domain:"shop.example",subject:"tenant",login:"bakery",
        uid:31001,resource:"zone-a",incarnation:$pin,provider:"external",ipv4:"192.0.2.10",mail_host:"mx.example",
        servers:["192.0.2.53","2001:db8::53"],knot_incarnation:""}'
    run external
    [[ "$status" == 0 && "$output" == "incarnation $pin" && "$(stat -c %i "$file")" == "$inode" ]]
    revoke --dry-run
    [[ -f "$file" ]]
    revoke
    revoke
    reject observe
    run external
    [[ "$status" == 0 && "$output" =~ ^incarnation\ [a-f0-9]{32}$ && "$output" != "incarnation $pin" ]]
}

@test "an external descriptor needs verified control, valid identities and one or two literal endpoints" {
    reject lemper_dns_command access enroll shop.example bakery --subject=tenant --resource=zone-a --provider=external "${records[@]}"
    reject lemper_dns_command access enroll ../shop bakery "${identity[@]}" --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example root "${identity[@]}" --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example absent "${identity[@]}" --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example bakery --verified --subject=alice/bob --resource=zone-a --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example bakery --verified --subject=tenant --resource=$'bad\nid' --provider=external "${records[@]}"
    reject external --verified
    reject enroll --provider=external --server=192.0.2.53
    reject enroll --provider=external --ipv4=192.0.2.10
    local endpoint
    for endpoint in ns.example 127.1 192.0.2.53:53 '[2001:db8::53]:53' 192.0.2.053 1:::2 fe80::1%eth0; do
        reject enroll --provider=external --ipv4=192.0.2.10 "--server=$endpoint"
    done
    reject external --server=198.51.100.53
    reject enroll --provider=external --ipv4=192.0.2.10 --server=192.0.2.53 --mail-host='/etc/passwd'
    reject enroll --provider=knot "${records[@]}"
    [[ ! -e "$dir" ]]
}

@test "dry runs, concurrent operations and failed publication never install partial DNS access" {
    external --dry-run
    [[ ! -e "$dir" && ! -e "$LEMPER_OPERATION_LOCK" ]]
    exec {fd}>"$LEMPER_OPERATION_LOCK"
    flock -x "$fd"
    reject external
    flock -u "$fd"
    exec {fd}>&-
    # shellcheck disable=SC2317 # Inject failure in the service's atomic publication.
    mv() { return 1; }
    reject external
    [[ -d "$dir" && -z "$(ls -A -- "$dir")" ]]
    unset -f mv
    external
    observe >/dev/null
}

@test "changed assignments, account UIDs and provider intent require revoke and re-enrollment" {
    external
    local original
    original=$(cat -- "$file")
    reject enroll --provider=external --ipv4=192.0.2.11 --server=192.0.2.53
    reject lemper_dns_command access enroll shop.example operator "${identity[@]}" --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example bakery --verified --subject=other --resource=zone-a --provider=external "${records[@]}"
    reject lemper_dns_command access enroll shop.example bakery --verified --subject=tenant --resource=zone-b --provider=external "${records[@]}"
    fixture_uid=31003
    reject observe
    reject external
    [[ "$(cat -- "$file")" == "$original" ]]
    revoke
    external
    observe | jq -e '.uid == 31003'
    getent() { echo "bakery:x:0:0::/home/bakery:/bin/bash"; }
    reject observe
    revoke
    reject external
}

@test "descriptors reject malformed content, hardlinks, symlinks and untrusted permissions" {
    external
    cp -- "$file" "$fixture/original"
    local mutation
    for mutation in '.uid = 31002' '.incarnation += "\n"' '.extra = 1' '.domain = "another.example"' \
        '.servers = null' '.subject += "\u0000"' '.version = 2'; do
        jq "$mutation" "$fixture/original" > "$file"
        reject observe
    done
    cat "$fixture/original" "$fixture/original" > "$file"
    reject observe
    cp -- "$fixture/original" "$file"
    ln "$file" "$fixture/second"
    reject observe
    reject revoke
    rm "$fixture/second"
    chmod 0640 "$file"
    reject observe
    reject external
    chmod 0600 "$file"
    chmod 0770 "$dir"
    reject observe
    reject revoke
    chmod 0700 "$dir"
    mv "$dir" "$fixture/real-dir"
    ln -s "$fixture/real-dir" "$dir"
    reject observe
    reject revoke
    rm "$dir"
    mv "$fixture/real-dir" "$dir"
    revoke
    ln -s "$fixture/missing" "$file"
    reject external
    reject revoke
    [[ -L "$file" && ! -e "$fixture/missing" ]]
}

@test "a live Knot enrollment precludes external access and must match login and epoch" {
    external
    mkdir -p "$zone"
    touch "$core/enabled"
    printf '%s\n' operator > "$zone/owner"
    core_enroll operator
    reject observe
    reject external
    revoke
    reject enroll --provider=knot
    reject core_enroll
    lemper_dns_command access enroll shop.example operator "${identity[@]}" --provider=knot
    observe | jq -e --arg core_pin "$(<"$zone/incarnation")" '.login == "operator" and .provider == "knot"
        and .knot_incarnation == $core_pin and .servers == [] and .ipv4 == "" and .mail_host == ""'
    rm "$core/enabled"
    reject observe
    touch "$core/enabled"
    mv "$zone/owner" "$fixture/owner"
    ln -s "$fixture/owner" "$zone/owner"
    reject observe
    reject core_enroll operator
    revoke
    reject external
}

@test "legacy Knot enrollment migrates in place and retired enrollment always gets a fresh pin" {
    mkdir -p "$zone"
    touch "$core/enabled"
    printf '%s\n' bakery > "$zone/owner"
    reject enroll --provider=knot
    lemper_dns_command zone enroll shop.example bakery --dry-run
    [[ ! -e "$zone/incarnation" ]]
    core_enroll
    local original request staged
    original=$(cat "$zone/incarnation")
    [[ "$original" =~ ^[a-f0-9]{32}$ ]]
    core_enroll
    [[ "$(<"$zone/incarnation")" == "$original" ]]
    enroll --provider=knot
    request=$(cat "$file")
    touch "$zone/retired"
    reject observe
    # shellcheck disable=SC2317 # Inject failure in the service's final activation step.
    rm() {
        if [[ "${!#}" == "$zone/retired" ]]; then return 1; fi
        command rm "$@"
    }
    reject core_enroll
    staged=$(cat "$zone/incarnation")
    [[ "$staged" != "$original" && -f "$zone/retired" ]]
    reject observe
    unset -f rm
    core_enroll
    [[ "$(<"$zone/incarnation")" != "$staged" && "$(<"$zone/incarnation")" != "$original" && ! -e "$zone/retired" ]]
    reject observe
    reject enroll --provider=knot
    [[ "$(cat "$file")" == "$request" ]]
    revoke
    enroll --provider=knot
    observe >/dev/null
}

@test "failed Knot retirement leaves the external provider ineligible until reload succeeds" {
    mkdir -p "$zone" "$core/published"
    touch "$core/enabled" "$core/knot.conf" "$core/published/shop.example.conf"
    printf '%s\n' bakery > "$zone/owner"
    core_enroll
    local revision reload=1
    revision=$(printf '%064d' 1)
    printf '%s\n' "$revision" > "$zone/committed"
    # shellcheck disable=SC2317 # Called by the loaded retirement command.
    knotc() { return "$reload"; }
    reject lemper_dns_command zone retire shop.example "--base=$revision" --yes
    [[ ! -e "$zone/retired" ]]
    reject external
    reload=0
    lemper_dns_command zone retire shop.example "--base=$revision" --yes
    [[ -f "$zone/retired" ]]
    external
    observe >/dev/null
}

#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_dns_fixture.bash
. "$BATS_TEST_DIRNAME/panel_dns_fixture.bash"

setup() {
    panel_dns_fixture
    local module
    for module in services/dns/zones services/dns/records services/panel/dns-edit; do lemper_load_module "$module"; done
    core="$tree/etc/knot/lemper"
    dir="$core/zones/alice.example"
    state="$tree/var/lib/lemper-panel-dns-edit"
    mkdir -p "$dir" "$core/published" "$tree/build" "$state"
    chmod 0700 "$state"
    touch "$core/enabled"
    echo dnsalice >"$dir/owner"
    printf '2%.0s' {1..32} >"$dir/incarnation"
    cat >"$core/knot.conf" <<'CONFIG'
server:
    listen: 127.0.0.1@53
acl:
  - id: transfer
    address: 192.0.2.200
mod-queryacl:
  - id: hidden
    address: [127.0.0.1,192.0.2.200]
template:
  - id: default
CONFIG
    cat >"$tree/master" <<'ZONE'
$TTL 300
@ IN SOA ns.alice.example. hostmaster.alice.example. 42 3600 600 86400 300
@ IN NS ns.alice.example.
ns IN A 192.0.2.2
www IN A 192.0.2.3
ZONE
    lemper_dns_compile alice.example "$tree/master" "$tree/build"
    base=$(sha256sum "$tree/build/zone")
    base="${base%% *}"
    cp "$tree/build/zone" "$dir/$base.zone"
    printf '%s\n' "$base" >"$dir/committed"
    update_json "$descriptor" '.provider="knot" | .knot_incarnation=("2"*32) | .ipv4="" | .mail_host="" | .servers=[]'
    update_json "$enrollment" '.resources[0].actions += ["zone.edit"]'
    update_json "$snapshot" '.grants[0].actions += ["zone.edit"]'
    target=$(jq -c --arg base "$base" '. + {$base}' <<< "$request")
    edit=$(jq -c '. + {owner:"proof",type:"TXT",ttl:300,values:["private record value"]}' <<< "$target")
    # Only the fixture publisher may handle an apply with a nonempty fixture tree.
    # shellcheck disable=SC2317,SC2329 # Invoked by the edit adapter.
    lemper_panel_dns_edit_apply_core() { [[ "$1" == "$tree" ]] && fixture_apply "$2" "$3" "$4"; }
}

teardown() { panel_dns_fixture_cleanup; }

fixture_apply() {
    local digest
    [[ "$1" == alice.example && "$3" == "$base" ]] || return 1
    # A second core reader cannot enter. The publication fence is shared.
    if flock -sn "$lock" true || flock -n "$store" true; then return 1; fi
    flock -sn "$store" true || return 1
    jq -e '.outcome == "attempt"' "$state/audit.jsonl" >/dev/null || return 1
    digest=$(sha256sum "$2") && digest="${digest%% *}" || return 1
    cp "$2" "$dir/$digest.zone" && printf '%s\n' "$digest" >"$dir/pending" || return 1
    [[ "${fail_primary:-false}" != true ]] || return 1
    mv -T "$dir/committed" "$dir/previous" && mv -T "$dir/pending" "$dir/committed"
}

job() { lemper_panel_dns_edit_job "$tree" "$lock" "$1" <<< "$2"; }

review() {
    command -v kzonecheck >/dev/null || skip 'preview requires the distribution Knot checker'
    preview=$(job preview "$edit") && candidate=$(jq -er .candidate <<< "$preview") &&
        apply=$(jq -c --arg candidate "$candidate" '. + {$candidate}' <<< "$edit")
}

with_peers() {
    cat >>"$core/knot.conf" <<'CONFIG'
remote:
  - id: secondary-one
    address: 192.0.2.1@53
    key: example-one
remote:
  - id: secondary-two
    address: 2001:db8::2@53
    key: example-two
CONFIG
}

@test "editable catalog and records require a pinned read and edit grant in both live and published policy" {
    run catalog
    [ "$status" == 0 ]
    jq -e '.zones[0].editable == true' <<< "$output"
    run job records "$target"
    [ "$status" == 0 ]
    jq -e '.secondaries == "none" and .records == [{owner:"www",type:"A",ttl:300,values:["192.0.2.3"]}]' <<< "$output"
    update_json "$snapshot" '.grants[0].actions = ["zone.read"]'
    run job preview "$edit"
    [[ "$status" == 3 && -z "$output" ]]
    run catalog
    jq -e '.zones[0] | .provider == "knot" and (has("editable")|not)' <<< "$output"
    update_json "$snapshot" '.grants[0].actions += ["zone.edit"]'
    update_json "$enrollment" '.resources[0].actions = ["zone.read"]'
    run job preview "$edit"
    [[ "$status" == 3 && -z "$output" ]]
    update_json "$enrollment" '.resources[0].actions = ["zone.edit"]'
    run job preview "$edit"
    [[ "$status" == 3 && -z "$output" ]]
    [ ! -e "$state/audit.jsonl" ]
}

@test "preview rebuilds the exact apply and only a reviewed candidate can pass core CAS" {
    review
    jq -e '.before == {ttl:0,values:[]} and .after == {ttl:300,values:["private record value"]} and .serial == 43' <<< "$preview"
    [ ! -e "$state/audit.jsonl" ]
    run job apply "$(jq -c '.candidate=("c"*64)' <<< "$apply")"
    [[ "$status" == 4 && -z "$output" ]]
    run job apply "$(jq -c '.values=["changed after preview"]' <<< "$apply")"
    [[ "$status" == 4 && -z "$output" ]]
    [ ! -e "$state/audit.jsonl" ]
    run job apply "$apply"
    [ "$status" == 0 ]
    jq -e --arg base "$base" --arg candidate "$candidate" '.primary == "verified" and .secondaries == "none"
        and .candidate == $candidate and .base == $base and .serial == 43 and (has("values")|not)' <<< "$output"
    [[ "$(<"$dir/committed")" == "$candidate" && "$(<"$dir/previous")" == "$base" ]]
    jq -es --arg base "$base" --arg candidate "$candidate" 'map(.outcome)==["attempt","verified"] and
        all(.[]; .subject=="alice" and .uid==12001 and .zone=="dns-a" and .base==$base and .candidate==$candidate)' "$state/audit.jsonl"
    [ "$(stat -c '%u:%a:%h' -- "$state/audit.jsonl")" == 0:600:1 ]
    if grep -Fq 'private record value' "$state/audit.jsonl"; then return 1; fi
    run job apply "$apply"
    [[ "$status" == 4 && -z "$output" ]]
}

@test "failed core activation reports the retained pending candidate and refuses further tenant edits" {
    with_peers
    review
    fail_primary=true run job apply "$apply"
    [ "$status" == 0 ]
    jq -e --arg candidate "$candidate" '.primary=="pending" and .secondaries=="unconfirmed" and .candidate==$candidate' <<< "$output"
    [[ "$(<"$dir/pending")" == "$candidate" && "$(<"$dir/committed")" == "$base" ]]
    jq -es 'map(.outcome)==["attempt","pending"]' "$state/audit.jsonl"
    run job apply "$apply"
    [[ "$status" == 4 && -z "$output" ]]
    run job records "$target"
    [[ "$status" == 4 && -z "$output" ]]
    run catalog
    jq -e --arg candidate "$candidate" '.zones[0].pending==$candidate' <<< "$output"
}

@test "secondary reports require authoritative matching UDP and TCP SOAs from every approved remote" {
    with_peers
    run job records "$target"
    [ "$status" == 0 ]
    jq -e '.secondaries == "verified"' <<< "$output"
    [ "$(wc -l <"$tree/bin/calls")" == 4 ]
    echo split >"$tree/bin/mode"
    run job records "$target"
    [ "$status" == 0 ]
    jq -e '.secondaries == "unconfirmed"' <<< "$output"
    echo nonaa >"$tree/bin/mode"
    run job records "$target"
    jq -e '.secondaries == "unconfirmed"' <<< "$output"
    sed -i 's/192.0.2.1@53/peer.example@53/' "$core/knot.conf"
    : >"$tree/bin/calls"
    run job records "$target"
    jq -e '.secondaries == "unconfirmed"' <<< "$output"
    [ ! -s "$tree/bin/calls" ]
}

@test "edit response is withheld across an unlocked probe when the revision, reservation or grant changes" {
    with_peers
    lemper_panel_dns_edit_secondaries() {
        flock -n "$lock" true && flock -n "$store" true || return 1
        case "$change" in
            revision) printf '%064d\n' 1 >"$dir/committed" ;;
            reserved) echo www >"$dir/panel-reserved" ;;
            revoke) update_json "$snapshot" '.grants[0].actions=["zone.read"]' ;;
        esac
        echo verified
    }
    change=revision
    run job records "$target"
    [[ "$status" == 4 && -z "$output" ]]
    printf '%s\n' "$base" >"$dir/committed"
    change=reserved
    run job records "$target"
    [[ "$status" == 4 && -z "$output" ]]
    change=revoke
    run job records "$target"
    [[ "$status" == 3 && -z "$output" ]]
}

@test "changed UID, installation, generation, incarnation, external mode and held locks refuse edits" {
    local held
    live_uid=12002 run job preview "$edit"
    [[ "$status" == 3 && -z "$output" ]]
    LEMPER_PANEL_DNS_INSTALLATION=old run job preview "$edit"
    [ "$status" == 3 ]
    run job preview "$(jq -c '.generation+=1' <<< "$edit")"
    [ "$status" == 4 ]
    run job preview "$(jq -c '.incarnation=("a"*32)' <<< "$edit")"
    [ "$status" == 4 ]
    exec {held}>>"$lock"
    flock -s "$held"
    run job apply "$(jq -c '.candidate=("b"*64)' <<< "$edit")"
    [ "$status" == 5 ]
    exec {held}>&-
    exec {held}<"$store"
    flock "$held"
    run job preview "$edit"
    [ "$status" == 5 ]
    exec {held}>&-
    echo retired >"$dir/retired"
    run job preview "$edit"
    [ "$status" == 3 ]
    update_json "$descriptor" '.provider="external" | .knot_incarnation="" | .ipv4="192.0.2.30" | .servers=["192.0.2.1"]'
    run job preview "$edit"
    [[ "$status" == 3 && -z "$output" ]]
    run catalog
    jq -e '.zones[0] | .provider=="external" and (has("editable")|not)' <<< "$output"
    [ ! -e "$state/audit.jsonl" ]
}

@test "strict edit input rejects duplicates, malformed numbers, injected fields, oversized or invalid bytes" {
    local bad
    for bad in "${edit/\"ttl\":300/\"ttl\":300,\"ttl\":300}" "${edit/\"values\":/\"values\":[],\"values\":}" \
        "${edit/\"ttl\":300/\"ttl\":0300}" "${edit/\"ttl\":300/\"ttl\":300.1}" "${edit/\"ttl\":300/\"ttl\":3e2}" \
        "$edit {}" "$(jq -c '.server="192.0.2.1"' <<< "$edit")" "$(jq -c '.values=[range(17)|tostring]' <<< "$edit")" \
        "$(jq -c '.values=["a"*256]' <<< "$edit")" "$(jq -c '.values=[]' <<< "$edit")"; do
        run job preview "$bad"
        [[ "$status" == 6 && -z "$output" ]]
    done
    run lemper_panel_dns_edit_job "$tree" "$lock" preview < <(printf '%s\000' "$edit")
    [[ "$status" == 6 && -z "$output" ]]
    run lemper_panel_dns_edit_job "$tree" "$lock" preview < <(printf '%s\377' "$edit")
    [ "$status" == 6 ]
    run lemper_panel_dns_edit_job "$tree" "$lock" preview < <(printf '%s%32768s' "$edit" ' ')
    [ "$status" == 6 ]
}

@test "unwritable or substituted audit state fails before mutation and rotation preserves bounded private files" {
    review
    ln -s "$tree/other" "$state/audit.jsonl"
    run job apply "$apply"
    [[ "$status" == 1 && ! -e "$tree/other" && "$(<"$dir/committed")" == "$base" ]]
    rm "$state/audit.jsonl"
    truncate -s 1048576 "$state/audit.jsonl"
    chmod 0600 "$state/audit.jsonl"
    run job apply "$apply"
    [ "$status" == 0 ]
    [[ "$(stat -c %s "$state/audit.previous.jsonl")" == 1048576 && "$(stat -c %s "$state/audit.jsonl")" -lt 2048 ]]
}

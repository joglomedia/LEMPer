#!/usr/bin/env bats

# shellcheck source=tests/unit/panel_dns_fixture.bash
. "$BATS_TEST_DIRNAME/panel_dns_fixture.bash"

setup() { panel_dns_fixture; }
teardown() { panel_dns_fixture_cleanup; }

@test "DNS catalog and check disclose only the enrolled tenant fields and query each endpoint as nobody" {
    run catalog
    [ "$status" -eq 0 ]
    jq -e --arg pin "$pin" '. == {zones:[{id:"dns-a",domain:"alice.example",generation:5,incarnation:$pin,
        provider:"external",ipv4:"192.0.2.30",mail_host:"mail.example",committed:"",pending:""}]}' <<< "$output"
    run check_zone
    [ "$status" -eq 0 ]
    jq -e --arg pin "$pin" '. == {zone:"dns-a",generation:5,incarnation:$pin,match:true}' <<< "$output"
    [ "$(sort -u "$tree/bin/calls" | wc -l)" -eq 12 ]
    update_json "$descriptor" '.mail_host = "" | .servers = [.servers[0]]'
    : >"$tree/bin/calls"
    run check_zone
    [ "$status" -eq 0 ]
    jq -e '.match == true' <<< "$output"
    [ "$(wc -l <"$tree/bin/calls")" -eq 4 ]
}

@test "DNS probe distinguishes authoritative mismatches and unreached servers from local errors" {
    local mode policy
    policy=$(cat "$descriptor")
    for mode in nonaa truncated negative split bad-a bad-mx bad-pref timeout oversized; do
        echo "$mode" >"$tree/bin/mode"
        run lemper_panel_dns_probe "$policy"
        [[ "$status" == 2 && -z "$output" ]]
    done
    echo timeout >"$tree/bin/mode"
    run check_zone
    [ "$status" -eq 0 ]
    jq -e '.match == false' <<< "$output"
    echo dependency >"$tree/bin/mode"
    run check_zone
    [[ "$status" == 1 && -z "$output" ]]
}

@test "missing dig leaves the verified DNS catalog readable and makes checks unavailable" {
    local bin="$tree/nodig" exe
    mkdir "$bin"
    for exe in awk chmod cmp dirname flock getent head iconv jq readlink realpath stat; do
        ln -s "/usr/bin/$exe" "$bin/$exe"
    done
    without_dig() { local PATH="$bin"; "$@"; }
    run without_dig catalog
    [ "$status" -eq 0 ]
    jq -e '.zones[0].provider == "external"' <<< "$output"
    run without_dig check_zone
    [[ "$status" == 1 && -z "$output" ]]
}

@test "DNS checks deny browser targets, wrong subjects, stale forms and either contended lock before probing" {
    local bad held
    for bad in '{"subject":"alice","subject":"alice"}' '{"subject":"alice","server":"127.0.0.1"}' \
        '{"subject":"../other"}' '{"subject":"alice"}{}'; do
        run lemper_panel_dns_job "$tree" "$lock" catalog <<< "$bad"
        [[ "$status" == 3 && -z "$output" ]]
    done
    run lemper_panel_dns_job "$tree" "$lock" catalog < <(printf '{"subject":"alice"}%2048s' ' ')
    [[ "$status" == 3 && -z "$output" ]]
    for bad in '.subject = "other"' '.domain = "other.example"' '.generation = 0' '.ip = "127.0.0.1"'; do
        run lemper_panel_dns_job "$tree" "$lock" check < <(jq "$bad" <<< "$request")
        [[ "$status" == 3 && -z "$output" ]]
    done
    for bad in '.generation += 1' '.incarnation = ("a" * 32)'; do
        run lemper_panel_dns_job "$tree" "$lock" check < <(jq "$bad" <<< "$request")
        [[ "$status" == 4 && -z "$output" ]]
    done
    LEMPER_PANEL_DNS_INSTALLATION=old run check_zone
    [ "$status" -eq 3 ]
    exec {held}>>"$lock"
    flock "$held"
    run check_zone
    [ "$status" -eq 5 ]
    exec {held}>&-
    exec {held}<"$store"
    flock "$held"
    run check_zone
    [ "$status" -eq 5 ]
    exec {held}>&-
    [ ! -s "$tree/bin/calls" ]
}

@test "DNS checks release both locks for network I/O and revalidate endpoints, grant and installation afterward" {
    local change
    # shellcheck disable=SC2329 # Invoked by the job after taking the first policy snapshot.
    lemper_panel_dns_probe() {
        flock -n "$lock" true && flock -n "$store" true || return 1
        case "$change" in
            endpoint) update_json "$descriptor" '.servers = ["192.0.2.99"]' ;;
            grant) update_json "$enrollment" '.resources[0].actions = []' ;;
            fence) rm -- "$tree/var/lib/lemper-panel-installation" ;;
        esac
    }
    change=endpoint
    run check_zone
    [[ "$status" == 4 && -z "$output" ]]
    change=grant
    run check_zone
    [[ "$status" == 3 && -z "$output" ]]
    update_json "$enrollment" '.resources[0].actions = ["zone.read"]'
    change=fence
    run check_zone
    [[ "$status" == 3 && -z "$output" ]]
}

@test "DNS catalog checks live UID, bindings, descriptor pins and last publication every time" {
    local rule
    live_uid=12002 run catalog
    [ "$status" -eq 3 ]
    cp -p "$descriptor" "$descriptor.saved"
    for rule in '.subject = "other"' '.resource = "other"' '.uid += 1' '.incarnation = ("9" * 32)' \
        '.servers = ["ns.example"]' '.servers = ["127.0.0.1:54"]'; do
        update_json "$descriptor" "$rule"
        run catalog
        [ "$status" -eq 0 ]
        jq -e '.zones == []' <<< "$output"
        cp -p "$descriptor.saved" "$descriptor"
    done
    mv "$descriptor" "$descriptor.real"
    ln -s "$descriptor.real" "$descriptor"
    run check_zone
    [ "$status" -eq 3 ]
    mv -Tf "$descriptor.real" "$descriptor"
    update_json "$snapshot" '.grants[0].generation += 1'
    run check_zone
    [ "$status" -eq 3 ]
    update_json "$bindings" '.identities = []'
    run catalog
    [ "$status" -eq 3 ]
    [ ! -s "$tree/bin/calls" ]
}

@test "Knot catalog reads only trusted revisions for the active enrolled incarnation and cannot probe" {
    local core="$tree/etc/knot/lemper" dir="$tree/etc/knot/lemper/zones/alice.example" rev
    mkdir -p "$dir"
    touch "$core/enabled"
    echo dnsalice >"$dir/owner"
    printf '2%.0s' {1..32} >"$dir/incarnation"
    rev=$(printf 'a%.0s' {1..64})
    printf '%s\n' "$rev" >"$dir/committed"
    update_json "$descriptor" '.provider="knot" | .knot_incarnation=("2"*32) | .ipv4="" | .mail_host="" | .servers=[]'
    run catalog
    [ "$status" -eq 0 ]
    jq -e --arg rev "$rev" '.zones[0] | .provider=="knot" and .committed==$rev and .pending==""' <<< "$output"
    run check_zone
    [ "$status" -eq 3 ]
    printf '%s' "$rev" >"$dir/pending"
    run catalog
    jq -e --arg rev "$rev" '.zones[0].pending == $rev' <<< "$output"
    chmod 0666 "$dir/pending"
    run catalog
    jq -e '.zones == []' <<< "$output"
    rm "$dir/pending"
    ln -s "$dir/committed" "$dir/pending"
    run catalog
    jq -e '.zones == []' <<< "$output"
    rm "$dir/pending"
    touch "$dir/retired"
    run catalog
    jq -e '.zones == []' <<< "$output"
    rm "$dir/retired"
    printf '3%.0s' {1..32} >"$dir/incarnation"
    run catalog
    jq -e '.zones == []' <<< "$output"
    [ ! -s "$tree/bin/calls" ]
}

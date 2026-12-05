#!/usr/bin/env bats

setup() {
    set -o pipefail
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Linux'
    local exe repo="$BATS_TEST_DIRNAME/../.."
    for exe in named-compilezone kzonecheck jq; do command -v "$exe" >/dev/null || skip "$exe required"; done
    . "$repo/lib/core/validation.sh"
    . "$repo/lib/core/security.sh"
    . "$repo/lib/core/execution.sh"
    lemper_load_module services/dns/zones
    lemper_load_module services/dns/records
    tree=$(mktemp -d)
    domain=shop.example
    core="$tree/etc/knot/lemper"
    dir="$core/zones/$domain"
    out="$tree/private"
    mkdir -p "$dir" && mkdir -m0700 "$out"
    touch "$core/enabled"
    echo customer > "$dir/owner"
    printf '%032d\n' 42 > "$dir/incarnation"
    cat >"$tree/master" <<'ZONE'
$TTL 300
@ IN SOA primary.host hostmaster (4294967295 1234 567 345678 90)
@ IN NS ns
ns IN A 192.0.2.10
primary.host IN A 192.0.2.11
@ IN MX 5 old-mail
old-mail IN A 192.0.2.12
web IN A 192.0.2.34
web IN A 192.0.2.13
other IN CNAME web
child IN NS ns-child
ns-child IN A 192.0.2.14
*.wild IN TXT "fixed"
*.aliases IN CNAME new
dname IN DNAME elsewhere.example.
* IN A 192.0.2.15
legacy IN TXT "multi" "two; segments"
legacy IN TXT "another"
binary IN TXT "a\000b"
v IN TXT "keep; \"quoted\" \\ path   with   spaces"
v IN AAAA 2001:db8::a
unusual IN TYPE65280 \# 4 01020304
_ldap._tcp IN SRV 0 0 389 web
default._domainkey.mail IN TXT "key"
_dmarc.mail IN TXT "provider"
_acme-challenge IN TXT "provider"
ZONE
    commit_fixture
}

teardown() { if [[ -n "${tree:-}" ]]; then rm -rf -- "$tree"; fi; }
error() { echo "$*" >&2; }

commit_fixture() {
    local work
    work=$(mktemp -d -- "$tree/compile.XXXXXXXX")
    lemper_dns_compile "$domain" "$tree/master" "$work"
    base=$(sha256sum -- "$work/zone")
    base=${base%% *}
    cp -- "$work/zone" "$dir/$base.zone"
    printf '%s\n' "$base" >"$dir/committed"
}

list_sets() { lemper_dns_edit_records "$tree" "$domain" "$base"; }
candidate() { lemper_dns_edit_candidate "$tree" "$domain" "$base" "$1" "$out"; }
request() {
    jq -nc --arg owner "$1" --arg type "$2" --argjson ttl "$3" --args \
        '{ $owner,$type,$ttl,values:$ARGS.positional }' "${@:4}"
}
refuse() {
    local expected="$1"
    shift
    run "$@"
    [[ "$status" == "$expected" && -z "$output" ]]
}

@test "listing exposes complete editable RRsets and omits authority, protected namespaces and complex TXT" {
    list_sets >"$tree/sets"
    jq -e 'map([.owner,.type]) == [["@","MX"],["old-mail","A"],["other","CNAME"],["v","AAAA"],["v","TXT"],["web","A"]]
        and (map(select(.owner=="web"))[0] == {owner:"web",type:"A",ttl:300,values:["192.0.2.13","192.0.2.34"]})
        and (map(select(.owner=="v" and .type=="TXT"))[0].values == ["keep; \"quoted\" \\ path   with   spaces"])' "$tree/sets"
    printf 'v\nweb\n' >"$dir/panel-reserved"
    list_sets | jq -e 'map(.owner) == ["@","old-mail","other"]'
    echo @ >"$dir/panel-reserved"
    [[ "$(list_sets)" == '[]' ]]
}

@test "MX replacement preserves all other raw RR data and SOA timers and hashes exactly as core apply" {
    local edit check digest
    edit=$(request @ MX 120 '10 NEW-MAIL.EXAMPLE.')
    candidate "$edit" >"$tree/preview"
    jq -e '.serial == 0 and .before == {ttl:300,values:["5 old-mail.shop.example."]}
        and .after == {ttl:120,values:["10 new-mail.example."]}' "$tree/preview"
    # Independent complete-zone comparison masks just the MX set and SOA serial.
    for check in "$dir/$base.zone" "$out/candidate.zone"; do
        awk '$4=="MX" {next} $4=="SOA" {$7=0} {print}' "$check" >"$check.unchanged"
    done
    cmp "$dir/$base.zone.unchanged" "$out/candidate.zone.unchanged"
    mkdir "$tree/apply"
    lemper_dns_compile "$domain" "$out/candidate.zone" "$tree/apply"
    kzonecheck -o "$domain" "$tree/apply/zone"
    cmp "$tree/apply/zone" "$out/candidate.zone"
    digest=$(sha256sum "$tree/apply/zone")
    [[ "${digest%% *}" == "$(jq -r .candidate "$tree/preview")" ]]
    candidate "$edit" | cmp - "$tree/preview"
    [[ "$(<"$dir/committed")" == "$base" && ! -e "$dir/pending" ]]
}

@test "one whole RRset is added or deleted and a no-op including normalized values is refused" {
    local edit
    # shellcheck disable=SC2016 # Shell and zone syntax here is literal TXT data.
    edit=$(request notes TXT 0 '' '  $(date); "quote" \\backslash $INCLUDE /x ')
    candidate "$edit" >"$tree/preview"
    jq -e --slurpfile want <(printf '%s' "$edit") '.before == {ttl:0,values:[]} and
        .after == ($want[0] | {ttl,values})' "$tree/preview"
    candidate "$(request v TXT 0)" >"$tree/preview"
    jq -e '.after == {ttl:0,values:[]} and (.before.values|length)==1' "$tree/preview"
    run grep -Eq '^v\.shop\.example\..* IN TXT' "$out/candidate.zone"
    [[ "$status" == 1 ]]
    grep -Eq '^v\.shop\.example\..* IN AAAA' "$out/candidate.zone"
    grep -Fq '"multi" "two; segments"' "$out/candidate.zone"
    refuse 6 candidate "$(request missing A 0)"
    refuse 6 candidate "$(request v AAAA 300 2001:0db8:0000::000a)"
    refuse 6 candidate "$(request web A 300 192.0.2.34 192.0.2.13)"
    refuse 6 candidate "$(request v AAAA 600 2001:db8::a 2001:db8:0::a)"
}

@test "owner, alias and delegation conflicts are refused before publication" {
    local name target
    printf 'hold.mail\n' > "$dir/panel-reserved"
    for name in child new.child below.ns.child ns-child primary.host ns dname below.dname '*' '*.more' 'Bad' 'trailing.' \
        other.example. a..b ../zone _acme-challenge new._dmarc.client s._domainkey.mail hold.mail x.hold.mail; do
        refuse 6 candidate "$(request "$name" A 300 192.0.2.90)"
    done
    for name in @ web other; do refuse 6 candidate "$(request "$name" CNAME 300 other.shop.example.)"; done
    refuse 6 candidate "$(request other TXT 300 conflict)"
    refuse 6 candidate "$(request old-mail CNAME 300 mail.example.)"
    for target in relative 'out.example.;' 'host..example.' '*.example.' 'x.child.shop.example.' \
        'ns.shop.example.' 'x.hold.mail.shop.example.' 'x._domainkey.shop.example.' 'x.aliases.shop.example.'; do
        refuse 6 candidate "$(request new CNAME 300 "$target")"
    done
    refuse 6 candidate "$(request @ MX 300 '10 other.shop.example.')"
    refuse 6 candidate "$(request legacy TXT 0)"
    refuse 6 candidate "$(request binary TXT 300 replace)"
    candidate "$(request old-mail AAAA 300 2001:db8:0:0::2)" | jq -e '.after.values == ["2001:db8::2"]'
    candidate "$(request alias CNAME 30 WEB.SHOP.EXAMPLE.)" | jq -e '.after.values == ["web.shop.example."]'
}

@test "request shape, syntax and counts fail closed without disclosing record values" {
    local bad
    # shellcheck disable=SC2016 # The submitted strings include literal DNS directives.
    for bad in '{"owner":"a","type":"TXT","ttl":30,"values":["first"],"values":["second"]}' \
        '{"owner":"a","type":"TXT","ttl":"30","values":["secret"]}' \
        '{"owner":"a","type":"TXT","ttl":30,"values":[null]}' \
        '{"owner":"a","type":"TXT","ttl":30,"values":["one\n$ORIGIN unsafe."]}' \
        '{"owner":"a","type":"TXT","ttl":30,"values":["\u0000"]}' \
        '{"owner":"a","type":"TXT","ttl":30,"values":["ok"],"path":"/some/path"}' \
        "$(request a A 0 192.0.2.032)" "$(request a AAAA 30 fe80::1%eth0)" \
        "$(request a MX 30 '65536 mail.example.')" "$(request a MX 30 '1 mail.example. ;x')" \
        "$(request a TXT 300)" "$(request a TXT 300 {1..17})" "$(request a TXT 300 "$(printf '%0256d' 0)")"; do
        refuse 6 candidate "$bad"
    done
    [[ ! -e "$out/candidate.zone" ]]
}

@test "base, activation, ownership and exceptional policy files fail closed" {
    local original="$base" policy="$dir/panel-reserved"
    base=$(printf '%064d' 0)
    refuse 4 list_sets
    base=$original
    touch "$dir/retired"
    refuse 3 list_sets
    rm "$dir/retired"
    echo "$base" >"$dir/pending"
    refuse 4 candidate "$(request x TXT 30 test)"
    rm "$dir/pending"
    ln -s "$tree/missing" "$policy"
    refuse 3 list_sets
    rm "$policy"
    printf 'customer\n\n' >"$policy"
    refuse 3 list_sets
    printf '\n' >"$policy"
    refuse 3 list_sets
    printf 'bad\000name\n' >"$policy"
    refuse 3 list_sets
    echo OK.Example >"$policy"
    refuse 3 list_sets
    echo reserved >"$policy"
    chmod 0666 "$policy"
    refuse 3 list_sets
    rm "$policy"
    chmod 0666 "$dir/$base.zone"
    refuse 3 list_sets
    chmod 0644 "$dir/$base.zone"
    echo '; changed' >>"$dir/$base.zone"
    refuse 1 list_sets
}

@test "large preexisting sets remain complete and over-limit or noncanonical zones cannot be edited" {
    local i edit
    for i in {1..20}; do printf 'many A 192.0.2.%d\n' "$i"; done >>"$tree/master"
    commit_fixture
    list_sets | jq -e 'map(select(.owner=="many"))[0].values | length == 20'
    edit=$(request many A 0)
    candidate "$edit" | jq -e '(.before.values|length) == 20 and .after.values == []'
    awk 'BEGIN {for (i=0;i<1024;i++) print "x" i " A 192.0.2.1"}' >>"$tree/master"
    commit_fixture
    refuse 6 list_sets
    refuse 6 candidate "$edit"
    printf '\044ORIGIN elsewhere.example.\n' >"$tree/noncanonical"
    base=$(sha256sum "$tree/noncanonical")
    base=${base%% *}
    cp "$tree/noncanonical" "$dir/$base.zone"
    echo "$base" >"$dir/committed"
    refuse 6 list_sets
}

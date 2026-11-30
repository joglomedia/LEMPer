#!/usr/bin/env bash

panel_dns_fixture() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Debian/Ubuntu'
    local base="$BATS_TEST_DIRNAME/../.."
    . "$base/lib/core/security.sh"
    . "$base/lib/core/validation.sh"
    . "$base/lib/core/execution.sh"
    local module
    for module in services/panel/lifecycle services/panel/inventory services/panel/publication \
        services/dns/access services/panel/dns-authority; do lemper_load_module "$module"; done
    # shellcheck disable=SC2317,SC2329 # Called by the job. The publication suite verifies the installed receipt.
    lemper_panel_publication_installed() { return 0; }
    tree=$(mktemp -d /tmp/lemper-panel-dns.XXXXXXXX)
    chmod 0711 "$tree"
    lock="$tree/run/lemper/operation.lock"
    store="$tree/run/lemper-panel-inventory"
    inputs="$tree/etc/lemper/panel"
    enrollment="$inputs/enrollments.json"
    bindings="$inputs/current-bindings.json"
    snapshot="$store/current/tenant/alice.json"
    descriptor="$tree/etc/lemper/dns-access/alice.example.json"
    pin=0123456789abcdef0123456789abcdef
    grant=$(jq -nc --arg incarnation "$pin" '{id:"dns-a",kind:"zone",key:"alice.example",owner:"alice",
        generation:5,$incarnation,actions:["zone.read"]}')
    mkdir -p "${lock%/*}" "${snapshot%/*}" "$inputs" "${descriptor%/*}" "$tree/var/lib" "$tree/bin"
    chmod 0700 "${lock%/*}" "$inputs" "${descriptor%/*}"
    export LEMPER_PANEL_DNS_INSTALLATION
    LEMPER_PANEL_DNS_INSTALLATION=$(printf '1%.0s' {1..64})
    printf '%s\n' "$LEMPER_PANEL_DNS_INSTALLATION" >"$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    jq -n --argjson grant "$grant" '{version:1,
        subjects:[{id:"alice",login:"dnsalice",uid:12001,role:"hosting"}],resources:[$grant]}' >"$enrollment"
    jq -n '{version:1,identities:[{subject:"alice",login:"dnsalice",uid:12001}],resources:[]}' >"$bindings"
    jq -n --argjson grant "$grant" '{version:1,role:"hosting",subject:"alice",
        grants:[$grant | .name=.key | del(.key,.owner)]}' >"$snapshot"
    jq -n '{version:1,subject:"alice",login:"dnsalice",uid:12001}' >"${snapshot%.json}.dashboard.json"
    jq -n --arg incarnation "$pin" '{version:1,domain:"alice.example",subject:"alice",login:"dnsalice",uid:12001,
        resource:"dns-a",$incarnation,provider:"external",ipv4:"192.0.2.30",mail_host:"mail.example",
        servers:["192.0.2.1","2001:db8::2"],knot_incarnation:""}' >"$descriptor"
    chmod 0600 "$enrollment" "$bindings" "$descriptor"
    request=$(jq -nc --arg incarnation "$pin" '{subject:"alice",zone:"dns-a",generation:5,$incarnation}')
    install_dig_fixture
}

panel_dns_fixture_cleanup() { if [[ -n "${tree:-}" ]]; then rm -rf -- "$tree"; fi; }

getent() {
    case "$*" in
        'passwd dnsalice'|'passwd 12001')
            # Both identity lookups must run under the core lock.
            if flock -n "$lock" true; then return 1; fi
            printf 'dnsalice:x:%s:12001::/home/dnsalice:/bin/sh\n' "${live_uid:-12001}" ;;
        *) command getent "$@" ;;
    esac
}

install_dig_fixture() {
    cat >"$tree/bin/dig" <<'DIG'
#!/bin/bash
set -eu
test "$(id -u):$(id -g)" = 65534:65534
awk '/^Groups:/ {if (NF != 1) exit 1} /^NoNewPrivs:/ {if ($2 != 1) exit 1}
    /^CapEff:/ {if ($2 !~ /^0+$/) exit 1}' /proc/self/status
dir=${0%/*}
read -r mode <"$dir/mode"
[[ $1 == -r && ( $2 == @192.0.2.1 || $2 == @2001:db8::2 ) && $3 == -p && $4 == 53 &&
   $5 == -q && $6 == alice.example. && $7 == -t ]]
case "$*" in
    *' +notcp '*) transport=udp ;;
    *' +tcp '*) transport=tcp ;;
    *) exit 1 ;;
esac
printf '%s %s %s\n' "$2" "$transport" "$8" >>"$dir/calls"
serial=42 address=192.0.2.30 exchange=MaiL.Example. priority=10 flags='qr aa' status=NOERROR
case "$mode" in
    timeout) exit 9 ;;
    dependency) exit 1 ;;
    oversized) head -c 70000 /dev/zero | tr '\0' X; exit 0 ;;
    nonaa) flags=qr ;;
    truncated) flags='qr aa tc' ;;
    negative) status=NXDOMAIN ;;
    split) [[ "$2" != @2001:db8::2 || "$transport" != tcp ]] || serial=43 ;;
    bad-a) [[ "$transport" != tcp ]] || address=192.0.2.31 ;;
    bad-mx) exchange=other.example. ;;
    bad-pref) priority=20 ;;
esac
printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n;; flags: %s; QUERY: 1, ANSWER: 1\n' "$status" "$flags"
case "$8" in
    SOA) printf 'alice.example. 300 IN SOA ns.example. hostmaster.example. %s 10 10 10 10\n' "$serial" ;;
    A) printf 'alice.example. 300 IN A %s\n' "$address" ;;
    MX) printf 'alice.example. 300 IN MX %s %s\n' "$priority" "$exchange" ;;
    *) exit 1 ;;
esac
DIG
    chmod 0755 "$tree/bin" "$tree/bin/dig"
    echo good >"$tree/bin/mode"
    chmod 0644 "$tree/bin/mode"
    install -m 0600 -o nobody /dev/null "$tree/bin/calls"
    export PATH="$tree/bin:$PATH"
}

update_json() {
    local file="$1"
    shift
    jq "$@" "$file" >"$file.next" && chmod --reference="$file" "$file.next" && mv -T -- "$file.next" "$file"
}
catalog() { lemper_panel_dns_job "$tree" "$lock" catalog <<< '{"subject":"alice"}'; }
check_zone() { lemper_panel_dns_job "$tree" "$lock" check <<< "$request"; }

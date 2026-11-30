#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The disposable package runner supplies the authenticated hosting sessions.

dns_work="$work/dns"
dns_grants="$panel_inputs/enrollments.json"
dns_descriptors=/etc/lemper/dns-access
dns_external="$second_site_host"
dns_knot=knot.panel-uat.test
dns_ipv4=192.0.2.14
dns_mail=mail.dns-uat.test
dns_check_form="//form[@method='post' and @action='/dns/check']"

panel_dns_request() {
    local expected="$1" host="$2" browser="$3" path="$4" status
    shift 4
    status=$(panel_browser_request "$host" "$browser" "$path" "$dns_work/page" --max-time 60 "$@")
    if [[ " $expected " != *" $status "* ]]; then
        printf 'Expected HTTP %s at %s%s, received %s.\n' "$expected" "$host" "$path" "$status" >&2
        return 1
    fi
}

panel_dns_xpath() {
    xmllint --nonet --html --xpath "$1" "$dns_work/page.html" 2>/dev/null
}

panel_dns_empty() {
    panel_dns_request 200 "$tenant_host" "$1" /dns
    [[ $(panel_dns_xpath "count(//main/section | //main//form)") == 0 ]]
    if grep -Fq -e "$dns_external" -e "$dns_knot" -e "$dns_ipv4" -e "$dns_mail" "$dns_work/page.html"; then
        return 1
    fi
}

panel_dns_form() {
    local label="$1" generation="$2" field
    panel_dns_request 200 "$tenant_host" tenant-session /dns
    [[ $(panel_dns_xpath "count($dns_check_form)") == 1 && $(panel_dns_xpath "count($dns_check_form//*[@name])") == 4 ]]
    install -d -m 0700 "$dns_work/$label"
    for field in csrf zone generation incarnation; do
        panel_dns_xpath "string($dns_check_form//input[@name='$field']/@value)" | tr -d '\n' >"$dns_work/$label/$field"
        [[ -s "$dns_work/$label/$field" ]]
    done
    [[ $(<"$dns_work/$label/zone") == uat-external && $(<"$dns_work/$label/generation") == "$generation" &&
        $(<"$dns_work/$label/incarnation") == "$(jq -er .incarnation "$dns_descriptors/$dns_external.json")" ]]
}

panel_dns_submit() {
    local expected="$1" browser="$2" form="$dns_work/$3" origin="$4" field data=()
    shift 4
    if [[ -n "$origin" ]]; then data+=(--header "Origin: https://$origin"); fi
    for field in csrf zone generation incarnation; do data+=(--data-urlencode "$field@$form/$field"); done
    panel_dns_request "$expected" "$tenant_host" "$browser" /dns/check "${data[@]}" "$@"
}

panel_dns_result() {
    panel_dns_submit 200 tenant-session "$1" "$tenant_host"
    [[ $(panel_dns_xpath "normalize-space(//main//*[@role='status']/strong)") == "$2" ]]
}

panel_dns_external_enroll() {
    lemperctl dns access enroll "$dns_external" "$fixture_user" "--subject=$tenant_subject" --resource=uat-external \
        --provider=external "--ipv4=$dns_ipv4" "--mail-host=$dns_mail" --server=127.0.0.1 --server=127.0.0.2 "$@"
}

panel_dns_descriptor() {
    local domain="$1" id="$2" provider="$3" file="$dns_descriptors/$1.json" pin='' ip='' mx='' servers='[]'
    if [[ "$provider" == knot ]]; then
        pin=$(<"/etc/knot/lemper/zones/$domain/incarnation")
        [[ "$pin" =~ ^[0-9a-f]{32}$ ]]
    else
        ip="$dns_ipv4"; mx="$dns_mail"; servers='["127.0.0.1","127.0.0.2"]'
    fi
    [[ ! -L "$file" && $(stat -c '%u:%g:%a:%h' "$file") == 0:0:600:1 ]]
    jq -e --arg domain "$domain" --arg subject "$tenant_subject" --arg login "$fixture_user" \
        --argjson uid "$(id -u "$fixture_user")" --arg resource "$id" --arg provider "$provider" \
        --arg ipv4 "$ip" --arg mail_host "$mx" --argjson servers "$servers" --arg knot_incarnation "$pin" '
        (.incarnation | type == "string" and test("\\A[0-9a-f]{32}\\z")) and
        del(.incarnation) == {version:1,$domain,$subject,$login,$uid,$resource,$provider,$ipv4,$mail_host,$servers,$knot_incarnation}
    ' "$file" >/dev/null
    if runuser -u lemper-panel-tenant -- test -r "$file"; then return 1; fi
}

panel_dns_grant() (
    local domain="$1" id="$2" generation="$3" actions fd inventory_fd
    case "${4:-read}" in
        read) actions='["zone.read"]' ;;
        edit) actions='["zone.read","zone.edit"]' ;;
        *) return 1 ;;
    esac
    exec {fd}>>/run/lemper/operation.lock
    flock -w 10 "$fd"
    exec {inventory_fd}<"${panel_publication%/current}"
    flock -w 10 "$inventory_fd"
    jq --arg key "$domain" --arg id "$id" --arg owner "$tenant_subject" --argjson generation "$generation" \
        --argjson actions "$actions" \
        --arg incarnation "$(jq -er .incarnation "$dns_descriptors/$domain.json")" '
        .resources |= (map(select(.id != $id)) +
            [{$id,kind:"zone",$key,$owner,$generation,$incarnation,$actions}])
    ' "$dns_grants" >"$dns_grants.next"
    mv -T -- "$dns_grants.next" "$dns_grants"
)

panel_dns_enrollment() {
    local field
    install -d -m 0700 "$dns_work"
    cp -- "$dns_grants" "$dns_work/original-grants"
    panel_dns_request 303 "$tenant_host" dns-anonymous /dns
    panel_dns_request 404 "$admin_host" admin-session /dns
    panel_dns_request 404 "$admin_host" admin-session /dns/check --data '' --header "Origin: https://$admin_host"
    jq -e --arg domain "$dns_external" 'any(.grants[]; .name == $domain and .kind == "site" and
        (.actions | index("site.read") != null))' "$panel_publication/tenant/$second_subject.json" >/dev/null
    if panel_dns_external_enroll; then return 1; fi
    [[ ! -e "$dns_descriptors/$dns_external.json" ]]
    panel_dns_external_enroll --verified
    panel_dns_descriptor "$dns_external" uat-external external
    "$panel_publisher"
    panel_dns_empty tenant-session
    panel_dns_grant "$dns_external" uat-external 1
    panel_dns_empty tenant-session
    "$panel_publisher"
    panel_dns_form original 1
    grep -Fq "$dns_external. A $dns_ipv4" "$dns_work/page.html"
    grep -Fq "$dns_external. MX 10 $dns_mail." "$dns_work/page.html"
    panel_dns_empty second-session
    panel_dns_request 400 "$tenant_host" tenant-session "/dns?domain=$dns_external"
    panel_dns_submit 403 tenant-session original ''
    panel_dns_submit 403 tenant-session original "$admin_host"
    panel_dns_submit 403 second-session original "$tenant_host"
    for field in "subject=$second_subject" "domain=$dns_external" "server=127.0.0.2" "ipv4=$dns_ipv4" "type=A"; do
        panel_dns_submit 400 tenant-session original "$tenant_host" --data-urlencode "$field"
    done
    cp -r -- "$dns_work/original" "$dns_work/forged"
    printf 'uat-other-zone' >"$dns_work/forged/zone"
    panel_dns_submit 403 tenant-session forged "$tenant_host"
    [[ $(systemctl show -p PrivateNetwork --value lemper-panel@tenant.service) == yes &&
        $(systemctl show -p RestrictAddressFamilies --value lemper-panel@tenant.service) == AF_UNIX ]]
}

# dnsmasq reads only this root-owned test configuration and has no recursive upstream.
panel_dns_responder_config() {
    local name="$1" address="$2" serial="$3" ipv4="$4" mx="$5"
    cat >"$dns_work/$name.conf" <<CONF
port=53
listen-address=$address
bind-interfaces
no-hosts
no-resolv
pid-file=
auth-server=ns.dns-uat.test,$address
auth-zone=$dns_external,192.0.2.0/24
auth-soa=$serial
host-record=$dns_external,$ipv4
mx-host=$dns_external,$mx,10
CONF
}

# Both approved endpoints listen on port 53. The second's UDP and TCP listeners
# relay to independent record sets so a successful UDP answer cannot hide bad TCP data.
panel_dns_responders() {
    local name
    apt-get install -y -qq --no-install-recommends dnsmasq-base dnsutils
    panel_dns_responder_config first 127.0.0.1 100 "$dns_ipv4" "$dns_mail"
    panel_dns_responder_config second ::1 100 "$dns_ipv4" "$dns_mail"
    for name in first second; do
        systemd-run --quiet --collect --property=Type=exec --unit="uat-dns-$name" /usr/sbin/dnsmasq \
            --keep-in-foreground "--conf-file=$dns_work/$name.conf"
    done
    systemd-run --quiet --collect --property=Type=exec --property=SuccessExitStatus=143 --unit=uat-dns-udp /usr/bin/socat -T2 \
        UDP4-RECVFROM:53,bind=127.0.0.2,reuseaddr,fork UDP4:127.0.0.1:53
    systemd-run --quiet --collect --property=Type=exec --property=SuccessExitStatus=143 --unit=uat-dns-tcp /usr/bin/socat -T2 \
        TCP4-LISTEN:53,bind=127.0.0.2,reuseaddr,fork 'TCP6:[::1]:53'
}

panel_dns_record() {
    local endpoint="$1" transport="$2" type="$3" expected="$4" answer attempt
    # Type=exec and a service restart both return before dnsmasq necessarily accepts queries.
    for attempt in {1..10}; do
        if answer=$(dig -r "@$endpoint" "$dns_external." "$type" "$transport" +norecurse +ignore +short +tries=1 +time=1); then
            if [[ "$type" == SOA ]]; then answer=$(awk '{print $3}' <<< "$answer"); fi
            if [[ "$answer" == "$expected" ]]; then return 0; fi
        fi
        sleep 0.1
    done
    printf 'DNS fixture %s did not serve the expected %s over %s after %s attempts.\n' "$endpoint" "$type" "$transport" "$attempt" >&2
    return 1
}

panel_dns_external() {
    local transport endpoint
    panel_dns_responders
    for endpoint in 127.0.0.1 127.0.0.2; do
        for transport in +notcp +tcp; do
            panel_dns_record "$endpoint" "$transport" SOA 100
        done
    done
    panel_dns_result original 'Verified.'
    panel_dns_responder_config second ::1 101 "$dns_ipv4" "$dns_mail"
    systemctl restart uat-dns-second
    panel_dns_record 127.0.0.2 +tcp SOA 101
    panel_dns_record 127.0.0.2 +notcp SOA 100
    panel_dns_result original 'Not verified.'
    panel_dns_responder_config second ::1 100 192.0.2.15 "$dns_mail"
    systemctl restart uat-dns-second
    panel_dns_record 127.0.0.2 +tcp A 192.0.2.15
    panel_dns_record 127.0.0.2 +notcp A "$dns_ipv4"
    panel_dns_result original 'Not verified.'
    panel_dns_responder_config second ::1 100 "$dns_ipv4" wrong.dns-uat.test
    systemctl restart uat-dns-second
    panel_dns_record 127.0.0.2 +tcp MX '10 wrong.dns-uat.test.'
    panel_dns_record 127.0.0.2 +notcp MX "10 $dns_mail."
    panel_dns_result original 'Not verified.'
    panel_dns_responder_config second ::1 100 "$dns_ipv4" "$dns_mail"
    systemctl restart uat-dns-second
    panel_dns_record 127.0.0.2 +tcp MX "10 $dns_mail."
    panel_dns_result original 'Verified.'
    systemctl stop uat-dns-udp
    panel_dns_record 127.0.0.2 +tcp SOA 100
    panel_dns_result original 'Not verified.'
    systemctl stop uat-dns-tcp uat-dns-second uat-dns-first
}

panel_dns_withdrawal() {
    local file="$dns_descriptors/$dns_external.json" pin
    pin=$(jq -er .incarnation "$file")
    cp -- "$dns_grants" "$dns_work/with-zone"
    install -m 0600 "$dns_work/original-grants" "$dns_grants"
    panel_dns_empty tenant-session
    panel_dns_submit 403 tenant-session original "$tenant_host"
    jq --arg owner "$second_subject" '(.resources[] | select(.id == "uat-external") | .owner) = $owner' \
        "$dns_work/with-zone" >"$dns_grants.next"
    mv -T -- "$dns_grants.next" "$dns_grants"
    "$panel_publisher"
    panel_dns_empty tenant-session
    panel_dns_empty second-session
    install -m 0600 "$dns_work/with-zone" "$dns_grants"
    "$panel_publisher"
    cp -- "$file" "$dns_work/descriptor"
    jq --argjson uid "$(id -u "$second_fixture_user")" '.uid = $uid' "$file" >"$file.next"
    mv -T -- "$file.next" "$file"
    panel_dns_empty tenant-session
    panel_dns_submit '403 409' tenant-session original "$tenant_host"
    install -m 0600 "$dns_work/descriptor" "$file"
    lemperctl dns access revoke "$dns_external"
    [[ ! -e "$file" ]]
    panel_dns_empty tenant-session
    panel_dns_submit '403 409' tenant-session original "$tenant_host"
    panel_dns_external_enroll --verified
    [[ $(jq -er .incarnation "$file") != "$pin" ]]
    "$panel_publisher"
    panel_dns_empty tenant-session
    panel_dns_grant "$dns_external" uat-external 2
    "$panel_publisher"
    panel_dns_form renewed 2
    panel_dns_submit 409 tenant-session original "$tenant_host"
    panel_dns_grant "$dns_external" uat-external 3
    panel_dns_empty tenant-session
    "$panel_publisher"
    panel_dns_form latest 3
    panel_dns_submit 409 tenant-session renewed "$tenant_host"
    lemperctl dns access revoke "$dns_external"
    install -m 0600 "$dns_work/original-grants" "$dns_grants"
    "$panel_publisher"
}

panel_dns_knot_view() {
    local row="//main/section[h2[normalize-space(.)='$dns_knot']]"
    panel_dns_request 200 "$tenant_host" tenant-session /dns
    [[ $(panel_dns_xpath "count($row)") == 1 && $(panel_dns_xpath "count(//main//form)") == 0 ]]
    grep -Fq 'Local Knot DNS' "$dns_work/page.html"
    [[ $(panel_dns_xpath "normalize-space($row//dt[.='Last committed revision']/following-sibling::dd[1])") == "$1" &&
        $(panel_dns_xpath "normalize-space($row//dt[.='Pending publication']/following-sibling::dd[1])") == "$2" ]]
}

panel_dns_knot() {
    local file="$dns_descriptors/$dns_knot.json" revision old_pin
    local enroll=(dns access enroll "$dns_knot" "$fixture_user" "--subject=$tenant_subject" --resource=uat-knot --provider=knot --verified)
    lemperctl stack install dns --yes
    if lemperctl "${enroll[@]}"; then return 1; fi
    lemperctl dns zone enroll "$dns_knot" "$fixture_user"
    if lemperctl dns access enroll "$dns_knot" "$second_fixture_user" "--subject=$second_subject" \
        --resource=uat-knot --provider=knot --verified; then return 1; fi
    lemperctl "${enroll[@]}"
    panel_dns_descriptor "$dns_knot" uat-knot knot
    old_pin=$(jq -er .knot_incarnation "$file")
    panel_dns_grant "$dns_knot" uat-knot 1
    "$panel_publisher"
    panel_dns_knot_view 'Not published' 'None'
    panel_dns_empty second-session
    cat >"$dns_work/knot.zone" <<'ZONE'
$TTL 60
@ IN SOA ns.dns-uat.test. hostmaster.dns-uat.test. 1 3600 600 1209600 60
@ IN NS ns.dns-uat.test.
@ IN A 192.0.2.18
ZONE
    lemperctl dns zone validate "$dns_knot" "$dns_work/knot.zone"
    lemperctl stack stop dns
    if lemperctl dns zone apply "$dns_knot" "$dns_work/knot.zone" --base=new; then return 1; fi
    revision=$(lemperctl dns zone status "$dns_knot" | awk '$1 == "pending" {print $2}')
    [[ "$revision" =~ ^[0-9a-f]{64}$ ]]
    panel_dns_knot_view 'Not published' "$revision"
    lemperctl stack start dns
    lemperctl dns zone resume "$dns_knot"
    [[ $(lemperctl dns zone status "$dns_knot" | awk '$1 == "committed" {print $2}') == "$revision" ]]
    panel_dns_knot_view "$revision" 'None'
    lemperctl dns zone retire "$dns_knot" "--base=$revision" --yes
    panel_dns_empty tenant-session
    lemperctl dns zone enroll "$dns_knot" "$fixture_user"
    [[ $(<"/etc/knot/lemper/zones/$dns_knot/incarnation") != "$old_pin" ]]
    panel_dns_empty tenant-session
    "$panel_publisher"
    panel_dns_empty tenant-session
    lemperctl dns access revoke "$dns_knot"
    lemperctl "${enroll[@]}"
    panel_dns_descriptor "$dns_knot" uat-knot knot
    panel_dns_grant "$dns_knot" uat-knot 2
    "$panel_publisher"
    panel_dns_knot_view "$revision" 'None'
    lemperctl dns access revoke "$dns_knot"
    install -m 0600 "$dns_work/original-grants" "$dns_grants"
    "$panel_publisher"
    lemperctl stack stop dns
}

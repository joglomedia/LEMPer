#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # Sourced by the guarded package runner after its DNS and account fixtures.

edit_zone=edit.panel-uat.test
edit_id=uat-edit
edit_dir="/etc/knot/lemper/zones/$edit_zone"
edit_work="$dns_work/edit"
edit_session=dns-edit-session
edit_secondary=127.0.0.2
edit_marker='panel UAT tenant TXT sample'

panel_dns_edit_ref() {
    lemperctl dns zone status "$edit_zone" | awk -v ref="$1" '$1==ref {print $2}'
}

# An empty answer counts as a deletion only when the primary returned an authoritative
# negative response. A delegation is a referral in the authority section instead.
panel_dns_edit_answer() {
    local owner="$1" type="$2" expected="$3" endpoint="${4:-127.0.0.1}" transport="${5:-+tcp}"
    local name="$edit_zone." mode=answer raw result attempt negative=0
    [[ "$owner" == @ ]] || name="$owner.$name"
    if [[ "$type" == referral ]]; then type=NS; mode=referral; fi
    if [[ -z "$expected" ]]; then negative=1; fi
    for attempt in {1..12}; do
        if raw=$(dig -r "@$endpoint" "$name" "$type" "$transport" +norecurse +nosearch +ignore +tries=1 +time=1 \
                +noall +comments +answer +authority +norrcomments 2>/dev/null) &&
            result=$(awk -v name="$name" -v type="$type" -v mode="$mode" -v negative="$negative" '
                /^;; ->>HEADER/ { ok = /status: NOERROR,/ || (negative && /status: NXDOMAIN,/) }
                /^;; flags:/ { aa = /[ ;]aa[ ;]/; truncated = /[ ;]tc[ ;]/ }
                /^;; ANSWER SECTION:/ { section = "answer" }
                /^;; AUTHORITY SECTION:/ { section = "referral" }
                section=="referral" && $3=="IN" && $4=="SOA" { soa=1 }
                section==mode && tolower($1)==name && $3=="IN" && $4==type {
                    if (type=="SOA") { print $7; next }
                    ttl=$2; sub(/^[^ \t]+[ \t]+[0-9]+[ \t]+IN[ \t]+[^ \t]+[ \t]+/, "")
                    print ttl, $0
                }
                END { if (!ok || truncated || (negative && !soa) || (mode=="answer" && !aa) || (mode=="referral" && aa)) exit 1 }
            ' <<<"$raw" | LC_ALL=C sort) && [[ "$result" == "$expected" ]]; then
            return 0
        fi
        sleep 0.1
    done
    printf 'Expected %s %s response at %s over %s after %s attempts.\n' "$name" "$type" "$endpoint" "$transport" "$attempt" >&2
    return 1
}

panel_dns_edit_capture() {
    local verb="$1" form="//form[@method='post' and @action='/dns/$1']" field control
    local fields=(csrf zone generation incarnation base)
    if [[ "$verb" != records ]]; then fields+=(owner type ttl values); fi
    if [[ "$verb" == apply ]]; then fields+=(candidate serial confirm); fi
    [[ $(panel_dns_xpath "count($form)") == 1 && $(panel_dns_xpath "count($form//*[@name])") == "${#fields[@]}" ]]
    install -d -m 0700 "$edit_work/$verb"
    for field in "${fields[@]}"; do
        control="$form//*[@name='$field']"
        [[ $(panel_dns_xpath "count($control)") == 1 ]]
        # Remove xmllint's output terminator, preserving newlines within RRset values.
        panel_dns_xpath "string($control/@value)" | sed -z 's/\n$//' >"$edit_work/$verb/$field"
    done
    [[ -s "$edit_work/$verb/csrf" && $(<"$edit_work/$verb/zone") == "$edit_id" &&
        $(<"$edit_work/$verb/base") =~ ^[0-9a-f]{64}$ &&
        $(<"$edit_work/$verb/incarnation") == "$(jq -er .incarnation "$dns_descriptors/$edit_zone.json")" ]]
}

panel_dns_edit_post() {
    local expected="$1" verb="$2" browser="$3" field data=()
    shift 3
    for field in "$edit_work/$verb/"*; do
        if [[ -s "$field" ]]; then
            data+=(--data-urlencode "${field##*/}@$field")
        else
            data+=(--data-urlencode "${field##*/}=")
        fi
    done
    panel_dns_request "$expected" "$tenant_host" "$browser" "/dns/$verb" --header "Origin: https://$tenant_host" "${data[@]}" "$@"
}

panel_dns_edit_open() {
    panel_dns_request 200 "$tenant_host" "$edit_session" /dns
    panel_dns_edit_capture records
    [[ $(<"$edit_work/records/base") == "$(panel_dns_edit_ref committed)" ]]
    panel_dns_edit_post 200 records "$edit_session"
    panel_dns_edit_capture preview
    cmp -s "$edit_work/records/base" "$edit_work/preview/base"
}

panel_dns_edit_input() {
    printf '%s' "$1" >"$edit_work/preview/owner"
    printf '%s' "$2" >"$edit_work/preview/type"
    printf '%s' "$3" >"$edit_work/preview/ttl"
    printf '%s' "$4" >"$edit_work/preview/values"
}

# Assert what the customer actually reviewed, independently of the hidden apply controls.
panel_dns_edit_review_data() {
    local heading="//h4[normalize-space(.)='$1']" values="$3" item list count=0
    [[ $(panel_dns_xpath "count($heading)") == 1 ]]
    if [[ -z "$values" ]]; then
        [[ $(panel_dns_xpath "count($heading/following-sibling::*[1][self::p])") == 1 &&
            $(panel_dns_xpath "count($heading/following-sibling::*[2][self::ul])") == 0 ]]
        return
    fi
    [[ $(panel_dns_xpath "normalize-space($heading/following-sibling::*[1])") == "TTL $2 seconds" ]]
    list="$heading/following-sibling::*[2][self::ul]/li/code"
    while IFS= read -r item; do
        # Fixture values contain no XPath single quotes.
        [[ $(panel_dns_xpath "count(${list}[.='$item'])") == 1 ]]
        count=$((count + 1))
    done <<< "$values"
    [[ $(panel_dns_xpath "count($list)") == "$count" ]]
}

panel_dns_edit_review() {
    local field
    printf 'Reviewing %s %s with TTL %s\n' "$1" "$2" "$3"
    panel_dns_edit_open
    panel_dns_edit_input "$1" "$2" "$3" "$4"
    panel_dns_edit_post 200 preview "$edit_session"
    panel_dns_edit_review_data Before "$5" "$6"
    panel_dns_edit_review_data After "$3" "$4"
    panel_dns_edit_capture apply
    for field in zone generation incarnation base owner type ttl values; do
        cmp -s "$edit_work/preview/$field" "$edit_work/apply/$field"
    done
    [[ $(<"$edit_work/apply/candidate") =~ ^[0-9a-f]{64}$ && $(<"$edit_work/apply/serial") =~ ^[0-9]{1,10}$ &&
        $(<"$edit_work/apply/confirm") == apply && $(panel_dns_edit_ref committed) == "$(<"$edit_work/apply/base")" &&
        -z $(panel_dns_edit_ref pending) ]]
}

panel_dns_edit_apply() {
    local primary="$1" secondaries="$2" status="//main//section[@role='status']//dt" serial candidate
    serial=$(<"$edit_work/apply/serial")
    candidate=$(<"$edit_work/apply/candidate")
    panel_dns_edit_post 200 apply "$edit_session"
    [[ $(panel_dns_xpath "normalize-space(${status}[.='Primary']/following-sibling::dd[1])") == "$primary" &&
        $(panel_dns_xpath "normalize-space(${status}[.='Secondaries']/following-sibling::dd[1])") == "$secondaries" &&
        $(panel_dns_xpath "normalize-space(${status}[.='SOA serial']/following-sibling::dd[1])") == "$serial" ]]
    if [[ "$primary" == Verified ]]; then
        [[ $(panel_dns_edit_ref committed) == "$candidate" && -z $(panel_dns_edit_ref pending) ]]
        panel_dns_edit_answer @ SOA "$serial"
    else
        [[ $(panel_dns_edit_ref pending) == "$candidate" && $(panel_dns_edit_ref committed) == "$(<"$edit_work/apply/base")" ]]
    fi
}

# Check the installed adapter as its real caller too, independently of browser CSRF.
panel_dns_edit_gateway_denied() {
    local subject="$1" domain="$2" id="$3" generation="$4" base="$5" status
    status=$(jq -nc --arg subject "$subject" --arg zone "$id" --argjson generation "$generation" \
        --arg incarnation "$(jq -er .incarnation "$dns_descriptors/$domain.json")" --arg base "$base" \
        '{$subject,$zone,$generation,$incarnation,$base}' |
        runuser -u lemper-panel-tenant -- curl "${curl_args[@]}" --max-time 60 --unix-socket /run/lemper-panel-dns-edit/tenant.sock \
            --header 'Content-Type: application/json' --data-binary @- --output /dev/null --write-out '%{http_code}' \
            http://gateway/v1/records)
    [[ "$status" == 403 ]]
}

panel_dns_edit_seed() {
    cat >"$edit_work/seed.zone" <<'ZONE'
$TTL 60
@ IN SOA ns.edit.panel-uat.test. hostmaster.panel-uat.test. 4294967295 3600 600 1209600 60
@ IN NS ns.edit.panel-uat.test.
ns IN A 192.0.2.53
@ IN MX 10 original.mail-uat.test.
verification IN TXT "keep this token" "and spaces"
delegated IN NS ns.delegation-uat.test.
ZONE
    lemperctl dns zone enroll "$edit_zone" "$fixture_user"
    printf 'billing\n' >"$edit_work/reserved"
    flock -w 10 /run/lemper/operation.lock install -m 0600 "$edit_work/reserved" "$edit_dir/panel-reserved"
    lemperctl dns zone apply "$edit_zone" "$edit_work/seed.zone" --base=new
    panel_dns_edit_answer @ SOA 4294967295
}

panel_dns_edit_retained() {
    panel_dns_edit_answer verification TXT '60 "keep this token" "and spaces"'
    panel_dns_edit_answer delegated referral '60 ns.delegation-uat.test.'
    panel_dns_edit_answer ns A '60 192.0.2.53'
}

panel_dns_edit_enroll() {
    local base target
    install -d -m 0700 "$edit_work"
    # The preceding Knot UAT left the managed instance stopped with its old revision history.
    lemperctl stack start dns
    panel_dns_edit_seed
    panel_dns_edit_retained
    lemperctl dns access enroll "$edit_zone" "$fixture_user" "--subject=$tenant_subject" "--resource=$edit_id" --provider=knot --verified
    panel_dns_external_enroll --verified
    # Even explicit operator edit intent for an external zone can publish only read access.
    panel_dns_grant "$dns_external" uat-external 4 edit
    panel_dns_grant "$edit_zone" "$edit_id" 1
    "$panel_publisher"
    panel_account_login accept "$tenant_host" "$edit_session" "$tenant_subject" tenant-initial
    panel_account_home "$tenant_host" "$edit_session" "$tenant_subject"
    panel_dns_request 200 "$tenant_host" "$edit_session" /dns
    base=$(panel_dns_edit_ref committed)
    [[ $(panel_dns_xpath "count(//main/section[h2[normalize-space(.)='$edit_zone']]//dd/code[.='$base'])") == 1 &&
        $(panel_dns_xpath "count(//form[@action='/dns/records'])") == 0 && $(panel_dns_xpath "count($dns_check_form)") == 1 ]]
    panel_dns_edit_gateway_denied "$tenant_subject" "$edit_zone" "$edit_id" 1 "$base"
    panel_dns_edit_gateway_denied "$tenant_subject" "$dns_external" uat-external 4 "$base"
    panel_dns_grant "$edit_zone" "$edit_id" 2 edit
    panel_dns_request 200 "$tenant_host" "$edit_session" /dns
    [[ $(panel_dns_xpath "count(//form[@action='/dns/records'])") == 0 ]]
    "$panel_publisher"
    panel_dns_empty second-session
    panel_dns_edit_gateway_denied "$second_subject" "$edit_zone" "$edit_id" 2 "$base"
    panel_dns_edit_open
    [[ $(panel_dns_xpath "count(//th[@scope='row'][normalize-space(.)='@ MX'])") == 1 ]]
    panel_dns_edit_post 403 records second-session
    panel_dns_edit_post 400 records "$edit_session" --data-urlencode "zone=$edit_id"
    cp -- "$edit_work/records/csrf" "$edit_work/valid-csrf"
    printf invalid >"$edit_work/records/csrf"
    panel_dns_edit_post 403 records "$edit_session"
    mv -T -- "$edit_work/valid-csrf" "$edit_work/records/csrf"
    for target in ns delegated host.delegated billing host.billing _acme-challenge; do
        panel_dns_edit_input "$target" A 60 192.0.2.95
        panel_dns_edit_post 422 preview "$edit_session"
    done
    panel_dns_edit_input @ NS 60 ns.provider-uat.test.
    panel_dns_edit_post 422 preview "$edit_session"
    [[ $(panel_dns_edit_ref committed) == "$base" && -z $(panel_dns_edit_ref pending) ]]
}

panel_dns_edit_records_uat() {
    local mx='20 changed.mail-uat.test.' two=$'192.0.2.41\n192.0.2.42'
    panel_dns_edit_review www A 120 "$two" 0 ''
    [[ $(<"$edit_work/apply/serial") == 0 ]]
    panel_dns_edit_answer www A ''
    cp -- "$edit_work/apply/candidate" "$edit_work/valid-candidate"
    printf '%064d' 0 >"$edit_work/apply/candidate"
    panel_dns_edit_post 403 apply "$edit_session"
    mv -T -- "$edit_work/valid-candidate" "$edit_work/apply/candidate"
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer www A $'120 192.0.2.41\n120 192.0.2.42'
    panel_dns_edit_review www AAAA 90 2001:db8::41 0 ''
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer www AAAA '90 2001:db8::41'
    panel_dns_edit_review alias CNAME 150 www.edit.panel-uat.test. 0 ''
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer alias CNAME '150 www.edit.panel-uat.test.'
    panel_dns_edit_review @ MX 180 "$mx" 60 '10 original.mail-uat.test.'
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer @ MX "180 $mx"
    panel_dns_edit_retained
    panel_dns_edit_review note TXT 75 "$edit_marker" 0 ''
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer note TXT "75 \"$edit_marker\""
    panel_dns_edit_review www A 0 '' 120 "$two"
    panel_dns_edit_apply Verified 'No secondaries configured'
    panel_dns_edit_answer www A ''
    panel_dns_edit_answer www AAAA '90 2001:db8::41'
}

panel_dns_edit_stale() {
    local base serial cli
    panel_dns_edit_review note TXT 120 obsolete 75 "$edit_marker"
    base=$(<"$edit_work/apply/base")
    serial=$(<"$edit_work/apply/serial")
    # Both edits target the same RRset and serial. The CLI publishes first.
    awk -v serial="$serial" -v owner="note.$edit_zone." \
        '$4=="SOA" {$7=serial} $1==owner && $4=="TXT" { print $1,210,"IN TXT \"operator change\""; next } {print}' \
        "$edit_dir/$base.zone" >"$edit_work/cli.zone"
    lemperctl dns zone apply "$edit_zone" "$edit_work/cli.zone" "--base=$base"
    cli=$(panel_dns_edit_ref committed)
    [[ "$cli" != "$base" && "$cli" != "$(<"$edit_work/apply/candidate")" ]]
    panel_dns_edit_post 409 apply "$edit_session"
    panel_dns_edit_answer note TXT '210 "operator change"'
    panel_dns_edit_review note TXT 105 renewed 210 'operator change'
    panel_dns_grant "$edit_zone" "$edit_id" 3
    panel_dns_edit_post '403 409' apply "$edit_session"
    "$panel_publisher"
    panel_dns_request 200 "$tenant_host" "$edit_session" /dns
    [[ $(panel_dns_xpath "count(//form[@action='/dns/records'])") == 0 && $(panel_dns_edit_ref committed) == "$cli" ]]
    panel_dns_edit_answer note TXT '210 "operator change"'
    panel_dns_grant "$edit_zone" "$edit_id" 4 edit
    "$panel_publisher"
    panel_dns_edit_post 409 apply "$edit_session"
}

panel_dns_edit_secondary_config() {
    local dns_external="$edit_zone"
    panel_dns_responder_config edit-secondary "$edit_secondary" "$1" "$dns_ipv4" "$dns_mail"
}

panel_dns_edit_secondaries() {
    local base serial
    base=$(panel_dns_edit_ref committed)
    serial=$(awk '$4=="SOA" {print $7}' "$edit_dir/$base.zone")
    panel_dns_edit_secondary_config "$serial"
    systemd-run --quiet --collect --property=Type=exec --unit=uat-dns-edit-secondary /usr/sbin/dnsmasq \
        --keep-in-foreground "--conf-file=$dns_work/edit-secondary.conf"
    panel_dns_edit_answer @ SOA "$serial" "$edit_secondary" +notcp
    panel_dns_edit_answer @ SOA "$serial" "$edit_secondary" +tcp
    # Keep both endpoints on loopback. Use the operator's normal Knot configuration path.
    install -d -m 0700 /etc/lemper/dns-keys
    (umask 077; set -C; openssl rand -base64 32 >"/etc/lemper/dns-keys/$edit_secondary.key")
    uat_profile_set "$config" DNS_ROLE public
    uat_profile_set "$config" DNS_TRANSFER_PEERS "\"$edit_secondary\""
    lemperctl stack install dns --yes
    panel_dns_edit_answer @ SOA "$serial"
    panel_dns_edit_review sync A 60 192.0.2.50 0 ''
    panel_dns_edit_apply Verified Unconfirmed
    panel_dns_edit_answer sync A '60 192.0.2.50'
    panel_dns_edit_answer @ SOA "$serial" "$edit_secondary"
    serial=$(<"$edit_work/apply/serial")
    panel_dns_edit_secondary_config "$serial"
    systemctl restart uat-dns-edit-secondary
    panel_dns_edit_answer @ SOA "$serial" "$edit_secondary" +notcp
    panel_dns_edit_answer @ SOA "$serial" "$edit_secondary" +tcp
    panel_dns_edit_open
    [[ $(panel_dns_xpath "count(//main//p[starts-with(normalize-space(.),'Secondaries') and contains(.,'Verified')])") == 1 ]]
}

panel_dns_edit_control_outage() (
    # The running primary still serves the reviewed base, but the publisher cannot
    # reload it. Stopping the daemon outright would fail the preflight SOA check.
    local socket=/run/knot/knot.sock
    [[ -S "$socket" && ! -e "$socket.uat" ]]
    mv -T -- "$socket" "$socket.uat"
    trap 'mv -T -- "$socket.uat" "$socket"' EXIT
    panel_dns_edit_apply Pending Unconfirmed
)

panel_dns_edit_recovery() {
    local pending serial rollback_serial
    panel_dns_edit_review sync A 90 192.0.2.51 60 192.0.2.50
    pending=$(<"$edit_work/apply/candidate")
    serial=$(<"$edit_work/apply/serial")
    panel_dns_edit_control_outage
    panel_dns_edit_answer sync A '60 192.0.2.50'
    panel_dns_edit_post 409 apply "$edit_session"
    lemperctl dns zone resume "$edit_zone"
    [[ $(panel_dns_edit_ref committed) == "$pending" && -z $(panel_dns_edit_ref pending) ]]
    panel_dns_edit_answer @ SOA "$serial"
    panel_dns_edit_answer sync A '90 192.0.2.51'
    lemperctl dns zone rollback "$edit_zone"
    rollback_serial=$(( (serial + 1) & 4294967295 ))
    [[ $(panel_dns_edit_ref previous) == "$pending" && $(panel_dns_edit_ref committed) != "$pending" &&
        -z $(panel_dns_edit_ref pending) ]]
    panel_dns_edit_answer @ SOA "$rollback_serial"
    panel_dns_edit_answer sync A '60 192.0.2.50'
    panel_dns_edit_retained
}

panel_dns_edit_cleanup() {
    local base
    base=$(panel_dns_edit_ref committed)
    panel_dns_edit_review sync A 90 192.0.2.99 60 192.0.2.50
    lemperctl dns access revoke "$edit_zone"
    panel_dns_edit_post 403 apply "$edit_session"
    [[ $(panel_dns_edit_ref committed) == "$base" && -z $(panel_dns_edit_ref pending) ]]
    panel_dns_edit_answer sync A '60 192.0.2.50'
    lemperctl dns access revoke "$dns_external"
    install -m 0600 "$dns_work/original-grants" "$dns_grants.next"
    flock -w 10 /run/lemper/operation.lock flock -w 10 "${panel_publication%/current}" mv -T -- "$dns_grants.next" "$dns_grants"
    "$panel_publisher"
    panel_dns_empty "$edit_session"
    lemperctl dns zone retire "$edit_zone" "--base=$base" --yes
    systemctl stop uat-dns-edit-secondary
    uat_profile_set "$config" DNS_ROLE local
    uat_profile_set "$config" DNS_TRANSFER_PEERS '""'
    lemperctl stack install dns --yes
    lemperctl stack stop dns
    rm -- "/etc/lemper/dns-keys/$edit_secondary.key"
    journalctl --no-pager -b -u lemper-panel-dns-edit.service -u lemper-panel@tenant.service >"$edit_work/journal"
    [[ -s /var/lib/lemper-panel-dns-edit/audit.jsonl ]]
    if grep -Fq -- "$edit_marker" /var/lib/lemper-panel-dns-edit/audit.jsonl "$edit_work/journal"; then
        printf 'A tenant TXT value appeared in DNS edit diagnostics.\n' >&2
        return 1
    fi
}

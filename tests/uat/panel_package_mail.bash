#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The signed package UAT supplies the two hosting sessions and installed mailer.

mail_work="$work/mail"
mail_state=/var/lib/lemper-panel-mail
mail_gateway_socket=/run/lemper-panel-mail/tenant.sock
mail_enrollments="$panel_inputs/enrollments.json"
mail_bindings="$panel_inputs/current-bindings.json"
mail_first_id=uat-mail-first
mail_second_id=uat-mail-second
# Each recipient is on the other tenant's enrolled site domain.
mail_first="staff@$second_site_host"
mail_second="desk@$guarded_site_host"
mail_alias="team@$panel_onboarding_domain"
mail_form="//form[@action='/mail/password']"

panel_mail_request() {
    local expected="$1" host="$2" browser="$3" path="$4" status
    shift 4
    status=$(panel_browser_request "$host" "$browser" "$path" "$mail_work/page" --max-time 60 "$@")
    cat "$mail_work/page.headers" "$mail_work/page.html" >>"$mail_work/responses"
    if [[ " $expected " != *" $status "* ]]; then
        printf 'Expected HTTP %s at %s%s, received %s.\n' "$expected" "$host" "$path" "$status" >&2
        return 1
    fi
}

panel_mail_xpath() {
    xmllint --nonet --html --xpath "$1" "$mail_work/page.html" 2>/dev/null
}

panel_mail_absent() {
    install -d -m 0700 "$mail_work"
    [[ ! -e /etc/lemper-mail/managed ]]
    if systemctl is-active --quiet dovecot || systemctl is-active --quiet postfix; then return 1; fi
    [[ -S "$mail_gateway_socket" && ! -L "$mail_gateway_socket" ]]
    systemctl is-active --quiet lemper-panel-mail.socket
    panel_mail_request 303 "$tenant_host" mail-anonymous /mail
    panel_mail_request 404 "$admin_host" admin-session /mail
    panel_mail_request 404 "$admin_host" admin-session /mail/password --data '' --header "Origin: https://$admin_host"
    panel_mail_view tenant-session '' "$mail_first" no 0
    [[ $(panel_mail_xpath "count(//main/h1)") == 1 ]]
    systemctl is-active --quiet lemper-panel-mail.service
}

panel_mail_cli() {
    if ! lemperctl mail "$@" >>"$mail_work/cli-output" 2>&1; then
        printf 'Installed mail CLI failed during %s %s.\n' "$1" "$2" >&2
        return 1
    fi
}

panel_mail_incarnation() {
    local value
    value=$(awk -F '\t' -v address="$1" '$1 == address && NF == 2 {print $2}' /etc/lemper-mail/current/mailbox-ids)
    [[ "$value" =~ ^[0-9a-f]{32}$ ]] || return 1
    printf '%s' "$value"
}

panel_mail_install_input() {
    install -m 0600 -- "$1" "$2.next"
    mv -T -- "$2.next" "$2"
}

panel_mail_view() {
    local browser="$1" visible="$2" hidden="$3" alias="$4" forms="$5" rows='//main/section[h2]'
    panel_mail_request 200 "$tenant_host" "$browser" /mail
    if [[ -n "$visible" ]]; then
        [[ $(panel_mail_xpath "count($rows)") == 1 && $(panel_mail_xpath "normalize-space($rows/h2)") == "$visible" ]]
    else
        [[ $(panel_mail_xpath "count($rows)") == 0 ]]
    fi
    if grep -Fq -e "$hidden" -e "$panel_onboarding_mailbox" -- "$mail_work/page.html"; then return 1; fi
    if [[ "$alias" == yes ]]; then
        grep -Fq -- "$mail_alias" "$mail_work/page.html"
    elif grep -Fq -- "$mail_alias" "$mail_work/page.html"; then
        return 1
    fi
    [[ $(panel_mail_xpath "count($mail_form)") == "$forms" ]]
}

panel_mail_verifier_patterns() {
    # Match just these disposable accounts' raw crypt checksums, with or without a scheme/salt prefix.
    awk -F '\t' -v first="$mail_first" -v second="$mail_second" '
        $1 == first || $1 == second {
            n=split($2, parts, /[$]/); if (n < 4 || length(parts[n]) != 86) exit 1
            print parts[n]; found++
        }
        END {if (found != 2) exit 1}' /etc/lemper-mail/current/accounts >>"$mail_work/secret-patterns"
}

panel_mail_fixtures() {
    local label first_inc second_inc
    systemctl is-active --quiet dovecot
    systemctl is-active --quiet postfix
    [[ -f /etc/lemper-mail/managed ]]
    for label in first second rotated rejected recreated; do
        openssl rand -hex 24 >"$mail_work/random"
        cat "$mail_work/random" >>"$mail_work/secret-patterns"
        if [[ "$label" == rotated ]]; then
            # Exercise the SHA512-CRYPT byte limit, form metacharacters and preserved whitespace over IMAP.
            printf '  +&é%%%0454d%s  ' 0 "$(<"$mail_work/random")" >"$mail_work/$label.password"
            [[ $(stat -c %s "$mail_work/$label.password") == 511 ]]
        else
            tr -d '\n' <"$mail_work/random" >"$mail_work/$label.password"
        fi
        sha256sum "$mail_work/$label.password" | cut -d' ' -f1 >>"$mail_work/secret-patterns"
    done
    panel_mail_cli domain add "$second_site_host"
    panel_mail_cli domain add "$guarded_site_host"
    panel_mail_cli account add "$mail_first" --password-file "$mail_work/first.password"
    panel_mail_cli account add "$mail_second" --password-file "$mail_work/second.password"
    panel_mail_verifier_patterns
    panel_mail_cli alias add "$mail_alias" "$mail_first"
    first_inc=$(panel_mail_incarnation "$mail_first")
    second_inc=$(panel_mail_incarnation "$mail_second")
    [[ "$first_inc" != "$second_inc" ]]

    cp -- "$mail_enrollments" "$mail_work/original-enrollments"
    cp -- "$mail_bindings" "$mail_work/original-bindings"
    jq --arg first "$mail_first" --arg second "$mail_second" --arg first_id "$mail_first_id" \
        --arg second_id "$mail_second_id" --arg owner "$tenant_subject" --arg other "$second_subject" '
        def grant($id; $key; $owner):
            {$id, $key, $owner, kind:"mailbox", generation:1, actions:["mailbox.read","mailbox.password.rotate"]};
        .resources += [grant($first_id; $first; $owner), grant($second_id; $second; $other)]' \
        "$mail_enrollments" >"$mail_work/enrolled"
    panel_mail_install_input "$mail_work/enrolled" "$mail_enrollments"
    "$panel_publisher"
    panel_mail_view tenant-session '' "$mail_first" no 0
    panel_mail_view second-session '' "$mail_second" no 0

    jq --arg first "$mail_first" --arg second "$mail_second" --arg first_id "$mail_first_id" \
        --arg second_id "$mail_second_id" --arg owner "$tenant_subject" --arg other "$second_subject" \
        --arg first_inc "$first_inc" --arg second_inc "$second_inc" '
        def bind($id; $key; $owner; $incarnation): {$id, $key, $owner, $incarnation, kind:"mailbox"};
        .resources += [bind($first_id; $first; $owner; $first_inc), bind($second_id; $second; $other; $second_inc)]' \
        "$mail_bindings" >"$mail_work/bound"
    panel_mail_install_input "$mail_work/bound" "$mail_bindings"
    "$panel_publisher"
    panel_mail_view tenant-session "$mail_first" "$mail_second" yes 1
    panel_mail_view second-session "$mail_second" "$mail_first" no 1
}

panel_mail_alias_move() {
    # No republication or new browser sessions between the CLI edit and these reads.
    panel_mail_cli alias edit "$mail_alias" "$mail_second"
    panel_mail_view tenant-session "$mail_first" "$mail_second" no 1
    panel_mail_view second-session "$mail_second" "$mail_first" yes 1
}

panel_mail_review() {
    local label="$1" browser="$2" id="$3" field form="${mail_form}[.//input[@name='mailbox' and @value='$3']]"
    panel_mail_request 200 "$tenant_host" "$browser" /mail
    [[ $(panel_mail_xpath "count($form)") == 1 && $(panel_mail_xpath "count($form//*[@name])") == 6 ]]
    [[ $(panel_mail_xpath "count($form//input[@name='password' and @type='password'])") == 1 ]]
    install -d -m 0700 "$mail_work/$label"
    for field in csrf mailbox generation revision request_id; do
        panel_mail_xpath "string($form//input[@name='$field']/@value)" | tr -d '\n' >"$mail_work/$label/$field"
        [[ -s "$mail_work/$label/$field" ]]
    done
    [[ $(<"$mail_work/$label/mailbox") == "$id" && $(<"$mail_work/$label/generation") == 1 &&
        $(<"$mail_work/$label/revision") =~ ^[0-9a-f]{64}$ && $(<"$mail_work/$label/request_id") =~ ^[0-9a-f]{32}$ ]]
}

panel_mail_post() {
    local expected="$1" browser="$2" form="$mail_work/$3" secret="$4" origin="$5" csrf="$mail_work/$6/csrf" field
    shift 6
    local data=(--data-urlencode "csrf@$csrf" --data-urlencode "password@$mail_work/$secret.password")
    for field in mailbox generation revision request_id; do data+=(--data-urlencode "$field@$form/$field"); done
    if [[ -n "$origin" ]]; then data+=(--header "Origin: https://$origin"); fi
    panel_mail_request "$expected" "$tenant_host" "$browser" /mail/password "${data[@]}" "$@"
}

panel_mail_authorization() {
    local field
    panel_mail_review first-form tenant-session "$mail_first_id"
    panel_mail_review second-form second-session "$mail_second_id"
    panel_mail_post 403 tenant-session first-form rejected "$admin_host" first-form
    panel_mail_post 403 tenant-session first-form rejected '' first-form
    for field in "subject=$second_subject" "address=$mail_second" "target=$mail_alias"; do
        panel_mail_post 400 tenant-session first-form rejected "$tenant_host" first-form --data-urlencode "$field"
    done
    # Supply the first session's CSRF cookie and matching form token with the second's real session and valid target.
    awk -F '\t' 'FNR==NR {if ($6 == "__Host-lemper-tenant-csrf") cookie=$0; next}
        $6 == "__Host-lemper-tenant-csrf" {print cookie; count++; next} {print}
        END {exit !length(cookie) || count != 1}' "$work/tenant-session.cookies" "$work/second-session.cookies" \
        >"$work/mail-mixed.cookies"
    panel_mail_post 403 mail-mixed second-form rejected "$tenant_host" first-form
    # The first subject has a valid CSRF token; the mailbox and review belong to its sibling.
    panel_mail_post 403 tenant-session second-form rejected "$tenant_host" first-form
    cp -r -- "$mail_work/first-form" "$mail_work/unknown"
    printf 'uat-nonexistent-mailbox' >"$mail_work/unknown/mailbox"
    panel_mail_post 403 tenant-session unknown rejected "$tenant_host" first-form

    jq --arg id "$mail_second_id" '(.resources[] | select(.id == $id) | .actions) = ["mailbox.read"]' \
        "$mail_work/enrolled" >"$mail_work/read-only"
    panel_mail_install_input "$mail_work/read-only" "$mail_enrollments"
    panel_mail_post 403 second-session second-form rejected "$tenant_host" second-form
    "$panel_publisher"
    panel_mail_view second-session "$mail_second" "$mail_first" yes 0
}

panel_mail_imap() {
    local expected="$1" address="$2" host="$panel_onboarding_mailhost" password rc=0
    password=$(<"$mail_work/$3.password")
    password="${password//\\/\\\\}"
    password="${password//\"/\\\"}"
    # curl reads its quoted user option on stdin. Status 67 specifically means login was denied.
    printf 'user = "%s:%s"\n' "$address" "$password" |
        curl "${curl_args[@]}" --max-time 25 --config - --resolve "$host:993:127.0.0.1" \
            --cacert "/etc/letsencrypt/live/$host/fullchain.pem" --output /dev/null "imaps://$host/INBOX" \
            2>/dev/null || rc=$?
    case "$expected:$rc" in
        allowed:0|denied:67) return 0 ;;
    esac
    printf 'IMAP probe for %s returned curl status %s (expected %s).\n' "$address" "$rc" "$expected" >&2
    return 1
}

panel_mail_rotate() {
    panel_mail_imap allowed "$mail_first" first
    panel_mail_imap allowed "$mail_second" second
    panel_mail_review apply tenant-session "$mail_first_id"
    readlink -- /etc/lemper-mail/current >"$mail_work/previous"
    panel_mail_post 200 tenant-session apply rotated "$tenant_host" apply
    grep -Fqf "$mail_work/apply/request_id" "$mail_work/page.html"
    readlink -- /etc/lemper-mail/current >"$mail_work/candidate"
    panel_mail_verifier_patterns
    panel_mail_imap denied "$mail_first" first
    panel_mail_imap allowed "$mail_first" rotated
    panel_mail_imap allowed "$mail_second" second
    panel_mail_imap denied "$mail_second" rotated
}

panel_mail_withdrawal() {
    local old_inc new_inc
    panel_mail_review stale tenant-session "$mail_first_id"
    panel_mail_cli account edit "$mail_first" --disable
    panel_mail_view tenant-session '' "$mail_first" no 0
    panel_mail_post '403 409' tenant-session stale rejected "$tenant_host" stale
    panel_mail_cli account edit "$mail_first" --enable
    panel_mail_review revoked tenant-session "$mail_first_id"
    panel_mail_review no-read tenant-session "$mail_first_id"
    jq --arg id "$mail_first_id" '.resources |= map(select(.id != $id))' "$mail_work/read-only" >"$mail_work/revoked.json"
    panel_mail_install_input "$mail_work/revoked.json" "$mail_enrollments"
    panel_mail_post 403 tenant-session revoked rejected "$tenant_host" revoked
    panel_mail_view tenant-session '' "$mail_first" no 0
    # A stale published review must also fail when the live enrollment lacks the prerequisite read action.
    jq --arg id "$mail_first_id" '(.resources[] | select(.id == $id) | .actions) = ["mailbox.password.rotate"]' \
        "$mail_work/read-only" >"$mail_work/rotate-only"
    panel_mail_install_input "$mail_work/rotate-only" "$mail_enrollments"
    panel_mail_post 403 tenant-session no-read rejected "$tenant_host" no-read
    panel_mail_install_input "$mail_work/read-only" "$mail_enrollments"

    panel_mail_review unbound tenant-session "$mail_first_id"
    jq --arg id "$mail_first_id" --arg other "$second_subject" '(.resources[] | select(.id == $id) | .owner) = $other' \
        "$mail_work/bound" >"$mail_work/wrong-owner"
    panel_mail_install_input "$mail_work/wrong-owner" "$mail_bindings"
    panel_mail_post 403 tenant-session unbound rejected "$tenant_host" unbound
    panel_mail_view tenant-session '' "$mail_first" no 0
    panel_mail_view second-session "$mail_second" "$mail_first" yes 0
    panel_mail_install_input "$mail_work/bound" "$mail_bindings"

    panel_mail_imap allowed "$mail_first" rotated
    panel_mail_review deleted tenant-session "$mail_first_id"
    old_inc=$(panel_mail_incarnation "$mail_first")
    panel_mail_cli account delete "$mail_first" --yes
    panel_mail_cli account add "$mail_first" --password-file "$mail_work/recreated.password"
    panel_mail_verifier_patterns
    new_inc=$(panel_mail_incarnation "$mail_first")
    [[ "$old_inc" != "$new_inc" ]]
    panel_mail_view tenant-session '' "$mail_first" no 0
    panel_mail_post '403 409' tenant-session deleted rejected "$tenant_host" deleted
    "$panel_publisher"
    panel_mail_view tenant-session '' "$mail_first" no 0
    jq --arg id "$mail_first_id" --arg inc "$new_inc" '(.resources[] | select(.id == $id) | .incarnation) = $inc' \
        "$mail_work/bound" >"$mail_work/rebound"
    panel_mail_install_input "$mail_work/rebound" "$mail_bindings"
    jq --arg id "$mail_first_id" '(.resources[] | select(.id == $id) | .generation) += 1' \
        "$mail_work/read-only" >"$mail_work/reenrolled"
    panel_mail_install_input "$mail_work/reenrolled" "$mail_enrollments"
    "$panel_publisher"
    panel_mail_view tenant-session "$mail_first" "$mail_second" no 1
    [[ $(panel_mail_xpath "string($mail_form//input[@name='generation']/@value)") == 2 ]]
    panel_mail_post '403 409' tenant-session deleted rejected "$tenant_host" deleted
    panel_mail_imap allowed "$mail_first" recreated
    panel_mail_imap allowed "$mail_second" second
}

panel_mail_audit() {
    local status=0 receipt
    [[ -d "$mail_state" && ! -L "$mail_state" && $(stat -c '%u:%a' "$mail_state") == 0:700 ]]
    [[ -z $(find "$mail_state" -type f \( ! -uid 0 -o -perm /077 \) -print -quit) ]]
    receipt=$(find "$mail_state" -type f -name "$mail_first_id.json")
    [[ -f "$receipt" ]]
    # Every receipt value can be reconstructed from the non-secret form fields and observed mail generations.
    jq -e --arg subject "$tenant_subject" --arg mailbox "$mail_first_id" --arg address "$mail_first" \
        --rawfile revision "$mail_work/apply/revision" --rawfile request_id "$mail_work/apply/request_id" \
        --arg previous "$(<"$mail_work/previous")" --arg candidate "$(<"$mail_work/candidate")" '
        . == {review:{$subject,$mailbox,generation:1,$revision,$request_id},$address,$previous,$candidate,state:"applied"}' \
        "$receipt" >/dev/null || return 1
    journalctl --no-pager -b -u 'lemper-panel-mail.*' -u 'lemper-panel@*' -u 'dovecot*' -u 'postfix*' \
        >"$mail_work/journal"
    # Match the random substrate even if a response escaped or trimmed the surrounding punctuation.
    grep -raFq -f "$mail_work/secret-patterns" -- \
        "$mail_state" "$mail_work/responses" "$mail_work/cli-output" "$mail_work/journal" "$logs" || status=$?
    if [[ "$status" != 1 ]]; then
        printf 'The mailbox secrecy check found credential material or could not read its destinations.\n' >&2
        return 1
    fi
    panel_mail_install_input "$mail_work/original-enrollments" "$mail_enrollments"
    panel_mail_install_input "$mail_work/original-bindings" "$mail_bindings"
    "$panel_publisher"
}

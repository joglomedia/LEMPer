#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The installed package UAT supplies the two live accounts and site fixtures.

status_receipts=/var/lib/lemper-panel-site-backups
status_fixture="$work/site-status"
status_enrollment="$panel_inputs/enrollments.json"
status_bindings="$panel_inputs/current-bindings.json"
status_peer_record="/etc/lemper/sites/$unenrolled_site_host.conf"
status_first_record="/etc/lemper/sites/$first_site_host.conf"
status_peer_nginx="/etc/nginx/sites-available/$unenrolled_site_host.conf"
status_archived=uat-archived-only.txt

# Compare the selected row in the operator publication and the same site's authenticated HTTPS view.
panel_status_expect() {
    local subject="$1" browser="$2" site="$3" database="$4" backup="$5"
    local db_label="//main//dt[normalize-space(.)='Assigned database']"
    local backup_label="//main//dt[normalize-space(.)='Last verified site backup']"
    local times=null field seconds datetime visible index=0
    if [[ "$backup" == verified ]]; then
        times=$(jq -ce '{backed_up_at,verified_at,restorable:true,recovery_points}' "$status_receipts/$site.json")
    fi
    jq -e --arg site "$site" --arg db "$database" --arg backup "$backup" --argjson times "$times" \
        --slurpfile snapshot "$panel_publication/tenant/$subject.json" '
        ($snapshot[0].grants[] | select(.id == $site and .kind == "site")) as $grant
        | [.sites[] | select(.id == $site)] | select(length == 1) | .[0]
        | .generation == $grant.generation and ($grant.actions | index("site.read") != null)
          and (($grant.actions | index("site.database.read") != null) == ($db != "hidden"))
          and (($grant.actions | index("site.backup.read") != null) == ($backup != "hidden"))
          and (del(.id,.runtime,.generation) ==
            ((if $db == "hidden" then {} elif $db == "Unavailable" then {database:null} else {database:$db} end)
             + (if $backup == "hidden" then {} else {backup:$times} end)))
    ' "$panel_publication/tenant/$subject.dashboard.json" >/dev/null

    panel_admin_expect_status 200 "$tenant_host" "$browser" "/sites?site=$site"
    if [[ "$database" == hidden ]]; then
        panel_admin_expect_xpath "not($db_label)" 'ungranted database'
    else
        panel_admin_expect_xpath "$db_label/following-sibling::dd[1][normalize-space(.)='$database']" 'assigned database'
    fi
    case "$backup" in
        hidden) panel_admin_expect_xpath "not($backup_label)" 'ungranted backup' ;;
        Unavailable)
            panel_admin_expect_xpath "$backup_label/following-sibling::dd[1][normalize-space(.)='Unavailable']" 'unavailable backup' ;;
        verified)
            for field in backed_up_at verified_at; do
                index=$((index + 1))
                seconds=$(jq -er --arg field "$field" '.[$field]' <<< "$times")
                datetime=$(date -u -d "@$seconds" '+%FT%TZ')
                visible=$(date -u -d "@$seconds" '+%F %T UTC')
                panel_admin_expect_xpath "$backup_label/following-sibling::dd[1]/time[$index][@datetime='$datetime' and normalize-space(.)='$visible']" "$field"
            done
            ;;
    esac
    panel_admin_expect_xpath 'not(//a[contains(@href,"backup") or contains(@href,"restore") or starts-with(@href,"/download")]
        or //form[contains(@action,"backup") or contains(@action,"restore") or contains(@action,"download")])' 'metadata-only site view'
}

panel_status_peer_owner() {
    # The other tenant's ordinary site sits below its writable home. Reuse the
    # admin fixture's marked site under /var/www for the second backup source.
    chown -- "$1" "$unenrolled_site_root"
    panel_file_site_record "$unenrolled_site_host" "$1" "$unenrolled_site_root" ''
    uat_profile_set "$status_peer_record" DATABASE "$2"
    panel_file_vhost "$unenrolled_site_host" "$1" "$unenrolled_site_root" 8.4
    nginx -t
    systemctl reload nginx
}

panel_status_fixtures() {
    local subject
    install -d -m 0700 "$status_fixture"
    cp -p -- "$status_enrollment" "$status_bindings" "$status_fixture/"
    cp -p -- "$status_first_record" "$status_fixture/first.conf"
    cp -p -- "$status_peer_record" "$status_fixture/peer.conf"
    cp -p -- "$status_peer_nginx" "$status_fixture/nginx.conf"
    for subject in "$tenant_subject" "$second_subject"; do
        cp -- "$panel_publication/tenant/$subject.json" "$status_fixture/$subject.grants"
    done
    [[ ! -e "$status_receipts/first-site.json" && ! -e "$status_receipts/status-peer.json" ]]
    panel_status_expect "$tenant_subject" tenant-session first-site hidden hidden
    panel_status_peer_owner "$second_fixture_user" ''
    uat_profile_set "$status_first_record" DATABASE app_statusfirst

    jq -n --arg host "$unenrolled_site_host" --arg root "$unenrolled_site_root" --arg owner "$second_subject" \
        '{id:"status-peer",kind:"site",key:$host,root:$root,owner:$owner}' >"$status_fixture/peer.json"
    jq --slurpfile peer "$status_fixture/peer.json" '
        ["site.database.read","site.backup.read"] as $actions
        | (.resources[] | select(.id == "first-site")) |= (.generation += 1 | .actions += $actions)
        | .resources += [($peer[0] + {generation:1,actions:(["site.read"] + $actions)})]
    ' "$status_enrollment" >"$status_enrollment.next"
    jq --slurpfile peer "$status_fixture/peer.json" '.resources += $peer' "$status_bindings" >"$status_bindings.next"
    mv -T -- "$status_enrollment.next" "$status_enrollment"
    mv -T -- "$status_bindings.next" "$status_bindings"
    "$panel_publisher"
    panel_status_expect "$tenant_subject" tenant-session first-site app_statusfirst Unavailable
    panel_status_expect "$second_subject" second-session status-peer Unavailable Unavailable
    panel_status_expect "$second_subject" second-session second-site hidden hidden
}

panel_status_receipt() {
    local id="$1" owner="$2" domain="$3" root="$4" login="$5" generation="$6" seconds="$7" snapshot="$8"
    local file="$status_receipts/$id.json"
    [[ -f "$file" && ! -L "$file" && $(stat -c '%u:%g:%a:%h' -- "$file") == 0:0:600:1 ]]
    jq -e --arg id "$id" --arg owner "$owner" --arg domain "$domain" --arg root "$root" --arg login "$login" \
        --argjson uid "$(id -u "$login")" --argjson generation "$generation" --argjson seconds "$seconds" \
        --arg snapshot "$snapshot" '
        keys == ["backed_up_at","binding","recovery_points","snapshot","verified_at","version"] and .version == 3
        and (.binding | .site == $id and .subject == $owner and .domain == $domain and .root == $root
             and .login == $login and .uid == $uid and .generation == $generation)
        and .backed_up_at == $seconds and .backed_up_at > 0
        and .snapshot == $snapshot and .recovery_points == [{snapshot:$snapshot,backed_up_at:.backed_up_at,verified_at:.verified_at}]
        and (.verified_at | type == "number" and floor == . and . <= now) and .verified_at >= .backed_up_at
    ' "$file" >/dev/null
}

panel_status_private() {
    local subject="$1" name="$2" database="$3"
    if grep -Fq -e "$name" -e "$database" -e "$first_site_root" -e "$unenrolled_site_root" -e "$second_site_root" \
        -e "$status_archived" -e "$status_receipts" -e /var/backups/lemper/data \
        -- "$work/account.html" "$panel_publication/tenant/$subject.dashboard.json" "$panel_publication/tenant/$subject.json"; then
        printf 'Tenant publication or site response contained private backup or peer data.\n' >&2
        return 1
    fi
}

panel_status_shared_backup() {
    local id seconds generation
    local RESTIC_REPOSITORY=/var/backups/lemper/data RESTIC_PASSWORD_FILE=/etc/lemper/restic.pass
    export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE
    [[ ! -e "$RESTIC_REPOSITORY" && ! -e "$RESTIC_PASSWORD_FILE" && ! -e "$first_site_root/$status_archived" ]]
    lemperctl stack install restic --yes
    dpkg-query -W -f='${Status}\n' restic | grep -Fxq 'install ok installed'
    uat_profile_set "$status_peer_record" DATABASE app_statuspeer
    printf 'Archived-only UAT file\n' >"$status_fixture/archive-payload"
    install -o "$fixture_user" -m 0644 "$status_fixture/archive-payload" "$first_site_root/$status_archived"
    lemperctl data backup-sites first-site status-peer
    restic snapshots --json >"$status_fixture/snapshots.json"
    id=$(jq -er --arg first "$first_site_root" --arg peer "$unenrolled_site_root" '
        select(length == 1) | .[0] | select((.paths | sort) == ([$first,$peer] | sort)) | .id | select(test("^[0-9a-f]{64}$"))
    ' "$status_fixture/snapshots.json")
    seconds=$(date -u -d "$(jq -er '.[0].time' "$status_fixture/snapshots.json")" +%s)
    restic ls --json "$id" | jq -es --arg file "$first_site_root/$status_archived" 'any(.[]; .path == $file and .type == "file")' >/dev/null
    rm -- "$first_site_root/$status_archived"
    [[ -d "$status_receipts" && ! -L "$status_receipts" && $(stat -c '%u:%g:%a' -- "$status_receipts") == 0:0:700 ]]
    generation=$(jq -er '.resources[] | select(.id == "first-site") | .generation' "$status_enrollment")
    panel_status_receipt first-site "$tenant_subject" "$first_site_host" "$first_site_root" "$fixture_user" "$generation" "$seconds" "$id"
    panel_status_receipt status-peer "$second_subject" "$unenrolled_site_host" "$unenrolled_site_root" "$second_fixture_user" 1 "$seconds" "$id"
    cp -p -- "$status_receipts/status-peer.json" "$status_fixture/original-receipt.json"
    "$panel_publisher"
    panel_status_expect "$tenant_subject" tenant-session first-site app_statusfirst verified
    panel_status_private "$tenant_subject" "$unenrolled_site_host" app_statuspeer
    panel_status_expect "$second_subject" second-session status-peer app_statuspeer verified
    panel_status_private "$second_subject" "$first_site_host" app_statusfirst
    panel_admin_expect_status 403 "$tenant_host" second-session '/sites?site=first-site'
    panel_status_private "$second_subject" "$first_site_host" app_statusfirst
    panel_admin_expect_status 403 "$tenant_host" tenant-session '/sites?site=status-peer'
    panel_status_private "$tenant_subject" "$unenrolled_site_host" app_statuspeer
    panel_admin_expect_status 200 "$tenant_host" tenant-session "/download?site=first-site&generation=$generation&path=index.html"
    cmp -- "$work/first-payload" "$work/account.html"
    panel_admin_expect_status 403 "$tenant_host" tenant-session "/download?site=first-site&generation=$generation&path=$status_archived"
}

panel_status_reassign() {
    local id dashboard="$panel_publication/tenant/$tenant_subject.dashboard.json"
    id=$(jq -er '.[0].id' "$status_fixture/snapshots.json")
    cp -p -- "$dashboard" "$status_fixture/before-revocation.dashboard.json"
    jq '(.resources[] | select(.id == "first-site")) |= (.actions -= ["site.database.read"] | .generation += 1)
        | (.resources[] | select(.id == "status-peer")) |= (.actions -= ["site.backup.read"] | .generation += 1)
    ' "$status_enrollment" >"$status_enrollment.next"
    mv -T -- "$status_enrollment.next" "$status_enrollment"
    "$panel_publisher"
    panel_status_expect "$tenant_subject" tenant-session first-site hidden Unavailable
    panel_status_expect "$second_subject" second-session status-peer app_statuspeer hidden

    # Keep the current grant and replay the real companion from the previous generation.
    cp -p -- "$status_fixture/before-revocation.dashboard.json" "$dashboard.next"
    mv -T -- "$dashboard.next" "$dashboard"
    panel_admin_expect_status 403 "$tenant_host" tenant-session '/sites?site=first-site'
    panel_admin_expect_xpath 'not(//main//time or //main//dt)' 'stale site dashboard'
    if grep -Fq app_statusfirst "$work/account.html"; then return 1; fi

    panel_status_peer_owner "$fixture_user" app_statusmoved
    jq --arg owner "$tenant_subject" '(.resources[] | select(.id == "status-peer")) |=
        (.owner = $owner | .generation += 1 | .actions += ["site.backup.read"])' "$status_enrollment" >"$status_enrollment.next"
    jq --arg owner "$tenant_subject" '(.resources[] | select(.id == "status-peer")).owner = $owner' \
        "$status_bindings" >"$status_bindings.next"
    mv -T -- "$status_enrollment.next" "$status_enrollment"
    mv -T -- "$status_bindings.next" "$status_bindings"
    "$panel_publisher"
    cmp -- "$status_receipts/status-peer.json" "$status_fixture/original-receipt.json"
    panel_status_expect "$tenant_subject" tenant-session status-peer app_statusmoved Unavailable
    panel_admin_expect_status 403 "$tenant_host" second-session '/sites?site=status-peer'
    panel_status_private "$second_subject" "$unenrolled_site_host" app_statusmoved
    panel_status_expect "$second_subject" second-session second-site hidden hidden
}

panel_status_cleanup() {
    local subject
    cp -p -- "$status_fixture/first.conf" "$status_first_record"
    cp -p -- "$status_fixture/peer.conf" "$status_peer_record"
    cp -p -- "$status_fixture/nginx.conf" "$status_peer_nginx"
    cp -p -- "$status_fixture/enrollments.json" "$status_enrollment"
    cp -p -- "$status_fixture/current-bindings.json" "$status_bindings"
    rm -- "$status_receipts/first-site.json" "$status_receipts/status-peer.json"
    nginx -t
    systemctl reload nginx
    "$panel_publisher"
    for subject in "$tenant_subject" "$second_subject"; do
        cmp -- "$status_fixture/$subject.grants" "$panel_publication/tenant/$subject.json"
    done
    panel_status_expect "$tenant_subject" tenant-session first-site hidden hidden
    panel_admin_expect_status 403 "$tenant_host" tenant-session '/sites?site=status-peer'
}

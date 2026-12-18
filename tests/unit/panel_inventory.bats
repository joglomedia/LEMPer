#!/usr/bin/env bats

setup() {
    local base="$BATS_TEST_DIRNAME/../.."
    fixtures="$base/panel/internal/inventory/testdata"
    enrollment="$fixtures/enrollments.json"
    observed="$fixtures/observed.json"
    changed="$BATS_TEST_TMPDIR/changed.json"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    lemper_load_module services/panel/inventory
}

@test "Bash produces the same private per-subject documents consumed by Go" {
    local subject
    for subject in person-01 person-02 person-03; do
        run lemper_panel_inventory "$enrollment" "$observed" "$subject"
        [ "$status" -eq 0 ]
        jq -e --arg subject "$subject" --slurpfile expected "$fixtures/expected.json" \
            '. == $expected[0][$subject]' <<< "$output"
    done
}

@test "unknown subjects, deleted accounts, changed UIDs and reused login/UID pairs have no snapshot" {
    local change
    run lemper_panel_inventory "$enrollment" "$observed" absent
    [ "$status" -ne 0 ]
    for change in 'del(.identities[1])' '.identities[1].uid += 10' '.identities[1].subject = "replacement"'; do
        jq "$change" "$observed" > "$changed"
        run lemper_panel_inventory "$enrollment" "$changed" person-02
        [ "$status" -ne 0 ]
    done
}

@test "site and app grants require current resource incarnation, root UID and owner" {
    local change
    for change in '.resources[1].id = "replacement"' '.resources[1].root_uid = 1203' \
        '.resources[1].owner = "unknown"' 'del(.resources[1].root)' '.resources[1].root = "/"' \
        '.resources[1].root = "/home/alice"'; do
        jq "$change" "$observed" > "$changed"
        run lemper_panel_inventory "$enrollment" "$changed" person-02
        [ "$status" -eq 0 ]
        jq -e 'all(.grants[]; .id != "res-02") and any(.grants[]; .id == "res-03")' <<< "$output"
    done
}

@test "reassignment requires a matching enrollment and revocation removes the resource immediately" {
    jq '(.resources[] | select(.id == "res-08")).owner = "person-02"' "$observed" > "$changed"
    local subject
    for subject in person-02 person-03; do
        run lemper_panel_inventory "$enrollment" "$changed" "$subject"
        [ "$status" -eq 0 ]
        jq -e 'all(.grants[]; .id != "res-08")' <<< "$output"
    done
    jq '(.resources[] | select(.id == "res-08")) |= (.owner = "person-02" | .generation += 1)' \
        "$enrollment" > "$BATS_TEST_TMPDIR/new-owner.json"
    run lemper_panel_inventory "$BATS_TEST_TMPDIR/new-owner.json" "$changed" person-02
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .id == "res-08" and .generation == 5)' <<< "$output"

    jq '.resources[1].actions = [] | .resources[1].generation += 1' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-02
    [ "$status" -eq 0 ]
    jq -e 'all(.grants[]; .id != "res-02")' <<< "$output"
}

@test "an independently owned nested root withholds file access while keeping site metadata" {
    jq '.resources[3].root = (.resources[1].root + "/shop")' "$observed" > "$changed"
    run lemper_panel_inventory "$enrollment" "$changed" person-02
    [ "$status" -eq 0 ]
    jq -e '.grants[] | select(.id == "res-02") | .actions == ["site.read"]' <<< "$output"
}

@test "write projection requires a complete site grant and current workspace evidence" {
    local approved="$BATS_TEST_TMPDIR/write-enrollment.json" live="$BATS_TEST_TMPDIR/write-observations.json" action
    jq '.resources[1] |= (.root += "/public" | .actions += ["files.write"])' "$enrollment" > "$approved"
    jq '.resources[1] |= (.root += "/public" | .workspace = {ino:"9223372036854775809",private_ino:"42"})' \
        "$observed" > "$live"
    run lemper_panel_inventory "$approved" "$live" person-02
    [ "$status" -eq 0 ]
    jq -e '.grants[] | select(.id == "res-02") | keys == ["actions","generation","id","kind","name"]
        and .actions == ["site.read","files.list","files.download","files.write"]' <<< "$output"

    for action in site.read files.list files.download; do
        # shellcheck disable=SC2016 # The expression expands jq's action argument.
        jq --arg action "$action" '.resources[1].actions -= [$action]' "$approved" > "$changed"
        run lemper_panel_inventory "$changed" "$live" person-02
        [ "$status" -eq 0 ]
        jq -e '.grants[] | select(.id == "res-02") | (.actions | index("files.write")) == null' <<< "$output"
    done

    local change
    for change in 'del(.resources[1].workspace)' '.resources[1].workspace.private_ino = "0"' \
        '.resources[1].workspace.ino = "18446744073709551616"' \
        '.resources[1].workspace.private_ino = .resources[1].workspace.ino' \
        '.resources[3].root = (.resources[1].root | rtrimstr("/public") + "/private")'; do
        jq "$change" "$live" > "$changed"
        run lemper_panel_inventory "$approved" "$changed" person-02
        [ "$status" -eq 0 ]
        jq -e '.grants[] | select(.id == "res-02") | .actions == ["site.read","files.list","files.download"]' <<< "$output"
    done
}

@test "non-site grants cannot opt in to file writes" {
    jq '(.resources[] | select(.kind == "app")).actions += ["files.write"]' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-03
    [ "$status" -ne 0 ]
}

@test "site status and deployment actions require an explicit site read on the same resource" {
    local action
    for action in site.database.read site.database.create site.database.rotate site.database.delete site.database.login.delete site.database.export site.database.download site.database.restore site.backup.read site.app.deploy; do
        jq --arg action "$action" '.resources[1].actions += [$action]' "$enrollment" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" person-02
        [ "$status" -eq 0 ]
        jq -e --arg action "$action" 'any(.grants[]; .id == "res-02" and (.actions | index($action) != null))
            and all(.grants[]; (has("database") or has("backup")) | not)' <<< "$output"
        jq --arg action "$action" '.resources[1].actions = [$action]' "$enrollment" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" person-02
        [ "$status" -ne 0 ]
        jq --arg action "$action" '(.resources[] | select(.kind == "mailbox")).actions += ["site.read",$action]' \
            "$enrollment" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" person-02
        [ "$status" -ne 0 ]
    done
}

@test "backup restore requires site read and backup read on the same site" {
    jq '.resources[1].actions += ["site.backup.read","site.backup.restore"]' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-02
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .id == "res-02" and (.actions | index("site.backup.restore") != null))' <<< "$output"

    jq '.resources[1].actions = ["site.read","site.backup.restore"]' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-02
    [ "$status" -ne 0 ]

    jq '.resources[1].actions = ["site.backup.read","site.backup.restore"]' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-02
    [ "$status" -ne 0 ]
}

@test "service reload projects only for an independently assigned localhost stack with its health grant" {
    local approved="$BATS_TEST_TMPDIR/stack.json" filter op
    op=$(jq -er '.resources[] | select(.kind=="stack") | .owner' "$enrollment")
    jq '(.resources[] | select(.kind=="stack")).actions += ["service.nginx.reload"]' "$enrollment" > "$approved"
    run lemper_panel_inventory "$approved" "$observed" "$op"
    [[ "$status" == 0 ]]
    jq -e 'any(.grants[]; .kind=="stack" and .name=="localhost"
        and (.actions|contains(["health.read","service.nginx.reload"])))' <<< "$output"
    for filter in '.actions=["service.nginx.reload"]' '.key="other"' '.kind="site"'; do
        jq "(.resources[] | select(.kind==\"stack\")) |= ($filter)" "$approved" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" "$op"
        [[ "$status" != 0 ]]
    done
}

@test "security observations require a complete localhost health grant" {
    local approved="$BATS_TEST_TMPDIR/security.json" filter op
    op=$(jq -er '.resources[] | select(.kind=="stack") | .owner' "$enrollment")
    jq '(.resources[] | select(.kind=="stack")).actions += ["security.read"]' "$enrollment" > "$approved"
    run lemper_panel_inventory "$approved" "$observed" "$op"
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .kind=="stack" and .name=="localhost"
        and (.actions|contains(["health.read","security.read"])))' <<< "$output"
    for filter in '.actions=["security.read"]' '.key="other"' '.kind="site"'; do
        jq "(.resources[] | select(.kind==\"stack\")) |= ($filter)" "$approved" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" "$op"
        [[ "$status" != 0 ]]
    done
}

@test "firewall review requires health, security and a localhost stack" {
    local approved="$BATS_TEST_TMPDIR/firewall.json" filter op
    op=$(jq -er '.resources[] | select(.kind=="stack") | .owner' "$enrollment")
    jq '(.resources[] | select(.kind=="stack")).actions += ["security.read","firewall.review"]' "$enrollment" > "$approved"
    run lemper_panel_inventory "$approved" "$observed" "$op"
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .kind=="stack" and .name=="localhost"
        and (.actions|contains(["health.read","security.read","firewall.review"])))' <<< "$output"
    for filter in '.actions=["security.read","firewall.review"]' '.actions-=["security.read"]' \
        '.actions-=["health.read"]' '.key="other"' '.kind="site"'; do
        jq "(.resources[] | select(.kind==\"stack\")) |= ($filter)" "$approved" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" "$op"
        [[ "$status" != 0 ]]
    done
}

@test "firewall apply requires review, security and a localhost stack" {
    local approved="$BATS_TEST_TMPDIR/firewall-apply.json" filter op
    op=$(jq -er '.resources[] | select(.kind=="stack") | .owner' "$enrollment")
    jq '(.resources[] | select(.kind=="stack")).actions += ["security.read","firewall.review","firewall.apply"]' \
        "$enrollment" > "$approved"
    run lemper_panel_inventory "$approved" "$observed" "$op"
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .kind=="stack" and .name=="localhost"
        and (.actions|contains(["health.read","security.read","firewall.review","firewall.apply"])))' <<< "$output"
    for filter in '.actions=["health.read","security.read","firewall.apply"]' \
        '.actions=["health.read","firewall.review","firewall.apply"]' \
        '.actions=["security.read","firewall.review","firewall.apply"]' \
        '.key="other"' '.kind="site"'; do
        jq "(.resources[] | select(.kind==\"stack\")) |= ($filter)" "$approved" > "$changed"
        run lemper_panel_inventory "$changed" "$observed" "$op"
        [[ "$status" != 0 ]]
    done
}

@test "cross-domain aliases follow their current target even when site ownership stays the same" {
    jq '.aliases[0].target = "admin@alice.example"' "$observed" > "$changed"
    run lemper_panel_inventory "$enrollment" "$changed" person-03
    [ "$status" -eq 0 ]
    jq -e '.grants[] | select(.kind == "mailbox") | .aliases == []' <<< "$output"
    run lemper_panel_inventory "$enrollment" "$changed" person-02
    [ "$status" -eq 0 ]
    jq -e '.grants[] | select(.kind == "mailbox") | .aliases == ["postmaster@alice.example","team@alice.example"]' <<< "$output"
}

@test "incompatible versions, duplicate evidence and unsupported operations fail closed" {
    local change
    for change in '.version += 1' '.resources += [.resources[0]]' '.identities[2].uid = .identities[1].uid' \
        '.aliases += [.aliases[0]]'; do
        jq "$change" "$observed" > "$changed"
        run lemper_panel_inventory "$enrollment" "$changed" person-02
        [ "$status" -ne 0 ]
    done
    jq '.resources[1].actions += ["health.read"]' "$enrollment" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" person-02
    [ "$status" -ne 0 ]
}

@test "package lifecycle actions project for the localhost stack only" {
    local approved="$BATS_TEST_TMPDIR/packages.json" op
    op=$(jq -er '.resources[] | select(.kind=="stack") | .owner' "$enrollment")
    jq '(.resources[] | select(.kind=="stack")).actions +=
        ["service.fail2ban.install","service.fail2ban.update",
         "service.monit.install","service.monit.update",
         "service.crowdsec.install","service.crowdsec.update","service.crowdsec.remove"]' "$enrollment" > "$approved"
    run lemper_panel_inventory "$approved" "$observed" "$op"
    [ "$status" -eq 0 ]
    jq -e 'any(.grants[]; .kind == "stack" and
        (.actions | contains(["service.fail2ban.install","service.fail2ban.update",
                              "service.monit.install","service.monit.update",
                              "service.crowdsec.install","service.crowdsec.update","service.crowdsec.remove"])))' <<< "$output"
    jq '.resources[] | select(.kind=="stack") | .actions += ["service.monit.remove"]' "$approved" > "$changed"
    run lemper_panel_inventory "$changed" "$observed" "$op"
    [ "$status" -ne 0 ]
}

@test "legacy reconciliation matches approved custom roots and flags unclear mappings without granting access" {
    run lemper_panel_review_legacy "$enrollment" "$observed" "$fixtures/legacy.json"
    [ "$status" -eq 0 ]
    jq -e --slurpfile expected "$fixtures/legacy-expected.json" '. == $expected[0]' <<< "$output"
    jq '.resources[2].root = .resources[1].root' "$observed" > "$changed"
    run lemper_panel_review_legacy "$enrollment" "$changed" "$fixtures/legacy.json"
    [ "$status" -eq 0 ]
    jq -e '.[0].status == "review"' <<< "$output"
}

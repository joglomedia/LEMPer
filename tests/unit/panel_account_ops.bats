#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Linux'
    local base="${BATS_TEST_DIRNAME}/../.." module
    . "$base/lib/core/security.sh"
    . "$base/lib/core/validation.sh"
    . "$base/lib/core/config.sh"
    . "$base/lib/core/execution.sh"
    . "$base/lib/services/nginx/site.sh"
    . "$base/lib/services/panel/publication.sh"
    . "$base/lib/services/panel/app-authority.sh"
    . "$base/lib/services/panel/stack-dashboard.sh"
    . "$base/lib/services/panel/account-host.sh"
    . "$base/lib/services/panel/account-host-site.sh"
    . "$base/lib/services/panel/service-nginx.sh"
    for module in account-ops-authority account-ops-ledger account-ops-stages account-ops-plans account-ops-contact account-ops-site account-ops-suspension account-ops-retention account-ops; do
        . "$base/lib/services/panel/$module.sh"
    done
    lemper_load_module services/panel/inventory
    lemper_load_module runtime/site/state
    lemper_load_module services/panel/lifecycle
    lemper_load_module services/hosting/plans
    lemper_load_module services/hosting/quota
    umask 077
    tree="$BATS_TEST_TMPDIR/tree"
    inputs="$tree/etc/lemper/panel"
    enrollment="$inputs/enrollments.json"
    bindings="$inputs/current-bindings.json"
    lock="$tree/run/lemper/operation.lock"
    current="$tree/run/lemper-panel-inventory/current"
    installation_file="$tree/var/lib/lemper-panel-installation"
    ledger_file="$tree/var/lib/lemper-panel-accounts/ledger.json"
    events="$tree/events"
    root="$tree/webroots/customer"
    fixture_uid=$(id -u daemon)
    first_actor=operator-01
    onboard_id=11111111111111111111111111111111
    plan_id=22222222222222222222222222222222
    offboard_id=33333333333333333333333333333333
    synthetic_token=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    export LEMPER_PANEL_ACCOUNTS_INSTALLATION=abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789
    mkdir -p "$inputs" "${lock%/*}" "${installation_file%/*}" "$tree/etc/nginx/sites-available" \
        "$tree/etc/nginx/sites-enabled" "$tree/webroots"
    printf '%s\n' "$LEMPER_PANEL_ACCOUNTS_INSTALLATION" > "$installation_file"
    chmod 0644 "$installation_file"
    printf '%s\n' '{"version":1,"operators":["operator-01","operator-02"]}' > "$inputs/account-managers.json"
    jq -cn --argjson ops "$(id -u nobody)" --argjson alternate "$(id -u games)" --argjson sibling "$(id -u bin)" '
        {version:1, subjects:[{id:"operator-01",role:"operator",login:"nobody",uid:$ops},
                              {id:"operator-02",role:"operator",login:"games",uid:$alternate},
                              {id:"independent",role:"hosting",login:"bin",uid:$sibling}],resources:[]}
    ' > "$enrollment"
    jq -c '{version,identities:[.subjects[] | {subject:.id,login,uid}],resources}' "$enrollment" > "$bindings"
    stub_account_operations
    lemper_panel_publish_inventory "$tree"
}

error() { printf '%s\n' "$1" >&2; }

stub_account_operations() {
    lemper_panel_publication_installed() { [[ "$1" == "$tree" ]]; }

    lemper_panel_publication_gid() {
        case "$1" in
            admin) printf '24002\n' ;;
            tenant) printf '24001\n' ;;
        esac
    }

    lemper_exec() {
        if [[ "$1" == mv && "${*: -1}" == "$enrollment" && -e "$tree/fail-enrollment" ]]; then
            return 1
        fi
        if [[ "$1" == mv && "${*: -1}" == "$bindings" && -e "$tree/fail-bindings" ]]; then
            return 1
        fi
        if [[ "$1" == mv && "${*: -1}" == "$ledger_file" && -e "$tree/fail-ledger" ]]; then
            return 1
        fi
        "$@"
    }

    lemper_panel_account_plans() {
        printf '%s\n' '[{"name":"normal","disk_hard_kib":32768,"inode_hard":1024},
                        {"name":"tiny","disk_hard_kib":1,"inode_hard":1}]'
    }

    lemper_panel_account_preflight() {
        [[ ! -e "$tree/site-conflict" ]] || return 4
    }

    lemper_panel_account_user() {
        [[ "$1:$2:$3" == "daemon:normal:$onboard_id" ]] || return 4
        printf '%s\n' user >> "$events"
        printf '%s\n' "$3" > "$tree/user-receipt"
        printf '%s\n' "$fixture_uid"
    }

    lemper_panel_account_verify_user() {
        [[ "$1:$2" == "daemon:$fixture_uid" && -f "$tree/user-receipt" && "$3" == "$(< "$tree/user-receipt")" ]] || return 4
    }

    lemper_panel_account_plan() {
        [[ "$1:$2" == "daemon:$fixture_uid" ]] || return 4
        printf 'quota %s\n' "$3" >> "$events"
        [[ "$3" != tiny || ! -e "$tree/fail-quota" ]] || return 4
        printf '%s\n' "$3" > "$tree/plan"
    }

    lemper_panel_accounts_assignment() {
        [[ "$1:$2" == "daemon:$fixture_uid" && -f "$tree/plan" ]] || return 4
        printf '%s:active\n' "$(< "$tree/plan")"
    }

    lemper_panel_publication_quota() {
        [[ "$1:$2:$3" == "$tree:daemon:$fixture_uid" && -f "$tree/plan" ]] || return 1
        printf '{"disk_used_kib":0,"disk_limit_kib":32768,"inodes_used":0,"inodes_limit":1024}\n'
    }

    lemper_panel_account_site() {
        [[ "$1:$2:$3:$4" == "daemon:$fixture_uid:customer.test:$onboard_id" ]] || return 4
        printf '%s\n' site >> "$events"
        [[ ! -e "$tree/fail-site" ]] || return 1
        mkdir -m 0755 -p -- "$root"
        chown -- daemon "$root"
        LEMPER_SITE_STATE_DIR="$tree/etc/lemper/sites" lemper_site_record "$3" "$1" "$root" static false || return 1
        lemper_panel_host_site_vhost "$3" "$root" > "$tree/etc/nginx/sites-available/$3.conf"
        ln -s -- "$tree/etc/nginx/sites-available/$3.conf" "$tree/etc/nginx/sites-enabled/$3.conf"
        printf '%s\n' "$root"
    }

    lemper_panel_accounts_site_identity() {
        [[ "$1" == "$root" ]] && lemper_panel_publication_site "$4" "$2" "$3" "$1" "$tree" >/dev/null || return 4
        stat -c '%d:%i' -- "$1"
    }

    lemper_panel_host_nginx_check() {
        [[ "$1:$2:$3:$4:$5" == "$tree:customer.test:$tree/etc/nginx/sites-enabled/customer.test.conf:$tree/etc/nginx/sites-enabled/customer.test.conf:true" ]] ||
            return 4
        [[ ! -e "$tree/conflicting-site" ]] || return 4
        if [[ -e "$tree/fail-maintenance-config" ]] && lemper_nginx_site_paused "$3"; then return 1; fi
    }

    lemper_panel_service_instance() {
        [[ ! -e "$tree/unmanaged-nginx" ]] || return 3
        printf 'active 12 %064d\n' 0
    }
    lemper_panel_service_pid_target() { [[ "$1" == "$tree/etc/nginx/nginx.conf" ]]; }
    lemper_panel_service_workers() { printf '13:1\n'; }
    lemper_panel_service_signal() { printf 'reload\n' >> "$events"; }
    lemper_panel_service_confirm() { [[ ! -e "$tree/fail-reload-confirmation" ]]; }

    lemper_panel_access_command() {
        [[ "$2" == tenant ]] || return 1
        case "$1" in
            check-unused) [[ ! -e "$tree/auth-$3" ]] || return 4 ;;
            issue)
                [[ ! -e "$tree/auth-$3" ]] || return 1
                printf '%s\n' issue >> "$events"
                printf '%s\n' pending > "$tree/auth-$3"
                printf 'subject=%s\ntoken=%s\n' "$3" "$synthetic_token" > "$4"
                [[ ! -e "$tree/fail-issue" ]]
                ;;
            disable)
                [[ ! -e "$tree/fail-auth-disable" ]] || return 1
                printf '%s\n' disable >> "$events"
                printf '%s\n' disabled > "$tree/auth-$3"
                ;;
            *) return 1 ;;
        esac
    }
}

catalog() {
    lemper_panel_accounts_entry "$tree" "$lock" catalog <<< "{\"actor\":\"${1:-$first_actor}\"}"
}

site_job() {
    local body
    body=$(jq -cn --arg actor "${4:-$first_actor}" --arg operation "$1" --arg revision "${2:-}" \
        --arg request_id "${3:-}" '{$actor,$operation,$revision,$request_id,subject:"customer"}')
    lemper_panel_accounts_entry "$tree" "$lock" site <<< "$body"
}

lifecycle_job() {
    local body
    body=$(jq -cn --arg actor "${4:-$first_actor}" --arg operation "$1" --arg revision "${2:-}" \
        --arg request_id "${3:-}" '{$actor,$operation,$revision,$request_id,subject:"customer"}')
    lemper_panel_accounts_entry "$tree" "$lock" lifecycle <<< "$body"
}

retention_job() {
    local body
    body=$(jq -cn --arg actor "$first_actor" --arg operation "$1" --arg revision "${2:-}" \
        --arg request_id "${3:-}" '{$actor,$operation,$revision,$request_id,subject:"customer"}')
    lemper_panel_accounts_entry "$tree" "$lock" retention <<< "$body"
}

@test "retention archives exact registrations and recovers as suspended after interrupted writes" {
    local proof saved_enrollment saved_bindings revision termination=44444444444444444444444444444444
    local recovery=55555555555555555555555555555555
    onboard >/dev/null
    run retention_job retention_review
    [ "$status" -eq 4 ]
    proof=$(lifecycle_job review | jq -er .revision)
    lifecycle_job suspend "$proof" "$plan_id" >/dev/null
    jq --arg id "site-$onboard_id" '.tls_renewals = [{actor:"operator-01",site:$id,generation:1}]' \
        "$enrollment" > "$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    saved_enrollment=$(jq -c '{resources,tls_renewals}' "$enrollment")
    saved_bindings=$(jq -c '.identities |= sort_by(.subject)' "$bindings")
    printf 'retained hosted data\n' > "$root/data"
    proof=$(retention_job retention_review | jq -er 'select(.state == "suspended" and .retention.site == "paused") | .revision')
    touch "$tree/fail-bindings"
    run retention_job terminate "$proof" "$termination"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "terminate"' <<< "$output"
    jq -e '.resources == [] and .tls_renewals == []' "$enrollment"
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-bindings"
    run retention_job terminate "$proof" "$termination"
    [ "$status" -eq 0 ]
    jq -e --argjson now "$EPOCHSECONDS" '.state == "retained" and .retention.until >= ($now + 2591900) and
        (.retention.resources | length == 1) and .retention.tls_approvals[0].actor == "operator-01"' <<< "$output"
    jq -e 'all(.identities[]; .subject != "customer") and .resources == []' "$bindings"
    run lifecycle_job review
    [ "$status" -eq 4 ]
    revision=$(retention_job retention_review | jq -er .revision)
    touch "$tree/fail-enrollment"
    run retention_job recover "$revision" "$recovery"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "recover"' <<< "$output"
    [ "$saved_bindings" = "$(jq -c '.identities |= sort_by(.subject)' "$bindings")" ]
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-enrollment"
    run retention_job recover "$revision" "$recovery"
    [ "$status" -eq 0 ]
    jq -e '.state == "suspended"' <<< "$output"
    [ "$saved_enrollment" = "$(jq -c '{resources,tls_renewals}' "$enrollment")" ]
    [ "$(cat "$root/data")" = 'retained hosted data' ]
    [ "$(cat "$tree/auth-customer")" = disabled ]
    [ ! -e "$current/tenant/customer.json" ]
}

@test "retention recovery refuses a conflicting registration and preserves its owner" {
    local proof revision termination=44444444444444444444444444444444
    onboard >/dev/null
    proof=$(lifecycle_job review | jq -er .revision)
    lifecycle_job suspend "$proof" "$plan_id" >/dev/null
    proof=$(retention_job retention_review | jq -er .revision)
    retention_job terminate "$proof" "$termination" >/dev/null
    revision=$(retention_job retention_review | jq -er .revision)
    jq --arg id "site-$onboard_id" --arg root "$root" '
        .resources += [{id:$id,kind:"site",key:"customer.test",root:$root,owner:"independent"}]
    ' "$bindings" > "$bindings.next"
    mv -T -- "$bindings.next" "$bindings"
    run retention_job recover "$revision" "$offboard_id"
    [ "$status" -eq 4 ]
    jq -e '.resources[0].owner == "independent"' "$bindings"
    jq -e '.accounts.customer.state == "retained"' "$ledger_file"
}

@test "suspension withdraws access before site changes and reinstatement advances grants once" {
    local proof restored enabled="$tree/etc/nginx/sites-enabled/customer.test.conf"
    onboard >/dev/null
    proof=$(lifecycle_job review | jq -er 'select(.state == "active" and .impact == "pause") | .revision')
    touch "$tree/fail-auth-disable"
    run lifecycle_job suspend "$proof" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending"' <<< "$output"
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/customer.json" ]
    [ -L "$enabled" ]
    rm -- "$tree/fail-auth-disable"
    touch "$tree/fail-reload-confirmation"
    run lifecycle_job suspend "$proof" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "suspend"' <<< "$output"
    jq -e 'all(.subjects[]; .id != "customer")' "$enrollment"
    [ ! -e "$current/tenant/customer.json" ]
    [ "$(cat "$tree/auth-customer")" = disabled ]
    lemper_nginx_site_paused "$enabled"
    run catalog
    jq -e '.accounts[0].lifecycle_pending == true and (.accounts[0] | has("resume") | not)' <<< "$output"
    run lifecycle_job suspend "$proof" "$plan_id" operator-02
    [ "$status" -eq 4 ]
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-reload-confirmation"
    run lifecycle_job suspend "$proof" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "suspended"' <<< "$output"
    jq '(.resources[] | select(.owner == "customer")).generation = 5' "$enrollment" > "$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    restored=$(lifecycle_job review | jq -er 'select(.state == "suspended" and .impact == "restore") | .revision')
    run lifecycle_job reinstate "$proof" "$offboard_id"
    [ "$status" -eq 4 ]
    touch "$tree/fail-enrollment"
    run lifecycle_job reinstate "$restored" "$offboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "reinstate"' <<< "$output"
    [ -L "$enabled" ]
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-enrollment"
    run lifecycle_job reinstate "$restored" "$offboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "active"' <<< "$output"
    run lifecycle_job reinstate "$restored" "$offboard_id"
    [ "$status" -eq 0 ]
    jq -e '.grants[0].generation == 6' "$current/tenant/customer.json"
    [ "$(cat "$tree/auth-customer")" = disabled ]
    [ -f "$current/tenant/independent.json" ]
}

@test "account reinstatement retains an independently paused primary site" {
    local proof paused
    onboard >/dev/null
    paused=$(site_job read | jq -er .revision)
    site_job pause "$paused" 44444444444444444444444444444444 >/dev/null
    run lifecycle_job review '' '' independent
    [ "$status" -eq 3 ]
    proof=$(lifecycle_job review | jq -er 'select(.impact == "retain") | .revision')
    run lifecycle_job suspend "$proof" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "suspended" and .impact == "retain"' <<< "$output"
    proof=$(lifecycle_job review | jq -er 'select(.impact == "retain") | .revision')
    run lifecycle_job reinstate "$proof" "$offboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "active" and .impact == "retain"' <<< "$output"
    lemper_nginx_site_paused "$tree/etc/nginx/sites-enabled/customer.test.conf"
    [ "$(grep -c '^reload$' "$events")" -eq 1 ]
}

@test "managed site pause and resume fence replays and preserve data" {
    local revision paused enabled="$tree/etc/nginx/sites-enabled/customer.test.conf"
    onboard >/dev/null
    printf 'preserved fixture\n' > "$root/payload"
    revision=$(site_job read | jq -er 'select(.state == "live") | .revision')
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 0 ]
    paused=$(jq -er 'select(.state == "paused") | .revision' <<< "$output")
    [ "$revision" != "$paused" ]
    lemper_nginx_site_paused "$enabled"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^reload$' "$events")" -eq 1 ]
    run site_job resume "$revision" "$offboard_id"
    [ "$status" -eq 4 ]
    run apply "$offboard_id" offboard '' '' '' "$onboard_id"
    [ "$status" -eq 4 ]
    run site_job resume "$paused" "$offboard_id"
    [ "$status" -eq 0 ]
    jq -e --arg revision "$revision" 'select(.state == "live" and .revision != $revision)' <<< "$output"
    [ -L "$enabled" ]
    [ "$(cat "$root/payload")" = 'preserved fixture' ]
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 4 ]
    [ "$(grep -c '^reload$' "$events")" -eq 2 ]
}

@test "incomplete managed site changes can be retried by the initiating manager" {
    local revision enabled="$tree/etc/nginx/sites-enabled/customer.test.conf"
    onboard >/dev/null
    revision=$(site_job read | jq -er .revision)
    touch "$tree/fail-maintenance-config"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "pause"' <<< "$output"
    [ -L "$enabled" ]
    rm -- "$tree/fail-maintenance-config"
    touch "$tree/fail-reload-confirmation"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .retry.operation == "pause"' <<< "$output"
    lemper_nginx_site_paused "$enabled"
    run site_job read '' '' operator-02
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and (has("retry") | not)' <<< "$output"
    run site_job pause "$revision" "$plan_id" operator-02
    [ "$status" -eq 4 ]
    rm -- "$tree/fail-reload-confirmation"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "paused" and (has("retry") | not)' <<< "$output"
}

@test "managed site controls reject non-managers and changing or independently disabled vhosts" {
    local revision conf="$tree/etc/nginx/sites-available/customer.test.conf"
    onboard >/dev/null
    run site_job read '' '' independent
    [ "$status" -eq 3 ]
    revision=$(site_job read | jq -er .revision)
    touch "$tree/conflicting-site"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 4 ]
    rm -- "$tree/conflicting-site"
    touch "$tree/unmanaged-nginx"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 4 ]
    rm -- "$tree/unmanaged-nginx"
    printf '# independent edit\n' >> "$conf"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 4 ]
    lemper_panel_host_site_vhost customer.test "$root" > "$conf"
    run site_job pause "$revision" "$plan_id"
    [ "$status" -eq 4 ]
    rm -- "$tree/etc/nginx/sites-enabled/customer.test.conf"
    run site_job read
    [ "$status" -eq 4 ]
    jq -e 'has("site_changes") | not' "$ledger_file"
}

contact() {
    local body
    body=$(jq -cn --arg actor "${5:-$first_actor}" --arg action "$1" --arg revision "${2:-}" \
        --arg name "${3:-}" --arg email "${4:-}" --arg subject "${6:-customer}" \
        '{$actor,$action,$subject,$revision,display_name:$name,$email}')
    lemper_panel_accounts_entry "$tree" "$lock" contact <<< "$body"
}

@test "contact edits preserve the account revision and reject stale saves" {
    local revision before after
    onboard >/dev/null
    jq -e 'has("contacts") | not' "$ledger_file"
    before=$(jq -c '{accounts,requests}' "$ledger_file")
    run contact read
    [ "$status" -eq 0 ]
    jq -e --arg birth "$onboard_id" '. == {subject:"customer",revision:$birth,display_name:"",email:""}' <<< "$output"
    run contact save "$onboard_id" 'Élodie & Partners' 'Owner+hosting@Customer.test' operator-02
    [ "$status" -eq 0 ]
    revision=$(jq -er .revision <<< "$output")
    [ "$revision" != "$onboard_id" ]
    jq -e --arg birth "$onboard_id" '.contacts[$birth].updated_by == "operator-02"' "$ledger_file"
    run contact save "$revision" 'Élodie & Partners' 'Owner+hosting@Customer.test'
    [ "$status" -eq 0 ]
    [ "$(jq -er .revision <<< "$output")" = "$revision" ]
    run contact save "$onboard_id" '' ''
    [ "$status" -eq 4 ]
    [ "$(contact read | jq -er .email)" = 'Owner+hosting@Customer.test' ]
    touch "$tree/fail-ledger"
    run contact save "$revision" '' ''
    [ "$status" -eq 1 ]
    [ "$(contact read | jq -er .revision)" = "$revision" ]
    rm -- "$tree/fail-ledger"
    run contact save "$revision" '' ''
    [ "$status" -eq 0 ]
    jq -e --arg revision "$revision" '.revision != $revision and .display_name == "" and .email == ""' <<< "$output"
    after=$(jq -c '{accounts,requests}' "$ledger_file")
    [ "$before" = "$after" ]
    [ "$(stat -c '%u:%g:%a' -- "$ledger_file")" = 0:0:600 ]
}

@test "contact access requires the current manager and verified managed account" {
    onboard >/dev/null
    run contact read '' '' '' independent
    [ "$status" -eq 3 ]
    run contact read '' '' '' "$first_actor" independent
    [ "$status" -eq 4 ]
    run contact save "$onboard_id" $'name\xE2\x80\xAE' 'owner@example.test'
    [ "$status" -eq 4 ]
    run contact save "$onboard_id" 'Customer' 'owner..test@example.test'
    [ "$status" -eq 4 ]
    run contact save "$onboard_id" "$(printf '%121s' x | tr ' ' a)" ''
    [ "$status" -eq 4 ]
    run contact save "$onboard_id" 'Customer' 'owner@example.test'
    [ "$status" -eq 0 ]
    run catalog
    [ "$status" -eq 0 ]
    [[ "$output" != *owner@example.test* && "$output" != *Customer* ]]
    rm -- "$tree/user-receipt"
    run contact read
    [ "$status" -eq 4 ]
}

submission() {
    jq -cn --arg actor "$first_actor" --arg request_id "$1" --arg operation "$2" --arg subject "${7:-customer}" \
        --arg login "$3" --arg domain "$4" --arg plan "$5" --arg revision "$6" \
        '{$actor,$request_id,$operation,$subject,$login,$domain,$plan,$revision}'
}

apply() {
    local body
    body=$(submission "$@")
    lemper_panel_accounts_entry "$tree" "$lock" apply <<< "$body"
}

onboard() { apply "$onboard_id" onboard daemon customer.test normal ''; }

plans_request() {
    local body
    body=$(jq -nc --arg actor "${6:-$first_actor}" --arg action "$1" --arg name "${2:-}" --arg revision "${3:-}" \
        --argjson hard "${4:-0}" --arg subject "${5:-}" --arg id "${7:-}" --argjson dbs "${8:-0}" \
        --argjson aliases "${9:-0}" '
        {$actor,$action,$name,$revision,$subject,request_id:$id,
         limits:{disk_soft:0,disk_hard:$hard,inode_soft:0,inode_hard:$hard,max_databases:$dbs,max_aliases:$aliases}}
    ')
    lemper_panel_accounts_entry "$tree" "$lock" plans <<< "$body"
}

@test "plan management shares core records and fences stale edits, retirement and deletion" {
    local revision retired
    run plans_request catalog
    [ "$status" -eq 0 ]
    jq -e '.plans == []' <<< "$output"
    run plans_request save starter '' 1024
    [ "$status" -eq 0 ]
    run plans_request save starter '' 4096
    [ "$status" -eq 4 ]
    revision=$(plans_request catalog | jq -er '.plans[0].revision')
    run plans_request save starter "$revision" 2048
    [ "$status" -eq 0 ]
    run plans_request delete starter "$revision"
    [ "$status" -eq 4 ]
    revision=$(plans_request catalog | jq -er '.plans[0].revision')
    run plans_request retire starter "$revision"
    [ "$status" -eq 0 ]
    retired=$(plans_request catalog | jq -cer '.plans[0] | select(.retired and .limits.disk_hard == 2048)')
    local LEMPER_HOSTING_ROOT="$tree/etc/lemper/hosting"
    [ "$(lemper_hosting_plan_read starter)" = '0 2048 0 2048' ]
    run lemper_hosting_plan_read starter available
    [ "$status" -ne 0 ]
    run plans_request delete starter "$(jq -er .revision <<< "$retired")"
    [ "$status" -eq 0 ]
    run plans_request catalog ''
    [ "$status" -eq 0 ]
    jq -e '.plans == []' <<< "$output"
    run plans_request catalog '' '' 0 '' independent
    [ "$status" -eq 3 ]
}

@test "reviewed assignment binds the live destination and reuses the account ledger" {
    local review proof revision
    onboard >/dev/null
    plans_request save tiny '' 16 >/dev/null
    review=$(plans_request review tiny '' 0 customer)
    jq -e '.review.current == "normal" and .review.destination.name == "tiny"' <<< "$review"
    proof=$(jq -er .review.revision <<< "$review")
    revision=$(jq -er .review.destination.revision <<< "$review")
    plans_request save tiny "$revision" 32 >/dev/null
    run plans_request assign tiny "$proof" 0 customer "$first_actor" "$plan_id"
    [ "$status" -eq 4 ]
    [ "$(cat "$tree/plan")" = normal ]
    proof=$(plans_request review tiny '' 0 customer | jq -er .review.revision)
    run plans_request assign tiny "$proof" 0 customer "$first_actor" "$plan_id"
    [ "$status" -eq 0 ]
    jq -e '.result.state == "complete"' <<< "$output"
    [ "$(cat "$tree/plan")" = tiny ]
    run plans_request assign tiny "$proof" 0 customer "$first_actor" "$plan_id"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^quota tiny$' "$events")" -eq 1 ]
}

@test "reviewed capped plan rejects a managed database reservation added before assignment" {
    local hosting="$tree/etc/lemper/hosting" claims review proof
    onboard >/dev/null
    plans_request save dbsmall '' 64 '' "$first_actor" '' 1 >/dev/null
    claims="$hosting/database-claims"
    mkdir -m 0700 "$claims"
    mariadb() { printf 'database\tmysql\ndatabase\tone\n'; }
    printf 'database one daemon %s active\n' "$fixture_uid" > "$claims/database.one.conf"
    review=$(plans_request review dbsmall '' 0 customer)
    jq -e '.review.destination.limits.max_databases == 1 and
        .review.databases_registered == 1 and .review.databases_reserved == 0' <<< "$review"
    proof=$(jq -er .review.revision <<< "$review")
    printf 'database two daemon %s pending\n' "$fixture_uid" > "$claims/database.two.conf"
    run plans_request assign dbsmall "$proof" 0 customer "$first_actor" "$plan_id"
    [ "$status" -eq 4 ]
    [ "$(cat "$tree/plan")" = normal ]
}

@test "reviewed mail plan uses the selected generation and refuses an alias cap below assigned use" {
    local mail="$tree/etc/lemper-mail" review proof selected
    onboard >/dev/null
    plans_request save mailsmall '' 64 '' "$first_actor" '' 0 1 >/dev/null
    selected="$mail/generations/.stage.fixture"
    mkdir -p "$selected"
    printf 'mail@customer.test\tfixture-verifier\tdisabled\n' > "$selected/accounts"
    printf 'mail@customer.test\tdaemon\t%s\n' "$fixture_uid" > "$selected/mailbox-owners"
    printf 'one@customer.test\tmail@customer.test\ntwo@other.test\tmail@customer.test\n' > "$selected/aliases"
    chmod 0600 "$selected/accounts" "$selected/mailbox-owners"
    ln -s "$selected" "$mail/current"
    review=$(plans_request review mailsmall '' 0 customer)
    jq -e '.review.destination.limits.max_aliases == 1 and .review.mailboxes == 1 and .review.aliases == 2' <<< "$review"
    proof=$(jq -er .review.revision <<< "$review")
    run plans_request assign mailsmall "$proof" 0 customer "$first_actor" "$plan_id"
    [ "$status" -eq 4 ]
    [ "$(cat "$tree/plan")" = normal ]
}

@test "only a currently published and allowed operator can open the catalog without health grants" {
    run catalog
    [ "$status" -eq 0 ]
    jq -e '.plans[0].name == "normal" and .accounts == []' <<< "$output"
    run catalog independent
    [ "$status" -eq 3 ]
    printf '%s\n' '{"version":1,"operators":["operator-02"]}' > "$inputs/account-managers.json"
    run catalog
    [ "$status" -eq 3 ]
    run catalog operator-02
    [ "$status" -eq 0 ]
    chmod 0640 "$inputs/account-managers.json"
    run catalog operator-02
    [ "$status" -eq 3 ]
}

@test "the original manager can resume a failed site using the exact submission" {
    touch "$tree/fail-site"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .stage == "site"' <<< "$output"
    run catalog
    [ "$status" -eq 0 ]
    jq -e --argjson original "$(submission "$onboard_id" onboard daemon customer.test normal '')" \
        '.accounts[0].resume == $original and .accounts[0].state == "pending"' <<< "$output"
    run catalog operator-02
    [ "$status" -eq 0 ]
    jq -e '.accounts[0] | has("resume") | not' <<< "$output"
    run apply "$onboard_id" onboard daemon other.test normal ''
    [ "$status" -eq 4 ]
    first_actor=operator-02
    run onboard
    [ "$status" -eq 4 ]
    first_actor=operator-01
    rm -- "$tree/fail-site"
    run onboard
    [ "$status" -eq 0 ]
    jq -e --arg token "$synthetic_token" '.state == "complete" and .invitation == $token' <<< "$output"
    [ "$(grep -c '^user$' "$events")" -eq 1 ]
    [ "$(grep -c '^quota normal$' "$events")" -eq 1 ]
    [ "$(grep -c '^issue$' "$events")" -eq 1 ]
    [ -f "$current/tenant/independent.json" ]
    jq -e '.grants | any(.actions == ["site.read"] and .name == "customer.test")' "$current/tenant/customer.json"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.state == "complete" and (has("invitation") | not)' <<< "$output"
    run grep -RFq -- "$synthetic_token" "${ledger_file%/*}" "$tree/run/lemper-panel-inventory"
    [ "$status" -eq 1 ]
    [ "$(stat -c '%u:%g:%a:%h' "$ledger_file")" = 0:0:600:1 ]
    printf '%s\n' '{"version":1,"operators":["operator-02"]}' > "$inputs/account-managers.json"
    run onboard
    [ "$status" -eq 3 ]
}

@test "a half-written pair resumes while preserving independently added grants" {
    touch "$tree/fail-enrollment"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.stage == "enroll" and .state == "pending"' <<< "$output"
    jq -e '.identities | any(.subject == "customer")' "$bindings"
    jq -e '.subjects | all(.id != "customer")' "$enrollment"
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-enrollment"
    local updated
    updated=$(jq -c '.resources += [{id:"mail-untouched",kind:"mailbox",key:"info@other.test",
                                    owner:"independent",generation:4,actions:["mailbox.read"]}]' "$enrollment")
    printf '%s\n' "$updated" > "$enrollment"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.stage == "complete"' <<< "$output"
    jq -e '.resources | any(.id == "mail-untouched" and .generation == 4)' "$enrollment"
}

@test "an ambiguous invitation is never reissued or replayed" {
    touch "$tree/fail-issue"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.state == "complete" and .stage == "invitation_recovery" and (has("invitation") | not)' <<< "$output"
    rm -- "$tree/fail-issue"
    run onboard
    [ "$status" -eq 0 ]
    jq -e '.stage == "invitation_recovery" and (has("invitation") | not)' <<< "$output"
    [ "$(grep -c '^issue$' "$events")" -eq 1 ]
    [ -z "$(find "${current%/*}" -name '.account-invitation-*' -print -quit)" ]
}

@test "downgrade conflict keeps the current revision and offboard withdraws live access only" {
    run onboard
    [ "$status" -eq 0 ]
    # Grant edits advance the site generation independently of the account revision.
    jq '(.resources[] | select(.owner == "customer") | .generation) += 1' "$enrollment" > "$tree/updated-grants"
    cat "$tree/updated-grants" > "$enrollment"
    touch "$tree/fail-quota"
    run apply "$plan_id" plan '' '' tiny "$onboard_id"
    [ "$status" -eq 4 ]
    run catalog
    jq -e --arg revision "$onboard_id" '.accounts[0] | .state == "active" and .revision == $revision' <<< "$output"
    touch "$tree/fail-bindings"
    run apply "$offboard_id" offboard '' '' '' "$onboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending" and .stage == "withdraw"' <<< "$output"
    [ ! -e "$current/workers/$fixture_uid.json" ]
    [ ! -e "$current/tenant/customer.json" ]
    [ "$(< "$tree/auth-customer")" = disabled ]
    jq -e '.identities | any(.subject == "customer")' "$bindings"
    lemper_panel_publish_inventory "$tree"
    [ ! -e "$current/workers/$fixture_uid.json" ]
    [ ! -e "$current/tenant/customer.json" ]
    rm -- "$tree/fail-bindings"
    run apply "$offboard_id" offboard '' '' '' "$onboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "complete" and (has("invitation") | not)' <<< "$output"
    [ "$(< "$tree/auth-customer")" = disabled ]
    [ "$(grep -c '^disable$' "$events")" -eq 1 ]
    [ "$(< "$tree/plan")" = normal ]
    [ -d "$root" ]
    [ -f "$tree/etc/nginx/sites-available/customer.test.conf" ]
    [ ! -e "$current/tenant/customer.json" ]
    [ ! -e "$current/workers/$fixture_uid.json" ]
    [ -f "$current/tenant/independent.json" ]
    jq -e '.subjects | all(.id != "customer")' "$enrollment"
    jq -e '.identities | all(.subject != "customer")' "$bindings"
    run onboard
    [ "$status" -eq 4 ]
    run apply aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa plan '' '' normal "$onboard_id"
    [ "$status" -eq 4 ]
    run catalog
    jq -e --arg revision "$offboard_id" '.accounts[0] | .state == "offboarded" and .revision == $revision' <<< "$output"
}

@test "plan changes require an intact host incarnation and compare-and-swap revision" {
    run onboard
    [ "$status" -eq 0 ]
    jq '(.resources[] | select(.owner == "customer") | .generation) += 1' "$enrollment" > "$tree/updated-grants"
    cat "$tree/updated-grants" > "$enrollment"
    printf '%s\n' stale > "$tree/user-receipt"
    run apply "$plan_id" plan '' '' tiny "$onboard_id"
    [ "$status" -eq 4 ]
    printf '%s\n' "$onboard_id" > "$tree/user-receipt"
    run apply "$plan_id" plan '' '' tiny "$onboard_id"
    [ "$status" -eq 0 ]
    jq -e '.state == "complete"' <<< "$output"
    [ "$(< "$tree/plan")" = tiny ]
    run apply "$offboard_id" offboard '' '' '' "$onboard_id"
    [ "$status" -eq 4 ]
    run catalog
    jq -e --arg revision "$plan_id" '.accounts[0] | .state == "active" and .revision == $revision' <<< "$output"
}

@test "collisions and an existing tenant credential deny new provisioning" {
    touch "$tree/auth-customer"
    run onboard
    [ "$status" -eq 4 ]
    [ ! -e "$events" ]
    rm -- "$tree/auth-customer"
    touch "$tree/site-conflict"
    run onboard
    [ "$status" -eq 4 ]
    [ ! -e "$events" ]
    rm -- "$tree/site-conflict"
    run apply "$onboard_id" onboard daemon customer.test normal independent
    [ "$status" -eq 4 ]
    touch "$tree/fail-site"
    run onboard
    [ "$status" -eq 0 ]
    run apply "$plan_id" onboard daemon other.test normal other
    [ "$status" -eq 4 ]
    run apply "$plan_id" onboard other customer.test normal other
    [ "$status" -eq 4 ]
    [ "$(grep -c '^user$' "$events")" -eq 1 ]
}

@test "the fence rejects old installations, scopes the catalog and leaves old work untouched" {
    touch "$tree/fail-site"
    run onboard
    [ "$status" -eq 0 ]
    local next_install previous
    previous="$LEMPER_PANEL_ACCOUNTS_INSTALLATION"
    printf -v next_install '%064d' 7
    printf '%s\n' "$next_install" > "$installation_file"
    run catalog
    [ "$status" -eq 3 ]
    export LEMPER_PANEL_ACCOUNTS_INSTALLATION="$next_install"
    run catalog
    [ "$status" -eq 0 ]
    jq -e '.accounts == []' <<< "$output"
    run onboard
    [ "$status" -eq 4 ]
    jq -e --arg install "$previous" '.requests | any(.installation == $install and .stage == "site")' "$ledger_file"
}

@test "duplicate keys, concatenated JSON and oversized input fail before mutations" {
    run lemper_panel_accounts_entry "$tree" "$lock" catalog <<< '{"actor":"operator-02","actor":"operator-01"}'
    [ "$status" -eq 4 ]
    run lemper_panel_accounts_entry "$tree" "$lock" catalog <<< '{"actor":"operator-01"} {"actor":"operator-01"}'
    [ "$status" -eq 4 ]
    local padding
    printf -v padding '%2049s' ''
    run lemper_panel_accounts_entry "$tree" "$lock" catalog <<< "{\"actor\":\"operator-01\"}$padding"
    [ "$status" -eq 4 ]
    [ ! -e "$ledger_file" ]
}

@test "another core operation returns busy with no host effects" {
    local locked
    exec {locked}>> "$lock"
    flock "$locked"
    run onboard
    [ "$status" -eq 5 ]
    [ ! -e "$events" ]
    flock -u "$locked"
    exec {locked}>&-
}

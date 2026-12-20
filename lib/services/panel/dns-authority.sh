#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel DNS Authority                                              |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

# Read only the core's single-line reference. Ignore zone contents and configuration.
function lemper_panel_dns_revision() {
    local file="$1"
    [[ -e "$file" || -L "$file" ]] || return 0
    lemper_panel_publication_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 65 ]] || return 1
    LC_ALL=C awk 'NR != 1 || length != 64 || /[^0-9a-f]/ {exit 1} {print} END {if (!NR) exit 1}' "$file"
}

# The CLI is the independent resource binding. The caller supplies verified
# login/UID rows from current-bindings and holds the shared core lock.
function lemper_panel_dns_observations() {
    local tree="$1" enrollment="$2" identities="$3" zone="${4:-}" candidates
    local id domain subject login uid pin descriptor committed pending dir
    candidates=$(jq -rs --slurpfile identities "$identities" --arg zone "$zone" '
        select(length == 1) | .[0] | . as $en
        | INDEX($identities[]; .subject) as $current
        | INDEX($en.subjects[]; .id) as $subjects
        | .resources[] | select(.kind == "zone" and ($zone == "" or .id == $zone)
            and (.actions == ["zone.read"] or (.actions | sort) == ["zone.edit","zone.read"]))
        | .owner as $owner | $subjects[$owner] as $a | $current[$owner] as $i
        | select($a.role == "hosting" and $i != null and $a.uid == $i.uid and $a.login == $i.login)
        | select((.incarnation | type == "string" and test("\\A[0-9a-f]{32}\\z"))
                 and (.key | type == "string" and test("\\A[a-z0-9.-]{4,253}\\z")))
        | [.id,.key,$owner,$i.login,$i.uid,.incarnation] | @tsv' "$enrollment") || return 1
    [[ -n "$candidates" ]] || return 0
    while IFS=$'\t' read -r id domain subject login uid pin; do
        core_is_valid_fqdn "$domain" || continue
        descriptor=$(lemper_dns_access_read "$tree" "$domain") || continue
        jq -e --arg id "$id" --arg subject "$subject" --arg login "$login" --arg uid "$uid" --arg pin "$pin" '
            .resource == $id and .subject == $subject and .login == $login and (.uid | tostring) == $uid
            and .incarnation == $pin' <<< "$descriptor" >/dev/null || continue
        committed="" pending=""
        if [[ "$(jq -r .provider <<< "$descriptor")" == knot ]]; then
            dir="$tree/etc/knot/lemper/zones/$domain"
            lemper_directory_trusted "$dir" || continue
            committed=$(lemper_panel_dns_revision "$dir/committed") || continue
            pending=$(lemper_panel_dns_revision "$dir/pending") || continue
        fi
        jq -c --arg committed "$committed" --arg pending "$pending" '
            {id:.resource,kind:"zone",key:.domain,owner:.subject,login,uid,incarnation,provider,ipv4,mail_host,
             servers,$committed,$pending}' <<< "$descriptor" || return 1
    done <<< "$candidates"
    return 0
}

function lemper_panel_dns_request() (
    set -o pipefail
    local verb="$1" raw
    raw=$(head -c 2049 | iconv -f UTF-8 -t UTF-8 | jq -Rers '
        select(utf8bytelength <= 2048 and (explode | index(0) == null))') || return 3
    # jq otherwise normalizes duplicate members during object construction.
    jq --stream -ne --arg verb "$verb" '
        [inputs | select(length == 2)] | length == (if $verb == "catalog" then 1 else 4 end)
    ' <<< "$raw" >/dev/null || return 3
    jq -ces --arg verb "$verb" '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        select(length == 1) | .[0] | select(type == "object" and (.subject | id))
        | select(if $verb == "catalog" then keys == ["subject"]
                 else keys == ["generation","incarnation","subject","zone"] and (.zone | id)
                    and (.generation | type == "number" and floor == . and . >= 1 and . <= 2147483647)
                    and (.incarnation | type == "string" and test("\\A[0-9a-f]{32}\\z")) end)' <<< "$raw" || return 3
)

# Acquire in lifecycle order. The callback may read both authorities and, with
# an exclusive operation lock, publish through the same core CAS as the CLI.
function lemper_panel_dns_with_locks() (
    local tree="$1" lock="$2" mode="$3" callback="$4" fd inventory_fd store="$1/run/lemper-panel-inventory"
    shift 4
    [[ "$mode" == -s || "$mode" == -x ]] || return 1
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" "$mode" || { [[ $? == 5 ]] && return 5; return 1; }
    lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {inventory_fd}<"$store" || return 3
    flock -sn -E 5 "$inventory_fd" || { [[ $? == 5 ]] && return 5; return 1; }
    "$callback" "$tree" "$@"
)

function lemper_panel_dns_policy() (
    set -o pipefail
    local tree="$1" request="$2" scope="$3" subject zone inputs="$1/etc/lemper/panel"
    local store="$1/run/lemper-panel-inventory" fence="$1/var/lib/lemper-panel-installation"
    local installation="${LEMPER_PANEL_DNS_INSTALLATION:-}" current file
    local bound identity login uid observations live grants selected
    subject=$(jq -er .subject <<< "$request") && zone=$(jq -r '.zone // ""' <<< "$request") || return 3
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] && lemper_panel_root_file "$fence" &&
        [[ "$(stat -c '%g:%a:%s' -- "$fence")" == 0:644:65 ]] &&
        cmp -s -- "$fence" <(printf '%s\n' "$installation") && lemper_panel_publication_installed "$tree" || return 3
    for file in "$inputs/enrollments.json" "$inputs/current-bindings.json"; do
        lemper_directory_trusted "$inputs" && lemper_panel_publication_private_file "$file" &&
            [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    current="$store/current/tenant/$subject"
    for file in "$current.json" "$current.dashboard.json"; do
        lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 2097152 ]] || return 3
    done
    bound=$(lemper_panel_publication_bindings "$inputs/current-bindings.json") || return 3
    identity=$(jq -ces --arg subject "$subject" --slurpfile bound <(printf '%s' "$bound") '
        select(length == 1) | .[0] | select(.version == 1 and .subject == $subject)
        | {subject,login,uid} as $i | select(any($bound[0].identities[]; . == $i)) | $i' "$current.dashboard.json") || return 3
    login=$(jq -er .login <<< "$identity") && uid=$(jq -er .uid <<< "$identity") &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null || return 3
    observations=$(lemper_panel_dns_observations "$tree" "$inputs/enrollments.json" <(printf '%s' "$identity") "$zone") || return 1
    live=$(jq -n --argjson identity "$identity" --slurpfile zones <(printf '%s' "$observations") '
        {version:1,identities:[$identity],resources:$zones,aliases:[]}') || return 1
    grants=$(lemper_panel_inventory "$inputs/enrollments.json" <(printf '%s' "$live") "$subject") || return 3
    selected=$(jq -ces --arg subject "$subject" --slurpfile live <(printf '%s' "$grants") \
        --slurpfile zones <(printf '%s' "$observations") '
        select(length == 1) | .[0] | select(.version == 1 and .subject == $subject and .role == "hosting")
        | select(.grants | type == "array" and (length == (unique_by(.id) | length)))
        | INDEX(.grants[]; .id) as $published | INDEX($zones[]; .id) as $records
        | $live[0] | select(.role == "hosting") | [.grants[] | select(.kind == "zone") as $grant
          | $published[.id] | select(del(.actions) == ($grant | del(.actions)) and
              (.actions == ["zone.read"] or (.actions | sort) == ["zone.edit","zone.read"]))
          | (($grant.actions | index("zone.edit")) != null and (.actions | index("zone.edit")) != null) as $edit
          | .generation as $generation | $records[.id]
          | {id,domain:.key,$generation,incarnation,provider,ipv4,mail_host,committed,pending,servers,login,uid}
            + (if $edit and .provider == "knot" then {editable:true} else {} end)]' "$current.json") || return 3
    if [[ -z "$zone" ]]; then
        jq -c '{zones:map(del(.servers,.login,.uid))}' <<< "$selected" || return 1
        return 0
    fi
    selected=$(jq -ce --arg zone "$zone" --arg scope "$scope" '.[] | select(.id == $zone and
        (if $scope == "edit" then .provider == "knot" and .editable == true else .provider == "external" end))' \
        <<< "$selected") || return 3
    jq -e --argjson request "$request" '.incarnation == $request.incarnation and .generation == $request.generation' \
        <<< "$selected" >/dev/null || return 4
    printf '%s\n' "$selected"
)

function lemper_panel_dns_locked() {
    lemper_panel_dns_with_locks "$1" "$2" -s lemper_panel_dns_policy "$3" read
}

# The only network client runs without root, supplementary groups, startup
# files or inherited environment. dig status 9 means no reply from the server.
function lemper_panel_dns_answer() (
    set -o pipefail
    local domain="$1" server="$2" transport="$3" type="$4" expected="$5" raw rc=0
    local LC_ALL=C
    raw=$(setpriv --reuid=nobody --regid=nogroup --clear-groups --no-new-privs \
        env -i PATH="$PATH" LC_ALL=C timeout -k 1s 2s dig -r "@$server" -p 53 -q "$domain." -t "$type" \
        +norecurse +nosearch +time=1 +tries=1 "$transport" +ignore +nocookie +noall +comments +answer +norrcomments \
        </dev/null 2>/dev/null | head -c 65537) || rc=$?
    [[ ${#raw} -le 65536 ]] || return 2
    case "$rc" in
        0) ;;
        9|124) return 2 ;;
        *) return 1 ;;
    esac
    # Require a complete, authoritative apex answer for this exact RR type.
    # Return only the bounded SOA serial, or a constant for the other types.
    awk -v name="$domain." -v type="$type" -v expected="$expected" '
        /^;; ->>HEADER/ {headers++; ok=($0 ~ /status: NOERROR,/)}
        /^;; flags:/ {aa=($0 ~ /[ ;]aa[ ;]/ && $0 ~ /[ ;]qr[ ;]/ && $0 !~ /[ ;]tc[ ;]/)}
        tolower($1)==name && $3=="IN" && $4==type {
            if (type=="SOA" && NF==11 && $7 ~ /^[0-9]+$/ && length($7)<=10 && $7+0<=4294967295) {serial=$7; seen++}
            if (type=="A" && NF==5 && $5==expected) seen++
            if (type=="MX" && NF==6 && $5=="10" && tolower($6)==expected ".") seen++
        }
        END {
            if (headers!=1 || !ok || !aa || !seen || (type=="SOA" && seen!=1)) exit 2
            print (type=="SOA" ? serial : "ok")
        }' <<< "$raw"
)

# Probe only the validated descriptor, with a budget across both transports
# and up to two approved endpoints. Status 2 means the answer was not verified.
function lemper_panel_dns_probe() {
    local policy="$1" domain ipv4 mx endpoints server transport serial first="" deadline=$((SECONDS + 12))
    domain=$(jq -er .domain <<< "$policy") && ipv4=$(jq -er .ipv4 <<< "$policy") &&
        mx=$(jq -er .mail_host <<< "$policy") && endpoints=$(jq -er '.servers[]' <<< "$policy") || return 1
    while IFS= read -r server; do
        for transport in +notcp +tcp; do
            ((SECONDS < deadline)) || return 2
            serial=$(lemper_panel_dns_answer "$domain" "$server" "$transport" SOA '') || return "$?"
            [[ -n "$first" ]] || first="$serial"
            [[ "$serial" == "$first" ]] || return 2
            lemper_panel_dns_answer "$domain" "$server" "$transport" A "$ipv4" >/dev/null || return "$?"
            if [[ -n "$mx" ]]; then
                lemper_panel_dns_answer "$domain" "$server" "$transport" MX "$mx" >/dev/null || return "$?"
            fi
        done
    done <<< "$endpoints"
}

function lemper_panel_dns_job() (
    local tree="$1" lock="$2" verb="$3" request policy rechecked rc=0 match=true tool
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true && "$verb" =~ ^(catalog|check)$ ]] || return 3
    umask 077
    for tool in jq iconv head flock; do command -v "$tool" >/dev/null || return 1; done
    request=$(lemper_panel_dns_request "$verb") || return "$?"
    policy=$(lemper_panel_dns_locked "$tree" "$lock" "$request") || return "$?"
    if [[ "$verb" == catalog ]]; then printf '%s\n' "$policy"; return; fi
    for tool in dig setpriv timeout awk; do command -v "$tool" >/dev/null || return 1; done
    lemper_panel_dns_probe "$policy" || rc=$?
    case "$rc" in
        0) ;;
        2) match=false ;;
        *) return 1 ;;
    esac
    rechecked=$(lemper_panel_dns_locked "$tree" "$lock" "$request") || return "$?"
    [[ "$policy" == "$rechecked" ]] || return 4
    jq -c --argjson match "$match" '{zone,generation,incarnation,$match}' <<< "$request" || return 1
)

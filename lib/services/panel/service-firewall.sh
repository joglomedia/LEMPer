#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Firewall Policy Review                                    |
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

# Review-only evidence for a proposed SSH management path. This module never
# edits nftables, UFW, systemd units or firewall configuration.

function lemper_panel_firewall_ssh_request() (
    set -o pipefail
    local raw
    raw=$(timeout -k 1s 2s head -c 2049 | jq -Rers 'select(utf8bytelength <= 2048 and index("\u0000") == null)') || return 3
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\[\\]\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null || return 3
    jq --stream -es '
        [.[] | select(length == 2 and (.[0] | length) == 1) | .[0][0]]
        | length == (unique | length)
    ' <<< "$raw" >/dev/null || return 3
    jq -cesS '
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["ports", "subject"])
        | select(.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
        | select(.ports | type == "array" and length >= 1 and length <= 20)
        | select(all(.ports[]; type == "number" and floor == . and . >= 1 and . <= 65535))
        | select(.ports | length == (unique | length))
        | .ports |= sort
    ' <<< "$raw" || return 3
)

function lemper_panel_firewall_ssh_current_ports() (
    set -o pipefail
    timeout -k 1s 2s sshd -T 2>/dev/null | awk '
        $1 == "port" && $2 ~ /^[0-9]+$/ && length($2) <= 5 {
            port = $2 + 0
            if (port < 1 || port > 65535 || seen[port]++) next
            if (++count > 20) exit 1
            print port
        }
        END { if (count == 0) exit 1 }
    ' | LC_ALL=C sort -n
)

function lemper_panel_firewall_ssh_sockets() (
    set -o pipefail
    local ports="$1"
    timeout -k 1s 2s /usr/bin/ss -H -lntu 2>/dev/null | awk -v ports="$ports" '
        BEGIN {
            split(ports, list, ",")
            for (i in list) keep[list[i]] = 1
        }
        $1 == "tcp" {
            local = $5
            position = match(local, /:[0-9]+$/)
            if (position == 0) next
            port = substr(local, position + 1) + 0
            if (!(port in keep)) next
            address = substr(local, 1, position - 1)
            if (address ~ /^\[.*\]$/) address = substr(address, 2, length(address) - 2)
            if (address ~ /%/ || address == "::1" || address ~ /^127[.]/ || address ~ /^::ffff:127[.]/) next
            if (address != "*" && address !~ /^[0-9A-Fa-f:.]+$/) next
            print address "\t" port
        }
    ' | LC_ALL=C sort -u
)

function lemper_panel_firewall_ssh_review() (
    set -o pipefail
    local tree="$1" request="$2" subject proposed authority generation installation
    local current current_state=available sockets listener_state=complete sockets_json warnings observed payload revision

    subject=$(jq -er '.subject' <<< "$request") || return 3
    proposed=$(jq -cer '.ports' <<< "$request") || return 3
    authority=$(lemper_panel_service_authority "$tree" "$subject" firewall.review) || return 3
    generation=$(jq -er '.generation' <<< "$authority") || return 3
    installation=${LEMPER_PANEL_INSTALLATION:-}
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] || return 3

    if current=$(lemper_panel_firewall_ssh_current_ports); then
        current=$(printf '%s\n' "$current" | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber) | sort') || return 1
    else
        current_state=unavailable current='[]'
    fi
    if sockets=$(lemper_panel_firewall_ssh_sockets "$(jq -r 'join(",")' <<< "$proposed")"); then
        sockets_json=$(printf '%s\n' "$sockets" | jq -Rsc '
            split("\n") | map(select(length > 0) | split("\t") | select(length == 2)
                | {address:.[0], port:(.[1] | tonumber)})
            | unique_by([.address, .port]) | sort_by([.address, .port])
        ') || return 1
    else
        listener_state=unavailable sockets_json='[]'
    fi

    warnings=$(jq -nc --argjson proposed "$proposed" --argjson current "$current" --argjson sockets "$sockets_json" \
        --arg current_state "$current_state" --arg listener_state "$listener_state" '
        [
          (if $current_state == "available" then
             $current[] as $port | select(($proposed | index($port)) == null)
             | "Port \($port) is currently configured for sshd but is not in the proposed policy. Removing it can end the current management path."
           else empty end),
          (if $current_state == "available" then
             $proposed[] as $port | select(($current | index($port)) == null)
             | "Port \($port) is not currently configured for sshd. Confirm sshd will listen before applying."
           else empty end),
          (if $listener_state == "complete" then
             $proposed[] as $port | select(($sockets | map(.port) | index($port)) == null)
             | "No non-loopback TCP listener was observed on port \($port)."
           else empty end),
          (if $current_state == "unavailable" then
             "Current sshd ports could not be verified; this review is incomplete."
           else empty end),
          (if $listener_state == "unavailable" then
             "Listening sockets could not be verified; the reachability review is incomplete."
           else empty end),
          "This review covers TCP management ports only. Source restrictions remain unrestricted."
        ]') || return 1

    observed=$(LC_ALL=C date -u '+%Y-%m-%dT%H:%M:%SZ') &&
        [[ "$observed" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
    payload=$(jq -ncS --argjson generation "$generation" --argjson proposed "$proposed" --argjson current "$current" \
        --argjson sockets "$sockets_json" --argjson warnings "$warnings" --arg current_state "$current_state" \
        --arg listener_state "$listener_state" --arg observed "$observed" '
        {service:"firewall", action:"ssh-review", $generation,
         validation:(if $current_state == "available" and $listener_state == "complete" then "valid" else "unchecked" end),
         proposed_ports:$proposed, current_ports:$current, current_ports_state:$current_state,
         listener_state:$listener_state, listeners:$sockets, warnings:$warnings, observed_at:$observed}') || return 1
    revision=$(printf '%s\0%s\0%s\0%s' "$installation" "$subject" "$authority" "$payload" | sha256sum) || return 1
    revision=${revision%% *}
    jq -c --arg revision "$revision" '. + {revision:$revision}' <<< "$payload"
)

function lemper_panel_firewall_job() (
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" verb="$3" request fd
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true && "$verb" == review ]] || return 3
    request=$(lemper_panel_firewall_ssh_request) || return "$?"
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || { [[ $? == 5 ]] && return 5; return 1; }
    lemper_panel_firewall_ssh_review "$tree" "$request"
) 2>/dev/null

function lemper_panel_firewall_policy_normalize() {
    jq -cesS '
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["rules", "subject"])
        | select(.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
        | select(.rules | type == "array" and length >= 1 and length <= 32)
        | select(all(.rules[];
              type == "object" and keys == ["port", "protocol", "sources"]
              and (.protocol == "tcp" or .protocol == "udp")
              and (.port | type == "number" and floor == . and . >= 1 and . <= 65535)
              and (.sources | type == "array" and length >= 1 and length <= 8)
              and all(.sources[]; type == "string" and test("^[0-9A-Fa-f:.]+/[0-9]{1,3}$"))
              and (.sources | length == (unique | length))
              and (.sources == (.sources | sort))
            ))
        | select([.rules[] | "\(.protocol)/\(.port)"] | length == (unique | length))
        | .rules |= sort_by(.port, .protocol)
    '
}

function lemper_panel_firewall_policy_request() (
    set -o pipefail
    # Keep aligned with servicejobs.MaxPolicyRequest in the panel consumer.
    local raw limit=16384
    raw=$(timeout -k 1s 2s head -c $((limit + 1)) | jq -Rers --argjson limit "$limit" \
        'select(utf8bytelength <= $limit and index("\u0000") == null)') || return 3
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\[\\]\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null || return 3
    jq --stream -es '
        [.[] | select(length == 2 and (.[0] | length) == 1) | .[0][0]]
        | length == (unique | length)
    ' <<< "$raw" >/dev/null || return 3
    lemper_panel_firewall_policy_normalize <<< "$raw" || return 3
)

function lemper_panel_firewall_policy_cidrs() (
    set -o pipefail
    local request="$1" source address bits sources
    sources=$(jq -er '.rules[].sources[]' <<< "$request") || return 1
    while IFS= read -r source; do
        [[ "$source" =~ ^([^/]+)/([0-9]{1,3})$ ]] || return 1
        address=${BASH_REMATCH[1]} bits=${BASH_REMATCH[2]}
        if [[ "$address" == *:* ]]; then
            core_is_valid_ipv6 "$address" && ((10#$bits <= 128)) || return 1
        else
            core_is_valid_ipv4 "$address" && ((10#$bits <= 32)) || return 1
        fi
    done <<< "$sources"
)

function lemper_panel_firewall_policy_sockets() (
    set -o pipefail
    timeout -k 1s 2s /usr/bin/ss -H -lntup 2>/dev/null | awk '
        BEGIN { count = 0 }
        {
            protocol = $1
            if (protocol != "tcp" && protocol != "udp") next
            local = $5
            position = match(local, /:[0-9]+$/)
            if (position == 0) next
            port = substr(local, position + 1) + 0
            address = substr(local, 1, position - 1)
            if (address ~ /^\[.*\]$/) address = substr(address, 2, length(address) - 2)
            if (address ~ /%/ || address == "::1" || address ~ /^127[.]/ || address ~ /^::ffff:127[.]/) next
            if (address != "*" && address !~ /^[0-9A-Fa-f:.]+$/) next
            if (port < 1 || port > 65535) next
            service = ""
            if (match($0, /users:\(\("/)) {
                rest = substr($0, RSTART + RLENGTH)
                if (match(rest, /^[A-Za-z0-9._+-]+/)) service = substr(rest, RSTART, RLENGTH)
                if (service !~ /^[A-Za-z0-9._+-]+$/ || length(service) > 64) service = ""
            }
            key = protocol "\t" address "\t" port "\t" service
            if (seen[key]++) next
            if (++count > 128) next
            print key
        }
    ' | LC_ALL=C sort
)

function lemper_panel_firewall_policy_ruleset() {
    jq -r '
        def has4: contains(":") | not;
        "add table inet lemper\n" +
        "delete table inet lemper\n" +
        "table inet lemper {\n" +
        " chain input { type filter hook input priority 0; policy drop;\n" +
        "  iifname \"lo\" accept\n" +
        "  ct state established,related accept\n" +
        "  ct state invalid drop\n" +
        "  meta l4proto { icmp, ipv6-icmp } accept\n" +
        ([.rules[] as $rule
          | ([$rule.sources[] | select(has4)] | unique) as $sources4
          | ([$rule.sources[] | select(has4 | not)] | unique) as $sources6
          | (if ($sources4 | length) > 0 then
               "  ip saddr { \($sources4 | join(", ")) } \($rule.protocol) dport \($rule.port) accept"
             else empty end),
            (if ($sources6 | length) > 0 then
               "  ip6 saddr { \($sources6 | join(", ")) } \($rule.protocol) dport \($rule.port) accept"
             else empty end)
         ] | join("\n")) +
        "\n }\n}\n"
    ' <<< "$1"
}

function lemper_panel_firewall_policy_revision() {
    local installation="$1" subject="$2" authority="$3" ruleset="$4" revision
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] || return 1
    revision=$(printf '%s\0%s\0%s\0%s' "$installation" "$subject" "$authority" "$ruleset" | sha256sum) || return 1
    printf '%s\n' "${revision%% *}"
}

function lemper_panel_firewall_policy_review() (
    set -o pipefail
    local tree="$1" request="$2" subject proposed authority generation installation
    local current current_state=available sockets listener_state=complete sockets_json ruleset ruleset_state=valid
    local warnings observed payload revision candidate_revision managed_table=absent

    subject=$(jq -er '.subject' <<< "$request") || return 3
    proposed=$(jq -cer '.rules' <<< "$request") || return 3
    lemper_panel_firewall_policy_cidrs "$request" || return 3
    authority=$(lemper_panel_service_authority "$tree" "$subject" firewall.review) || return 3
    generation=$(jq -er '.generation' <<< "$authority") || return 3
    installation=${LEMPER_PANEL_INSTALLATION:-}
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] || return 3

    if current=$(lemper_panel_firewall_ssh_current_ports); then
        current=$(printf '%s\n' "$current" | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber) | sort') || return 1
    else
        current_state=unavailable current='[]'
    fi
    if sockets=$(lemper_panel_firewall_policy_sockets); then
        sockets_json=$(printf '%s\n' "$sockets" | jq -Rsc '
            split("\n") | map(select(length > 0) | split("\t") | select(length == 4)
                | {protocol:.[0], address:.[1], port:(.[2] | tonumber), service:.[3]})
            | unique_by([.protocol, .address, .port, .service])
            | sort_by([.protocol, .address, .port, .service])
        ') || return 1
    else
        listener_state=unavailable sockets_json='[]'
    fi

    ruleset=$(lemper_panel_firewall_policy_ruleset "$request") || return 1
    candidate_revision=$(lemper_panel_firewall_policy_revision "$installation" "$subject" "$authority" "$ruleset") || return 1
    if command -v nft >/dev/null 2>&1; then
        printf '%s' "$ruleset" | timeout -k 1s 2s nft -c -f - >/dev/null 2>&1 || return 1
        nft list table inet lemper >/dev/null 2>&1 && managed_table=active
    else
        ruleset_state=unchecked managed_table=unavailable
    fi

    warnings=$(jq -nc --argjson proposed "$proposed" --argjson current "$current" --argjson sockets "$sockets_json" \
        --arg current_state "$current_state" --arg listener_state "$listener_state" \
        --arg ruleset_state "$ruleset_state" --arg managed_table "$managed_table" '
        ([$proposed[] | select(.protocol == "tcp") | .port]) as $tcp
        | [
          (if $current_state == "available" then
             [$current[] as $port | select(($tcp | index($port)) == null) | $port] as $dropped
             | if ($dropped | length) > 0 then
                 "Current sshd port(s) \($dropped | join(", ")) are not in the proposed policy. Removing them can end the current management path."
               else empty end
           else "Current sshd ports could not be verified; the management path is incomplete." end),
          (if $listener_state == "unavailable" then
             "Listening sockets could not be verified; affected services are incomplete."
           else empty end),
          (if $ruleset_state == "unchecked" then
             "The candidate ruleset could not be checked by nft; treat this preview as incomplete."
           else empty end),
          (if $managed_table == "absent" then
             "No active managed inet lemper table was observed; this preview would install a new scoped table."
           elif $managed_table == "unavailable" then
             "The current inet lemper table could not be observed."
           else empty end),
          (if any($proposed[]; any(.sources[]; test("/0$"))) then
             "At least one rule accepts every source in its address family. Restrict sources where possible."
           else empty end),
          "The preview keeps loopback, established/related connections and ICMP accepted.",
          "This preview covers only table inet lemper; provider, UFW, CSF, APF and unrelated tables are not changed."
        ]') || return 1

    observed=$(LC_ALL=C date -u '+%Y-%m-%dT%H:%M:%SZ') &&
        [[ "$observed" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
    payload=$(jq -ncS --argjson generation "$generation" --argjson proposed "$proposed" --argjson current "$current" \
        --argjson sockets "$sockets_json" --arg ruleset "$ruleset" --arg ruleset_state "$ruleset_state" \
        --arg candidate_revision "$candidate_revision" \
        --argjson warnings "$warnings" --arg current_state "$current_state" --arg listener_state "$listener_state" \
        --arg managed_table "$managed_table" --arg observed "$observed" '
        def has4: contains(":") | not;
        def reach($sources; $family):
            [$sources[] | select((has4) == ($family == "ipv4"))] as $list
            | if ($list | length) == 0 then "blocked"
              elif any($list[]; test("/0$")) then "any"
              else "restricted" end;
        def rules: [$proposed[] as $rule
            | {protocol:$rule.protocol, port:$rule.port, sources:$rule.sources,
               reachability:{ipv4:reach($rule.sources; "ipv4"), ipv6:reach($rule.sources; "ipv6")},
               listeners:[$sockets[] | select(.protocol == $rule.protocol and .port == $rule.port)
                   | {address,port,service}] | .[0:16]}];
        ([$proposed[] | select(.protocol == "tcp") | .port]) as $tcp
        | {service:"firewall", action:"policy-review", $generation, candidate_revision:$candidate_revision,
         validation:(if $current_state == "available" and $listener_state == "complete" and $ruleset_state == "valid"
                     then "valid" else "unchecked" end),
         ruleset_state:$ruleset_state, ruleset:$ruleset, rules:rules,
         current_ports:$current, current_ports_state:$current_state, listener_state:$listener_state,
         management_covered:(if $current_state == "available" then
             ([$current[] as $port | select(($tcp | index($port)) == null)] | length) == 0
           else false end),
         warnings:$warnings, observed_at:$observed}') || return 1
    revision=$(printf '%s\0%s\0%s\0%s' "$installation" "$subject" "$authority" "$payload" | sha256sum) || return 1
    revision=${revision%% *}
    jq -c --arg revision "$revision" '. + {revision:$revision}' <<< "$payload"
)

function lemper_panel_firewall_policy_apply_request() (
    set -o pipefail
    # Keep aligned with servicejobs.MaxPolicyApplyRequest in the panel consumer.
    local raw limit=24576 request policy
    raw=$(timeout -k 1s 2s head -c $((limit + 1)) | jq -Rers --argjson limit "$limit" \
        'select(utf8bytelength <= $limit and index("\u0000") == null)') || return 3
    jq -Rse 'gsub("\"(?:[^\"\\\\]|\\\\.)*\"";"S") | test("\\A(?:[S{}:,\\[\\]\\x20\\t\\r\\n]|\\b[1-9][0-9]{0,9}\\b)*\\z")' \
        <<< "$raw" >/dev/null || return 3
    jq --stream -es '
        [.[] | select(length == 2 and (.[0] | length) == 1) | .[0][0]]
        | length == (unique | length)
    ' <<< "$raw" >/dev/null || return 3
    request=$(jq -cesS '
        select(length == 1) | .[0]
        | select(type == "object" and keys == ["candidate_revision", "generation", "request_id", "rules", "subject"])
        | select(.subject | type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z"))
        | select(.request_id | type == "string" and test("\\A[a-f0-9]{64}\\z"))
        | select(.candidate_revision | type == "string" and test("\\A[a-f0-9]{64}\\z"))
        | select(.generation | type == "number" and floor == . and . > 0 and . <= 2147483647)
        | {subject, generation, request_id, candidate_revision, rules}
    ' <<< "$raw") || return 3
    policy=$(jq -c '{subject, rules}' <<< "$request") || return 3
    policy=$(lemper_panel_firewall_policy_normalize <<< "$policy") || return 3
    jq -c --argjson policy "$policy" '.rules = $policy.rules' <<< "$request"
)

function lemper_panel_firewall_policy_apply() (
    set -o pipefail
    local tree="$1" request="$2" subject generation request_id candidate_revision authority installation
    local ruleset current port candidate_file rc
    local -A allowed=()
    subject=$(jq -er '.subject' <<< "$request") || return 3
    generation=$(jq -er '.generation' <<< "$request") || return 3
    request_id=$(jq -er '.request_id' <<< "$request") || return 3
    candidate_revision=$(jq -er '.candidate_revision' <<< "$request") || return 3
    authority=$(lemper_panel_service_authority "$tree" "$subject" firewall.apply) || return 3
    [[ "$(jq -er '.generation' <<< "$authority")" == "$generation" ]] || return 4
    installation=${LEMPER_PANEL_INSTALLATION:-}
    [[ "$installation" =~ ^[0-9a-f]{64}$ ]] || return 3
    ruleset=$(lemper_panel_firewall_policy_ruleset "$request") || return 1
    [[ "$(lemper_panel_firewall_policy_revision "$installation" "$subject" "$authority" "$ruleset")" == "$candidate_revision" ]] || return 4
    current=$(lemper_panel_firewall_ssh_current_ports) || return 4
    while IFS= read -r port; do
        [[ -n "$port" ]] && allowed[$port]=1
    done < <(jq -r '.rules[] | select(.protocol == "tcp") | .port' <<< "$request")
    [[ ${#allowed[@]} -gt 0 ]] || return 4
    while IFS= read -r port; do
        [[ -n "$port" && -n "${allowed[$port]:-}" ]] || return 4
    done <<< "$current"
    command -v nft >/dev/null 2>&1 || return 1
    printf '%s' "$ruleset" | timeout -k 1s 2s nft -c -f - >/dev/null 2>&1 || return 4
    candidate_file=$(mktemp "${TMPDIR:-/tmp}/.lemper-firewall.XXXXXXXX") || return 1
    trap 'rm -f -- "$candidate_file"' EXIT
    printf '%s\n' "$ruleset" > "$candidate_file" || return 1
    chmod 0600 "$candidate_file" || return 1
    lemper_load_module services/firewall/nftables || return 1
    rc=0
    lemper_nft_apply_reviewed "$candidate_file" "$candidate_revision" "$request_id" "$subject" "$generation" >/dev/null || rc=$?
    case "$rc" in
        0|6) jq -nc --argjson generation "$generation" --arg revision "$candidate_revision" --arg request_id "$request_id" \
                 '{service:"firewall",action:"policy-apply",$request_id,$generation,state:"pending",$revision}' ;;
        7) jq -nc --argjson generation "$generation" --arg revision "$candidate_revision" --arg request_id "$request_id" \
                 '{service:"firewall",action:"policy-apply",$request_id,$generation,state:"confirmed",$revision}' ;;
        *) return "$rc" ;;
    esac
)

function lemper_panel_firewall_policy_job() (
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" verb="$3" request fd
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true && "$verb" =~ ^(review|apply)$ ]] || return 3
    case "$verb" in
        review) request=$(lemper_panel_firewall_policy_request) || return "$?" ;;
        apply) request=$(lemper_panel_firewall_policy_apply_request) || return "$?" ;;
    esac
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    lemper_acquire_operation_lock "$lock" "$fd" || { [[ $? == 5 ]] && return 5; return 1; }
    case "$verb" in
        review) lemper_panel_firewall_policy_review "$tree" "$request" ;;
        apply) lemper_panel_firewall_policy_apply "$tree" "$request" ;;
    esac
) 2>/dev/null

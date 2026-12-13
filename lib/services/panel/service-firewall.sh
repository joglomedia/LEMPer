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
        $1 == "port" && $2 ~ /^[0-9]{1,5}$/ {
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
    flock -n -E 5 "$fd" || { [[ $? == 5 ]] && return 5; return 1; }
    lemper_panel_firewall_ssh_review "$tree" "$request"
) 2>/dev/null

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel DNS Record Editing                                         |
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

# Read one bounded UTF-8 document. The only numbers on this wire are unsigned
# decimal integers. Check their spelling before jq can round or normalize them.
function lemper_panel_dns_edit_request() {
    local verb="$1" work="$2"
    head -c 32769 >"$work/raw" || return 1
    [[ "$(stat -c %s -- "$work/raw")" -le 32768 ]] &&
        iconv -f UTF-8 -t UTF-8 "$work/raw" >/dev/null &&
        cmp -s -- "$work/raw" <(tr -d '\000' <"$work/raw") || return 6
    jq -Rse '
        gsub("\"(?:[^\"\\\\\\x00-\\x1f]|\\\\(?:[\"\\\\/bfnrt]|u[0-9a-fA-F]{4}))*\""; "S")
        | test("\\A(?:[S\\x20\\t\\r\\n,:{}\\[\\]]|\\b(?:0|[1-9][0-9]{0,9})\\b)*\\z")
    ' "$work/raw" >/dev/null || return 6
    # Count scalar/empty members and the end of each nonempty member container.
    # This also detects repeated arrays when their lengths or contents differ.
    jq --stream -ne '
        [inputs | select((length == 2 and (.[0]|length) == 1) or
                         (length == 1 and (.[0]|length) == 2)) | .[0][0]]
        | length == (unique | length)
    ' "$work/raw" >/dev/null || return 6
    jq -ces --arg verb "$verb" '
        def id: type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");
        def digest: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def uint: type == "number" and floor == . and . >= 0 and . <= 2147483647;
        ["base","generation","incarnation","subject","zone"] as $target
        | select(length == 1) | .[0] | select(type == "object" and (.subject|id) and (.zone|id)
            and (.generation | uint and . > 0) and (.base|digest)
            and (.incarnation | type == "string" and test("\\A[0-9a-f]{32}\\z")))
        | select(if $verb == "records" then keys == $target else
            keys == (($target + ["owner","type","ttl","values"] + (if $verb == "apply" then ["candidate"] else [] end))|sort)
            and ($verb != "apply" or (.candidate|digest))
            and (.owner | type == "string" and length <= 253 and test("\\A(?:@|[a-z0-9_.-]+)\\z"))
            and (.type | IN("A","AAAA","CNAME","MX","TXT")) and (.ttl|uint)
            and (.values | type == "array" and length <= 16 and all(.[];
                type == "string" and length <= 260 and test("\\A[ -~]*\\z")))
            and ((.values|length) != 0 or .ttl == 0)
            and (.type != "TXT" or all(.values[]; length <= 255)) end)
    ' "$work/raw" >"$work/request" || return 6
}

# Read only addresses inside generated remote blocks. Never copy a key, ACL,
# listener, or queryacl address. Ambiguous configuration means unconfirmed.
function lemper_panel_dns_edit_peers() {
    local file="$1/etc/knot/lemper/knot.conf" raw address
    lemper_panel_root_file "$file" && [[ -s "$file" && "$(stat -c %s -- "$file")" -le 65536 ]] || return 1
    raw=$(LC_ALL=C awk '
        /^[^[:space:]#]/ {
            if (remote && (!count || !address)) bad=1
            remote=($0 == "remote:")
            if ($0 ~ /^remote[[:space:]]*:/ && !remote) bad=1
            count=0; address=0
            next
        }
        !remote || /^[[:space:]]*(#|$)/ {next}
        $1 == "-" && $2 == "id:" && NF == 3 {
            if (count++ && !address) bad=1
            address=0; next
        }
        $1 == "address:" && NF == 2 && $2 ~ /^[0-9A-Fa-f:.]+@53$/ {
            if (!count || address++ || ++total > 16) bad=1
            sub(/@53$/, "", $2); if (seen[$2]++) bad=1
            print $2; next
        }
        $1 == "key:" && NF == 2 {next}
        {bad=1}
        END {if (bad || (remote && (!count || !address))) exit 1}
    ' "$file") || return 1
    if [[ -n "$raw" ]]; then
        while IFS= read -r address; do
            lemper_dns_access_ipv4 "$address" || core_is_valid_ipv6 "$address" || return 1
        done <<< "$raw"
        printf '%s\n' "$raw"
    fi
}

function lemper_panel_dns_edit_secondaries() {
    local domain="$1" expected="$2" peers="$3" server transport serial deadline=$((SECONDS + 10))
    [[ -n "$peers" ]] || { echo none; return; }
    if [[ "$peers" != unconfirmed ]]; then
        while IFS= read -r server; do
            for transport in +notcp +tcp; do
                if ((SECONDS >= deadline)) ||
                    ! serial=$(lemper_panel_dns_answer "$domain" "$server" "$transport" SOA '') ||
                    [[ "$serial" != "$expected" ]]; then
                    echo unconfirmed
                    return
                fi
            done
        done <<< "$peers"
        echo verified
    else
        echo unconfirmed
    fi
}

# Called with the core lock held exclusively. Reserve space for an outcome
# when rotating so each retained attempt stays together with its outcome.
function lemper_panel_dns_edit_audit() {
    local state="$1/var/lib/lemper-panel-dns-edit" request="$2" outcome="$3" uid="$4" file
    lemper_directory_trusted "$state" && [[ "$(stat -c '%u:%g:%a' -- "$state")" == 0:0:700 ]] || return 1
    for file in "$state/audit.jsonl" "$state/audit.previous.jsonl"; do
        [[ -e "$file" || -L "$file" ]] || continue
        lemper_panel_publication_private_file "$file" && [[ "$(stat -c %s -- "$file")" -le 1048576 ]] || return 1
    done
    file="$state/audit.jsonl"
    if [[ "$outcome" == attempt && -f "$file" && "$(stat -c %s -- "$file")" -gt 1046528 ]]; then
        lemper_exec mv -Tf -- "$file" "$state/audit.previous.jsonl" || return 1
    fi
    jq -c --arg outcome "$outcome" --argjson uid "$uid" '
        {time:(now|floor),$outcome,subject,$uid,zone,generation,incarnation,base,candidate}
    ' "$request" >>"$file" && lemper_exec sync -- "$file" && lemper_exec sync -- "$state"
}

# The core publisher targets the running local Knot. Keep alternate inventory
# trees from ever dispatching their verified fixture data to the host daemon.
function lemper_panel_dns_edit_apply_core() {
    [[ -z "$1" ]] || return 1
    shift
    lemper_dns_apply "$@"
}

# This helper returns only after the audit outcome is durable. If the process
# is killed, the durable attempt and core pending ref remain for operator recovery.
function lemper_panel_dns_edit_publish() {
    local tree="$1" work="$2" domain="$3" base="$4" candidate="$5" uid="$6"
    local dir="$tree/etc/knot/lemper/zones/$domain" committed pending outcome=failed
    local published="$tree/etc/knot/lemper/published"
    lemper_panel_root_file "$tree/etc/knot/lemper/knot.conf" &&
        lemper_directory_trusted "$published" && [[ -d "$published" ]] || return 1
    if [[ -e "$published/$domain.conf" || -L "$published/$domain.conf" ]]; then
        lemper_panel_root_file "$published/$domain.conf" || return 1
    fi
    if [[ -e "$dir/$candidate.zone" || -L "$dir/$candidate.zone" ]]; then
        lemper_dns_root_file "$dir/$candidate.zone" &&
            cmp -s -- "$dir/$candidate.zone" "$work/candidate.zone" || return 1
    fi
    lemper_panel_dns_revision "$dir/previous" >/dev/null || return 1
    lemper_panel_dns_edit_audit "$tree" "$work/request" attempt "$uid" || return 1
    # Keep compiler diagnostics, core progress and answers out of both wire and journal.
    local rc=0
    lemper_panel_dns_edit_apply_core "$tree" "$domain" "$work/candidate.zone" "$base" >/dev/null 2>&1 || rc=$?
    if committed=$(lemper_panel_dns_revision "$dir/committed") &&
        pending=$(lemper_panel_dns_revision "$dir/pending"); then
        if [[ "$pending" == "$candidate" && ( "$committed" == "$base" || "$committed" == "$candidate" ) ]]; then
            outcome=pending
        elif [[ "$rc" == 0 && "$committed" == "$candidate" && -z "$pending" ]]; then
            outcome=verified
        fi
    fi
    lemper_panel_dns_edit_audit "$tree" "$work/request" "$outcome" "$uid" || return 1
    [[ "$outcome" != failed ]] || return 1
    printf '%s\n' "$outcome"
}

# Core records/candidate validate the committed file's digest, bound the input
# and enforce RRset policy. Only selected response fields leave this process.
function lemper_panel_dns_edit_locked() {
    local tree="$1" verb="$2" work="$3" target="$4" policy domain base dir preview edit candidate digest primary uid
    local serial peers committed pending reservations
    policy=$(lemper_panel_dns_policy "$tree" "$target" edit) || return "$?"
    domain=$(jq -er .domain <<< "$policy") && base=$(jq -er .base <<< "$target") || return 1
    jq -e --arg base "$base" '.committed == $base and .pending == ""' <<< "$policy" >/dev/null || return 4
    dir="$tree/etc/knot/lemper/zones/$domain"
    if [[ "$verb" == records ]]; then
        lemper_dns_edit_records "$tree" "$domain" "$base" >"$work/records" || return "$?"
        [[ "$(stat -c %s -- "$work/records")" -le 2097152 ]] || return 1
        serial=$(awk -v name="$domain." 'tolower($1)==name && $4=="SOA" {value=$7; n++}
            END {if(n!=1 || value !~ /^[0-9]+$/ || length(value)>10 || value+0>4294967295) exit 1; print value}' \
            "$dir/$base.zone") || return 1
        jq -c --slurpfile rows "$work/records" 'select(($rows|length)==1 and ($rows[0]|type)=="array")
            | del(.subject) + {records:($rows[0] | map({owner,type,ttl,values}))}' <<< "$target" >"$work/result" || return 1
    else
        edit=$(jq -c '{owner,type,ttl,values}' "$work/request") || return 1
        lemper_dns_edit_candidate "$tree" "$domain" "$base" "$edit" "$work" >"$work/proposal" || return "$?"
        preview=$(jq -ces '
            select(length == 1) | .[0] | select((.candidate|type == "string" and test("\\A[0-9a-f]{64}\\z"))
                and (.serial|type == "number" and floor == . and . >= 0 and . <= 4294967295))
            | {candidate,serial,before:(.before|{ttl,values}),after:(.after|{ttl,values})}
        ' "$work/proposal") || return 1
        candidate=$(jq -er .candidate <<< "$preview") && serial=$(jq -er .serial <<< "$preview") &&
            lemper_panel_publication_root_file "$work/candidate.zone" &&
            digest=$(sha256sum -- "$work/candidate.zone") && [[ "${digest%% *}" == "$candidate" ]] || return 1
        if [[ "$verb" == preview ]]; then
            jq -ce --slurpfile preview <(printf '%s' "$preview") 'del(.subject) + $preview[0]' \
                <<< "$target" >"$work/result" || return 1
            return 0
        fi
        [[ "$candidate" == "$(jq -er .candidate "$work/request")" ]] || return 4
        uid=$(jq -er .uid <<< "$policy") || return 1
        primary=$(lemper_panel_dns_edit_publish "$tree" "$work" "$domain" "$base" "$candidate" "$uid") || return "$?"
        committed=$(lemper_panel_dns_revision "$dir/committed") && pending=$(lemper_panel_dns_revision "$dir/pending") &&
            policy=$(jq -c --arg committed "$committed" --arg pending "$pending" '. + {$committed,$pending}' <<< "$policy") &&
            jq -c --arg primary "$primary" --arg candidate "$candidate" --argjson serial "$serial" \
                'del(.subject) + {$primary,$candidate,$serial}' <<< "$target" >"$work/result" || return 1
    fi
    peers=$(lemper_panel_dns_edit_peers "$tree") || peers=unconfirmed
    if [[ -n "$peers" && "$peers" != unconfirmed ]]; then
        reservations=$(lemper_dns_edit_policy "$dir/panel-reserved") &&
            sha256sum <"$reservations" >"$work/reservations" || return 3
    fi
    printf '%s' "$policy" >"$work/policy" && printf '%s' "$peers" >"$work/peers" && printf '%s' "$serial" >"$work/serial"
}

function lemper_panel_dns_edit_recheck() {
    local tree="$1" target="$2" work="$3" policy peers domain reservations digest
    policy=$(lemper_panel_dns_policy "$tree" "$target" edit) || return "$?"
    peers=$(lemper_panel_dns_edit_peers "$tree") || peers=unconfirmed
    [[ "$policy" == "$(<"$work/policy")" && "$peers" == "$(<"$work/peers")" ]] || return 4
    domain=$(jq -er .domain <<< "$policy") &&
        reservations=$(lemper_dns_edit_policy "$tree/etc/knot/lemper/zones/$domain/panel-reserved") &&
        digest=$(sha256sum <"$reservations") || return 3
    [[ "$digest" == "$(<"$work/reservations")" ]] || return 4
}

function lemper_panel_dns_edit_job() (
    set +x
    set -o pipefail
    umask 077
    local tree="$1" lock="$2" verb="$3" work target mode=-s domain peers secondaries
    [[ $# == 3 && "$EUID" == 0 && "${DRYRUN:-false}" != true && "$verb" =~ ^(records|preview|apply)$ ]] || return 3
    work=$(lemper_exec mktemp -d) || return 1
    trap 'lemper_exec rm -rf -- "$work"' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    lemper_panel_dns_edit_request "$verb" "$work" || return "$?"
    target=$(jq -ce '{subject,zone,generation,incarnation,base}' "$work/request") || return 1
    [[ "$verb" != apply ]] || mode=-x
    lemper_panel_dns_with_locks "$tree" "$lock" "$mode" lemper_panel_dns_edit_locked "$verb" "$work" "$target" || return "$?"
    if [[ "$verb" != preview ]]; then
        domain=$(jq -er .domain "$work/policy") && peers=$(cat -- "$work/peers") || return 1
        secondaries=$(lemper_panel_dns_edit_secondaries "$domain" "$(<"$work/serial")" "$peers") || return 1
        if [[ -n "$peers" && "$peers" != unconfirmed ]]; then
            lemper_panel_dns_with_locks "$tree" "$lock" -s lemper_panel_dns_edit_recheck "$target" "$work" || return "$?"
        fi
        jq -ce --arg secondaries "$secondaries" '. + {$secondaries}' "$work/result" >"$work/response" || return 1
    else
        lemper_exec mv -- "$work/result" "$work/response" || return 1
    fi
    [[ -s "$work/response" && "$(stat -c %s -- "$work/response")" -le 2097152 ]] || return 1
    cat -- "$work/response"
)

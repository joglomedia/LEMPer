#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Verified Site Backups                                            |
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

# Older Restic versions report a short snapshot ID in the backup summary.
# Resolve that invocation's ID and check actual directory nodes, including
# empty sites. Absolute sources retain their complete hierarchy in Restic.
function lemper_restic_site_snapshot() (
    set -o pipefail
    local prefix
    prefix=$(lemper_exec restic backup --json --tag lemper-data --exclude "$RESTIC_PASSWORD_FILE" -- "$@" |
        jq -ner '[inputs | select(.message_type == "summary") | .snapshot_id]
            | select(length == 1) | .[0] | strings | select(test("\\A([0-9a-f]{8}|[0-9a-f]{64})\\z"))') || return 1
    lemper_exec restic ls --json --no-cache "$prefix" "$@" | jq -ner --arg prefix "$prefix" --args '
        $ARGS.positional as $roots | input as $snapshot
        | select(($snapshot.struct_type // $snapshot.message_type) == "snapshot"
            and ($snapshot.id | test("\\A[0-9a-f]{64}\\z") and startswith($prefix))
            and ($snapshot.paths | sort) == ($roots | sort)
            and ($snapshot.tags | index("lemper-data")) != null)
        | reduce inputs as $entry ($roots;
            if ($entry.struct_type // $entry.message_type) == "node" and $entry.type == "dir"
            then . - [$entry.path] else . end)
        | select(length == 0) | [$snapshot.id, $snapshot.time] | @tsv
    ' "$@"
)

# Read the exact snapshot members below one verified root without extracting
# tenant files. Outputs file count, node count (inodes) and regular-file bytes.
function lemper_restic_site_archive_facts() {
    local snapshot="$1" root="$2"
    [[ "$snapshot" =~ ^[a-f0-9]{64}$ && "$root" == /* && "$root" != *[[:cntrl:]]* ]] || return 1
    lemper_restic_run ls --json --no-cache "$snapshot" "$root" | jq -ner --arg snapshot "$snapshot" --arg root "$root" '
        input as $snap
        | select(($snap.struct_type // $snap.message_type) == "snapshot"
            and $snap.id == $snapshot and ($snap.tags | index("lemper-data")) != null
            and ($snap.paths | index($root)) != null)
        | reduce inputs as $entry ({files:0,inodes:0,bytes:0};
            if (($entry.struct_type // $entry.message_type) == "node")
               and ($entry.path == $root or ($entry.path | startswith($root + "/"))) then
                .inodes += 1
                | if $entry.type == "file" then
                      .files += 1
                      | .bytes += (($entry.size // 0) | if type == "number" and . >= 0 and floor == . then . else 0 end)
                  else . end
            else . end)
        | select(.inodes > 0) | [.files,.inodes,.bytes] | @tsv
    '
}

function lemper_restic_site_receipt_target() {
    [[ ! -e "$1" && ! -L "$1" ]] || {
        lemper_panel_publication_private_file "$1" && [[ "$(stat -c %g -- "$1")" == 0 &&
            "$(stat -c %s -- "$1")" -le 32768 ]]
    }
}

# Return verified recovery points already recorded for the exact site binding.
# A malformed, foreign or oversized receipt contributes no history so a fresh
# verified snapshot can replace it without trusting earlier contents.
function lemper_restic_site_history() {
    local file="$1" binding="$2"
    [[ -f "$file" && ! -L "$file" && "$(stat -c %s -- "$file")" -le 32768 ]] ||
        { printf '[]\n'; return 0; }
    jq --stream -es '
        (map(select(length == 2) | .[0]) | length == (unique | length)) and
        ([.[] | select(length == 1) | .[0][:-1]] | all(. == [] or . == ["binding"]
            or . == ["recovery_points"]
            or (length == 2 and .[0] == "recovery_points" and (.[1] | type == "number"))))
    ' "$file" >/dev/null 2>&1 || { printf '[]\n'; return 0; }
    jq -ces --argjson binding "$binding" '
        def timestamp: type == "number" and . > 0 and floor == . and . <= now;
        def snapshot: type == "string" and test("\\A[0-9a-f]{64}\\z");
        def point: type == "object" and keys == ["backed_up_at","snapshot","verified_at"]
            and (.snapshot | snapshot) and (.backed_up_at | timestamp)
            and (.verified_at | timestamp) and .backed_up_at <= .verified_at;
        select(length == 1) | .[0] | select(type == "object" and .binding == $binding)
        | if .version == 2 and keys == ["backed_up_at","binding","snapshot","verified_at","version"]
             and (.snapshot | snapshot) and (.backed_up_at | timestamp)
             and (.verified_at | timestamp) and .backed_up_at <= .verified_at then
              [{snapshot, backed_up_at, verified_at}]
          elif .version == 3 and keys == ["backed_up_at","binding","recovery_points","snapshot","verified_at","version"]
               and (.recovery_points | type == "array" and length > 0 and length <= 8
                    and all(.[]; point)) then
              [.recovery_points[] | select(point)]
          else []
          end
    ' "$file" 2>/dev/null || printf '[]\n'
}

# Restore any earlier receipts if a later recheck or atomic rename fails.
# 'stage', 'store' and 'publishing' belong to the locked backup subshell.
function lemper_restic_site_receipts_cleanup() {
    local status="$1" site
    if (( status != 0 )); then
        for site in "${publishing[@]}"; do
            [[ ! -e "$stage/new.$site" ]] || continue
            if [[ -e "$stage/old.$site" ]]; then
                lemper_exec mv -fT -- "$stage/old.$site" "$store/$site.json" || return 1
            else
                lemper_exec rm -f -- "$store/$site.json" || return 1
            fi
        done
    fi
    lemper_exec rm -rf --one-file-system -- "$stage"
}

# The CLI supplies the fixed host tree ('') and holds the shared operation lock.
function lemper_restic_backup_sites() (
    set +x
    set -o pipefail
    umask 077
    local LC_ALL=C tree="$1" store="$1/var/lib/lemper-panel-site-backups"
    shift
    [[ "$EUID" == 0 && $# -ge 1 && $# -le 64 ]] || return 1
    local site binding root identity previous metadata snapshot snapshot_time backed_up_at verified_at history stage
    local roots=() publishing=()
    local -A bindings=() identities=()
    lemper_restic_environment && lemper_directory_trusted "$store" && [[ -d "${store%/*}" ]] || return 1
    if [[ -e "$store" ]]; then
        [[ -d "$store" && "$(stat -c '%u:%g:%a' -- "$store")" == 0:0:700 ]] || return 1
    fi
    for site in "$@"; do
        [[ "$site" =~ ^[a-z][a-z0-9_-]{0,63}$ && -z "${bindings[$site]+x}" ]] || return 1
        lemper_restic_site_receipt_target "$store/$site.json" || return 1
        binding=$(lemper_panel_site_backup_binding "$tree" "$site") || return 1
        root=$(jq -er --arg site "$site" 'select(.site == $site) | .root | strings' <<< "$binding") || return 1
        lemper_restic_paths_valid "$root" || return 1
        identity=$(stat -c '%d:%i' -- "$root") || return 1
        [[ -z "${identities[$identity]+x}" && "$identity" == "$(jq -er '.dev + ":" + .ino' <<< "$binding")" ]] || return 1
        for previous in "${roots[@]}"; do
            if lemper_panel_publication_overlap "$previous" "$root"; then return 1; fi
        done
        roots+=("$root")
        bindings[$site]="$binding"
        identities[$identity]=1
    done
    [[ "${DRYRUN:-false}" != true ]] || return 0

    metadata=$(lemper_restic_site_snapshot "${roots[@]}") || return 1
    IFS=$'\t' read -r snapshot snapshot_time <<< "$metadata" || return 1
    [[ "$snapshot_time" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || return 1
    backed_up_at=$(date --date="$snapshot_time" +%s) || return 1
    for root in "${roots[@]}"; do
        # Stream authenticated snapshot content through tar without extracting
        # or keeping any tenant files. A present empty directory has a valid tar.
        lemper_exec restic dump --archive tar --no-cache "$snapshot" "$root" | tar -tf - >/dev/null || return 1
    done
    verified_at=$(date +%s) || return 1
    [[ "$backed_up_at" =~ ^[1-9][0-9]*$ && "$verified_at" =~ ^[1-9][0-9]*$ && "$verified_at" -ge "$backed_up_at" ]] || return 1

    if [[ ! -d "$store" ]]; then lemper_exec install -d -m 0700 -o 0 -g 0 -- "$store" || return 1; fi
    stage=$(lemper_exec mktemp -d -- "$store/.pending.XXXXXXXX") || return 1
    trap 'lemper_restic_site_receipts_cleanup "$?" || exit 1' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for site in "$@"; do
        history=$(lemper_restic_site_history "$store/$site.json" "${bindings[$site]}") || return 1
        jq -nce --argjson binding "${bindings[$site]}" --argjson history "$history" \
            --argjson backed_up_at "$backed_up_at" --argjson verified_at "$verified_at" \
            --arg snapshot "$snapshot" '
            [ {snapshot:$snapshot, backed_up_at:$backed_up_at, verified_at:$verified_at} ]
            + ($history | map(select(.snapshot != $snapshot)))
            | reduce .[] as $point ([]; if any(.[]; .snapshot == $point.snapshot)
                  then . else . + [$point] end)
            | [range(0;length) as $i | .[$i] + {rank:$i}]
            | sort_by([-.backed_up_at, .rank])
            | .[0:8] | map(del(.rank))
            | {version:3, binding:$binding, snapshot:.[0].snapshot,
               backed_up_at:.[0].backed_up_at, verified_at:.[0].verified_at, recovery_points:.}
        ' > "$stage/new.$site" &&
            lemper_exec chown 0:0 -- "$stage/new.$site" || return 1
        if [[ -f "$store/$site.json" ]]; then
            lemper_exec cp -p -- "$store/$site.json" "$stage/old.$site" || return 1
        fi
    done
    for site in "$@"; do
        binding=$(lemper_panel_site_backup_binding "$tree" "$site") && [[ "$binding" == "${bindings[$site]}" ]] || return 1
        root=$(jq -er '.root' <<< "$binding") && lemper_restic_paths_valid "$root" || return 1
        publishing+=("$site")
        lemper_exec mv -fT -- "$stage/new.$site" "$store/$site.json" || return 1
    done
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel TLS Renewal Service                                        |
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

function lemper_panel_tls_nginx() {
    local domain="$1" conf="$2" root="$3" code dump refs file kind path server selected canonical
    local enabled="/etc/nginx/sites-enabled/$domain.conf" live="/etc/letsencrypt/live/$domain"
    local archive="/etc/letsencrypt/archive/$domain" certs=0 keys=0
    code=$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")") || return 1
    lemper_panel_root_file /etc/nginx/nginx.conf || return 3
    dump=$(set -o pipefail; timeout --foreground -k 1s 5s /usr/sbin/nginx -T | head -c 2097153) || return 1
    [[ ${#dump} -lt 2097152 ]] || return 1
    refs=$(LEMPER_TLS_CHECK_ROOT="$root" awk -v domain="$domain" -v live="$live" \
        -v enabled="$enabled" -v resolved="$conf" -f "$code/tls-nginx.awk" <<< "$dump") || return 3
    selected="${refs##*$'\n'}"
    while IFS=$'\t' read -r file kind path server; do
        canonical=$(realpath -e -- "$path") || return 3
        if [[ "$path" == "$live/"* || "$canonical" == "$archive/"* ||
              "$path" -ef "$live/cert.pem" || "$path" -ef "$live/chain.pem" ||
              "$path" -ef "$live/fullchain.pem" || "$path" -ef "$live/privkey.pem" ]]; then
            [[ "$server" == "$selected" && ( "$file" == "$enabled" || "$file" == "$conf" ) ]] || return 3
            case "$kind:$path" in
                "ssl_certificate:$live/fullchain.pem") ((certs+=1)) ;;
                "ssl_certificate_key:$live/privkey.pem") ((keys+=1)) ;;
                "ssl_trusted_certificate:$live/fullchain.pem") ;;
                *) return 3 ;;
            esac
        fi
    done <<< "${refs%$'\n'*}"
    [[ "$certs:$keys" == 1:1 ]] || return 3
}

function lemper_panel_tls_render_target() {
    local site="$1" generation="$2" domain="$3" fingerprint="$4" end="$5" expires
    expires=$(date -u -d "@$end" +%FT%TZ) || return 1
    jq -cn --arg site "$site" --argjson generation "$generation" --arg domain "$domain" \
        --arg fingerprint "$fingerprint" --arg expires "$expires" '{$site,$generation,$domain,$fingerprint,$expires}'
}

function lemper_panel_tls_reload() {
    timeout --foreground -k 1s 5s /usr/sbin/nginx -t >/dev/null &&
        lemper_exec timeout --foreground -k 1s 10s /usr/bin/systemctl reload nginx.service >/dev/null
}

function lemper_panel_tls_target() {
    local action="$1" row="$2" baseline="$3" site generation domain owner login uid root actor_login actor_uid
    local conf disk fingerprint start end before served attempt status=0 previous_end minimum_remaining live
    IFS=$'\t' read -r site generation domain owner login uid root actor_login actor_uid <<< "$row"
    [[ -n "$owner" ]] && lemper_panel_publication_account "$actor_login" "$actor_uid" >/dev/null &&
        lemper_panel_publication_account "$login" "$uid" >/dev/null || return 3
    conf=$(lemper_panel_tls_site "$domain" "$login" "$uid" "$root") || return $?
    lemper_panel_tls_lineage "$domain" || return $?
    live="/etc/letsencrypt/live/$domain"
    disk=$(lemper_panel_tls_disk_leaf "$domain" "$live" /etc/ssl/certs/ca-certificates.crt observed) || return $?
    read -r fingerprint start end <<< "$disk"
    served=$(lemper_panel_tls_served_leaf "$domain" observed) && [[ "$served" == "$fingerprint" ]] || return 4
    lemper_panel_tls_nginx "$domain" "$conf" "$root" || return $?
    if [[ "$action" != renew ]]; then
        lemper_panel_tls_render_target "$site" "$generation" "$domain" "$fingerprint" "$end"
        return $?
    fi
    [[ "$baseline" == "$fingerprint" ]] || return 4

    before="$fingerprint"
    previous_end="$end"
    lemper_panel_tls_renew_lineage "$domain" || status=$?
    # A command can fail after Certbot switched the live symlinks. Reconcile
    # its effect before choosing the result or trying to reload Nginx.
    lemper_panel_tls_lineage "$domain" &&
        disk=$(lemper_panel_tls_disk_leaf "$domain" "$live" /etc/ssl/certs/ca-certificates.crt current) || return 4
    read -r fingerprint start end <<< "$disk"
    (( end > EPOCHSECONDS )) || return 4
    if [[ "$fingerprint" != "$before" ]]; then
        (( end > previous_end )) || return 4
        # The deploy-hook directories are disabled for the fixed Certbot call.
        # If another service has loaded the new leaf, no reload is necessary.
        if ! served=$(lemper_panel_tls_served_leaf "$domain" current) || [[ "$served" != "$fingerprint" ]]; then
            lemper_panel_tls_reload || return 4
        fi
        for ((attempt=0; attempt<8; attempt++)); do
            if served=$(lemper_panel_tls_served_leaf "$domain" current) && [[ "$served" == "$fingerprint" ]]; then
                lemper_panel_tls_render_target "$site" "$generation" "$domain" "$fingerprint" "$end"
                return $?
            fi
            sleep 0.25
        done
        return 4
    elif (( status == 0 )); then
        # Use a conservative window covering both legacy 30-day Certbot and
        # lifetime-based thresholds. A successful command can skip a due leaf.
        minimum_remaining=$(( (end - start) / 3 ))
        (( minimum_remaining >= 2592000 )) || minimum_remaining=2592000
        (( end - EPOCHSECONDS > minimum_remaining )) || return 4
        served=$(lemper_panel_tls_served_leaf "$domain" current) && [[ "$served" == "$fingerprint" ]] || return 4
        lemper_panel_tls_render_target "$site" "$generation" "$domain" "$fingerprint" "$end"
        return $?
    fi
    served=$(lemper_panel_tls_served_leaf "$domain" current) && [[ "$served" == "$fingerprint" ]] || return 4
    return 1
}

function lemper_panel_tls_installed() {
    local identity=/var/lib/lemper-panel-installation
    lemper_panel_root_file "$identity" &&
        [[ "$(stat -c '%g:%a:%s' -- "$identity")" == 0:644:65 ]] &&
        grep -Exq '[a-f0-9]{64}' "$identity" &&
        lemper_panel_publication_installed ''
}

function lemper_panel_tls_locked() {
    local action="$1" actor="$2" site="${3:-}" generation="${4:-0}" baseline="${5:-}"
    local candidates rows row result output=() status started="$SECONDS"
    lemper_panel_tls_installed || return 3
    candidates=$(lemper_panel_tls_targets "$actor" "$tls_role") || return 1
    rows=$(jq -r --arg action "$action" --arg site "$site" --argjson generation "$generation" '
        .[] | select($action == "list" or (.site == $site and .generation == $generation))
        | [.site,.generation,.domain,.owner,.login,.uid,.root,.actor_login,.actor_uid] | join("\t")
    ' <<< "$candidates") || return 1
    if [[ "$action" != list ]]; then
        [[ -n "$rows" ]] || return 3
        lemper_panel_tls_target "$action" "$rows" "$baseline"
        return $?
    fi
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        (( SECONDS - started < 8 )) || return 1
        if result=$(lemper_panel_tls_target list "$row" ''); then
            output+=("$result")
        else
            status=$?
            [[ "$status" == 3 || "$status" == 4 ]] || return 1
        fi
    done <<< "$rows"
    printf '%s\n' "${output[@]}" | jq -sc .
}

function lemper_panel_tls_entry() (
    local lock="$1" fd status store_fd store=/run/lemper-panel-inventory tls_role=operator
    shift
    local action="${1:-}" actor="${2:-}"
    local id_regex='^[a-z][a-z0-9_-]{0,63}$'
    [[ "$actor" =~ $id_regex ]] || return 3
    if [[ "$action" == tenant-* ]]; then
        tls_role=hosting
        action="${action#tenant-}"
    fi
    case "$action:$#" in
        list:2) ;;
        inspect:4|renew:5)
            [[ "$3" =~ $id_regex && "$4" =~ ^[1-9][0-9]{0,9}$ ]] && (( 10#$4 <= 2147483647 )) || return 3
            [[ "$action" != renew || "$5" =~ ^[a-f0-9]{64}$ ]] || return 4
            ;;
        *) return 1 ;;
    esac
    umask 077
    lemper_lock_path "$lock" && exec {fd}>>"$lock" || return 1
    # The installed CLI uses this same lock path. Reserve status 5 for
    # nonblocking contention from flock itself.
    lemper_acquire_operation_lock "$lock" "$fd" || {
        status=$?
        [[ "$status" != 5 ]] || return 5
        return 1
    }
    if [[ "$tls_role" == hosting ]]; then
        lemper_directory_trusted "$store" && [[ -d "$store" ]] && exec {store_fd}<"$store" || return 3
        flock -n -E 5 "$store_fd" || return "$?"
    fi
    lemper_panel_tls_locked "$action" "${@:2}"
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Certbot Lineage Verification                               |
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

# Certbot also reads its default cli.ini when given an explicit --config.
# Allow the distribution's log rotation and interactive messaging settings.
function lemper_panel_tls_global_config() {
    local file="$1"
    [[ -e "$file" || -L "$file" ]] || return 0
    lemper_panel_root_file "$file" && [[ "$(stat -c '%s' -- "$file")" -le 16384 ]] || return 1
    awk '
        /^[ \t]*(#.*)?$/ { next }
        /^[ \t]*max-log-backups[ \t]*=[ \t]*[0-9]+[ \t]*$/ { next }
        /^[ \t]*preconfigured-renewal[ \t]*=[ \t]*(True|true|False|false)[ \t]*$/ { next }
        { exit 1 }
    ' "$file"
}

function lemper_panel_tls_renewal_config() {
    local domain="$1" file="$2" live="$3" archive="$4"
    awk -v domain="$domain" -v live="$live" -v archive="$archive" '
        BEGIN { section=0 }
        function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
        function reject() { invalid=1; exit 1 }
        {
            # ConfigObj comments are harmless, but quoted values, lists other
            # than the expected webroot list, interpolation and hooks are out of scope.
            line=trim($0)
            if (line == "" || line ~ /^#/) next
            if (line == "[renewalparams]" && section == 0) { section=1; next }
            if (line == "[[webroot_map]]" && section == 1) { section=2; next }
            at=index(line, "=")
            if (!at) reject()
            key=trim(substr(line, 1, at-1))
            value=trim(substr(line, at+1))
            if (seen[section,key]++) reject()
            if (section == 0) {
                if (key == "version" && value ~ /^[0-9]+\.[0-9]+\.[0-9]+$/) next
                if (key == "archive_dir" && value == archive) next
                if (key ~ /^(cert|privkey|chain|fullchain)$/ && value == live "/" key ".pem") next
            } else if (section == 1) {
                if (key == "authenticator" && value == "webroot") next
                if (key == "server" && value == "https://acme-v02.api.letsencrypt.org/directory") next
                if (key == "config_dir" && value == "/etc/letsencrypt") next
                if (key == "work_dir" && value == "/var/lib/letsencrypt") next
                if (key == "logs_dir" && value == "/var/log/letsencrypt") next
                if (key == "account" && length(value) == 32 && value ~ /^[0-9a-f]+$/) next
                if (key == "key_type" && value ~ /^(rsa|ecdsa)$/) next
                if (key == "rsa_key_size" && value ~ /^(2048|3072|4096)$/) next
                if (key == "elliptic_curve" && value ~ /^(secp256r1|secp384r1)$/) next
                if (key ~ /^(preferred_challenges|pref_challs)$/ && value ~ /^(http|http-01),?$/) next
                if (key == "webroot_path" && value ~ /^\/var\/lib\/letsencrypt,?$/) next
            } else if (key == domain && value == "/var/lib/letsencrypt") next
            reject()
        }
        END {
            if (invalid || !seen[0,"version"] || !seen[0,"archive_dir"] ||
                !seen[0,"cert"] || !seen[0,"chain"] || !seen[0,"fullchain"] || !seen[0,"privkey"] ||
                !seen[1,"authenticator"] || !seen[1,"server"] || !seen[2,domain]) exit 1
        }
    ' "$file"
}

function lemper_panel_tls_lineage() {
    local domain="$1" base=/etc/letsencrypt
    local live="$base/live/$domain" archive="$base/archive/$domain" renewal="$base/renewal/$domain.conf"
    lemper_panel_root_file "$renewal" && [[ "$(stat -c '%s' -- "$renewal")" -le 16384 ]] &&
        lemper_directory_trusted "$live" && lemper_directory_trusted "$archive" &&
        [[ -d /var/lib/letsencrypt/.well-known/acme-challenge && -d /var/log/letsencrypt ]] &&
        lemper_directory_trusted /var/lib/letsencrypt/.well-known/acme-challenge &&
        lemper_directory_trusted /var/log/letsencrypt &&
        lemper_panel_tls_global_config "$base/cli.ini" || return 3
    lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive" || return 3
    lemper_panel_tls_lineage_links "$domain" "$live" "$archive"
}

function lemper_panel_tls_lineage_links() {
    local domain="$1" live="$2" archive="$3" part file link revision='' mask
    for part in cert chain fullchain privkey; do
        file="$live/$part.pem"
        [[ -L "$file" && "$(stat -c '%u' -- "$file")" == 0 ]] || return 4
        IFS= read -r -d '' link < <(readlink -z -- "$file") || return 4
        [[ "$link" == "../../archive/$domain/$part"* ]] || return 4
        link="${link#"../../archive/$domain/$part"}"
        [[ "$link" =~ ^([1-9][0-9]{0,8})\.pem$ ]] || return 4
        [[ -z "$revision" || "$revision" == "${BASH_REMATCH[1]}" ]] || return 4
        revision="${BASH_REMATCH[1]}"
        mask=07022
        [[ "$part" != privkey ]] || mask=07027
        file="$archive/$part$revision.pem"
        lemper_panel_root_file "$file" "$mask" && [[ "$(stat -c '%s' -- "$file")" -le 1048576 ]] || return 4
    done
}

function lemper_panel_tls_fingerprint() (
    set -o pipefail
    local digest
    digest=$(openssl x509 "$@" -outform DER | sha256sum) || return 1
    printf '%s\n' "${digest%% *}"
)

function lemper_panel_tls_disk_leaf() {
    local domain="$1" live="$2" trust="$3" verification="$4" leaf san dates start end fingerprint timing=()
    leaf=$(openssl x509 -in "$live/cert.pem" -outform PEM) || return 4
    fingerprint=$(lemper_panel_tls_fingerprint <<< "$leaf") &&
        [[ "$fingerprint" == "$(lemper_panel_tls_fingerprint -in "$live/fullchain.pem")" ]] || return 4
    san=$(openssl x509 -noout -ext subjectAltName <<< "$leaf") || return 4
    # Only the site's one DNS name is allowed. Checking a hostname alone
    # would accept wildcard, extra DNS names and non-DNS SAN identifiers.
    [[ "$san" == "X509v3 Subject Alternative Name:"*$'\n'* &&
       "${san#*$'\n'}" == "    DNS:$domain" ]] || return 3
    [[ "$verification" != observed ]] || timing=(-no_check_time)
    openssl verify "${timing[@]}" -purpose sslserver -verify_hostname "$domain" \
        -CAfile "$trust" -no-CApath \
        -untrusted "$live/chain.pem" <<< "$leaf" >/dev/null || return 3
    dates=$(openssl x509 -noout -startdate -enddate <<< "$leaf") || return 4
    [[ "$dates" == notBefore=*$'\n'notAfter=* ]] || return 4
    start=${dates%%$'\n'*}
    start=$(date -u -d "${start#notBefore=}" +%s) &&
        end=$(date -u -d "${dates##*$'\n'notAfter=}" +%s) &&
        (( start <= EPOCHSECONDS && end > start )) || return 4
    printf '%s %s %s\n' "$fingerprint" "$start" "$end"
}

function lemper_panel_tls_served_leaf() (
    set -o pipefail
    local timing=()
    [[ "$2" != observed ]] || timing=(-no_check_time)
    timeout --foreground -k 1s 3s openssl s_client -connect 127.0.0.1:443 -servername "$1" \
        -verify_hostname "$1" -verify_return_error "${timing[@]}" \
        -CAfile /etc/ssl/certs/ca-certificates.crt -no-CApath </dev/null |
        lemper_panel_tls_fingerprint
)

function lemper_panel_tls_certbot() {
    [[ "$1" == certbot ]] || return 1
    shift
    # Suppress per-user cli.ini discovery for this fixed service operation.
    lemper_exec env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C XDG_CONFIG_HOME=/dev/null \
        timeout --foreground -k 5s 180s /usr/bin/certbot "$@" >/dev/null
}

function lemper_panel_tls_renew_lineage() {
    local domain="$1" executable=/usr/bin/certbot target
    if [[ -L "$executable" ]]; then
        [[ "$(stat -c '%u' -- "$executable")" == 0 ]] || return 1
        IFS= read -r -d '' target < <(readlink -z -- "$executable") || return 1
        [[ "$target" == /opt/certbot/bin/certbot ]] || return 1
        executable="$target"
    fi
    lemper_panel_root_file "$executable" && [[ -x "$executable" ]] || return 1
    lemper_ssl_renew_lineage lemper_panel_tls_certbot "$domain" \
        --config /dev/null --config-dir /etc/letsencrypt \
        --work-dir /var/lib/letsencrypt --logs-dir /var/log/letsencrypt \
        --server https://acme-v02.api.letsencrypt.org/directory --non-interactive \
        --no-directory-hooks --no-random-sleep-on-renew
}

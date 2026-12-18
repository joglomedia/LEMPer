#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Mail Service Evidence                                      |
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

function lemper_panel_mail_service_proof() {
    local tree="$1" target="$2" fragment="$3" unit template manifest="$1/var/lib/dpkg/info"
    [[ -z "$4" ]] || return 1
    case "$target" in
        postfix) template=postfix@.service ;;
        dovecot) template=dovecot.service ;;
        *) return 1 ;;
    esac
    [[ "$fragment" == "/lib/systemd/system/$template" || "$fragment" == "/usr/lib/systemd/system/$template" ]] &&
        unit=$(realpath -e -- "$tree$fragment") &&
        [[ "$unit" == "$tree/lib/systemd/system/$template" || "$unit" == "$tree/usr/lib/systemd/system/$template" ]] || return 1
    if [[ "$target" == postfix ]]; then
        lemper_panel_service_package_files "$tree" "$manifest/postfix.md5sums" "$unit" "$tree/usr/sbin/postconf" \
            "$tree/usr/sbin/postmulti" "$tree/usr/sbin/postfix" "$tree/usr/lib/postfix/sbin/master"
    else
        lemper_panel_service_package_files "$tree" "$manifest/dovecot-core.md5sums" "$unit" "$tree/usr/sbin/dovecot" \
            "$tree/usr/bin/doveconf" "$tree/usr/bin/doveadm" &&
            lemper_panel_service_package_files "$tree" "$manifest/dovecot-imapd.md5sums" "$tree/usr/lib/dovecot/imap-login" &&
            lemper_panel_service_package_files "$tree" "$manifest/dovecot-lmtpd.md5sums" "$tree/usr/lib/dovecot/lmtp"
    fi
}

function lemper_panel_mail_service_generation() {
    local root="$1/etc/lemper-mail" target file
    [[ ! -e "$root/installing" && ! -L "$root/installing" && -L "$root/current" &&
        "$(stat -c %u -- "$root/current")" == 0 ]] || return 1
    target=$(readlink -- "$root/current") &&
        [[ "${target%/*}" == "$root/generations" && "${target##*/}" =~ ^\.mail-v1\.[a-zA-Z0-9]+$ ]] &&
        lemper_directory_trusted "$target" && [[ -d "$target" ]] || return 1
    for file in passwd domains.db mailboxes.db sender_login.db virtual_aliases.db; do
        lemper_panel_root_file "$target/$file" || return 1
    done
    printf '%s\n' "$target"
}

function lemper_panel_mail_postconf() {
    [[ -z "$1" ]] || return 1
    shift
    timeout -k 1s 3s /usr/sbin/postconf -c /etc/postfix "$@"
}

function lemper_panel_mail_postfix_profile() {
    local tree="$1" hostname="$2" dkim="$3" settings layout services overrides item cert key
    local root=/etc/lemper-mail filter=unix:lemper-mail-author/filter.sock primary=''
    if [[ "$dkim" == true ]]; then primary=inet:127.0.0.1:8891; filter+=",$primary"; fi
    layout=$(lemper_panel_mail_postconf "$tree" -h config_directory queue_directory daemon_directory \
        multi_instance_name multi_instance_directories multi_instance_enable master_service_disable) &&
        [[ "$layout" == $'/etc/postfix\n/var/spool/postfix\n/usr/lib/postfix/sbin\n\n\nno' ]] &&
        settings=$(lemper_panel_mail_postconf "$tree" -nx) &&
        services=$(lemper_panel_mail_postconf "$tree" -M) &&
        overrides=$(lemper_panel_mail_postconf "$tree" -P) || return 1
    local -a settings_required=(
        "myhostname = $hostname" 'inet_interfaces = all' 'inet_protocols = all'
        'mynetworks = 127.0.0.0/8 [::1]/128'
        'smtpd_relay_restrictions = permit_mynetworks,reject_unauth_destination'
        'smtpd_sasl_auth_enable = no' 'smtpd_sasl_type = dovecot' 'smtpd_sasl_path = private/auth'
        'smtpd_tls_auth_only = yes' 'smtpd_tls_security_level = may' 'smtpd_tls_protocols = >=TLSv1.2'
        'smtpd_tls_mandatory_protocols = >=TLSv1.2'
        "virtual_mailbox_domains = proxy:hash:$root/current/domains"
        "virtual_mailbox_maps = proxy:hash:$root/current/mailboxes"
        "virtual_alias_maps = proxy:hash:$root/current/virtual_aliases"
        "smtpd_sender_login_maps = proxy:hash:$root/current/sender_login"
        'virtual_transport = lmtp:unix:private/dovecot-lmtp'
    )
    for item in "${settings_required[@]}"; do grep -Fxq -- "$item" <<< "$settings" || return 1; done
    [[ "$(lemper_panel_mail_postconf "$tree" -hx smtpd_milters)" == "$primary" ]] &&
        awk '
            $2 == "inet" {
                if ($8 != "smtpd") exit 1
                if ($1 == "smtp") {
                    if (NF != 8 || smtp++) exit 1
                    next
                }
                if ($1 != "submission" || submission++ || (NF-8)%2) exit 1
                for (i=9; i<=NF; i+=2) if ($i != "-o") exit 1
            }
            END {if (smtp != 1 || submission != 1) exit 1}
        ' <<< "$services" || return 1
    local -a overrides_required=(
        'smtpd_tls_security_level = encrypt' 'smtpd_sasl_auth_enable = yes'
        'smtpd_relay_restrictions = permit_sasl_authenticated,reject'
        'smtpd_recipient_restrictions = permit_sasl_authenticated,reject'
        'smtpd_sender_restrictions = reject_authenticated_sender_login_mismatch'
        "smtpd_milters = $filter" 'milter_default_action = tempfail' 'milter_macro_daemon_name = ORIGINATING'
    )
    awk -v count="${#overrides_required[@]}" '
        /^smtp\/inet\// {exit 1}
        /^submission\/inet\// {seen++}
        END {if (seen != count) exit 1}
    ' <<< "$overrides" || return 1
    for item in "${overrides_required[@]}"; do grep -Fxq "submission/inet/$item" <<< "$overrides" || return 1; done
    cert=$(sed -n 's/^smtpd_tls_cert_file = //p' <<< "$settings") &&
        key=$(sed -n 's/^smtpd_tls_key_file = //p' <<< "$settings") &&
        [[ "$cert" == */fullchain.pem && "$key" == "${cert%/*}/privkey.pem" ]] &&
        printf '%s\n' "${cert%/*}"
}

function lemper_panel_mail_dovecot_profile() {
    local tree="$1" config="$2" scratch="$3" hostname="$4" version="$5" template release cert key domain uid
    [[ -z "$tree" ]] && lemper_load_module services/mail/configure &&
        template=$(lemper_mail_dovecot_template "${version#*:}") || return 1
    case "$template" in
        dovecot.conf)
            cert=$(sed -n 's/^ssl_cert = <//p' "$config") && key=$(sed -n 's/^ssl_key = <//p' "$config") || return 1 ;;
        dovecot-2.4.conf)
            cert=$(sed -n 's/^ssl_server_cert_file = //p' "$config") && key=$(sed -n 's/^ssl_server_key_file = //p' "$config") || return 1 ;;
        *) return 1 ;;
    esac
    [[ "$cert" =~ ^/[A-Za-z0-9_./-]+/fullchain\.pem$ && "$key" == "${cert%/*}/privkey.pem" ]] ||
        return 1
    domain=$(sed -n 's/^  postmaster_address = postmaster@//p' "$config") && core_is_valid_fqdn "$domain" &&
        uid=$(id -u vmail) && [[ "$uid" =~ ^[1-9][0-9]*$ ]] &&
        [[ ! -L /var/vmail && -d /var/vmail && "$(stat -c '%u:%G:%a' -- /var/vmail)" == "$uid:vmail:750" ]] ||
        return 1
    release=$(cd -P -- "${BASH_SOURCE[0]%/*}/../../.." && pwd -P) &&
        lemper_mail_template "$release/etc/mail/$template" "$scratch/dovecot.conf" "${cert%/*}" "$hostname" "$domain" \
            /etc/lemper-mail /var/vmail "$uid" &&
        cmp -s -- "$config" "$scratch/dovecot.conf" &&
        timeout -k 1s 3s /usr/bin/doveconf -c /etc/dovecot/dovecot.conf -n > /dev/null &&
        printf '%s\n' "${cert%/*}"
}

function lemper_panel_mail_postfix_pidfile() {
    local file="$1/var/spool/postfix/pid/master.pid"
    lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 64 ]] &&
        awk 'NR == 1 && NF == 1 && $1 ~ /^[1-9][0-9]*$/ && length($1) <= 10 {print $1; next} {exit 1}' "$file"
}

function lemper_panel_mail_service_pid() {
    local tree="$1" target="$2" pid="$4" cgroup process
    [[ "$3" == running ]] || return 1
    if [[ "$target" == postfix ]]; then
        pid=$(lemper_panel_mail_postfix_pidfile "$tree") || return 1
        [[ "$4" == 0 || "$pid" == "$4" ]] || return 1
        cgroup=/system.slice/system-postfix.slice/postfix@-.service process=master
    else
        cgroup=/system.slice/dovecot.service process=dovecot
    fi
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ && "$(<"$tree/proc/$pid/comm")" == "$process" &&
        "$(<"$tree/proc/$pid/cgroup")" == "0::$cgroup" ]] && printf '%s\n' "$pid"
}

function lemper_panel_mail_listeners() {
    timeout -k 1s 1s /usr/bin/ss -H -lntO --cgroup "$1"
}

function lemper_panel_mail_service_tcp() {
    local group first second sockets
    case "$1" in
        postfix) group=system-postfix.slice/postfix@-.service first=25 second=587 ;;
        dovecot) group=dovecot.service first=143 second=993 ;;
        *) return 1 ;;
    esac
    sockets=$(lemper_panel_mail_listeners "sport = :$first or sport = :$second") || return 1
    if [[ "$2" == free ]]; then [[ -z "$sockets" ]]; return; fi
    awk -v group="cgroup:/system.slice/$group" -v first="$first" -v second="$second" '
        $1 != "LISTEN" || NF != 6 || $6 != group {exit 1}
        {port=$4; sub(/.*:/, "", port); seen[port]=1}
        END {if (!seen[first] || !seen[second]) exit 1}
    ' <<< "$sockets"
}

function lemper_panel_mail_socket_identity() {
    [[ -S "$1" && ! -L "$1" ]] && stat -c '%U:%G:%a:%d:%i' -- "$1"
}

function lemper_panel_mail_dovecot_sockets() {
    local directory="$1/var/spool/postfix/private" auth lmtp
    lemper_directory_trusted "${directory%/*}" &&
        [[ ! -L "$directory" && "$(stat -c '%U:%G:%a' -- "$directory")" == postfix:root:700 ]] &&
        auth=$(lemper_panel_mail_socket_identity "$directory/auth") &&
        lmtp=$(lemper_panel_mail_socket_identity "$directory/dovecot-lmtp") &&
        [[ "$auth" == postfix:postfix:660:* && "$lmtp" == postfix:postfix:600:* ]] &&
        printf '%s\n' "$auth" "$lmtp"
}

function lemper_panel_mail_postfix_dependencies() {
    local tree="$1" dkim="$2" auth author sockets directory="$1/var/spool/postfix/lemper-mail-author"
    auth=$(lemper_panel_mail_dovecot_sockets "$tree") &&
        lemper_panel_mail_service_tcp dovecot owned &&
        [[ ! -L "$directory" && "$(stat -c '%U:%G:%a' -- "$directory")" == lemper-mail-author:postfix:750 ]] &&
        author=$(lemper_panel_mail_socket_identity "$directory/filter.sock") &&
        [[ "$author" == lemper-mail-author:postfix:660:* ]] &&
        timeout -k 1s 2s /usr/bin/systemctl is-active --quiet lemper-mail-author.service || return 1
    if [[ "$dkim" == true ]]; then
        sockets=$(lemper_panel_mail_listeners 'sport = :8891') &&
            awk '$4 != "127.0.0.1:8891" || $6 != "cgroup:/system.slice/opendkim.service" {exit 1}' <<< "$sockets" ||
            return 1
    fi
    printf '%s\n' "$auth" "$author" "${sockets:-}"
}

function lemper_panel_mail_service_config() (
    set -o pipefail
    local tree="$1" target="$2" scratch="$3" version="$4" action="$5" root="$1/etc/lemper-mail"
    local generation hostname certdir cert key file stamp dkim=false dependencies='' pid pidfile="$1/var/spool/postfix/pid/master.pid"
    local -a files=("$root/hostname")
    [[ -f "$tree/sys/fs/cgroup/cgroup.controllers" ]] && generation=$(lemper_panel_mail_service_generation "$tree") &&
        lemper_panel_root_file "$root/hostname" && [[ "$(stat -c %s -- "$root/hostname")" -le 254 ]] &&
        hostname=$(<"$root/hostname") && core_is_valid_fqdn "$hostname" || return 1
    if [[ "$action" == start ]]; then
        lemper_panel_mail_service_tcp "$target" free || return 1
        if [[ "$target" == postfix && ( -e "$pidfile" || -L "$pidfile" ) ]]; then
            pid=$(lemper_panel_mail_postfix_pidfile "$tree") && [[ "$pid" =~ ^[1-9][0-9]{0,9}$ && ! -e "$tree/proc/$pid" ]] ||
                return 1
        fi
    else
        lemper_panel_mail_service_tcp "$target" owned || return 1
    fi
    case "$target" in
        postfix) files+=("$tree/etc/postfix/main.cf" "$tree/etc/postfix/master.cf") ;;
        dovecot) files+=("$tree/etc/dovecot/dovecot.conf") ;;
        *) return 1 ;;
    esac
    for file in "${files[@]:1}"; do
        lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 262144 ]] || return 1
    done
    if [[ "$target" == postfix ]]; then
        if [[ -e "$root/dkim-enabled" || -L "$root/dkim-enabled" ]]; then
            lemper_panel_root_file "$root/dkim-enabled" || return 1
            dkim=true
        fi
        certdir=$(lemper_panel_mail_postfix_profile "$tree" "$hostname" "$dkim") &&
            dependencies=$(lemper_panel_mail_postfix_dependencies "$tree" "$dkim") || return 1
    else
        certdir=$(lemper_panel_mail_dovecot_profile "$tree" "${files[1]}" "$scratch" "$hostname" "$version") || return 1
    fi
    cert=$(lemper_panel_service_tls_file "$tree" "$certdir/fullchain.pem" 07022 mail) &&
        key=$(lemper_panel_service_tls_file "$tree" "$certdir/privkey.pem" 07027 mail) &&
        lemper_panel_service_tls_leaf "$cert" "$key" "$scratch/mail-leaf.pem" &&
        timeout -k 1s 2s openssl verify -partial_chain -trusted "$scratch/mail-leaf.pem" -verify_hostname "$hostname" \
            "$scratch/mail-leaf.pem" > /dev/null && printf '%s\n' "$hostname" > "$scratch/mail-hostname" &&
        printf '%s\n' "$dkim" > "$scratch/mail-dkim" || return 1
    stamp=$({ printf '%s\n' "$generation" "$dependencies" && sha256sum -- "${files[@]}" && sha256sum < "$scratch/mail-leaf.pem"; } |
        sha256sum) || return 1
    printf '%s\n' "${stamp%% *}"
)

function lemper_panel_mail_tls_probe() (
    set -o pipefail
    local port="$1" scratch="$2" hostname commands leaf="$2/mail-leaf.pem" transcript="$2/mail-response"
    local -a mode=()
    hostname=$(<"$scratch/mail-hostname") || return 1
    case "$port" in
        25|587) mode=(-starttls smtp); commands=$'EHLO localhost\r\nQUIT\r\n' ;;
        993) commands=$'a1 CAPABILITY\r\na2 LOGOUT\r\n' ;;
        *) return 1 ;;
    esac
    printf '%s' "$commands" |
        timeout -k 1s 4s openssl s_client "${mode[@]}" -connect "127.0.0.1:$port" -servername "$hostname" \
            -verify_hostname "$hostname" -min_protocol TLSv1.2 -CAfile "$leaf" -no-CApath -no-CAstore \
            -partial_chain -verify_return_error -showcerts -ign_eof |
        head -c 65536 > "$transcript" || return 1
    timeout -k 1s 2s openssl x509 -in "$transcript" -out "$scratch/mail-served.pem" &&
        cmp -s -- "$leaf" "$scratch/mail-served.pem" || return 1
    case "$port" in
        25) grep -Eq '^221 ' "$transcript" && ! grep -Eq '^250[- ]AUTH' "$transcript" ;;
        587) grep -Eq '^221 ' "$transcript" && grep -Eq '^250[- ]AUTH ' "$transcript" ;;
        993) grep -Eq '^\* CAPABILITY .*IMAP4rev1' "$transcript" && grep -Eq '^a1 OK ' "$transcript" ;;
    esac
)

function lemper_panel_mail_service_probe() {
    local target="$1" substate="$2" main="$3" before="$4" scratch="$5" pid
    pid=$(lemper_panel_mail_service_pid '' "$target" "$substate" "$main") &&
        [[ "$pid" != "$before" ]] && lemper_panel_mail_service_tcp "$target" owned || return 1
    if [[ "$target" == postfix ]]; then
        lemper_panel_mail_tls_probe 25 "$scratch" && lemper_panel_mail_tls_probe 587 "$scratch" &&
            lemper_panel_mail_postfix_dependencies '' "$(<"$scratch/mail-dkim")" > /dev/null || return 1
    else
        lemper_panel_mail_tls_probe 993 "$scratch" && lemper_panel_mail_dovecot_sockets '' > /dev/null || return 1
    fi
    [[ "$(lemper_panel_mail_service_pid '' "$target" "$substate" "$main")" == "$pid" ]] &&
        lemper_panel_mail_service_tcp "$target" owned
}

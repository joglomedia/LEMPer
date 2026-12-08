#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel FTP Service Evidence                                       |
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

function lemper_panel_ftp_config_file() {
    lemper_panel_root_file "$1" && [[ "$(stat -c %s -- "$1")" -le 65536 ]]
}

function lemper_panel_pureftpd_init_digest() {
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    timeout -k 1s 2s dpkg-query -W -f='${Conffiles}\n' pure-ftpd |
        awk '$1 == "/etc/init.d/pure-ftpd" && NF == 2 {print $2}'
}

function lemper_panel_ftp_service_proof() {
    local tree="$1" target="$2" fragment="$3" dropins="$4" source_path="$5" unit digest
    local manifest="$tree/var/lib/dpkg/info"
    [[ -z "$dropins" ]] || return 1
    case "$target" in
        pureftpd)
            local init="$tree/etc/init.d/pure-ftpd"
            [[ "$source_path:$fragment" == '/etc/init.d/pure-ftpd:/run/systemd/generator.late/pure-ftpd.service' ]] &&
                lemper_panel_ftp_config_file "$tree$fragment" &&
                grep -Fxq 'ExecStart=/etc/init.d/pure-ftpd start' "$tree$fragment" &&
                grep -Fxq 'ExecStop=/etc/init.d/pure-ftpd stop' "$tree$fragment" &&
                lemper_panel_ftp_config_file "$init" &&
                digest=$(lemper_panel_pureftpd_init_digest) &&
                [[ "$digest" =~ ^[a-f0-9]{32}$ && "$(md5sum < "$init")" == "$digest  -" ]] &&
                lemper_panel_service_package_files "$tree" "$manifest/pure-ftpd-common.md5sums" "$tree/usr/sbin/pure-ftpd-wrapper" &&
                lemper_panel_service_package_files "$tree" "$manifest/pure-ftpd.md5sums" "$tree/usr/sbin/pure-ftpd" ;;
        vsftpd)
            [[ -z "$source_path" ]] || return 1
            case "$fragment" in /lib/systemd/system/vsftpd.service|/usr/lib/systemd/system/vsftpd.service) ;; *) return 1 ;; esac
            unit=$(realpath -e -- "$tree$fragment") &&
                [[ "$unit" == "$tree/usr/lib/systemd/system/vsftpd.service" || "$unit" == "$tree/lib/systemd/system/vsftpd.service" ]] &&
                lemper_panel_service_package_files "$tree" "$manifest/vsftpd.md5sums" "$unit" "$tree/usr/sbin/vsftpd" ;;
        *) return 1 ;;
    esac
}

function lemper_panel_pureftpd_options() {
    [[ -z "$1" ]] && timeout -k 1s 2s env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin STANDALONE_OR_INETD=standalone \
        /usr/sbin/pure-ftpd-wrapper --show-options
}

function lemper_panel_pureftpd_config() {
    local tree="$1" scratch="$2" base="$1/etc/pure-ftpd" defaults="$1/etc/default/pure-ftpd-common" file name link
    local -a configs=("$defaults" "$tree/etc/pam.d/pure-ftpd" "$tree/run/systemd/generator.late/pure-ftpd.service")
    # The packaged SysV script sources these defaults.
    lemper_panel_ftp_config_file "$defaults" && awk '
        /^[ \t]*(#|$)/ {next}
        /^(STANDALONE_OR_INETD=standalone|VIRTUALCHROOT=false|UPLOAD(SCRIPT|UID|GID)=)$/ {
            split($0, pair, "="); if (seen[pair[1]]++) exit 1; next
        }
        {exit 1}
        END {if (!seen["STANDALONE_OR_INETD"]) exit 1}
    ' "$defaults" && lemper_directory_trusted "$base/conf" && lemper_directory_trusted "$base/auth" || return 1
    for file in "$base"/auth/*; do
        case "$file" in
            "$base/auth/65unix") name=UnixAuthentication ;;
            "$base/auth/70pam") name=PAMAuthentication ;;
            *) return 1 ;;
        esac
        [[ -L "$file" && "$(stat -c %u -- "$file")" == 0 ]] &&
            link=$(readlink -- "$file") &&
            [[ "$link" == "../conf/$name" || "$link" == "/etc/pure-ftpd/conf/$name" ]] || return 1
    done
    [[ -L "$base/auth/65unix" && -L "$base/auth/70pam" ]] || return 1
    for file in "$base"/conf/*; do
        case "${file##*/}" in
            AltLog|BrokenClientsCompatibility|ChrootEveryone|CustomerProof|DontResolve|ForcePassiveIP|FSCharset|MaxClientsNumber|\
            MaxClientsPerIP|MaxDiskUsage|MaxIdleTime|MaxLoad|MinUID|NoAnonymous|PAMAuthentication|PassivePortRange|PureDB|\
            TLS|TLSCipherSuite|UnixAuthentication|VerboseLog) ;;
            *) return 1 ;;
        esac
        configs+=("$file")
    done
    for file in "${configs[@]}"; do lemper_panel_ftp_config_file "$file" || return 1; done
    [[ "$(<"$base/conf/ChrootEveryone")" == yes && "$(<"$base/conf/NoAnonymous")" == yes &&
        "$(<"$base/conf/PAMAuthentication")" == yes && "$(<"$base/conf/UnixAuthentication")" == no &&
        "$(<"$base/conf/TLS")" == 3 ]] || return 1
    lemper_panel_pureftpd_options "$tree" > /dev/null 2> "$scratch/ftp-options.err" &&
        [[ ! -s "$scratch/ftp-options.err" ]] || return 1
    sha256sum -- "${configs[@]}"
}

function lemper_panel_vsftpd_config_test() {
    [[ -z "$1" ]] && timeout -k 1s 2s /usr/sbin/vsftpd /etc/vsftpd.conf -v > /dev/null
}

function lemper_panel_vsftpd_config() {
    local tree="$1" config="$1/etc/vsftpd.conf" file
    local -a configs=("$config" "$tree/etc/pam.d/vsftpd" "$tree/etc/vsftpd.userlist")
    for file in "${configs[@]}"; do lemper_panel_ftp_config_file "$file" || return 1; done
    awk -F= '
        /^[ \t]*($|#)/ {next}
        NF != 2 || $1 !~ /^[a-z_0-9]+$/ || $2 ~ /[[:space:]]/ || ($1 in option) {exit 1}
        {option[$1]=$2}
        END {
            if (option["listen"] != "YES" || option["listen_ipv6"] != "NO" ||
                ("listen_address" in option && option["listen_address"] != "0.0.0.0") ||
                ("listen_port" in option && option["listen_port"] != "21") ||
                ("background" in option && option["background"] != "NO") ||
                ("implicit_ssl" in option && option["implicit_ssl"] != "NO") ||
                ("ssl_tlsv11" in option && option["ssl_tlsv11"] != "NO") ||
                ("ssl_tlsv12" in option && option["ssl_tlsv12"] != "YES") ||
                ("user_config_dir" in option) || ("tcp_wrappers" in option && option["tcp_wrappers"] != "NO") ||
                ("guest_enable" in option && option["guest_enable"] != "NO") ||
                ("chroot_list_enable" in option && option["chroot_list_enable"] != "NO") ||
                option["anonymous_enable"] != "NO" || option["local_enable"] != "YES" ||
                option["chroot_local_user"] != "YES" || option["pam_service_name"] != "vsftpd" ||
                option["userlist_enable"] != "YES" || option["userlist_deny"] != "NO" ||
                option["userlist_file"] != "/etc/vsftpd.userlist" ||
                option["ssl_enable"] != "YES" || option["force_local_logins_ssl"] != "YES" ||
                option["force_local_data_ssl"] != "YES" || option["ssl_tlsv1"] != "NO" ||
                option["ssl_sslv2"] != "NO" || option["ssl_sslv3"] != "NO" ||
                (option["ssl_ciphers"] != "HIGH+TLSv1.2:!aNULL:!MD5" &&
                 (option["ssl_tlsv11"] != "NO" || option["ssl_ciphers"] != "HIGH:!aNULL:!MD5")) ||
                option["rsa_cert_file"] == "" || option["rsa_private_key_file"] == "") exit 1
            print option["rsa_cert_file"], option["rsa_private_key_file"]
        }
    ' "$config" && lemper_panel_vsftpd_config_test "$tree" && sha256sum -- "${configs[@]}"
}

function lemper_panel_ftp_tls_file() {
    local tree="$1" path="$2" mode="$3" file="$1$2" host stem resolved
    [[ "$path" =~ ^/etc/(ssl|lemper/ssl|letsencrypt/live)/[A-Za-z0-9._/-]+$ &&
        "$(realpath -ms -- "$file")" == "$file" ]] || return 1
    if [[ -L "$file" && "$path" =~ ^/etc/letsencrypt/live/([A-Za-z0-9.-]+)/(fullchain|privkey)\.pem$ ]]; then
        host="${BASH_REMATCH[1]}" stem="${BASH_REMATCH[2]}"
        lemper_directory_trusted "${file%/*}" && [[ "$(stat -c %u -- "$file")" == 0 ]] || return 1
        resolved=$(realpath -e -- "$file") &&
            [[ "${resolved%/*}" == "$tree/etc/letsencrypt/archive/$host" &&
                "${resolved##*/}" =~ ^${stem}[0-9]+\.pem$ ]] || return 1
        file="$resolved"
    fi
    lemper_panel_root_file "$file" "$mode" && [[ "$(stat -c %s -- "$file")" -le 262144 ]] &&
        printf '%s\n' "$file"
}

function lemper_panel_ftp_service_config() (
    set -o pipefail
    local tree="$1" target="$2" scratch="$3" cert key paths checks certpub keypub stamp
    local leaf="$3/ftp-leaf.pem"
    [[ -f "$tree/sys/fs/cgroup/cgroup.controllers" ]] || return 1
    if [[ "$target" == pureftpd ]]; then
        checks=$(lemper_panel_pureftpd_config "$tree" "$scratch") || return 1
        cert=/etc/ssl/private/pure-ftpd.pem key=/etc/ssl/private/pure-ftpd.pem
    else
        checks=$(lemper_panel_vsftpd_config "$tree") || return 1
        paths="${checks%%$'\n'*}" checks="${checks#*$'\n'}"
        read -r cert key <<< "$paths" || return 1
    fi
    cert=$(lemper_panel_ftp_tls_file "$tree" "$cert" 07022) &&
        key=$(lemper_panel_ftp_tls_file "$tree" "$key" 07027) || return 1
    timeout -k 1s 2s openssl x509 -in "$cert" -out "$leaf" &&
        timeout -k 1s 2s openssl verify -partial_chain -trusted "$leaf" -purpose sslserver "$leaf" > /dev/null &&
        certpub=$(timeout -k 1s 2s openssl x509 -in "$leaf" -pubkey -noout) &&
        keypub=$(timeout -k 1s 2s openssl pkey -in "$key" -passin pass: -pubout) &&
        [[ -n "$certpub" && "$certpub" == "$keypub" ]] || return 1
    stamp=$({ printf '%s\n' "$checks" && sha256sum < "$leaf"; } | sha256sum) || return 1
    printf '%s\n' "${stamp%% *}"
)

function lemper_panel_ftp_service_listeners() {
    timeout -k 1s 1s /usr/bin/ss -H -lntO --cgroup 'sport = :21'
}

function lemper_panel_pureftpd_pidfile() {
    local file="$1/run/pure-ftpd/pure-ftpd.pid" pid
    lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 12 ]] &&
        pid=$(<"$file") && [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] && printf '%s\n' "$pid"
}

function lemper_panel_ftp_port_available() {
    local tree="$1" target="$2" listeners pid file="$1/run/pure-ftpd/pure-ftpd.pid"
    listeners=$(lemper_panel_ftp_service_listeners) && [[ -z "$listeners" ]] || return 1
    if [[ "$target" == pureftpd && ( -e "$file" || -L "$file" ) ]]; then
        pid=$(lemper_panel_pureftpd_pidfile "$tree") && [[ ! -e "$tree/proc/$pid" ]] || return 1
    fi
}

# The generated Pure-FTPd unit has no MainPID and its init script signals the
# PID file on restart. Check the process and every port 21 listener against
# the service cgroup without granting the gateway process inspection powers.
function lemper_panel_ftp_service_pid() {
    local tree="$1" target="$2" unit="$3" state="$4" main="$5" pid listeners daemon
    local cgroup="/system.slice/$3"
    case "$target:$state:$main" in
        pureftpd:running:0|pureftpd:exited:0) daemon=pure-ftpd; pid=$(lemper_panel_pureftpd_pidfile "$tree") || return 1 ;;
        vsftpd:running:*) daemon=vsftpd; pid="$main" ;;
        *) return 1 ;;
    esac
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ && "$(<"$tree/proc/$pid/comm")" == "$daemon" &&
        "$(<"$tree/proc/$pid/cgroup")" == "0::$cgroup" ]] &&
        listeners=$(lemper_panel_ftp_service_listeners) &&
        awk -v group="cgroup:$cgroup" '
            NF != 6 || $1 != "LISTEN" || $4 !~ /:21$/ || $6 != group {exit 1}
        ' <<< "$listeners" && printf '%s\n' "$pid"
}

function lemper_panel_ftp_service_probe() (
    set -o pipefail
    local target="$1" unit="$2" state="$3" main="$4" before="$5" scratch="$6" pid _attempt
    local leaf="$6/ftp-leaf.pem"
    for _attempt in {1..6}; do
        if pid=$(lemper_panel_ftp_service_pid '' "$target" "$unit" "$state" "$main") && [[ "$pid" != "$before" ]]; then
            # Compare the served leaf as well as verifying against the reviewed trust anchor.
            timeout -k 1s 4s openssl s_client -starttls ftp -connect 127.0.0.1:21 \
                -min_protocol TLSv1.2 -CAfile "$leaf" -no-CApath -no-CAstore -partial_chain -verify_return_error -showcerts < /dev/null |
                timeout -k 1s 2s openssl x509 -out "$scratch/ftp-served.pem" &&
                cmp -s -- "$leaf" "$scratch/ftp-served.pem" &&
                [[ "$(lemper_panel_ftp_service_pid '' "$target" "$unit" "$state" "$main")" == "$pid" ]]
            return
        fi
        sleep 0.15
    done
    return 1
)

#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Mail Filter Service Evidence                               |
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

function lemper_panel_mail_filter_template() {
    local release
    release=$(cd -P -- "${BASH_SOURCE[0]%/*}/../../.." && pwd -P) &&
        lemper_panel_root_file "$1" &&
        cmp -s -- "$1" <(sed 's|@ROOT@|/etc/lemper-mail|g' "$release/etc/mail/$2")
}

function lemper_panel_mail_filter_proof() {
    local tree="$1" target="$2" fragment="$3" unit manifest="$1/var/lib/dpkg/info"
    [[ -z "$4" ]] && lemper_panel_root_file "$tree/etc/lemper-mail/managed" &&
        [[ ! -s "$tree/etc/lemper-mail/managed" ]] || return 1
    case "$target" in
        opendkim)
            [[ "$fragment" == /lib/systemd/system/opendkim.service ||
                "$fragment" == /usr/lib/systemd/system/opendkim.service ]] &&
                unit=$(realpath -e -- "$tree$fragment") &&
                [[ "$unit" == "$tree/lib/systemd/system/opendkim.service" || "$unit" == "$tree/usr/lib/systemd/system/opendkim.service" ]] &&
                lemper_panel_service_package_files "$tree" "$manifest/opendkim.md5sums" "$unit" "$tree/usr/sbin/opendkim" ;;
        lemper-mail-author)
            [[ "$fragment" == /etc/systemd/system/lemper-mail-author.service ]] &&
                lemper_panel_mail_filter_template "$tree$fragment" submission-author.service &&
                lemper_panel_service_package_files "$tree" "$manifest/rspamd.md5sums" "$tree/usr/bin/rspamd" "$tree/usr/bin/rspamadm" ;;
        *) return 1 ;;
    esac
}

function lemper_panel_mail_filter_pid() {
    local tree="$1" target="$2" pid="$3" process="$2"
    if [[ "$target" == lemper-mail-author ]]; then process=rspamd; fi
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ && "$(<"$tree/proc/$pid/comm")" == "$process" &&
        "$(<"$tree/proc/$pid/cgroup")" == "0::/system.slice/$target.service" ]]
}

function lemper_panel_mail_filter_endpoint() {
    local tree="$1" target="$2" action="$3" rows directory socket identity
    case "$target" in
        opendkim)
            rows=$(lemper_panel_mail_listeners 'sport = :8891') || return 1
            if [[ -z "$rows" ]]; then [[ "$action" != active ]]; return; fi
            [[ "$action" != start ]] && awk '
                NR != 1 || NF != 6 || $1 != "LISTEN" || $4 != "127.0.0.1:8891" || $6 != "cgroup:/system.slice/opendkim.service" {exit 1}
            ' <<< "$rows" ;;
        lemper-mail-author)
            directory="$tree/var/spool/postfix/lemper-mail-author"
            socket="$directory/filter.sock"
            lemper_directory_trusted "${directory%/*}" &&
                [[ -d "$directory" && ! -L "$directory" &&
                    "$(stat -c '%U:%G:%a' -- "$directory")" == lemper-mail-author:postfix:750 ]] || return 1
            if [[ ! -e "$socket" && ! -L "$socket" ]]; then [[ "$action" != active ]]; return; fi
            [[ "$action" != start ]] && identity=$(lemper_panel_mail_socket_identity "$socket") &&
                [[ "$identity" == lemper-mail-author:postfix:660:* ]] ;;
        *) return 1 ;;
    esac
}

function lemper_panel_mail_filter_key_tables() {
    local tree="$1" generation="$2" scratch="$3" root="$1/etc/lemper-mail/keys"
    local file domain record directory key selector
    for file in domains key.table signing.table; do
        lemper_panel_root_file "$generation/$file" && [[ "$(stat -c %s -- "$generation/$file")" -le 1048576 ]] || return 1
    done
    [[ -d "$root" && ! -L "$root" && "$(stat -c '%U:%G:%a' -- "$root")" == opendkim:opendkim:750 ]] || return 1
    : > "$scratch/key.table" && : > "$scratch/signing.table" && : > "$scratch/key-identities" || return 1
    while IFS=$'\t' read -r domain record; do
        [[ "$record" == OK && "$domain" == "${domain,,}" ]] && core_is_valid_fqdn "$domain" || return 1
        directory="$root/$domain" key="$root/$domain/lemper.private" selector="lemper._domainkey.$domain"
        [[ -d "$directory" && ! -L "$directory" && "$(stat -c '%U:%G:%a' -- "$directory")" == opendkim:opendkim:750 &&
            -s "$key" && -f "$key" && ! -L "$key" && "$(stat -c '%U:%G:%a:%h' -- "$key")" == opendkim:opendkim:600:1 ]] &&
            stat -c '%d:%i:%s:%Y:%Z' -- "$key" >> "$scratch/key-identities" &&
            printf '%s %s:lemper:/etc/lemper-mail/keys/%s/lemper.private\n' "$selector" "$domain" "$domain" >> "$scratch/key.table" &&
            printf '*@%s %s\n' "$domain" "$selector" >> "$scratch/signing.table" || return 1
    done < "$generation/domains"
    cmp -s -- "$scratch/key.table" "$generation/key.table" && cmp -s -- "$scratch/signing.table" "$generation/signing.table"
}

function lemper_panel_mail_filter_author_identity() {
    local uid home shell
    IFS=: read -r _ _ uid _ _ home shell < <(getent passwd lemper-mail-author) &&
        [[ "$uid" =~ ^[1-9][0-9]*$ && "$home" == /nonexistent && "$shell" == /usr/sbin/nologin &&
            "$(id -gn lemper-mail-author)" == postfix ]]
}

function lemper_panel_mail_filter_native_config() {
    [[ -z "$1" ]] || return 1
    case "$2" in
        opendkim) timeout -k 1s 3s /usr/sbin/opendkim -n -x /etc/opendkim.conf ;;
        lemper-mail-author) timeout -k 1s 4s /usr/bin/rspamadm configtest -qs -c /etc/lemper-mail/submission-author.conf ;;
        *) return 1 ;;
    esac > /dev/null
}

function lemper_panel_mail_filter_config() (
    set -o pipefail
    local tree="$1" target="$2" action="$3" scratch="$4" root="$1/etc/lemper-mail" generation stamp
    local -a files=()
    [[ -f "$tree/sys/fs/cgroup/cgroup.controllers" ]] && generation=$(lemper_panel_mail_service_generation "$tree") &&
        lemper_panel_mail_filter_endpoint "$tree" "$target" "$action" || return 1
    case "$target" in
        opendkim)
            lemper_panel_mail_filter_template "$tree/etc/opendkim.conf" opendkim.conf &&
                lemper_panel_mail_filter_key_tables "$tree" "$generation" "$scratch" || return 1
            files=("$tree/etc/opendkim.conf" "$generation/key.table" "$generation/signing.table") ;;
        lemper-mail-author)
            lemper_panel_mail_filter_author_identity &&
                lemper_panel_mail_filter_template "$root/submission-author.conf" submission-author.conf &&
                lemper_panel_mail_filter_template "$root/submission-author.lua" submission-author.lua &&
                lemper_panel_root_file "$generation/sender_login" || return 1
            files=("$root/submission-author.conf" "$root/submission-author.lua" "$generation/sender_login") ;;
        *) return 1 ;;
    esac
    lemper_panel_mail_filter_native_config "$tree" "$target" || return 1
    stamp=$({
        printf '%s\n' "$generation" && sha256sum -- "${files[@]}" &&
            { [[ "$target" != opendkim ]] || sha256sum < "$scratch/key-identities"; }
    } | sha256sum) || return 1
    printf '%s\n' "${stamp%% *}"
)

function lemper_panel_mail_filter_probe() {
    local target="$1" pid="$2" binary=/usr/local/lib/lemper-panel/lemper-panel
    lemper_panel_root_file "$binary" &&
        lemper_panel_mail_filter_pid '' "$target" "$pid" &&
        lemper_panel_mail_filter_endpoint '' "$target" active &&
        timeout -k 1s 4s "$binary" probe-mail-filter "$target" "$pid" &&
        lemper_panel_mail_filter_endpoint '' "$target" active
}

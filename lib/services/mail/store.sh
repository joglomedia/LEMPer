#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer PHP Extension Package Selection                                  |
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

# Each generation is immutable after publication; one symlink switches all maps.
# Account metadata is root-only; only Dovecot may also read the derived passdb.
function lemper_mail_root() { printf '%s\n' "${LEMPER_MAIL_ROOT:-/etc/lemper-mail}"; }
function lemper_mail_home_root() { printf '%s\n' "${LEMPER_MAIL_HOME_ROOT:-/var/vmail}"; }

function lemper_mail_domain_valid() {
    local domain="$1"
    [[ "$domain" == "${domain,,}" && "$domain" != *. && "$(validate_fqdn "$domain")" == true ]]
}
function lemper_mail_address_valid() {
    local address="$1" name="${1%@*}" domain="${1#*@}"
    [[ ${#address} -le 254 && ${#name} -le 64 && "$address" == "$name@$domain" &&
       "$name" =~ ^[a-z0-9][a-z0-9._+-]*$ && "$name" != *..* && "$name" != *. ]] &&
        lemper_mail_domain_valid "$domain"
}
function lemper_mail_exists() {
    local file="$1" key="$2"
    awk -F '\t' -v key="$key" '$1 == key { found=1 } END { exit !found }' "$file"
}
function lemper_mail_ready() {
    local root
    root=$(lemper_mail_root)
    [[ -f "$root/managed" && -L "$root/current" && -f "$root/current/accounts" ]] || {
        error "Install the managed mailer first: lemperctl stack install mailer."
        return 1
    }
}
function lemper_mail_stage() {
    local root stage file
    root=$(lemper_mail_root)
    stage=$(mktemp -d "$root/generations/.mail-v1.XXXXXXXX") || return 1
    for file in domains accounts aliases mailbox-owners; do
        if [[ -e "$root/current/$file" || -L "$root/current/$file" ]]; then
            if [[ ! -f "$root/current/$file" || -L "$root/current/$file" ]] ||
                ! cp -p "$root/current/$file" "$stage/$file"; then
                rm -rf -- "$stage"
                return 1
            fi
        else
            install -m 0600 /dev/null "$stage/$file" || { rm -rf -- "$stage"; return 1; }
        fi
    done
    printf '%s\n' "$stage"
}
function lemper_mail_key() {
    local domain="$1" root directory
    root=$(lemper_mail_root)
    [[ -f "$root/dkim-enabled" ]] || return 0
    directory="$root/keys/$domain"
    install -d -o opendkim -g opendkim -m 0750 "$directory" || return 1
    # Repeated installs and re-adding a domain must preserve its published key.
    if [[ ! -s "$directory/lemper.private" ]]; then
        opendkim-genkey -b 2048 -d "$domain" -D "$directory" -s lemper || return 1
    fi
    chown opendkim:opendkim "$directory/lemper.private" "$directory/lemper.txt" || return 1
    chmod 0600 "$directory/lemper.private" || return 1
    chmod 0644 "$directory/lemper.txt" || return 1
}

# The owner table contains only explicitly assigned mailboxes. Old generations
# can omit it. Route and ownership changes publish through the same selector.
function lemper_mail_owner_rows() {
    local generation="$1" owners="$1/mailbox-owners"
    [[ -e "$owners" || -L "$owners" ]] || return 0
    [[ -f "$owners" && ! -L "$owners" && "$(stat -c '%u:%g:%a:%h' -- "$owners")" == 0:0:600:1 ]] || return 1
    LC_ALL=C awk -F '\t' '
        FILENAME == ARGV[1] {addresses[$1] = 1; next}
        NF != 3 || !($1 in addresses) || seen[$1]++ || $2 !~ /^[a-z_][a-z0-9_-]*$/ || length($2) > 32 ||
            $2 == "root" || $3 !~ /^[1-9][0-9]*$/ || length($3) > 10 {exit 1}
        {print}
    ' "$generation/accounts" "$owners"
}

# Every account, including a disabled one, has one unique, credential-independent ID.
function lemper_mail_ids_valid() {
    local ids="$1" accounts="$2"
    [[ -f "$ids" && ! -L "$ids" && "$(stat -c '%u:%a:%h' -- "$ids")" == 0:600:1 ]] &&
        LC_ALL=C awk -F '\t' '
            FILENAME == ARGV[1] {
                if (NF != 2 || $1 !~ /^[a-z0-9._+-]+@[a-z0-9.-]+$/ || length($2) != 32 ||
                    $2 !~ /^[0-9a-f]+$/ || ($1 in ids) || used[$2]++) exit 1
                ids[$1] = $2
                next
            }
            { if (!($1 in ids)) exit 1; delete ids[$1] }
            END { if (length(ids)) exit 1 }
        ' "$ids" "$accounts"
}

function lemper_mail_render() {
    local stage="$1" root domain address hash enabled target owner incarnation previous
    local -A ids=()
    root=$(lemper_mail_root)
    previous=$(readlink -- "$root/current") || previous=""
    if [[ -e "$root/current/mailbox-ids" || -L "$root/current/mailbox-ids" ]]; then
        lemper_mail_ids_valid "$root/current/mailbox-ids" "$root/current/accounts" || return 1
        while IFS=$'\t' read -r address incarnation; do ids[$address]="$incarnation"; done < "$root/current/mailbox-ids"
    elif [[ "${previous##*/}" == .mail-v1.* ]]; then
        # Only pre-ID generations can migrate. A damaged current sidecar needs recovery.
        return 1
    fi
    install -m 0600 /dev/null "$stage/mailbox-ids" || return 1
    install -m 0600 /dev/null "$stage/passwd" || return 1
    : > "$stage/mailboxes"
    : > "$stage/sender_login"
    : > "$stage/virtual_aliases"
    : > "$stage/key.table"
    : > "$stage/signing.table"
    while IFS=$'\t' read -r address hash enabled; do
        [[ -n "$address" ]] || continue
        lemper_mail_address_valid "$address" && lemper_mail_exists "$stage/domains" "${address#*@}" || return 1
        [[ "$hash" == "{SHA512-CRYPT}\$6\$"* && "$hash" != *:* && "$hash" != *[[:space:]]* ]] || return 1
        [[ "$enabled" == enabled || "$enabled" == disabled ]] || return 1
        incarnation="${ids[$address]:-}"
        if [[ -z "$incarnation" ]]; then incarnation=$(openssl rand -hex 16) || return 1; fi
        printf '%s\t%s\n' "$address" "$incarnation" >> "$stage/mailbox-ids" || return 1
        printf '%s\t%s/%s/Maildir/\n' "$address" "${address#*@}" "${address%@*}" >> "$stage/mailboxes"
        if [[ "$enabled" == enabled ]]; then
            printf '%s:%s\n' "$address" "$hash" >> "$stage/passwd"
            printf '%s\t%s\n' "$address" "$address" >> "$stage/sender_login"
        fi
    done < "$stage/accounts"
    lemper_mail_ids_valid "$stage/mailbox-ids" "$stage/accounts" || return 1
    lemper_mail_owner_rows "$stage" >/dev/null || return 1
    while IFS=$'\t' read -r address target; do
        [[ -n "$address" ]] || continue
        lemper_mail_address_valid "$address" && lemper_mail_address_valid "$target" || return 1
        lemper_mail_exists "$stage/domains" "${address#*@}" && lemper_mail_exists "$stage/accounts" "$target" || return 1
        ! lemper_mail_exists "$stage/accounts" "$address" || return 1
        printf '%s\t%s\n' "$address" "$target" >> "$stage/virtual_aliases"
        owner=$(awk -F '\t' -v key="$target" '$1 == key && $3 == "enabled" { print $1 }' "$stage/accounts")
        [[ -z "$owner" ]] || printf '%s\t%s\n' "$address" "$owner" >> "$stage/sender_login"
    done < "$stage/aliases"
    while IFS=$'\t' read -r domain _; do
        [[ -n "$domain" ]] || continue
        lemper_mail_domain_valid "$domain" || return 1
        if [[ -f "$root/dkim-enabled" ]]; then
            lemper_mail_key "$domain" || return 1
            printf 'lemper._domainkey.%s %s:lemper:%s/keys/%s/lemper.private\n' "$domain" "$domain" "$root" "$domain" >> "$stage/key.table"
            printf '*@%s lemper._domainkey.%s\n' "$domain" "$domain" >> "$stage/signing.table"
        fi
    done < "$stage/domains"
    chmod 0600 "$stage/accounts" || return 1
    chown root:dovecot "$stage/passwd" || return 1
    chmod 0640 "$stage/passwd" || return 1
    chmod 0644 "$stage/domains" "$stage/mailboxes" "$stage/sender_login" "$stage/aliases" "$stage/virtual_aliases" "$stage/key.table" "$stage/signing.table" || return 1
    local map
    for map in domains mailboxes sender_login virtual_aliases; do
        postmap "hash:$stage/$map" || return 1
        chmod 0644 "$stage/$map.db" || return 1
    done
    chmod 0755 "$stage"
}
function lemper_mail_select() {
    local root="$1" target="$2" selector
    selector=$(mktemp "$root/.current.XXXXXXXX") || return 1
    if ! ln -sfn "$target" "$selector" || ! mv -Tf "$selector" "$root/current"; then
        rm -f "$selector"
        return 1
    fi
}
function lemper_mail_author_configtest() (
    # rspamadm opens /etc/resolv.conf and its compiled-in cache before reading
    # the supplied configuration. Give it only the worker's cache and loopback.
    local resolver
    resolver=$(mktemp /run/lemper-mail-resolver.XXXXXXXX) || return 1
    trap 'rm -f -- "$resolver"' EXIT
    printf 'nameserver 127.0.0.1\n' > "$resolver" && chmod 0644 "$resolver" || return 1
    systemd-run --quiet --wait --pipe --collect -p User=lemper-mail-author -p Group=postfix \
        -p PrivateNetwork=yes -p PrivateTmp=yes -p NoNewPrivileges=yes -p ProtectSystem=strict -p ProtectHome=yes \
        -p CacheDirectory=lemper-mail-author -p CacheDirectoryMode=0700 -p UMask=0077 \
        -p BindPaths=/var/cache/lemper-mail-author:/var/lib/rspamd \
        -p "BindReadOnlyPaths=$resolver:/etc/resolv.conf" \
        /usr/bin/rspamadm --var=DBDIR=/var/cache/lemper-mail-author configtest -qs -c "$1/submission-author.conf"
)
function lemper_mail_check() {
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would validate Postfix, Dovecot, submission author policy, and enabled DKIM configuration."
        return 0
    fi
    local root
    root=$(lemper_mail_root)
    postfix check && doveconf -n >/dev/null || return 1
    if [[ -f "$root/submission-author.conf" ]]; then
        lemper_mail_author_configtest "$root" || return 1
    fi
    [[ ! -f "$root/dkim-enabled" ]] || opendkim -n -x /etc/opendkim.conf
}
function lemper_mail_reload() {
    local root
    root=$(lemper_mail_root)
    if [[ -f "$root/submission-author.conf" ]]; then
        systemctl start lemper-mail-author || return 1
        [[ -S /var/spool/postfix/lemper-mail-author/filter.sock ]] || return 1
    fi
    # OpenDKIM cannot change its listening socket on SIGHUP after package startup.
    if [[ -f "$root/dkim-enabled" ]]; then systemctl restart opendkim || return 1; fi
    systemctl reload-or-restart dovecot && systemctl reload-or-restart postfix
}
function lemper_mail_publish() {
    local stage="$1" root previous="" rc=0
    root=$(lemper_mail_root)
    previous=$(readlink "$root/current") || previous=""
    if ! lemper_mail_render "$stage" || ! sync -f -- "$stage"; then rm -rf "$stage"; return 1; fi
    if ! lemper_mail_select "$root" "$stage"; then rm -rf "$stage"; return 1; fi
    if ! sync -- "$root" || ! lemper_mail_check || ! lemper_mail_reload; then
        rc=1
        if [[ -n "$previous" ]]; then
            if ! lemper_mail_select "$root" "$previous" || ! sync -- "$root" || ! lemper_mail_reload; then
                error "Mail rollback needs service recovery."
            fi
        else
            rm -f "$root/current"
        fi
        error "Mail configuration failed; previous maps restored."
    fi
    # Retain the prior generation for recovery; no credentials are printed.
    return "$rc"
}
function lemper_mail_delete_row() {
    local file="$1" key="$2" temporary
    temporary=$(mktemp "${file}.XXXXXXXX") || return 1
    if ! awk -F '\t' -v key="$key" '$1 != key' "$file" > "$temporary" || ! mv -f "$temporary" "$file"; then
        rm -f "$temporary"
        return 1
    fi
}

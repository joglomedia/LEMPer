#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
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



function lemper_nft_rules() {
    local ports="${LEMPER_SSH_ALLOWED_PORTS:-${SSH_PORT:-22}}" port tcp=(80 443 8082 8083) ssh=()
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        local active_port="${SSH_CONNECTION##* }"
        [[ "$active_port" =~ ^[0-9]{1,5}$ ]] || return 1
        ports="$ports,$active_port"
    fi
    IFS=, read -r -a ssh <<< "$ports"
    [[ ${#ssh[@]} -gt 0 && ${#ssh[@]} -le 20 ]] || return 1
    for port in "${ssh[@]}"; do
        [[ "$port" =~ ^[0-9]{1,5}$ ]] || { error "Invalid SSH firewall port."; return 1; }
        ((10#$port > 0 && 10#$port <= 65535)) || { error "Invalid SSH firewall port."; return 1; }
        tcp+=("$((10#$port))")
    done
    [[ "${INSTALL_MAILER:-false}" != true ]] || tcp+=(25 465 587 993)
    [[ "${MYSQL_ALLOW_REMOTE:-false}" != true ]] || tcp+=(3306)
    if [[ "${INSTALL_FTP_SERVER:-false}" == true ]]; then
        local minimum="${FTP_MIN_PORT:-45000}" maximum="${FTP_MAX_PORT:-45099}"
        [[ "$minimum" =~ ^[0-9]{1,5}$ && "$maximum" =~ ^[0-9]{1,5}$ ]] &&
            ((10#$minimum > 0 && 10#$maximum <= 65535 && 10#$minimum <= 10#$maximum)) || return 1
        tcp+=(21 "$((10#$minimum))-$((10#$maximum))")
    fi
    # add/delete in one atomic transaction replaces only LEMPer's own table.
    printf 'add table inet lemper
delete table inet lemper
table inet lemper {
'
    printf ' chain input { type filter hook input priority 0; policy drop;
'
    printf '  iifname "lo" accept
  ct state established,related accept
  ct state invalid drop
'
    printf '  meta l4proto { icmp, ipv6-icmp } accept
  tcp dport { '
    local joined
    joined=$(IFS=,; printf '%s' "${tcp[*]}")
    printf '%s } accept\n' "$joined"
    [[ "${NGINX_HTTP3:-false}" != true ]] || printf '  udp dport 443 accept\n'
    if [[ "${INSTALL_DNS:-false}" == true ]]; then
        lemper_load_module services/dns/lifecycle && lemper_dns_network || return 1
        local address="${DNS_LISTEN_IPV4:-127.0.0.1}" peer peers=()
        case "${DNS_ROLE:-local}" in
            public) printf '  ip daddr %s meta l4proto { udp, tcp } th dport 53 accept\n' "$address" ;;
            hidden)
                read -r -a peers <<< "$DNS_TRANSFER_PEERS"
                for peer in "${peers[@]}"; do
                    printf '  ip saddr %s ip daddr %s meta l4proto { udp, tcp } th dport 53 accept\n' "$peer" "$address"
                done ;;
        esac
    fi
    printf ' }\n}\n'
}

function lemper_nft_meta_get() {
    local file="$1" key="$2" line name value
    [[ "$key" =~ ^[a-z_]+$ ]] || return 1
    [[ -f "$file" && ! -L "$file" ]] || return 1
    while IFS= read -r line; do
        [[ "$line" == *=* ]] || return 1
        name=${line%%=*} value=${line#*=}
        [[ "$name" =~ ^[a-z_]+$ ]] || return 1
        if [[ "$name" == "$key" ]]; then printf '%s\n' "$value"; return 0; fi
    done < "$file"
    return 1
}

function lemper_nft_pending_meta() {
    lemper_nft_meta_get /etc/lemper/firewall/pending.meta "$1"
}

function lemper_nft_candidate_valid() {
    local file="$1" size line
    [[ -f "$file" && ! -L "$file" ]] || return 1
    size=$(stat -c %s -- "$file") || return 1
    ((size > 0 && size <= 65536)) || return 1
    [[ "$(grep -c '^add table inet lemper$' "$file")" == 1 ]] || return 1
    [[ "$(grep -c '^delete table inet lemper$' "$file")" == 1 ]] || return 1
    [[ "$(grep -c '^table inet lemper {$' "$file")" == 1 ]] || return 1
    [[ "$(grep -c '^ chain input { type filter hook input priority 0; policy drop;$' "$file")" == 1 ]] || return 1
    grep -Eq '(^|[[:space:]])(flush|include|define)[[:space:]]' "$file" && return 1
    grep -Eq 'hook[[:space:]]+(output|forward)' "$file" && return 1
    grep -Eq 'policy[[:space:]]+accept' "$file" && return 1
    grep -q '#' "$file" && return 1
    while IFS= read -r line; do
        case "$line" in
            *table*)
                [[ "$line" =~ ^[[:space:]]*table[[:space:]]+inet[[:space:]]+lemper[[:space:]]*\{ ]] ||
                    [[ "$line" =~ ^[[:space:]]*(add|delete)[[:space:]]+table[[:space:]]+inet[[:space:]]+lemper[[:space:]]*$ ]] || return 1 ;;
        esac
        case "$line" in
            *chain*)
                [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+input[[:space:]]*\{ ]] || return 1 ;;
        esac
    done < "$file"
}

function lemper_nft_pending_write() {
    local root="$1" source="$2" revision="$3" request="$4" subject="$5" generation="$6" temporary deadline
    [[ "$source" =~ ^(host|panel)$ && "$revision" =~ ^[a-f0-9]{64}$ ]] || return 1
    [[ -z "$request" || "$request" =~ ^[a-f0-9]{64}$ ]] || return 1
    [[ -z "$subject" || "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || return 1
    [[ -z "$generation" || "$generation" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    deadline=$(( $(date +%s) + 120 ))
    temporary=$(mktemp "$root/.pending.XXXXXXXX") || return 1
    {
        printf 'source=%s\n' "$source"
        printf 'revision=%s\n' "$revision"
        printf 'request=%s\n' "$request"
        printf 'subject=%s\n' "$subject"
        printf 'generation=%s\n' "$generation"
        printf 'deadline=%s\n' "$deadline"
    } > "$temporary" || { rm -f "$temporary"; return 1; }
    if ! chmod 0600 "$temporary" || ! mv -T "$temporary" "$root/pending.meta"; then
        rm -f "$temporary"
        return 1
    fi
    touch "$root/pending"
}

function lemper_nft_pending_matches() {
    local revision="$1" request="$2"
    [[ "$(lemper_nft_pending_meta revision)" == "$revision" &&
        "$(lemper_nft_pending_meta request)" == "$request" ]]
}

function lemper_nft_pending_abort() {
    local root="$1" request="$2"
    rm -f "$root/pending" "$root/pending.meta"
    [[ -z "$request" ]] || rm -f "$root/receipts/$request"
}

function lemper_nft_receipt_write() {
    local root="$1" request="$2" state="$3" source="$4" revision="$5" subject="$6" generation="$7"
    local directory="$root/receipts" temporary
    [[ "$request" =~ ^[a-f0-9]{64}$ && "$state" =~ ^(pending|confirmed|rolled_back)$ ]] || return 1
    install -d -m0700 "$directory" || return 1
    temporary=$(mktemp "$directory/.receipt.XXXXXXXX") || return 1
    {
        printf 'state=%s\n' "$state"
        printf 'source=%s\n' "$source"
        printf 'revision=%s\n' "$revision"
        printf 'request=%s\n' "$request"
        printf 'subject=%s\n' "$subject"
        printf 'generation=%s\n' "$generation"
        printf 'updated=%s\n' "$(date +%s)"
    } > "$temporary" || { rm -f "$temporary"; return 1; }
    if ! chmod 0600 "$temporary" || ! mv -T "$temporary" "$directory/$request"; then
        rm -f "$temporary"
        return 1
    fi
}

function lemper_nft_pending_replay() {
    local root="$1" revision="$2" request="$3" receipt="$1/receipts/$3" state
    [[ -f "$receipt" ]] || return 2
    state=$(lemper_nft_meta_get "$receipt" state) || return 1
    case "$state" in
        pending)
            lemper_nft_pending_matches "$revision" "$request" && return 6
            error "Another reviewed firewall change is pending."; return 4 ;;
        confirmed)
            [[ "$(lemper_nft_meta_get "$receipt" revision)" == "$revision" ]] && return 7
            error "This request was already confirmed for a different revision."; return 4 ;;
        rolled_back)
            error "The reviewed firewall change was rolled back. Review the policy again."; return 4 ;;
        *) error "Unreadable firewall receipt."; return 1 ;;
    esac
}

# Shared explicit-pending apply. Exit status 6 is an idempotent replay of the
# same pending request and 7 is a replay of the same confirmed request.
function lemper_nft_apply_rules() {
    local root=/etc/lemper/firewall candidate="$1" migrate="${2:-false}" source="$3" revision="$4"
    local request="$5" subject="$6" generation="$7" arm="$8" ufw_active=false old rc=0 module template
    [[ -f "$candidate" && ! -L "$candidate" ]] || return 1
    lemper_nft_candidate_valid "$candidate" || { error "Refusing an unsafe candidate firewall policy."; return 1; }
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then ufw_active=true; fi
    if [[ "$ufw_active" == true && "$migrate" != true ]]; then
        error "UFW is active. Use firewall apply --migrate-from-ufw for an explicit backed-up migration."; return 1
    fi
    if command -v csf >/dev/null || command -v apf >/dev/null; then
        error "Remove or migrate CSF/APF explicitly before selecting native nftables."; return 1
    fi
    [[ ! -L "$root" ]] || return 1
    install -d -m 0700 "$root" || return 1
    if [[ ! -f "$root/managed" ]] && { [[ -e "$root/current.nft" ]] || nft list table inet lemper >/dev/null 2>&1; }; then
        error "Refusing to replace an unmanaged inet lemper table/configuration."; return 1
    fi
    if [[ -n "$request" ]]; then
        lemper_nft_pending_replay "$root" "$revision" "$request" || rc=$?
        [[ "$rc" == 2 ]] || return "$rc"
    fi
    if [[ -f "$root/pending" ]]; then
        if [[ -n "$request" ]] && lemper_nft_pending_matches "$revision" "$request"; then return 6; fi
        error "Confirm or roll back the pending firewall change first."; return 4
    fi
    command -v nft >/dev/null 2>&1 || { error "nft is unavailable."; return 1; }
    nft -c -f "$candidate" || return 1
    old=$(nft list table inet lemper 2>/dev/null) || old=""
    printf '%s\n' "$old" > "$root/previous.nft" || return 1
    if [[ -f "$root/current.nft" ]]; then cp -p "$root/current.nft" "$root/previous-config.nft" || return 1; else rm -f "$root/previous-config.nft"; fi
    printf '%s\n' "$ufw_active" > "$root/previous-ufw" || return 1
    lemper_nft_pending_write "$root" "$source" "$revision" "$request" "$subject" "$generation" || return 1
    if [[ -n "$request" ]]; then
        lemper_nft_receipt_write "$root" "$request" pending "$source" "$revision" "$subject" "$generation" ||
            { lemper_nft_pending_abort "$root" "$request"; return 1; }
    fi
    if [[ "$arm" == true ]]; then
        # Arm recovery before the rule change; confirmation requires a successful new login.
        module=$(readlink -f "${BASH_SOURCE[0]}") || { lemper_nft_pending_abort "$root" "$request"; return 1; }
        template="$(dirname "$module")/../../../etc/lemper/firewall-recovery.sh"
        lemper_exec install -m0600 "$module" "$root/recovery-driver.sh" ||
            { lemper_nft_pending_abort "$root" "$request"; return 1; }
        lemper_exec install -m0700 "$template" "$root/recover" ||
            { lemper_nft_pending_abort "$root" "$request"; return 1; }
        systemctl stop lemper-firewall-rollback.timer 2>/dev/null || true
        systemctl stop lemper-firewall-rollback.service 2>/dev/null || true
        systemctl reset-failed lemper-firewall-rollback.timer lemper-firewall-rollback.service 2>/dev/null || true
        if ! lemper_exec systemd-run --unit=lemper-firewall-rollback --on-active=2m "$root/recover"; then
            error "Could not arm firewall recovery."; lemper_nft_pending_abort "$root" "$request"; return 1
        fi
    fi
    if ! lemper_exec nft -f "$candidate"; then
        lemper_nft_rollback_policy; return 1
    fi
    if [[ "$ufw_active" == true ]] && ! lemper_exec ufw disable; then
        lemper_nft_rollback_policy; return 1
    fi
    chmod 0600 "$candidate" || { lemper_nft_rollback_policy; return 1; }
    mv -T "$candidate" "$root/current.nft" || { lemper_nft_rollback_policy; return 1; }
    cat > /etc/systemd/system/lemper-nftables.service <<'UNIT'
[Unit]
Description=LEMPer scoped inet firewall
Before=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/lemper/firewall/current.nft
ExecReload=/usr/sbin/nft -f /etc/lemper/firewall/current.nft
[Install]
WantedBy=multi-user.target
UNIT
    if ! systemd-analyze verify /etc/systemd/system/lemper-nftables.service ||
       ! lemper_exec systemctl daemon-reload || ! lemper_exec systemctl enable lemper-nftables.service || ! lemper_exec systemctl start lemper-nftables.service; then
        lemper_nft_rollback_policy; return 1
    fi
}

function lemper_nft_apply_policy() {
    local migrate="${1:-false}" root=/etc/lemper/firewall temporary revision rc=0
    if [[ "${DRYRUN:-false}" == true ]]; then lemper_nft_rules >/dev/null || return 1; info "Would apply only inet lemper firewall rules."; return 0; fi
    [[ ! -L "$root" ]] || return 1
    install -d -m 0700 "$root" || return 1
    temporary=$(mktemp "$root/.rules.XXXXXXXX") || return 1
    if ! lemper_nft_rules > "$temporary" || ! lemper_nft_candidate_valid "$temporary"; then rm -f "$temporary"; return 1; fi
    revision=$(sha256sum "$temporary") || { rm -f "$temporary"; return 1; }
    revision=${revision%% *}
    lemper_nft_apply_rules "$temporary" "$migrate" host "$revision" '' '' '' \
        "$([[ -n "${SSH_CONNECTION:-}" ]] && printf true || printf false)" || rc=$?
    case "$rc" in
        0) if [[ -z "${SSH_CONNECTION:-}" ]]; then lemper_nft_confirm_policy; else
               info "Firewall recovery is armed for two minutes; confirm from a working new SSH session."
           fi ;;
        6) if [[ -z "${SSH_CONNECTION:-}" ]]; then lemper_nft_confirm_policy; else
               info "This firewall policy is already pending confirmation."
           fi ;;
        7) info "This firewall policy is already confirmed." ;;
        *) return "$rc" ;;
    esac
}

function lemper_nft_apply_reviewed_policy() {
    local candidate="$1" revision="$2" request="$3" subject="$4" generation="$5"
    [[ "$revision" =~ ^[a-f0-9]{64}$ && "$request" =~ ^[a-f0-9]{64}$ &&
        "$subject" =~ ^[a-z][a-z0-9_-]{0,63}$ && "$generation" =~ ^[1-9][0-9]{0,9}$ ]] || return 3
    [[ -f "$candidate" && ! -L "$candidate" ]] || return 1
    lemper_nft_apply_rules "$candidate" false panel "$revision" "$request" "$subject" "$generation" true
}

function lemper_nft_confirm_policy() {
    local root=/etc/lemper/firewall request revision source subject generation
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would confirm pending firewall rules."; return 0; fi
    [[ -f "$root/pending" ]] || { error "No pending firewall change."; return 1; }
    request=$(lemper_nft_pending_meta request || true)
    revision=$(lemper_nft_pending_meta revision || true)
    source=$(lemper_nft_pending_meta source || true)
    subject=$(lemper_nft_pending_meta subject || true)
    generation=$(lemper_nft_pending_meta generation || true)
    if [[ -n "$request" ]]; then
        lemper_nft_receipt_write "$root" "$request" confirmed "$source" "$revision" "$subject" "$generation" || return 1
    fi
    systemctl stop lemper-firewall-rollback.timer 2>/dev/null || true
    rm -f "$root/pending" "$root/pending.meta"
    touch "$root/managed"
}

function lemper_nft_rollback_policy() {
    local root=/etc/lemper/firewall temporary request revision source subject generation
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would restore the previous scoped firewall policy."; return 0; fi
    [[ -f "$root/pending" ]] || { error "No pending firewall change."; return 1; }
    request=$(lemper_nft_pending_meta request || true)
    revision=$(lemper_nft_pending_meta revision || true)
    source=$(lemper_nft_pending_meta source || true)
    subject=$(lemper_nft_pending_meta subject || true)
    generation=$(lemper_nft_pending_meta generation || true)
    if [[ -s "$root/previous.nft" ]]; then
        temporary=$(mktemp "$root/.rollback.XXXXXXXX") || return 1
        { printf 'add table inet lemper
delete table inet lemper
'; cat "$root/previous.nft"; } > "$temporary"
        if ! nft -c -f "$temporary" || ! lemper_exec nft -f "$temporary"; then rm -f "$temporary"; return 1; fi
        rm -f "$temporary"
    else
        if nft list table inet lemper >/dev/null 2>&1; then
            lemper_exec nft delete table inet lemper || return 1
        fi
        systemctl disable lemper-nftables.service >/dev/null 2>&1 || true
    fi
    if [[ -f "$root/previous-config.nft" ]]; then
        mv -T "$root/previous-config.nft" "$root/current.nft" || return 1
    else
        rm -f "$root/current.nft" || return 1
    fi
    if [[ "$(cat "$root/previous-ufw" 2>/dev/null)" == true ]]; then lemper_exec ufw --force enable || return 1; fi
    systemctl stop lemper-firewall-rollback.timer 2>/dev/null || true
    if [[ -n "$request" ]]; then
        lemper_nft_receipt_write "$root" "$request" rolled_back "$source" "$revision" "$subject" "$generation" || return 1
    fi
    rm -f "$root/pending" "$root/pending.meta"
    info "Previous firewall policy restored; unrelated tables retained."
}
function lemper_nft_remove_policy() {
    if [[ "${DRYRUN:-false}" == true ]]; then info "Would remove only inet lemper rules."; return 0; fi
    [[ ! -f /etc/lemper/firewall/pending ]] || { error "Confirm or roll back before removing the firewall."; return 1; }
    [[ -f /etc/lemper/firewall/current.nft ]] || { error "No managed firewall configuration."; return 1; }
    if nft list table inet lemper >/dev/null 2>&1; then lemper_exec nft delete table inet lemper || return 1; fi
    lemper_exec systemctl disable --now lemper-nftables.service
}

# A dedicated mutex lets timed recovery proceed during unrelated long backups,
# while serializing it with normal apply/confirm/rollback operations.
function lemper_nft_execute() {
    local callback="$1" root=/etc/lemper/firewall
    shift
    if [[ "${DRYRUN:-false}" == true ]]; then "$callback" "$@"; return $?; fi
    [[ ! -L "$root" ]] || { error "Refusing a symlink firewall state directory."; return 1; }
    install -d -m0700 "$root" || return 1
    (
        local fd
        umask 077
        exec {fd}>"$root/recovery.lock" || return 1
        flock "$fd" || return 1
        "$callback" "$@"
    )
}
function lemper_nft_apply() { lemper_nft_execute lemper_nft_apply_policy "$@"; }
function lemper_nft_apply_reviewed() { lemper_nft_execute lemper_nft_apply_reviewed_policy "$@"; }
function lemper_nft_confirm() { lemper_nft_execute lemper_nft_confirm_policy "$@"; }
function lemper_nft_rollback() { lemper_nft_execute lemper_nft_rollback_policy "$@"; }
function lemper_nft_remove() { lemper_nft_execute lemper_nft_remove_policy "$@"; }

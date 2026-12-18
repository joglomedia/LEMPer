#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Stack Dashboard                                             |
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

# A missing unit can produce complete property output and a nonzero status.
# Return a separate failure for an unavailable or incomplete systemd response.
function lemper_panel_stack_unit_state() {
    local unit="$1" data status=0 load active
    [[ "$unit" =~ ^[a-z][a-z0-9_.@-]{0,63}$ ]] || return 1
    case "$unit" in *.timer|*.socket) ;; *) unit+=.service ;; esac
    data=$(systemctl show --no-pager --property=LoadState --property=ActiveState -- "$unit" 2>/dev/null) || status=$?
    case "$data" in
        LoadState=*$'\n'ActiveState=*)
            load="${data%%$'\n'*}"
            active="${data#*$'\n'}" ;;
        ActiveState=*$'\n'LoadState=*)
            active="${data%%$'\n'*}"
            load="${data#*$'\n'}" ;;
        *) return 1 ;;
    esac
    [[ "$load" =~ ^LoadState=[a-z][a-z-]*$ && "$active" =~ ^ActiveState=[a-z][a-z-]*$ ]] || return 1
    if [[ "$load:$active" == LoadState=not-found:ActiveState=inactive ]]; then
        printf 'absent\n'
    elif [[ "$status" != 0 ]]; then
        return 1
    elif [[ "$load" != LoadState=loaded ]]; then
        printf 'unknown\n'
    else
        case "$active" in
            ActiveState=active) printf 'active\n' ;;
            ActiveState=inactive) printf 'stopped\n' ;;
            ActiveState=failed) printf 'failed\n' ;;
            *) printf 'unknown\n' ;;
        esac
    fi
}

function lemper_panel_stack_php() {
    local package_versions installed_units loaded_units list unit version state discovery=true
    local -A php_units=()
    package_versions=$(lemper_php_inventory fpm) || discovery=false
    installed_units=$(systemctl list-unit-files --no-legend --no-pager 'php*-fpm.service' 2>/dev/null) ||
        discovery=false
    loaded_units=$(systemctl list-units --all --plain --no-legend --no-pager 'php*-fpm.service' 2>/dev/null) ||
        discovery=false
    while IFS= read -r version; do
        [[ "$version" =~ ^[0-9]{1,4}\.[0-9]{1,4}$ ]] || continue
        php_units[php$version-fpm]=1
    done <<< "$package_versions"
    for list in "$installed_units" "$loaded_units"; do
        while read -r unit _; do
            [[ "$unit" =~ ^php[0-9]{1,4}\.[0-9]{1,4}-fpm\.service$ ]] || continue
            php_units[${unit%.service}]=1
        done <<< "$list"
    done
    if (("${#php_units[@]}" == 0)); then
        state=unknown
        [[ "$discovery" != true ]] || state=absent
        printf 'php\t%s\tphp\n' "$state"
        return
    fi
    for unit in "${!php_units[@]}"; do
        state=$(lemper_panel_stack_unit_state "$unit") || state=unknown
        printf '%s\t%s\tphp\n' "$unit" "$state" || return 1
    done
}

function lemper_panel_stack_modsec_present() {
    local connector
    # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
    connector=$(dpkg-query -W -f='${db:Status-Status}' libnginx-mod-http-modsecurity 2>/dev/null) &&
        [[ "$connector" == installed ]]
}

function lemper_panel_stack_security_firewall() {
    local tree="$1" root="$1/etc/lemper/firewall" backend=none managed=absent pending=none
    if [[ -L "$root" ]]; then
        printf 'unknown\tunknown\tunknown\n'
        return
    fi
    if [[ -e "$root/pending" || -L "$root/pending" ]]; then
        pending=armed
        [[ -f "$root/pending" && ! -L "$root/pending" ]] || pending=unknown
    fi
    if [[ -e "$root/current.nft" || -e "$root/managed" || -e "$root/previous.nft" || -e "$root/pending" ]]; then
        backend=nftables
        if command -v nft >/dev/null 2>&1; then
            if nft list table inet lemper >/dev/null 2>&1; then
                managed=unmanaged
                [[ ! -f "$root/managed" ]] || managed=active
            else
                managed=inactive
            fi
        else
            managed=unknown
        fi
    elif command -v ufw >/dev/null 2>&1; then
        backend=ufw managed=not-managed
        if ! LC_ALL=C ufw status 2>/dev/null | grep -qx 'Status: active'; then
            LC_ALL=C ufw status 2>/dev/null | grep -qx 'Status: inactive' || {
                backend=unknown managed=unknown
            }
        fi
    elif command -v csf >/dev/null 2>&1; then
        backend=csf managed=not-managed
    elif command -v apf >/dev/null 2>&1; then
        backend=apf managed=not-managed
    elif command -v nft >/dev/null 2>&1 && nft list table inet lemper >/dev/null 2>&1; then
        backend=nftables managed=unmanaged
    fi
    printf '%s\t%s\t%s\n' "$backend" "$managed" "$pending"
}

function lemper_panel_stack_security_deadline() {
    local value
    value=$(timeout -k 1s 2s systemctl show --no-pager --property=NextElapseUSecRealtime --value \
        lemper-firewall-rollback.timer 2>/dev/null) || return 1
    [[ "$value" =~ ^[1-9][0-9]{14,18}$ || "$value" == *[0-9][0-9]:[0-9][0-9]:[0-9][0-9]* ]] || return 1
    if [[ "$value" =~ ^[1-9][0-9]{14,18}$ ]]; then
        date -u -d "@$((value / 1000000))" '+%Y-%m-%dT%H:%M:%SZ'
    else
        date -u -d "$value" '+%Y-%m-%dT%H:%M:%SZ'
    fi
}

function lemper_panel_stack_security_parse_listeners() {
    awk '
        BEGIN { count = 0 }
        {
            protocol = $1
            local = $5
            if (protocol != "tcp" && protocol != "udp") next
            position = match(local, /:[0-9]+$/)
            if (position == 0) next
            port = substr(local, position + 1) + 0
            address = substr(local, 1, position - 1)
            if (address ~ /^\[.*\]$/) address = substr(address, 2, length(address) - 2)
            if (address ~ /%/ || address == "::1" || address ~ /^127[.]/ || address ~ /^::ffff:127[.]/) next
            if (address != "*" && address !~ /^[0-9A-Fa-f:.]+$/) next
            if (port < 1 || port > 65535) next
            key = protocol "\t" address "\t" port
            if (seen[key]++) next
            if (++count > 128) next
            print key
        }
    ' | LC_ALL=C sort
}

function lemper_panel_stack_security_listeners() (
    set -o pipefail
    timeout -k 1s 2s /usr/bin/ss -H -lntu 2>/dev/null | lemper_panel_stack_security_parse_listeners
)

function lemper_panel_stack_security() {
    local tree="$1" backend managed pending deadline='' listener_state=complete listeners listeners_json
    IFS=$'\t' read -r backend managed pending < <(lemper_panel_stack_security_firewall "$tree") || return 1
    [[ "$backend" =~ ^(nftables|ufw|csf|apf|none|unknown)$ &&
        "$managed" =~ ^(active|inactive|absent|unmanaged|not-managed|unknown)$ &&
        "$pending" =~ ^(none|armed|unknown)$ ]] || return 1
    if [[ "$pending" == armed ]]; then deadline=$(lemper_panel_stack_security_deadline || true); fi
    if listeners=$(lemper_panel_stack_security_listeners); then
        listeners_json=$(printf '%s\n' "$listeners" | jq -Rsc '
            split("\n") | map(select(length > 0) | split("\t") | select(length == 3)
                | {protocol:.[0], address:.[1], port:(.[2] | tonumber)})
        ') || return 1
    else
        listener_state=unavailable listeners_json='[]'
    fi
    jq -nc --arg backend "$backend" --arg managed "$managed" --arg pending "$pending" --arg deadline "$deadline" \
        --arg listener_state "$listener_state" --argjson listeners "$listeners_json" \
        '{firewall_backend:$backend,firewall_managed:$managed,firewall_pending:$pending,
          firewall_deadline:$deadline,listener_state:$listener_state,listeners:$listeners}'
}

function lemper_panel_stack_components() {
    local tree="$1" ids component units unit state clusters primary _installer _remover _options
    local -a unit_list=()
    ids=$(lemper_component_ids) || return 1
    while IFS= read -r component; do
        read -r _installer _remover units _options < <(lemper_component_spec "$component") || return 1
        case "$component" in
            php) lemper_panel_stack_php || return 1; continue ;;
            postgres)
                lemper_load_module services/panel/service-postgres || return 1
                clusters=$(lemper_panel_postgres_service_units "$tree" | paste -sd, -) || return 1
                if [[ -n "$clusters" ]]; then units="$clusters"; fi ;;
            mailer) units+=,opendkim,lemper-mail-author ;;
            memcached) units+=,memcached@memcache,memcached@www-data ;;
            modsec)
                # Its stack command controls nginx. Package evidence is about the connector itself.
                if lemper_panel_stack_modsec_present; then
                    printf 'modsec\tinstalled\tmodsec\n' || return 1
                fi
                continue ;;
        esac
        if [[ "$units" == - ]]; then
            if lemper_component_present "$component"; then printf '%s\tinstalled\t%s\n' "$component" "$component" || return 1; fi
            continue
        fi
        IFS=, read -r -a unit_list <<< "$units"
        for unit in "${unit_list[@]}"; do
            # A complete response other than not-found identifies the unit, even if its state is unknown.
            if ! state=$(lemper_panel_stack_unit_state "$unit"); then state=""; fi
            if [[ "$unit" == postfix && -n "$state" && "$state" != absent ]]; then
                if primary=$(lemper_panel_stack_unit_state postfix@-) && [[ "$primary" != absent ]]; then state="$primary"; fi
            fi
            # systemd can instantiate an inactive memcached@ name from the template alone.
            if [[ "$unit" == memcached@* && "$state" == stopped && ! -f "$tree/etc/memcached_${unit#*@}.conf" ]]; then
                continue
            fi
            if [[ -z "$state" || "$state" == absent ]]; then
                case "$unit" in
                    nginx|mariadb|knot|postfix|dovecot) ;;
                    *)
                        # Package evidence can still identify optional units when the bus is unavailable.
                        [[ "$unit" == "${unit_list[0]}" || "$component" == panel ]] || continue
                        lemper_component_present "$component" || continue ;;
                esac
            fi
            printf '%s\t%s\t%s\n' "$unit" "${state:-unknown}" "$component" || return 1
        done
    done <<< "$ids"
}

function lemper_panel_stack_catalog() {
    local tree="$1" observed="$2" ids component row state marker branch versions installation ownership package_state
    local -A present=() unknown=() php_managed=()
    while IFS=$'\t' read -r row state component; do
        case "$state" in active|stopped|failed|installed) present[$component]=1 ;; unknown) unknown[$component]=1 ;; esac
        if [[ "$component" == php && "$row" =~ ^php([0-9]+[.][0-9]+)-fpm$ && "$state" != absent ]]; then
            branch="${BASH_REMATCH[1]}"
            if lemper_panel_root_file "$tree/etc/lemper/installed/php-$branch"; then php_managed[$branch]=1; fi
        fi
    done < "$observed"
    ids=$(lemper_component_ids) || return 1
    while IFS= read -r component; do
        installation=absent ownership=unmarked
        marker="$tree/etc/lemper/installed/$component"
        case "$component" in
            php)
                # The family can exist with CLI packages only. A legacy family
                # marker does not establish ownership of any particular branch.
                versions=$(lemper_php_inventory all) || return 1
                if [[ -n "$versions" ]]; then present[$component]=1; fi
                if (( ${#php_managed[@]} > 0 )); then ownership=managed; fi ;;
            modsec) if lemper_panel_stack_modsec_present; then present[$component]=1; fi ;;
            *) if lemper_component_present "$component"; then present[$component]=1; fi ;;
        esac
        if [[ "$component" != php ]] && lemper_panel_root_file "$marker"; then ownership=managed; fi
        if [[ -n "${present[$component]:-}" ]]; then installation=installed
        elif [[ -n "${unknown[$component]:-}" ]]; then installation=unknown; fi
        # dpkg unpacks the unit before postinst finishes. Do not offer a
        # second installation or claim success while configuration is incomplete.
        if [[ "$component" == crowdsec ]]; then
            # shellcheck disable=SC2016 # dpkg-query expands its own format fields.
            package_state=$(dpkg-query -W -f='${db:Status-Status}' crowdsec 2>/dev/null) || package_state=''
            case "$package_state" in
                installed) installation=installed ;;
                unpacked|half-installed|half-configured|triggers-awaited|triggers-pending) installation=unknown ;;
            esac
        fi
        printf '%s\t%s\t%s\n' "$component" "$installation" "$ownership" || return 1
    done <<< "$ids"
}

function lemper_panel_stack_live_uid() {
    local login="$1" uid LC_ALL=C
    is_valid_username "$login" && [[ "$login" != root ]] || return 1
    uid=$(id -u -- "$login") && [[ "$uid" =~ ^[1-9][0-9]{0,9}$ && "$uid" -lt 4294967295 ]] || return 1
    lemper_panel_publication_account "$login" "$uid" > /dev/null && printf '%s\n' "$uid"
}

function lemper_panel_stack_accounts() {
    local stage="$2" directory="$1/etc/lemper/accounts" name login uid LC_ALL=C
    lemper_directory_trusted "$directory" || return 1
    [[ -d "$directory" ]] || return 0
    find "$directory" -mindepth 1 -maxdepth 1 -name '*.conf' -printf '%f\0' > "$stage/account-names" || return 1
    while IFS= read -r -d '' name; do
        login="${name%.conf}"
        is_valid_username "$login" && [[ "$login" != root ]] || continue
        uid=""
        if lemper_panel_publication_private_file "$directory/$name"; then
            uid=$(lemper_panel_stack_live_uid "$login") || uid=""
        fi
        printf '%s\t%s\n' "$login" "$uid" || return 1
    done < "$stage/account-names"
}

function lemper_panel_stack_sites() (
    # The vhost reader uses a pipeline. An unreadable vhost cannot prove ownership.
    set -o pipefail
    local tree="$1" stage="$2" enrollment="$3" directory name domain owner uid state="$1/etc/lemper/sites"
    local -A names=() record=()
    for directory in "$state" "$tree/etc/nginx/sites-available" "$tree/etc/nginx/sites-enabled"; do
        lemper_directory_trusted "$directory" || return 1
        [[ -d "$directory" ]] || continue
        if [[ "$directory" == "$state" ]]; then
            find "$directory" -mindepth 1 -maxdepth 1 -name '*.conf' -printf '%f\0' > "$stage/site-names" || return 1
        else
            find "$directory" -mindepth 1 -maxdepth 1 \( -type f -o -type l \) -printf '%f\0' > "$stage/site-names" ||
                return 1
        fi
        while IFS= read -r -d '' name; do
            domain="${name%.conf}"
            core_is_valid_fqdn "$domain" && names[$domain]=1
        done < "$stage/site-names"
    done
    jq -r '.resources[] | select(.kind == "site") | .key' "$stage/bindings" "$enrollment" > "$stage/site-claims" ||
        return 1
    while IFS= read -r domain; do
        core_is_valid_fqdn "$domain" && names[$domain]=1
    done < "$stage/site-claims"
    for domain in "${!names[@]}"; do
        owner=""
        if lemper_panel_publication_record "$state/$domain.conf" record &&
            uid=$(lemper_panel_stack_live_uid "${record[OWNER]:-}") &&
            lemper_panel_publication_site "$domain" "${record[OWNER]}" "$uid" "${record[WEBROOT]:-}" "$tree" \
                > /dev/null; then
            owner="${record[OWNER]}"
        fi
        printf '%s\t%s\n' "$domain" "$owner" || return 1
    done
)

function lemper_panel_stack_collect() {
    local tree="$1" stage="$2" enrollment="$3" security="${4:-false}" observed_at
    lemper_panel_stack_components "$tree" > "$stage/stack-components" &&
        lemper_panel_stack_catalog "$tree" "$stage/stack-components" > "$stage/stack-catalog" &&
        lemper_panel_stack_accounts "$tree" "$stage" > "$stage/stack-accounts" &&
        lemper_panel_stack_sites "$tree" "$stage" "$enrollment" > "$stage/stack-sites" || return 1
    if [[ "$security" == true ]]; then
        lemper_panel_stack_security "$tree" > "$stage/stack-security" || return 1
    else
        printf 'null\n' > "$stage/stack-security" || return 1
    fi
    observed_at=$(LC_ALL=C date -u '+%Y-%m-%dT%H:%M:%SZ') &&
        [[ "$observed_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
    jq -ne --arg observed_at "$observed_at" --rawfile components "$stage/stack-components" \
        --rawfile catalog "$stage/stack-catalog" --rawfile accounts "$stage/stack-accounts" --rawfile sites "$stage/stack-sites" \
        --slurpfile en "$enrollment" --slurpfile bound "$stage/bindings" --slurpfile live "$stage/observations" \
        --slurpfile security "$stage/stack-security" '
        def rows: split("\n")[] | select(length > 0) | split("\t");
        def sites_by_domain: INDEX(.[] | select(.kind == "site"); .key);
        INDEX($en[0].subjects[] | select(.role == "hosting"); .login) as $hosting
        | INDEX($live[0].identities[]; .subject) as $people
        | ($en[0].resources | sites_by_domain) as $approved_sites
        | ($bound[0].resources | sites_by_domain) as $bound_sites
        | ($live[0].resources | sites_by_domain) as $current_sites
        | ([$components | rows | {name:.[0], state:.[1], component:.[2]}] | sort_by(.name)) as $units
        | ($units | group_by(.component) | INDEX(.[]; .[0].component)) as $by_component
        | ({observed_at:$observed_at,
           components:[$units[] | del(.component)],
           catalog:[$catalog | rows | .[0] as $name
             | {name:$name, installation:.[1], ownership:.[2], units:[$by_component[$name][]? | .name]}] | sort_by(.name),
           accounts:[$accounts | rows | .[0] as $login | .[1] as $uid | $hosting[$login] as $account
             | {login:$login, state:
                (if $uid == "" then "unverified"
                 elif $account == null then "unenrolled"
                 elif ($account.uid | tostring) == $uid and $people[$account.id].login == $login
                      and $people[$account.id].uid == $account.uid then "verified"
                 else "unverified" end)}] | sort_by(.login),
           sites:([$sites | rows] | group_by(.[0] | ascii_downcase) | map(
             .[0] as [$key, $owner] | ($key | ascii_downcase) as $domain
             | $approved_sites[$key] as $approval | $bound_sites[$key] as $binding
             | $current_sites[$key] as $site | $hosting[$owner] as $account
             | if length != 1 or $owner == ""
                  or ($binding != null and ($site == null or $people[$site.owner].login != $owner))
                  or ($approval != null and
                      ($site == null or $approval.id != $site.id or $approval.owner != $site.owner
                       or $approval.root != $site.root or $account.id != $site.owner or $account.uid != $site.root_uid))
               then {domain:$domain, owner:"", state:"unverified"}
               else {domain:$domain, owner:$owner,
                     state:(if ($approval.actions | length) > 0 then "verified" else "unenrolled" end)}
               end))})
          + (if $security[0] == null then {} else {security:$security[0]} end)
    '
}

function lemper_panel_publication_stack_dashboard() {
    local tree="$1" stage="$2" enrollment="$3" subject="$4" gid="$5" security
    jq -c '
        .grants[] | select(.kind == "stack" and .name == "localhost" and (.actions | index("health.read")))
        | {stack:.id, generation, security:((.actions | index("security.read")) != null)}
    ' "$stage/snapshot" > "$stage/stack-grant" || return 1
    [[ -s "$stage/stack-grant" ]] || return 0
    security=$(jq -r '.security | tostring | select(. == "true" or . == "false")' "$stage/stack-grant") || return 1
    # Preserve authorized primary inventories when any dashboard scan is incomplete.
    lemper_panel_stack_collect "$tree" "$stage" "$enrollment" "$security" > "$stage/stack-payload" || return 0
    jq --slurpfile stack "$stage/stack-grant" --slurpfile health "$stage/stack-payload" '
        {version, subject} + ($stack[0] | del(.security)) + $health[0]
    ' "$stage/snapshot" > "$stage/admin-dashboard" &&
        lemper_exec install -o 0 -g "$gid" -m 0640 -- "$stage/admin-dashboard" \
            "$stage/current/admin/$subject.dashboard.json"
}

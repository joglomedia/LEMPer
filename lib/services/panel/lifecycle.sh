#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Lifecycle                                                  |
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

function lemper_panel_root_file() {
    local file="$1" metadata mode
    [[ -f "$file" && ! -L "$file" ]] && lemper_directory_trusted "${file%/*}" || return 1
    metadata=$(stat -c '%u:%h:%a' -- "$file") || return 1
    [[ "$metadata" == 0:1:* ]] || return 1
    mode="${metadata##*:}"
    (( (8#$mode & ${2:-07022}) == 0 ))
}

function lemper_panel_certificate() {
    local host="$1" stem="$2" live="/etc/letsencrypt/live/$1" file target name mask=07022
    file="$live/$stem.pem"
    lemper_directory_trusted "$live" || return 1
    if [[ -L "$file" ]]; then
        [[ "$(stat -c %u -- "$file")" == 0 ]] || return 1
        target=$(realpath -e -- "$file") || return 1
        name="${target##*/}"
        [[ "${target%/*}" == "/etc/letsencrypt/archive/$host" && "$name" =~ ^${stem}[0-9]+\.pem$ ]] || return 1
        file="$target"
    fi
    if [[ "$stem" == privkey ]]; then mask=07027; fi
    lemper_panel_root_file "$file" "$mask"
}

function lemper_panel_receipt() {
    local name file digest
    for name in "${names[@]}"; do
        file="${destination[$name]}"
        if [[ $# == 1 ]]; then file="$1/$name"; fi
        digest=$(sha256sum -- "$file") || return 1
        printf '%s  %s\n' "${digest%% *}" "$name"
    done
}

function lemper_panel_version() (
    local file="$1" fd
    # Pass the verified inode while keeping the staging directory root-only.
    exec {fd}<"$file" || return 1
    timeout --kill-after=2s 5s env -i PATH=/usr/bin:/bin setpriv \
        --reuid 65534 --regid 65534 --clear-groups --no-new-privs "/proc/self/fd/$fd" version
)

function lemper_panel_verify_release() {
    local candidate="$1" release="$2" public_key="$3"
    local version=0.16.0 arch machine asset file digest header modulus
    case "$(uname -m)" in
        x86_64) arch=amd64; machine='3e 00' ;;
        aarch64) arch=arm64; machine='b7 00' ;;
        *) return 1 ;;
    esac
    asset="lemper-panel-v$version-linux-$arch"
    lemper_panel_root_file "$public_key" &&
        lemper_exec install -m 0600 -- "$public_key" "$stage/panel-release.pub" || return 1
    for file in "$release/SHA256SUMS" "$release/SHA256SUMS.sig" "$release/$asset"; do
        lemper_panel_root_file "$file" || return 1
        lemper_exec install -m 0600 -- "$file" "$stage/${file##*/}" || return 1
    done
    modulus=$(openssl rsa -pubin -in "$stage/panel-release.pub" -noout -modulus 2>/dev/null) || return 1
    modulus="${modulus#Modulus=}"
    [[ "$modulus" =~ ^[0-9A-F]+$ && "$(stat -c %s -- "$stage/SHA256SUMS.sig")" == "$((${#modulus} / 2))" ]] ||
        return 1
    openssl dgst -sha256 -verify "$stage/panel-release.pub" -signature "$stage/SHA256SUMS.sig" \
        "$stage/SHA256SUMS" >/dev/null 2>&1 || return 1
    digest=$(LC_ALL=C awk -v asset="$asset" -v prefix="lemper-panel-v$version-linux-" '
        NF != 2 || length($1) != 64 || $1 ~ /[^[:xdigit:]]/ {bad=1; next}
        {name=$2; sub(/^\*/, "", name)}
        (name != prefix "amd64" && name != prefix "arm64") || seen[name]++ {bad=1}
        name == asset {digest=tolower($1)}
        END {if (bad || NR != 2 || !digest) exit 1; print digest}
    ' "$stage/SHA256SUMS") || return 1
    printf '%s  %s\n' "$digest" "$stage/$asset" | sha256sum --check --status || return 1
    header=$(od -An -v -t x1 -N 20 -- "$stage/$asset" | xargs) || return 1
    [[ "$header" == "7f 45 4c 46 02 01 01 "* && "$header" =~ \ 0[23]\ 00\ $machine$ ]] || return 1
    lemper_exec install -m 0755 -- "$stage/$asset" "$candidate" || return 1
    lemper_panel_version "$candidate" > "$stage/version" &&
        cmp -s "$stage/version" <(printf 'lemper-panel %s inventory-v1\n' "$version")
}

function lemper_panel_account() {
    local name="$1" record group shell home uid gid reverse password_status
    record=$(getent passwd "$name") || return 1
    IFS=: read -r name _ uid gid _ home shell <<< "$record"
    [[ "$name" == "$1" && "$uid" != 0 && "$gid" != 0 && "$home" == /nonexistent ]] &&
        [[ "$shell" == /usr/sbin/nologin ]] || return 1
    reverse=$(getent passwd "$uid") && [[ "$record" == "$reverse" ]] || return 1
    group=$(getent group "$gid") && [[ "$group" == "$name":*:*: ]] || return 1
    [[ "$(id -G "$name")" == "$gid" ]] || return 1
    password_status=$(passwd -S "$name") && [[ "$password_status" == "$name L "* ]] || return 1
    printf '%s %s:%s\n' "$name" "$uid" "$gid"
}

function lemper_panel_check_state_directories() {
    local account path credentials
    for account in lemper-panel-tenant lemper-panel-admin; do
        path="/var/lib/$account"
        if [[ ! -e "$path" && ! -L "$path" ]]; then continue; fi
        [[ -d "$path" && ! -L "$path" && -n "$1" ]] || return 1
        credentials=$(lemper_panel_account "$account") || return 1
        [[ "$(stat -c '%u:%g:%a' -- "$path")" == "${credentials#* }:700" ]] || return 1
    done
}

function lemper_panel_units() {
    local unit fragment drop paths data state
    local patterns=('lemper-panel@*' 'lemper-panel-worker@*' 'lemper-panel-gateway.*' 'lemper-panel-accounts.*'
        'lemper-panel-apps.*' 'lemper-panel-tenant-tls.*' 'lemper-panel-mail.*' 'lemper-panel-dns.*' 'lemper-panel-dns-edit.*'
        'lemper-panel-services.*' 'lemper-panel-cache-control.*' 'lemper-panel-reconcile.*')
    # A successful search with no matching unit files returns status 1.
    data=$(systemctl list-unit-files --no-legend --no-pager "${patterns[@]}" 2>&1) ||
        [[ $? == 1 && -z "$data" ]] || return 1
    # Unit files include enabled instances that have never been loaded by systemd.
    paths=$(systemctl list-units --all --plain --no-legend --no-pager "${patterns[@]}") ||
        return 1
    while read -r unit _; do
        [[ -n "$unit" ]] || continue
        [[ "$managed" == true ]] || return 1
        case "$unit" in
            lemper-panel@.socket | lemper-panel@.service | \
            lemper-panel-worker@.socket | lemper-panel-worker@.service) continue ;;
            lemper-panel@tenant.socket | lemper-panel@admin.socket | \
            lemper-panel@tenant.service | lemper-panel@admin.service) ;;
            lemper-panel-gateway.socket | lemper-panel-gateway.service | \
            lemper-panel-accounts.socket | lemper-panel-accounts.service | \
            lemper-panel-apps.socket | lemper-panel-apps.service | lemper-panel-tenant-tls.socket | \
            lemper-panel-mail.socket | lemper-panel-mail.service | lemper-panel-dns.socket | lemper-panel-dns.service | \
            lemper-panel-dns-edit.socket | lemper-panel-dns-edit.service | \
            lemper-panel-services.socket | lemper-panel-services.service | \
            lemper-panel-cache-control.socket | lemper-panel-cache-control.service | \
            lemper-panel-reconcile.timer | lemper-panel-reconcile.service)
                [[ -v "unit_set[$unit]" ]] || return 1 ;;
            lemper-panel-worker@?*.socket | lemper-panel-worker@?*.service)
                unit_set["${unit%.*}.socket"]=1
                unit_set["${unit%.*}.service"]=1
                ;;
            *) return 1 ;;
        esac
    done <<< "$data"$'\n'"$paths"
    [[ "$managed" == true ]] || return 0
    for unit in "${!unit_set[@]}"; do
        fragment=$(systemctl show -p FragmentPath --value "$unit") || return 1
        drop=$(systemctl show -p DropInPaths --value "$unit") || return 1
        case "$unit" in
            lemper-panel-worker@*) paths="lemper-panel-worker@.${unit##*.}" ;;
            lemper-panel@*) paths="lemper-panel@.${unit##*.}" ;;
            *) paths="$unit" ;;
        esac
        [[ "$fragment" == "${destination[$paths]}" && -z "$drop" ]] || return 1
        state=$(systemctl is-enabled "$unit" 2>/dev/null) || :
        case "$state" in
            enabled) enabled_units+=("$unit") ;;
            enabled-runtime) runtime_units+=("$unit") ;;
            disabled | static | indirect) ;;
            *) return 1 ;;
        esac
        if systemctl is-active --quiet "$unit"; then active_units+=("$unit"); fi
    done
    # Also check uninstantiated worker templates and lower-priority drop-ins.
    for unit in "${templates[@]}"; do
        data=$(systemctl cat --no-pager "$unit") || return 1
        [[ "$data" == "# ${destination[$unit]}"$'\n'"$(cat -- "${destination[$unit]}")" ]] || return 1
    done
}

function lemper_panel_check_new_units() {
    local managed=true enabled_units=() runtime_units=() active_units=()
    lemper_panel_units
}

# Extend the staged package only after verifying and backing up the previous
# receipt. Each gateway first appeared in a different pilot.
function lemper_panel_add_gateway_units() {
    local gateway="$1" trigger="${2:-socket}" unit
    local files=("$gateway.$trigger")
    if [[ "$gateway" != lemper-panel-tenant-tls ]]; then files+=("$gateway.service"); fi
    for unit in "${files[@]}"; do
        names+=("$unit")
        templates+=("$unit")
        unit_set[$unit]=1
    done
    web_sockets+=("$gateway.$trigger")
}

function lemper_panel_replace() {
    local file="$1" target="$2" mode="$3" scratch
    scratch=$(lemper_exec mktemp --tmpdir="${target%/*}" .lemper-panel.XXXXXXXX) || return 1
    if ! lemper_exec install -o root -g root -m "$mode" -- "$file" "$scratch" ||
       ! lemper_exec mv -Tf -- "$scratch" "$target"; then
        lemper_exec rm -f -- "$scratch"
        return 1
    fi
}

function lemper_panel_stop() {
    local unit
    lemper_exec systemctl stop "$@" || return 1
    for unit in "$@"; do
        if systemctl is-failed --quiet "$unit"; then
            lemper_exec systemctl reset-failed "$unit" || return 1
        fi
    done
}

function lemper_panel_nginx() {
    local host
    # nginx -t alone allows duplicate virtual hosts and unused include files.
    nginx -T > "$stage/nginx.conf" 2> "$stage/nginx.errors" || return 1
    for host in "$tenant" "$admin"; do
        if grep -Fq -- "conflicting server name \"${host,,}\"" "$stage/nginx.errors"; then return 1; fi
    done
    grep -Fxq -- "# configuration file ${destination[lemper-panel-tenant.conf]}:" "$stage/nginx.conf" &&
        grep -Fxq -- "# configuration file ${destination[lemper-panel-admin.conf]}:" "$stage/nginx.conf"
}

function lemper_panel_invalidate_inventory() (
    local store=/run/lemper-panel-inventory current retired fd
    current="$store/current"
    if [[ ! -e "$store" && ! -L "$store" ]]; then return 0; fi
    lemper_directory_trusted "$store" && exec {fd}<"$store" && flock "$fd" || return 1
    if [[ ! -e "$current" && ! -L "$current" ]]; then return 0; fi
    lemper_directory_trusted "$current" || return 1
    retired=$(lemper_exec mktemp -d "$store/.retired.XXXXXXXX") || return 1
    if ! lemper_exec mv -T -- "$current" "$retired/current"; then
        lemper_exec rmdir -- "$retired"
        return 1
    fi
    if ! lemper_exec rm -rf --one-file-system -- "$retired"; then
        warning "Retired panel inventory needs cleanup at $retired."
    fi
)

function lemper_panel_rollback() {
    local name file account failed=false
    if [[ "$units_changed" == true ]]; then
        lemper_exec systemctl disable --now "${web_sockets[@]}" >/dev/null || failed=true
        lemper_panel_stop "${affected_units[@]}" || failed=true
    fi
    for name in "${changed[@]}"; do
        file="${destination[$name]}"
        if [[ -f "$stage/previous/$name" ]]; then
            lemper_panel_replace "$stage/previous/$name" "$file" "${modes[$name]}" || failed=true
        else
            lemper_exec rm -f -- "$file" || failed=true
        fi
    done
    if [[ "$units_changed" == true || "$units_reloaded" == true ]]; then
        lemper_exec systemctl daemon-reload || failed=true
    fi
    if [[ "$units_changed" == true ]]; then
        if ((${#enabled_units[@]})); then lemper_exec systemctl enable "${enabled_units[@]}" || failed=true; fi
        if ((${#runtime_units[@]})); then
            lemper_exec systemctl enable --runtime "${runtime_units[@]}" || failed=true
        fi
        if ((${#active_units[@]})); then lemper_exec systemctl start "${active_units[@]}" || failed=true; fi
    fi
    if [[ "$reload_attempted" == true ]]; then
        nginx -t && lemper_exec systemctl reload nginx || failed=true
    fi
    # Reserve any identities whose StateDirectory may have been created during health checks.
    if [[ "$accounts_changed" == true && ! -d /var/lib/lemper-panel-tenant && ! -d /var/lib/lemper-panel-admin ]]; then
        lemper_exec rm -f -- "$identities" || failed=true
        for account in "${created_users[@]}"; do lemper_exec userdel "$account" || failed=true; done
    fi
    if [[ "$failed" == true ]]; then
        error "Panel rollback was incomplete. Previous files are saved at $stage/previous."
        return 1
    fi
}

function lemper_panel_cleanup() {
    if [[ "$committed" != true ]]; then lemper_panel_rollback || return 1; fi
    lemper_exec rm -rf -- "$stage"
}

function lemper_panel_install_entry() {
    lemper_panel_lifecycle install "$@"
}

function lemper_panel_remove_entry() {
    lemper_panel_lifecycle remove "$@"
}

function lemper_panel_lifecycle() (
    local action="$1" source stage name file account existing receipt role host pattern response
    local tenant="${PANEL_TENANT_HOST:-}" admin="${PANEL_ADMIN_HOST:-}" managed=false
    local identities=/etc/lemper/panel/identities marker=/etc/lemper/installed/panel
    local installation=/var/lib/lemper-panel-installation installation_present=false
    local committed=false units_changed=false units_reloaded=false reload_attempted=false accounts_changed=false
    local web_sockets=(lemper-panel@tenant.socket lemper-panel@admin.socket)
    local gateways=(lemper-panel-gateway lemper-panel-accounts lemper-panel-apps lemper-panel-tenant-tls
        lemper-panel-mail lemper-panel-dns lemper-panel-dns-edit lemper-panel-services lemper-panel-cache-control)
    local gateway previous_units=() unit_files=()
    local -a template_options=()
    local templates=(
        lemper-panel@.socket lemper-panel@.service lemper-panel-worker@.socket lemper-panel-worker@.service
    )
    local names=(lemper-panel "${templates[@]}" lemper-panel-tenant.conf lemper-panel-admin.conf)
    local accounts=(lemper-panel-tenant lemper-panel-admin) created_users=() changed=() affected_units=()
    local enabled_units=() runtime_units=() active_units=()
    local -A destination=(
        [lemper-panel]=/usr/local/lib/lemper-panel/lemper-panel
        [lemper-panel-tenant.conf]=/etc/nginx/conf.d/lemper-panel-tenant.conf
        [lemper-panel-admin.conf]=/etc/nginx/conf.d/lemper-panel-admin.conf
        [panel]="$marker"
        [installation]="$installation"
    ) modes=([lemper-panel]=0755 [panel]=0600 [installation]=0644) unit_set=(
        [lemper-panel@tenant.socket]=1 [lemper-panel@admin.socket]=1
        [lemper-panel@tenant.service]=1 [lemper-panel@admin.service]=1
    )
    shift
    [[ $# == 0 ]] || { error "Panel lifecycle takes no arguments."; return 1; }
    if [[ "$action" == install ]]; then
        if ! core_is_valid_fqdn "$tenant" || ! core_is_valid_fqdn "$admin" ||
            [[ "${tenant,,}" == "${admin,,}" ]]; then
            error "Set distinct PANEL_TENANT_HOST and PANEL_ADMIN_HOST names."
            return 1
        fi
    fi
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would $action the LEMPer panel."
        return 0
    fi
    [[ "$EUID" == 0 ]] || { error "Panel lifecycle requires root."; return 1; }
    umask 077
    if [[ -e "$installation" || -L "$installation" ]]; then
        if ! lemper_panel_root_file "$installation" ||
            [[ "$(stat -c '%g:%a:%s' -- "$installation")" != 0:644:65 ]] ||
            ! LC_ALL=C grep -Exq '[a-f0-9]{64}' "$installation"; then
            error "Unsafe panel installation identifier."
            return 1
        fi
        installation_present=true
    fi
    lemper_directory_trusted "${marker%/*}" || { error "Unsafe panel receipt directory."; return 1; }
    if [[ -e "$marker" || -L "$marker" ]]; then
        lemper_panel_root_file "$marker" 07177 || { error "Unsafe panel installation receipt."; return 1; }
        managed=true
        for gateway in "${gateways[@]}"; do
            if grep -Fq "  $gateway.socket" "$marker"; then lemper_panel_add_gateway_units "$gateway"; fi
        done
        if grep -Fq '  lemper-panel-reconcile.timer' "$marker"; then
            lemper_panel_add_gateway_units lemper-panel-reconcile timer
        fi
    elif [[ "$action" == remove ]]; then
        lemper_panel_invalidate_inventory || { error "Could not invalidate the published panel inventory."; return 1; }
        if [[ "$installation_present" == true ]]; then lemper_exec rm -- "$installation" || return 1; fi
        info "No managed LEMPer panel installation."
        return 0
    fi
    for name in "${templates[@]}"; do destination[$name]="/etc/systemd/system/$name"; done
    for name in "${names[@]}"; do modes[$name]="${modes[$name]:-0644}"; done
    for file in "${destination[@]}" "$identities"; do
        lemper_directory_trusted "${file%/*}" || { error "Unsafe panel directory: ${file%/*}."; return 1; }
    done
    if ! lemper_directory_trusted /run/lemper-panel || ! lemper_directory_trusted /run/lemper-panel-workers; then
        error "Unsafe panel socket directory."
        return 1
    fi
    for gateway in "${gateways[@]}"; do
        file="/run/$gateway/admin.sock"
        case "$gateway" in
            lemper-panel-apps|lemper-panel-mail|lemper-panel-dns|lemper-panel-dns-edit|lemper-panel-cache-control)
                file="/run/$gateway/tenant.sock" ;;
        esac
        if [[ "$gateway" == lemper-panel-tenant-tls ]]; then file=/run/lemper-panel-gateway/tenant.sock; fi
        lemper_directory_trusted "${file%/*}" || { error "Unsafe gateway socket directory."; return 1; }
        [[ -e "$file" || -L "$file" ]] || continue
        if [[ ! -v "unit_set[$gateway.socket]" || ! -S "$file" || -L "$file" ]] ||
            ! systemctl is-active --quiet "$gateway.socket"; then
            error "Unmanaged gateway socket."
            return 1
        fi
    done
    for file in /var/lib/lemper-panel-jobs /var/lib/lemper-panel-accounts /var/lib/lemper-panel-apps \
        /var/lib/lemper-panel-mail /var/lib/lemper-panel-dns-edit /var/lib/lemper-panel-services \
        /var/lib/lemper-panel-cache-control; do
        [[ -e "$file" || -L "$file" ]] || continue
        if ! lemper_directory_trusted "$file" || [[ "$(stat -c '%u:%g:%a' -- "$file")" != 0:0:700 ]]; then
            error "Unsafe panel audit directory."
            return 1
        fi
    done
    for name in "${names[@]}"; do
        file="${destination[$name]}"
        if [[ "$managed" == true ]]; then
            if ! lemper_panel_root_file "$file" || [[ "$(stat -c %a -- "$file")" != "${modes[$name]#0}" ]]; then
                error "Unsafe or missing managed panel file: $file."
                return 1
            fi
        elif [[ -e "$file" || -L "$file" ]]; then
            error "Refusing to replace unmanaged panel file: $file."
            return 1
        fi
    done
    if [[ "$managed" == true ]]; then
        if ! receipt=$(lemper_panel_receipt) || [[ "$receipt" != "$(cat -- "$marker")" ]]; then
            error "Managed panel files differ from the installation receipt."
            return 1
        fi
    fi
    # Keep these dedicated identities reserved across removal and reinstallation.
    if [[ -e "$identities" || -L "$identities" ]]; then
        lemper_panel_root_file "$identities" 07177 || { error "Unsafe panel identity receipt."; return 1; }
        if ! existing=$(lemper_panel_account "${accounts[0]}" && lemper_panel_account "${accounts[1]}") ||
            [[ "$existing" != "$(cat -- "$identities")" ]]; then
            error "Panel service identities changed."
            return 1
        fi
    else
        [[ "$managed" != true ]] || { error "Missing panel identity receipt."; return 1; }
        for account in "${accounts[@]}"; do
            if getent passwd "$account" >/dev/null || getent group "$account" >/dev/null; then
                error "Unmanaged service identity: $account."
                return 1
            fi
        done
    fi
    if [[ "$action" == install ]] && ! lemper_panel_check_state_directories "${existing:-}"; then
        error "Panel state directories could not be verified."
        return 1
    fi
    lemper_panel_units || { error "An unmanaged panel unit or override exists."; return 1; }
    for role in tenant admin; do
        file="/run/lemper-panel/$role.sock"
        if [[ -e "$file" || -L "$file" ]]; then
            if [[ "$managed" != true || ! -S "$file" || -L "$file" ]] ||
                ! systemctl is-active --quiet "lemper-panel@$role.socket"; then
                error "Refusing to replace unmanaged panel socket: $file."
                return 1
            fi
        fi
    done
    stage=$(lemper_exec mktemp -d /var/tmp/.lemper-panel.XXXXXXXX) || return 1
    trap 'lemper_panel_cleanup' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    lemper_exec mkdir -m 0700 -- "$stage/previous" "$stage/next" || return 1
    if [[ "$managed" == true ]]; then
        for name in "${names[@]}" panel; do
            lemper_exec cp -p -- "${destination[$name]}" "$stage/previous/$name" || return 1
        done
    fi
    if [[ "$action" == install ]]; then
        previous_units=("${!unit_set[@]}")
        for gateway in "${gateways[@]}"; do
            [[ ! -v "unit_set[$gateway.socket]" ]] || continue
            lemper_panel_add_gateway_units "$gateway"
            for name in "$gateway.socket" "$gateway.service"; do
                [[ -v "unit_set[$name]" ]] || continue
                file="/etc/systemd/system/$name"
                [[ ! -e "$file" && ! -L "$file" ]] || { error "Unmanaged gateway unit: $name."; return 1; }
                destination[$name]="$file"
                modes[$name]=0644
            done
        done
        if [[ ! -v 'unit_set[lemper-panel-reconcile.timer]' ]]; then
            lemper_panel_add_gateway_units lemper-panel-reconcile timer
            for name in lemper-panel-reconcile.timer lemper-panel-reconcile.service; do
                file="/etc/systemd/system/$name"
                [[ ! -e "$file" && ! -L "$file" ]] || { error "Unmanaged panel unit: $name."; return 1; }
                destination[$name]="$file"
                modes[$name]=0644
            done
        fi
        source=$(realpath -e -- "${BASH_SOURCE[0]}") || return 1
        source="${source%/lib/services/panel/lifecycle.sh}"
        if ! lemper_panel_verify_release "$stage/next/lemper-panel" /var/cache/lemper/panel-release \
            /etc/lemper/panel-release.pub; then
            error "Panel release verification failed."
            return 1
        fi
        for name in "${templates[@]}"; do
            lemper_exec install -m 0644 -- "$source/etc/systemd/$name" "$stage/next/$name" || return 1
        done
        for role in tenant admin; do
            host="${!role}"
            if ! lemper_panel_certificate "$host" fullchain || ! lemper_panel_certificate "$host" privkey; then
                error "Expected trusted TLS material for $host."
                return 1
            fi
            file="/etc/letsencrypt/live/$host/fullchain.pem"
            if ! response=$(LC_ALL=C openssl x509 -in "$file" -noout -checkhost "$host" 2>/dev/null) ||
                [[ "$response" != "Hostname $host does match certificate" ]] ||
                ! openssl x509 -in "$file" -noout -checkend 0 >/dev/null 2>&1; then
                error "Expected an unexpired TLS certificate for $host."
                return 1
            fi
            pattern="${host,,}"
            template_options=()
            if [[ "$role" == admin ]]; then
                template_options=(-e '/# BEGIN tenant .*forms/,/# END tenant .*forms/d')
            fi
            sed "${template_options[@]}" -e "s|@HOST@|${host,,}|g" -e "s|@CERT_HOST@|$host|g" -e "s|@ROLE@|$role|g" \
                -e "s|@HOST_PATTERN@|${pattern//./[.]}|g" "$source/etc/nginx/panel.conf.dist" \
                > "$stage/next/lemper-panel-$role.conf" || return 1
        done
        lemper_panel_receipt "$stage/next" > "$stage/next/panel" || return 1
        # A gateway can be activated before the first app mount, hosting state, or managed mailbox.
        # systemd resolves its ReadWritePaths when the service starts.
        for file in "${destination[lemper-panel]%/*}" "${marker%/*}" "${identities%/*}" \
            /etc/lemper/site-apps /etc/lemper/hosting /etc/nginx/site-apps /etc/lemper-mail /var/www/lemper-panel-projects; do
            lemper_directory_trusted "$file" || { error "Unsafe panel directory: $file."; return 1; }
            if [[ -d "$file" ]]; then continue; fi
            if [[ "$file" == /var/www/lemper-panel-projects ]]; then
                lemper_exec install -d -o root -g root -m 0711 -- "$file" || return 1
            elif [[ "$file" == /usr/local/lib/* || "$file" == /etc/nginx/site-apps || "$file" == /etc/lemper-mail ]]; then
                lemper_exec install -d -o root -g root -m 0755 -- "$file" || return 1
            else
                lemper_exec install -d -o root -g root -m 0700 -- "$file" || return 1
            fi
        done
        if [[ ! -f "$identities" ]]; then
            accounts_changed=true
            for account in "${accounts[@]}"; do
                lemper_exec useradd --system --user-group --no-create-home --home-dir /nonexistent \
                    --shell /usr/sbin/nologin "$account" || return 1
                created_users+=("$account")
            done
            {
                lemper_panel_account "${accounts[0]}" && lemper_panel_account "${accounts[1]}"
            } > "$stage/next/identities" || return 1
            lemper_panel_replace "$stage/next/identities" "$identities" 0600 || return 1
        fi
        for name in "${names[@]}" panel; do
            file="${destination[$name]}"
            if cmp -s "$stage/next/$name" "$file"; then continue; fi
            changed+=("$name")
            lemper_panel_replace "$stage/next/$name" "$file" "${modes[$name]}" || return 1
        done
        if [[ "$installation_present" != true ]]; then
            openssl rand -hex 32 > "$stage/next/installation" || return 1
            changed+=(installation)
            lemper_panel_replace "$stage/next/installation" "$installation" 0644 || return 1
        fi
        lemper_panel_nginx || { error "Nginx rejected the panel virtual hosts or an origin already exists."; return 1; }
        affected_units=("${web_sockets[@]}" lemper-panel@tenant.service lemper-panel@admin.service)
        for gateway in "${gateways[@]}"; do
            if [[ -v "unit_set[$gateway.service]" ]]; then affected_units+=("$gateway.service"); fi
        done
        if ((${#changed[@]})); then
            for name in "${templates[@]}"; do unit_files+=("${destination[$name]}"); done
            systemd-analyze verify "${unit_files[@]}" || return 1
            affected_units=("${!unit_set[@]}")
        fi
        if ((${#changed[@]})); then
            if [[ "$managed" == true ]]; then
                units_changed=true
                lemper_panel_stop "${previous_units[@]}" || return 1
            fi
            units_reloaded=true
            lemper_exec systemctl daemon-reload || return 1
            lemper_panel_check_new_units || { error "An unmanaged panel unit or override exists."; return 1; }
        fi
        units_changed=true
        lemper_exec systemctl enable --now "${web_sockets[@]}" || return 1
        if ((${#changed[@]} && ${#active_units[@]})); then
            lemper_exec systemctl start "${active_units[@]}" || return 1
        fi
        for role in tenant admin; do
            if ! response=$(curl --noproxy '*' --fail --silent --show-error --max-time 5 \
                --output "$stage/health" --write-out '%{http_code}' \
                --unix-socket "/run/lemper-panel/$role.sock" http://localhost/healthz) ||
                [[ "$response" != 200 ]] || ! cmp -s "$stage/health" <(printf '%s ready\n' "$role"); then
                error "The $role panel service did not become ready."
                return 1
            fi
        done
    else
        affected_units=("${!unit_set[@]}")
        units_changed=true
        if ((${#enabled_units[@]})); then lemper_exec systemctl disable "${enabled_units[@]}" || return 1; fi
        if ((${#runtime_units[@]})); then lemper_exec systemctl disable --runtime "${runtime_units[@]}" || return 1; fi
        lemper_panel_stop "${affected_units[@]}" || return 1
        for name in "${names[@]}" panel; do
            changed+=("$name")
            lemper_exec rm -- "${destination[$name]}" || return 1
        done
        lemper_exec systemctl daemon-reload && nginx -t || return 1
    fi
    reload_attempted=true
    lemper_exec systemctl reload nginx || return 1
    if [[ "$action" == remove ]]; then
        lemper_panel_invalidate_inventory || { error "Could not invalidate the published panel inventory."; return 1; }
        if [[ "$installation_present" == true ]]; then lemper_exec rm -- "$installation" || return 1; fi
    fi
    committed=true
    info "Panel $action complete."
)

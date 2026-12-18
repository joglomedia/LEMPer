#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed ModSecurity Package Maintenance                          |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.           |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

function lemper_modsec_package_fresh_profile() {
    local tree="$1" snippet="$1/etc/nginx/includes/modsec.conf" directory file stamp
    for directory in "$tree"/etc/modsecurity/crs "$tree"/etc/nginx/{includes,modules-enabled} "$tree"/var/log/modsecurity; do
        lemper_directory_trusted "$directory" || return 1
    done
    for file in "$tree"/etc/modsecurity/{modsecurity.conf,lemper-tuning.conf,crs/crs-setup.conf} \
        "$tree"/etc/nginx/modules-enabled/{50-mod-http-modsecurity.conf,50-mod-http-modsecurity.conf.removed,mod-http-modsecurity.conf} \
        "$tree"/usr/lib/nginx/modules/ngx_http_modsecurity_module.so \
        "$tree"/usr/share/nginx/modules-available/mod-http-modsecurity.conf "$tree"/var/log/modsecurity/modsec_audit.log; do
        [[ ! -e "$file" && ! -L "$file" ]] || return 1
    done
    if [[ -e "$snippet" || -L "$snippet" ]]; then
        lemper_panel_modsec_snippet "$snippet" && stamp=$(sha256sum < "$snippet") || return 1
        printf '%s\n' "${stamp%% *}"
    else
        printf 'absent\n'
    fi
}

function lemper_modsec_package_nginx() {
    local tree="$1" arch="$2" scratch="$3" selected package version includes instance digest stamp
    local pending="$1/var/lib/lemper-panel-services/${LEMPER_PANEL_INSTALLATION:-}/pending"
    [[ "${LEMPER_PANEL_INSTALLATION:-}" =~ ^[a-f0-9]{64}$ && ! -e "$pending" && ! -L "$pending" ]] || return 1
    selected=$(timeout -k 1s 4s dpkg-query -S /usr/sbin/nginx) &&
        [[ "$selected" == *': /usr/sbin/nginx' && "$selected" != *$'\n'* ]] || return 1
    selected="${selected%: /usr/sbin/nginx}" package="${selected%:"$arch"}"
    case "$package" in nginx|nginx-core|nginx-full|nginx-light|nginx-extras) ;; *) return 1 ;; esac
    version=$(lemper_apt_component_installed "$selected") && [[ -n "$version" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/$selected.md5sums" "$tree/usr/sbin/nginx" &&
        instance=$(lemper_panel_service_instance "$tree") && [[ "$instance" == active\ * ]] &&
        includes=$(lemper_panel_service_include_names "$tree/etc/nginx/nginx.conf") &&
        grep -Fxq -e '/etc/nginx/modules-enabled/*.conf' -e 'modules-enabled/*.conf' <<< "$includes" &&
        digest=$(lemper_panel_service_candidate "$tree" "$scratch") || return 1
    stamp=$(printf '%s\0' "$selected" "$version" "$instance" "$digest" | sha256sum) &&
        printf '%s\n' "${stamp%% *}"
}

function lemper_modsec_package_install_changes() {
    local changes="$1" connector="$2" crs="$3" arch="$4"
    jq -e --arg connector "$connector" --arg crs "$crs" --arg arch "$arch" '
        all(.[]; .action == "install" and
            ((.name | IN("libnginx-mod-http-ndk","libnginx-mod-http-modsecurity")) or
             ((.name | test("^(nginx([.-]|$)|libnginx)")) | not))) and
        any(.[]; .name == "libnginx-mod-http-modsecurity" and .candidate == $connector and .arch == $arch) and
        any(.[]; .name == "modsecurity-crs" and .candidate == $crs and .arch == "all")
    ' <<< "$changes" >/dev/null
}

function lemper_modsec_package_crs_same_major() {
    local old="${1#*:}" next="${2#*:}"
    [[ "${old%%.*}" =~ ^[0-9]+$ && "${old%%.*}" == "${next%%.*}" ]]
}

function lemper_modsec_package_update_changes() {
    local changes="$1" engine="$2" candidate="$3" installed="$4" arch="$5" name old next
    jq -e --arg engine "$engine" --arg candidate "$candidate" --arg installed "$installed" --arg arch "$arch" '
        all(.[]; .action == "update" and
            (.arch == (if .name == "modsecurity-crs" then "all" else $arch end)) and
            ((.name | IN("modsecurity-crs","libnginx-mod-http-modsecurity","libmodsecurity-dev")) or .name == $engine)) and
        ([.[] | select(.name == "libnginx-mod-http-modsecurity")] as $connector |
            if $connector == [] then $installed == $candidate
            else $connector[0].installed == $installed and $connector[0].candidate == $candidate end)
    ' <<< "$changes" >/dev/null || return 1
    while IFS='|' read -r name old next; do
        dpkg --compare-versions "$next" gt "$old" || return 1
        if [[ "$name" == modsecurity-crs ]]; then
            lemper_modsec_package_crs_same_major "$old" "$next" || return 1
        fi
    done < <(jq -r '.[] | [.name,.installed,.candidate] | join("|")' <<< "$changes")
}

function lemper_modsec_package_simulate_update() {
    local arch="$1" candidate="$2" installed="$3" engine='' name version changes audit
    local -a targets=()
    audit=$(timeout -k 1s 5s dpkg --audit) && [[ -z "$audit" ]] || return 1
    for name in libmodsecurity3 libmodsecurity3t64; do
        version=$(lemper_apt_component_installed "$name") || return 1
        if [[ -n "$version" ]]; then
            [[ -z "$engine" ]] || return 1
            engine="$name"
        fi
    done
    [[ -n "$engine" ]] || return 1
    targets=("libnginx-mod-http-modsecurity=$candidate" modsecurity-crs "$engine")
    version=$(lemper_apt_component_installed libmodsecurity-dev) || return 1
    if [[ -n "$version" ]]; then targets+=(libmodsecurity-dev); fi
    changes=$(lemper_apt_transaction_simulate "$arch" --no-remove install --only-upgrade "${targets[@]}") &&
        lemper_modsec_package_update_changes "$changes" "$engine" "$candidate" "$installed" "$arch" &&
        printf '%s\n' "$changes"
}

function lemper_modsec_package_update_profile() {
    local tree="$1" main="$1/etc/modsecurity/modsecurity.conf" profile
    profile=$(lemper_panel_modsec_profile "$tree") &&
        grep -Fxq 'Include /usr/share/modsecurity-crs/rules/*.conf' "$main" &&
        printf '%s\n' "$profile"
}

function lemper_modsec_package_stock_crs() (
    shopt -s nullglob
    local tree="$1" manifest="$1/var/lib/dpkg/info/modsecurity-crs.md5sums" expected
    local -a rules=("$1"/usr/share/modsecurity-crs/rules/*.conf)
    ((${#rules[@]} > 0 && ${#rules[@]} <= 128)) &&
        lemper_panel_root_file "$manifest" && [[ "$(stat -c %s -- "$manifest")" -le 262144 ]] &&
        expected=$(awk '$2 ~ /^usr\/share\/modsecurity-crs\/rules\/[^/]+[.]conf$/ {count++} END {print count+0}' "$manifest") &&
        [[ "$expected" == "${#rules[@]}" ]] &&
        lemper_panel_service_package_files "$tree" "$manifest" "${rules[@]}"
)

function lemper_modsec_package_simulate_crs_update() {
    local arch="$1" candidate="$2" installed="$3" changes audit
    audit=$(timeout -k 1s 5s dpkg --audit) && [[ -z "$audit" ]] &&
        changes=$(lemper_apt_transaction_simulate "$arch" --no-remove install --only-upgrade "modsecurity-crs=$candidate") || return 1
    if [[ "$candidate" == "$installed" ]]; then
        [[ "$changes" == '[]' ]] && printf '[]\n'
        return
    fi
    dpkg --compare-versions "$candidate" gt "$installed" &&
        lemper_modsec_package_crs_same_major "$installed" "$candidate" &&
        jq -ce --arg candidate "$candidate" --arg installed "$installed" '
            select(. == [{name:"modsecurity-crs",action:"update",$installed,$candidate,arch:"all"}])
        ' <<< "$changes"
}

function lemper_modsec_package_simulate_remove() {
    local arch="$1" installed="$2" changes audit
    audit=$(timeout -k 1s 5s dpkg --audit) && [[ -z "$audit" ]] &&
        changes=$(lemper_apt_transaction_simulate "$arch" remove libnginx-mod-http-modsecurity) &&
        changes=$(lemper_apt_transaction_state "$changes" before "$arch") || return 1
    jq -ce --arg installed "$installed" --arg arch "$arch" '
        select(. == [{name:"libnginx-mod-http-modsecurity",action:"remove",$installed,candidate:"",$arch}])
    ' <<< "$changes"
}

function lemper_modsec_package_remove_dependencies() {
    local tree="$1" scratch="$2" removed="$1/etc/nginx/modules-enabled/50-mod-http-modsecurity.conf.removed"
    [[ ! -e "$removed" && ! -L "$removed" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/libnginx-mod-http-modsecurity.md5sums" \
            "$tree/usr/lib/nginx/modules/ngx_http_modsecurity_module.so" \
            "$tree/usr/share/nginx/modules-available/mod-http-modsecurity.conf" || return 3
    lemper_panel_service_config_graph "$tree" "$scratch" --check-modsec
}

function lemper_modsec_package_plan() (
    local tree="$1" action="$2" distro='' release='' arch='' installed='' candidate='' owner='' reason=unsupported
    local platform crs installed_crs='' pristine scratch nginx changes='[]' digests='{}' observed verified module rc=0
    local dependency_revision='' connector_version='' target=libnginx-mod-http-modsecurity
    [[ "$action" =~ ^(install|update|update-crs|remove)$ ]] || return 1
    if [[ "$action" == update-crs ]]; then target=modsecurity-crs; fi
    for module in apt/component-package apt/component-transaction panel/service-config panel/service-nginx panel/service-modsec; do
        lemper_load_module "services/$module" || return 1
    done
    if platform=$(lemper_apt_component_platform "$tree"); then
        read -r distro release arch <<< "$platform"
        reason=blocked
        if connector_version=$(lemper_apt_component_installed libnginx-mod-http-modsecurity) &&
            installed_crs=$(lemper_apt_component_installed modsecurity-crs) &&
            owner=$(lemper_apt_component_ownership "$tree" modsec installed); then
            reason=unmanaged
            if [[ "$action" == install ]]; then
                if [[ -n "$connector_version" ]]; then
                    reason=installed
                elif [[ -z "$installed_crs" && "$owner" == unmarked ]] &&
                    pristine=$(lemper_modsec_package_fresh_profile "$tree"); then
                    reason=eligible
                fi
            elif [[ -z "$connector_version" || ( "$action" == update-crs && -z "$installed_crs" ) ]]; then
                reason=absent
            elif [[ "$owner" == managed* ]]; then
                if [[ "$action" == remove ]]; then
                    if pristine=$(lemper_panel_modsec_profile "$tree"); then reason=eligible; fi
                elif [[ -n "$installed_crs" ]] && pristine=$(lemper_modsec_package_update_profile "$tree"); then
                    if [[ "$action" != update-crs ]] || lemper_modsec_package_stock_crs "$tree"; then reason=eligible; fi
                fi
            fi
        fi
        if [[ "$reason" == eligible ]]; then
            scratch=$(lemper_exec mktemp -d /tmp/.lemper-modsec-review.XXXXXXXX) || return 1
            trap 'rm -rf -- "$scratch"' EXIT
            if [[ "$action" == remove ]]; then
                dependency_revision=$(lemper_modsec_package_remove_dependencies "$tree" "$scratch") || rc=$?
                case "$rc" in
                    0) ;;
                    6) reason=in-use ;;
                    *) reason=blocked ;;
                esac
            fi
        fi
        if [[ "$reason" == eligible ]]; then
            reason='nginx-required'
            if nginx=$(lemper_modsec_package_nginx "$tree" "$arch" "$scratch"); then
                owner="$owner:$pristine:$nginx" reason='no-candidate'
                if [[ "$action" == remove ]]; then
                    reason=blocked
                    if observed=$(lemper_modsec_package_simulate_remove "$arch" "$connector_version"); then
                        changes="$observed" reason=ready
                    fi
                elif candidate=$(lemper_apt_component_candidate_version "$target"); then
                    observed=''
                    if [[ "$action" == install ]]; then
                        if crs=$(lemper_apt_component_candidate_version modsecurity-crs); then
                            reason=blocked
                            observed=$(lemper_apt_transaction_simulate "$arch" --no-remove install \
                                "libnginx-mod-http-modsecurity=$candidate" "modsecurity-crs=$crs") &&
                                lemper_modsec_package_install_changes "$observed" "$candidate" "$crs" "$arch" || observed=''
                        fi
                    elif [[ "$action" == update ]]; then
                        reason=blocked
                        observed=$(lemper_modsec_package_simulate_update "$arch" "$candidate" "$connector_version") || observed=''
                    else
                        reason=blocked
                        observed=$(lemper_modsec_package_simulate_crs_update "$arch" "$candidate" "$installed_crs") || observed=''
                    fi
                    if [[ "$action" != install && "$observed" == '[]' ]]; then
                        reason=current
                    elif [[ -n "$observed" ]] && observed=$(lemper_apt_transaction_state "$observed" before "$arch") &&
                        verified=$(lemper_apt_transaction_digests "$observed"); then
                        changes="$observed" digests="$verified" reason=ready
                    fi
                fi
            fi
        fi
    fi
    if [[ "$action" == update-crs ]]; then installed="$installed_crs"; else installed="$connector_version"; fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg owner "$owner" --arg reason "$reason" --arg dependency_revision "$dependency_revision" \
        --argjson changes "$changes" --argjson sha "$digests" \
        '{$distro,$release,$arch,$installed,$candidate,$owner,$reason,$changes,$sha} +
            (if $dependency_revision == "" then {} else {$dependency_revision} end)'
)

function lemper_modsec_package_write_policy() {
    local scratch="$1" snippet=/etc/nginx/includes/modsec.conf audit=/var/log/modsecurity/modsec_audit.log directory file
    local setup=/etc/modsecurity/crs/crs-setup.conf
    local source="${BASH_SOURCE[0]%/*}/../../../etc/nginx/includes/modsec.conf"
    for directory in /etc/modsecurity/crs /etc/nginx/includes /var/log/modsecurity; do
        lemper_directory_trusted "$directory" || return 1
        if [[ ! -d "$directory" ]]; then lemper_exec install -d -m 0755 -- "$directory" || return 1; fi
    done
    for file in /etc/modsecurity/{modsecurity.conf,lemper-tuning.conf} "$audit"; do
        [[ ! -e "$file" && ! -L "$file" ]] || return 1
    done
    if [[ ! -e "$snippet" && ! -L "$snippet" ]]; then
        lemper_exec install -m 0644 -- "$source" "$snippet" || return 1
    fi
    if [[ ! -e "$setup" && ! -L "$setup" ]]; then
        lemper_panel_root_file "$setup.example" && lemper_exec install -m 0644 -- "$setup.example" "$setup" || return 1
    fi
    lemper_panel_root_file "$setup" && lemper_panel_modsec_snippet "$snippet" &&
        lemper_modsec_render_tuning DetectionOnly 1 5 4 > "$scratch/lemper-tuning.conf" &&
        lemper_modsec_render_main 20971520 > "$scratch/modsecurity.conf" &&
        lemper_exec install -m 0640 -o www-data -g adm -- /dev/null "$audit" &&
        lemper_exec install -m 0644 -- "$scratch/"{modsecurity.conf,lemper-tuning.conf} /etc/modsecurity &&
        lemper_exec sync -- /etc/modsecurity /etc/nginx/includes /var/log/modsecurity
}

function lemper_modsec_package_test_policy() (
    local conf="$1/modsec-preview.conf"
    cat > "$conf" <<'CONF' || return 1
include /etc/nginx/modules-enabled/*.conf;
error_log stderr;
events {}
http { include /etc/nginx/includes/modsec.conf; }
CONF
    ulimit -v 524288 || return 1
    exec timeout -k 1s 8s /usr/sbin/nginx -t -q -e stderr -c "$conf"
)

function lemper_modsec_package_validate_policy() {
    lemper_panel_modsec_profile '' >/dev/null &&
        lemper_modsec_package_test_policy "$1" &&
        lemper_panel_service_candidate '' "$1" /usr/share/nginx/modules-available/mod-http-modsecurity.conf >/dev/null
}

function lemper_modsec_package_policy_snapshot() {
    local action="$1" directory="$2" file saved permissions
    local -a files=(/etc/modsecurity/modsecurity.conf /etc/modsecurity/lemper-tuning.conf
        /etc/modsecurity/crs/crs-setup.conf /etc/nginx/includes/modsec.conf)
    [[ "$action" == save || "$action" == restore ]] || return 1
    if [[ "$action" == save ]]; then
        [[ "${directory##*/}" =~ ^[a-f0-9]{64}[.]modsec-policy$ ]] &&
            lemper_directory_trusted "${directory%/*}" &&
            [[ "$(stat -c '%u:%g:%a' -- "${directory%/*}")" == 0:0:700 ]] &&
            lemper_exec mkdir -m 0700 -- "$directory" || return 1
    fi
    lemper_directory_trusted "$directory" && [[ "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:700 ]] || return 1
    for file in "${files[@]}"; do
        saved="$directory/${file##*/}"
        if [[ "$action" == save ]]; then
            lemper_panel_root_file "$file" && lemper_exec cp -p -- "$file" "$saved" &&
                lemper_exec sync -- "$saved" || return 1
        else
            lemper_panel_root_file "$saved" && lemper_directory_trusted "${file%/*}" || return 1
            if [[ -e "$file" || -L "$file" ]]; then lemper_panel_root_file "$file" || return 1; fi
            permissions=$(stat -c %a -- "$saved") || return 1
            if cmp -s -- "$saved" "$file" && [[ "$(stat -c %a -- "$file")" == "$permissions" ]]; then continue; fi
            lemper_panel_modsec_replace "$saved" "$file" "$permissions" || return 1
        fi
    done
    if [[ "$action" == save ]]; then lemper_exec sync -- "$directory" "${directory%/*}"; fi
}

function lemper_modsec_package_update() {
    local scratch="$1" snapshot="$2" changes="$3" arch="$4" instance="$5" master="$6" before="$7"
    local status=0 active new_master
    shift 7
    lemper_modsec_package_policy_snapshot save "$snapshot" || return 1
    # Defer the distro's Nginx reload trigger until the packaged policy validates.
    lemper_exec dpkg --no-triggers --force-confold --install "$@" || status=$?
    lemper_modsec_package_policy_snapshot restore "$snapshot" && (( status == 0 )) &&
        lemper_modsec_package_validate_policy "$scratch" &&
        [[ "$(lemper_panel_service_instance '')" == "$instance" ]] &&
        lemper_exec dpkg --triggers-only --pending &&
        lemper_apt_transaction_state "$changes" after "$arch" >/dev/null &&
        [[ "$(lemper_panel_service_instance '')" == "$instance" ]] || return 1
    if jq -e 'all(.[]; .name == "modsecurity-crs")' <<< "$changes" >/dev/null; then
        lemper_panel_service_signal '' && lemper_panel_service_confirm '' "$master" "$before" "$instance"
    else
        lemper_exec timeout -k 2s 25s /usr/bin/systemctl restart nginx.service &&
            active=$(lemper_panel_service_instance '') && [[ "$active" == active\ * && "$active" != "$instance" ]] &&
            read -r _ new_master _ <<< "$active" && [[ -n "$new_master" && "$new_master" != "$master" ]] &&
            lemper_panel_service_confirm '' "$new_master" "$before" "$active"
    fi
}

function lemper_modsec_package_remove() {
    local scratch="$1" snapshot="$2" changes="$3" arch="$4" instance="$5" master="$6" before="$7" dependencies="$8"
    local loader=/etc/nginx/modules-enabled/50-mod-http-modsecurity.conf marker=/etc/lemper/installed/modsec
    local module=/usr/lib/nginx/modules/ngx_http_modsecurity_module.so mapping audit status=0
    [[ "$dependencies" =~ ^[a-f0-9]{64}$ ]] &&
        lemper_modsec_package_policy_snapshot save "$snapshot" &&
        mapping=$(lemper_panel_modsec_unicode_map /etc/modsecurity/modsecurity.conf) &&
        lemper_panel_root_file "$mapping" &&
        lemper_exec cp -p -- "$mapping" "$snapshot/unicode.mapping" &&
        lemper_exec sync -- "$snapshot/unicode.mapping" "$snapshot" || return 1
    # The connector post-removal hook schedules an Nginx reload trigger.
    lemper_exec dpkg --no-triggers --remove "libnginx-mod-http-modsecurity:$arch" || status=$?
    lemper_modsec_package_policy_snapshot restore "$snapshot" && ((status == 0)) &&
        [[ ! -e "$loader" && ! -L "$loader" && ! -e "$module" && ! -L "$module" ]] &&
        lemper_apt_transaction_state "$changes" after "$arch" >/dev/null &&
        [[ "$(lemper_panel_service_config_graph '' "$scratch" --check-modsec)" == "$dependencies" ]] &&
        lemper_panel_service_candidate '' "$scratch" >/dev/null &&
        [[ "$(lemper_panel_service_instance '')" == "$instance" ]] &&
        lemper_exec dpkg --triggers-only --pending &&
        audit=$(timeout -k 1s 5s dpkg --audit) && [[ -z "$audit" && "$(lemper_panel_service_instance '')" == "$instance" ]] || return 1
    if ! lemper_panel_service_confirm '' "$master" "$before" "$instance"; then
        lemper_panel_service_signal '' && lemper_panel_service_confirm '' "$master" "$before" "$instance" || return 1
    fi
    lemper_exec rm -- "$marker" && lemper_exec sync -- "${marker%/*}"
}

function lemper_modsec_package_apply() (
    set -o pipefail
    local action="$1" plan="$2" scratch="$3" snapshot="${4:-}" arch changes digests files current instance before master dependencies
    local marker=/etc/lemper/installed/modsec
    local -a archives=() automatic=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true && "$action" =~ ^(install|update|update-crs|remove)$ ]] &&
        jq -e '.reason == "ready"' <<< "$plan" >/dev/null &&
        lemper_load_module services/apt/component-transaction &&
        lemper_load_module services/security/modsec_install &&
        lemper_load_module services/panel/service-nginx &&
        lemper_load_module services/panel/service-config &&
        lemper_load_module services/panel/service-modsec || return 1
    arch=$(jq -er '.arch | select(IN("amd64","arm64"))' <<< "$plan") &&
        changes=$(jq -ce '.changes | select(type == "array" and length > 0 and length <= 64)' <<< "$plan") || return 1
    if [[ "$action" != remove ]]; then
        digests=$(jq -ce '.sha | select(type == "object")' <<< "$plan") &&
            files=$(lemper_apt_transaction_download "$scratch" "$changes" "$digests") && [[ -n "$files" ]] || return 1
        mapfile -t archives <<< "$files"
    fi
    current=$(lemper_modsec_package_plan '' "$action") && [[ "$current" == "$plan" ]] &&
        instance=$(lemper_panel_service_instance '') && [[ "$instance" == active\ * ]] || return 1
    read -r _ master _ <<< "$instance"
    before=$(lemper_panel_service_workers "$master" | LC_ALL=C sort) && [[ -n "$before" ]] || return 1

    if declare -F lemper_package_phase >/dev/null; then lemper_package_phase applying; fi
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$action" == remove ]]; then
        dependencies=$(jq -er .dependency_revision <<< "$plan") &&
            lemper_modsec_package_remove "$scratch" "$snapshot" "$changes" "$arch" "$instance" "$master" "$before" "$dependencies"
        return
    fi
    if [[ "$action" == update || "$action" == update-crs ]]; then
        lemper_modsec_package_update "$scratch" "$snapshot" "$changes" "$arch" "$instance" "$master" "$before" "${archives[@]}"
        return
    fi
    lemper_exec dpkg --force-confold --install "${archives[@]}" &&
        lemper_apt_transaction_state "$changes" after "$arch" >/dev/null &&
        lemper_modsec_package_write_policy "$scratch" &&
        lemper_modsec_package_validate_policy "$scratch" &&
        [[ "$(lemper_panel_service_instance '')" == "$instance" ]] || return 1
    if ! lemper_panel_service_confirm '' "$master" "$before" "$instance"; then
        lemper_panel_service_signal '' && lemper_panel_service_confirm '' "$master" "$before" "$instance" || return 1
    fi
    mapfile -t automatic < <(jq -r '.[] | select(.name != "libnginx-mod-http-modsecurity" and .name != "modsecurity-crs") | .name' <<< "$changes")
    if (( ${#automatic[@]} )); then lemper_exec apt-mark auto "${automatic[@]}" || return 1; fi
    lemper_exec timeout -k 1s 12s systemctl try-restart lemper-panel-services.service || return 1
    lemper_directory_trusted "${marker%/*}" && [[ ! -e "$marker" && ! -L "$marker" ]] || return 1
    if [[ ! -d "${marker%/*}" ]]; then lemper_exec install -d -m 0700 -- "${marker%/*}" || return 1; fi
    lemper_exec install -m 0600 -- /dev/null "$marker" && lemper_exec sync -- "$marker" "${marker%/*}"
)

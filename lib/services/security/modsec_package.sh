#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Reviewed ModSecurity Package Installation                         |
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

function lemper_modsec_package_plan() (
    local tree="$1" action="$2" distro='' release='' arch='' installed='' candidate='' owner='' reason=unsupported
    local platform crs installed_crs pristine scratch nginx changes='[]' digests='{}' observed verified module
    [[ "$action" == install ]] || return 1
    for module in apt/component-package apt/component-transaction panel/service-config panel/service-nginx panel/service-modsec; do
        lemper_load_module "services/$module" || return 1
    done
    if platform=$(lemper_apt_component_platform "$tree"); then
        read -r distro release arch <<< "$platform"
        reason=blocked
        if installed=$(lemper_apt_component_installed libnginx-mod-http-modsecurity) &&
            installed_crs=$(lemper_apt_component_installed modsecurity-crs) &&
            owner=$(lemper_apt_component_ownership "$tree" modsec installed); then
            if [[ -n "$installed" ]]; then
                reason=installed
            elif [[ -n "$installed_crs" || "$owner" != unmarked ]] ||
                ! pristine=$(lemper_modsec_package_fresh_profile "$tree"); then
                reason=unmanaged
            else
                scratch=$(lemper_exec mktemp -d /tmp/.lemper-modsec-review.XXXXXXXX) || return 1
                trap 'rm -rf -- "$scratch"' EXIT
                if nginx=$(lemper_modsec_package_nginx "$tree" "$arch" "$scratch"); then
                    reason=no-candidate owner="$owner:$pristine:$nginx"
                    if candidate=$(lemper_apt_component_candidate_version libnginx-mod-http-modsecurity) &&
                        crs=$(lemper_apt_component_candidate_version modsecurity-crs); then
                        reason=blocked
                        if observed=$(lemper_apt_transaction_simulate "$arch" --no-remove install \
                            "libnginx-mod-http-modsecurity=$candidate" "modsecurity-crs=$crs") &&
                            lemper_modsec_package_install_changes "$observed" "$candidate" "$crs" "$arch" &&
                            observed=$(lemper_apt_transaction_state "$observed" before "$arch") &&
                            verified=$(lemper_apt_transaction_digests "$observed"); then
                            changes="$observed" digests="$verified" reason=ready
                        fi
                    fi
                else
                    reason='nginx-required'
                fi
            fi
        fi
    fi
    jq -ncS --arg distro "$distro" --arg release "$release" --arg arch "$arch" --arg installed "$installed" \
        --arg candidate "$candidate" --arg owner "$owner" --arg reason "$reason" \
        --argjson changes "$changes" --argjson sha "$digests" \
        '{$distro,$release,$arch,$installed,$candidate,$owner,$reason,$changes,$sha}'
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

function lemper_modsec_package_apply() (
    set -o pipefail
    local action="$1" plan="$2" scratch="$3" arch changes digests files current instance before master
    local marker=/etc/lemper/installed/modsec
    local -a archives=() automatic=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true && "$action" == install ]] &&
        jq -e '.reason == "ready"' <<< "$plan" >/dev/null &&
        lemper_load_module services/apt/component-transaction &&
        lemper_load_module services/security/modsec_install &&
        lemper_load_module services/panel/service-nginx &&
        lemper_load_module services/panel/service-config &&
        lemper_load_module services/panel/service-modsec || return 1
    arch=$(jq -er '.arch | select(IN("amd64","arm64"))' <<< "$plan") &&
        changes=$(jq -ce '.changes | select(type == "array" and length > 0 and length <= 64)' <<< "$plan") &&
        digests=$(jq -ce '.sha | select(type == "object")' <<< "$plan") &&
        files=$(lemper_apt_transaction_download "$scratch" "$changes" "$digests") && [[ -n "$files" ]] || return 1
    mapfile -t archives <<< "$files"
    mapfile -t automatic < <(jq -r '.[] | select(.name != "libnginx-mod-http-modsecurity" and .name != "modsecurity-crs") | .name' <<< "$changes")
    current=$(lemper_modsec_package_plan '' "$action") && [[ "$current" == "$plan" ]] &&
        instance=$(lemper_panel_service_instance '') && [[ "$instance" == active\ * ]] || return 1
    read -r _ master _ <<< "$instance"
    before=$(lemper_panel_service_workers "$master" | LC_ALL=C sort) && [[ -n "$before" ]] || return 1

    umask 022
    export DEBIAN_FRONTEND=noninteractive
    lemper_exec dpkg --force-confold --install "${archives[@]}" &&
        lemper_apt_transaction_state "$changes" after "$arch" >/dev/null &&
        lemper_modsec_package_write_policy "$scratch" &&
        lemper_panel_modsec_profile '' >/dev/null &&
        lemper_modsec_package_test_policy "$scratch" &&
        lemper_panel_service_candidate '' "$scratch" /usr/share/nginx/modules-available/mod-http-modsecurity.conf >/dev/null &&
        [[ "$(lemper_panel_service_instance '')" == "$instance" ]] || return 1
    if ! lemper_panel_service_confirm '' "$master" "$before" "$instance"; then
        lemper_panel_service_signal '' && lemper_panel_service_confirm '' "$master" "$before" "$instance" || return 1
    fi
    if (( ${#automatic[@]} )); then lemper_exec apt-mark auto "${automatic[@]}" || return 1; fi
    lemper_exec timeout -k 1s 12s systemctl try-restart lemper-panel-services.service || return 1
    lemper_directory_trusted "${marker%/*}" && [[ ! -e "$marker" && ! -L "$marker" ]] || return 1
    if [[ ! -d "${marker%/*}" ]]; then lemper_exec install -d -m 0700 -- "${marker%/*}" || return 1; fi
    lemper_exec install -m 0600 -- /dev/null "$marker" && lemper_exec sync -- "$marker" "${marker%/*}"
)

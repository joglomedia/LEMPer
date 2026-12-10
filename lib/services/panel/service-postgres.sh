#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel PostgreSQL Service Evidence                                |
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

function lemper_panel_postgres_cluster_target() {
    [[ "$1" =~ ^postgres-([1-9][0-9]{0,2})-([a-z0-9][a-z0-9_]{0,31})$ ]] &&
        printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

function lemper_panel_postgres_service_units() (
    shopt -s nullglob
    local root="$1/etc/postgresql" conf cluster_path version cluster
    for conf in "$root/"*/*/postgresql.conf; do
        cluster_path="${conf#"$root"/}"
        cluster_path="${cluster_path%/postgresql.conf}"
        version="${cluster_path%/*}" cluster="${cluster_path##*/}"
        lemper_panel_postgres_cluster_target "postgres-$version-$cluster" >/dev/null || continue
        printf 'postgresql@%s-%s\n' "$version" "$cluster"
    done
)

# The existing ownership marker describes the component. Require an
# unambiguous cluster before treating it as evidence for a particular unit.
function lemper_panel_postgres_service_major() (
    shopt -s nullglob dotglob
    local root="$1/etc/postgresql" version name
    local -a clusters=("$root/"*/*)
    [[ "${#clusters[@]}" == 1 ]] || return 1
    name="${clusters[0]#"$root"/}" version="${name%/*}"
    [[ "$name" == "$version/main" && "$version" =~ ^[1-9][0-9]{0,2}$ ]] &&
        [[ -f "$root/$name/postgresql.conf" ]] && printf '%s\n' "$version"
)

function lemper_panel_postgres_service_proof() {
    local tree="$1" fragment="$2" dropins="$3" major="$4" unit common client prefix="$1/usr/lib/postgresql/$4/bin"
    [[ -z "$dropins" && "$major" =~ ^[1-9][0-9]{0,2}$ ]] || return 1
    case "$fragment" in /lib/systemd/system/postgresql@.service|/usr/lib/systemd/system/postgresql@.service) ;; *) return 1 ;; esac
    unit=$(realpath -e -- "$tree$fragment") &&
        [[ "$unit" == "$tree/usr/lib/systemd/system/postgresql@.service" || "$unit" == "$tree/lib/systemd/system/postgresql@.service" ]] ||
        return 1
    common=$(lemper_panel_runtime_service_package postgresql-common) &&
        client=$(lemper_panel_runtime_service_package postgresql-client-common) &&
        [[ "$common" == "$client" && "$common" == "install ok installed"$'\t'*$'\t'postgresql-common ]] || return 1
    [[ -x "$tree/usr/bin/pg_conftool" && -x "$tree/usr/bin/pg_ctlcluster" && -x "$prefix/postgres" && -x "$prefix/pg_ctl" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/postgresql-common.md5sums" \
            "$unit" "$tree/usr/bin/pg_ctlcluster" "$tree/usr/bin/pg_conftool" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/postgresql-client-common.md5sums" \
            "$tree/usr/share/perl5/PgCommon.pm" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/postgresql-$major.md5sums" \
            "$prefix/postgres" "$prefix/pg_ctl"
}

function lemper_panel_postgres_account() {
    timeout -k 1s 3s getent passwd postgres
}

function lemper_panel_postgres_service_environment() {
    timeout -k 1s 3s /usr/bin/systemctl show-environment | awk '
        /^(PG[A-Z0-9_]+|POSTGRES[A-Z0-9_]+|LD_[A-Z0-9_]+|PERL5LIB|PERL5OPT|PERLLIB)=./ {bad=1}
        END {exit bad}
    '
}

# These package directories and files can be owned by the cluster's account.
# Verify type, ownership, and that the service can read the canonical inputs.
function lemper_panel_postgres_service_path() {
    local path="$1" uid="$2" gid="$3" kind="$4" owner group links mode need=0400
    [[ ! -L "$path" ]] || return 1
    if [[ "$kind" == dir ]]; then
        [[ -d "$path" ]] || return 1
        need=0500
    else
        [[ -f "$path" && "$(stat -c %s -- "$path")" -le 262144 ]] || return 1
    fi
    read -r owner group links mode < <(stat -c '%u %g %h %a' -- "$path") || return 1
    [[ "$kind" == dir || "$links" == 1 ]] && (( (8#$mode & 07022) == 0 )) || return 1
    case "$owner" in
        "$uid") (( (8#$mode & need) == need )) ;;
        0)
            (( (8#$mode & (need >> 6)) == (need >> 6) ||
                (group == gid && (8#$mode & (need >> 3)) == (need >> 3)) )) ;;
        *) return 1 ;;
    esac
}

# Bind the canonical cluster to its data directory and PostgreSQL system
# identifier. Ordinary checkpoints update pg_control without changing the ID.
function lemper_panel_postgres_cluster_identity() (
    set -o pipefail
    local tree="$1" major="$2" cluster="$3" account name uid gid directory tool system_id before after digest
    local root="$1/var/lib/postgresql" data="$1/var/lib/postgresql/$2/$3"
    lemper_panel_postgres_cluster_target "postgres-$major-$cluster" >/dev/null &&
        account=$(lemper_panel_postgres_account) || return 1
    IFS=: read -r name _ uid gid _ _ _ <<< "$account"
    [[ "$name" == postgres && "$uid" =~ ^[1-9][0-9]{0,9}$ && "$gid" =~ ^[1-9][0-9]{0,9}$ ]] &&
        lemper_directory_trusted "$tree/var/lib" || return 1
    for directory in "$root" "$root/$major" "$data" "$data/global"; do
        lemper_panel_postgres_service_path "$directory" "$uid" "$gid" dir || return 1
    done
    case "$(stat -c '%u:%a' -- "$data")" in "$uid:700"|"$uid:750") ;; *) return 1 ;; esac
    lemper_panel_postgres_service_path "$data/PG_VERSION" "$uid" "$gid" file &&
        lemper_panel_postgres_service_path "$data/global/pg_control" "$uid" "$gid" file &&
        cmp -s -- "$data/PG_VERSION" <(printf '%s\n' "$major") || return 1
    tool="$tree/usr/lib/postgresql/$major/bin/pg_controldata"
    [[ -x "$tool" ]] && lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/postgresql-$major.md5sums" "$tool" &&
        before=$(stat -c '%d:%i:%u:%g' -- "$data" "$data/global/pg_control") || return 1
    system_id=$(timeout -k 1s 3s /usr/bin/env -i LC_ALL=C "$tool" "$data" | awk '
        /^Database system identifier:[[:blank:]]+[1-9][0-9]*$/ {if (++seen == 1 && length($NF) <= 20) print $NF}
        END {if (seen != 1) exit 1}
    ') && [[ -n "$system_id" ]] && after=$(stat -c '%d:%i:%u:%g' -- "$data" "$data/global/pg_control") &&
        [[ "$before" == "$after" ]] || return 1
    digest=$(printf '%s\0' "$major" "$cluster" "$system_id" "$after" | sha256sum) || return 1
    printf '%s\n' "${digest%% *}"
)

function lemper_panel_postgres_cluster_registration() {
    local marker="$1/etc/lemper/panel/postgres-clusters/$2-$3" identity
    lemper_panel_root_file "$marker" 07077 && [[ "$(stat -c %s -- "$marker")" == 65 ]] &&
        identity=$(lemper_panel_postgres_cluster_identity "$1" "$2" "$3") &&
        cmp -s -- "$marker" <(printf '%s\n' "$identity") && printf '%s\n' "$identity"
}

function lemper_panel_postgres_register_cluster() (
    umask 077
    local tree="$1" major="$2" cluster="$3" replace="$4" target="postgres-$2-$3"
    local dir="$1/etc/lemper/panel/postgres-clusters" marker="$1/etc/lemper/panel/postgres-clusters/$2-$3"
    local installation state scratch unit properties package id
    local -a targets=("$target")
    local -A prop=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] &&
        lemper_panel_postgres_cluster_target "$target" >/dev/null &&
        lemper_panel_publication_installed "$tree" && installation=$(lemper_panel_site_installation "$tree") &&
        lemper_directory_trusted "$dir" || return 1
    state="$tree/var/lib/lemper-panel-services/$installation"
    if [[ "$cluster" == main ]]; then targets+=(postgres); fi
    for id in "${targets[@]}"; do
        [[ ! -e "$state/$id/pending" && ! -L "$state/$id/pending" ]] || return 1
    done
    unit="postgresql@$major-$cluster.service"
    package=$(lemper_panel_runtime_service_package "postgresql-$major") &&
        [[ "$package" == "install ok installed"$'\t'*$'\t'"postgresql-$major" ]] &&
        properties=$(lemper_panel_runtime_service_unit "$unit") && lemper_panel_service_props prop "$properties" &&
        [[ "${prop[Id]:-}:${prop[LoadState]:-}:${prop[NeedDaemonReload]:-}" == "$unit:loaded:no" ]] &&
        lemper_panel_postgres_service_proof "$tree" "${prop[FragmentPath]:-}" "${prop[DropInPaths]-missing}" "$major" &&
        id=$(lemper_panel_postgres_cluster_identity "$tree" "$major" "$cluster") || return 1
    scratch=$(lemper_exec mktemp -d /tmp/.lemper-postgres.XXXXXXXX) || return 1
    trap 'rm -rf -- "$scratch"' EXIT
    lemper_panel_postgres_service_config "$tree" "$major" "$scratch" "$cluster" >/dev/null &&
        [[ "$(lemper_panel_postgres_cluster_identity "$tree" "$major" "$cluster")" == "$id" ]] || return 1
    if [[ -e "$marker" || -L "$marker" ]]; then
        lemper_panel_root_file "$marker" 07077 && [[ "$(stat -c %s -- "$marker")" == 65 ]] || return 1
        if cmp -s -- "$marker" <(printf '%s\n' "$id"); then return 0; fi
        [[ "$replace" == true ]] || return 1
    fi
    if [[ ! -d "$dir" ]]; then lemper_exec install -d -m 0700 -- "$dir" || return 1; fi
    lemper_directory_trusted "$dir" && lemper_panel_service_note "$marker" "$id"
)

# Match the package include layout before passing files to pg_conftool.
# Auth files must keep their rules inline. Startup arguments and environment
# must stay at their stock defaults.
function lemper_panel_postgres_option_layout() {
    local file="$1" kind="$2"
    cmp -s -- "$file" <(tr -d '\000' < "$file") || return 1
    awk -v kind="$kind" '
        {
            sub(/\r$/, "")
            if (length($0) > 4096 || $0 ~ /[\001-\010\013-\037\177]/) {bad=1; exit}
            sub(/^[[:blank:]]+/, "")
            if ($0 == "" || $0 ~ /^#/) next
            line=tolower($0)
            if (kind == "start") {
                if (line !~ /^(auto|manual)[[:blank:]]*(#.*)?$/ || ++starts != 1) {bad=1; exit}
                next
            }
            if (kind == "environment") {bad=1; exit}
            if (kind == "control" && line !~ /^pg_ctl_options[[:blank:]]*=[[:blank:]]*\047\047[[:blank:]]*(#.*)?$/) {bad=1; exit}
            if (kind == "auth") {
                if (line ~ /[@\\]/ || line ~ /^"?include[[:alnum:]_]*"?([[:blank:]]|$)/) {bad=1; exit}
                next
            }
            if (line ~ /^include[[:alnum:]_.-]*([[:blank:]=]|$)/) {
                if (kind != "primary" || line !~ /^include_dir[[:blank:]]*=/ ||
                    $0 !~ /^[^=]+=[[:blank:]]*\047conf[.]d\047[[:blank:]]*(#.*)?$/ ||
                    ++includes != 1) {bad=1; exit}
            }
            if (line ~ /^(data_directory|hba_file|ident_file|port|listen_addresses|unix_socket_directories|external_pid_file)([[:blank:]=]|$)/ &&
                index(line, "\\")) {bad=1; exit}
        }
        END {exit (bad || (kind == "start" && starts != 1))}
    ' "$file"
}

function lemper_panel_postgres_service_options() {
    timeout -k 1s 4s /usr/bin/env -i LC_ALL=C "$1/usr/bin/pg_conftool" "$2" show all 2>/dev/null
}

function lemper_panel_postgres_option_copy() {
    local file="$1" copy="$2" kind="$3"
    lemper_exec timeout -k 1s 3s dd if="$file" of="$copy" bs=65536 count=262145 \
        iflag=count_bytes,nofollow,nonblock status=none &&
        [[ "$(stat -c %s -- "$copy")" -le 262144 ]] && lemper_panel_postgres_option_layout "$copy" "$kind"
}

function lemper_panel_postgres_start_mode() {
    awk '
        {sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")}
        NF {if (++seen != 1 || $0 !~ /^(auto|manual)$/) bad=1; mode=$0}
        END {if (bad || seen != 1) exit 1; print mode}
    ' "$1"
}

function lemper_panel_postgres_service_profile() {
    awk -v major="$1" -v cluster="${2:-main}" '
        BEGIN {conf="/etc/postgresql/" major "/" cluster}
        NF {
            if ($0 !~ /^[a-z][a-z0-9_.-]* = [^[:cntrl:]]+$/) {bad=1; exit}
            key=$1
            value=substr($0,length(key)+4)
            if (value ~ /^\047.*\047$/) value=substr(value,2,length(value)-2)
            if (key == "data_directory") { if (value != "/var/lib/postgresql/" major "/" cluster) {bad=1; exit}; data=1 }
            if (key == "hba_file") { if (value != conf "/pg_hba.conf") {bad=1; exit}; hba=1 }
            if (key == "ident_file") { if (value != conf "/pg_ident.conf") {bad=1; exit}; ident=1 }
            if (key == "external_pid_file") {
                sub(/^\/var\/run\//, "/run/", value)
                if (value != "/run/postgresql/" major "-" cluster ".pid") {bad=1; exit}
                pid=1
            }
            if (key == "unix_socket_directories") {
                if (value != "/run/postgresql" && value != "/var/run/postgresql") {bad=1; exit}
                socket=1
            }
            if (key == "port") {
                if (value !~ /^[1-9][0-9]*$/ || length(value) > 5 || value + 0 > 65535) {bad=1; exit}
                port=value
            }
            if (key == "listen_addresses" && value != "") {
                count=split(value, addrs, ",")
                for (i=1; i<=count; i++) {
                    sub(/^[[:blank:]]+/, "", addrs[i])
                    sub(/[[:blank:]]+$/, "", addrs[i])
                    if (addrs[i] !~ /^(localhost|127[.]0[.]0[.]1|::1)$/) {bad=1; exit}
                }
            }
            if (key ~ /^(primary_conninfo|primary_slot_name|restore_command|archive_cleanup_command|recovery_end_command|recovery_target.*)$/ &&
                value != "") {bad=1; exit}
        }
        END {
            if (bad || !data || !hba || !ident || !pid || !socket || !port) exit 1
            print port
        }
    '
}

function lemper_panel_postgres_service_stamp() {
    local conf="$1" data="$2"
    shift 2
    { stat -c '%d:%i:%u:%g:%a' -- "$conf" "$data" "$@" && sha256sum -- "$@"; } | sha256sum
}

function lemper_panel_postgres_service_config() (
    set -o pipefail
    umask 077
    shopt -s nullglob
    local tree="$1" major="$2" scratch="$3" cluster="${4:-main}" root="$1/etc/postgresql" storage="$1/var/lib/postgresql"
    local conf="$root/$major/$cluster" data="$storage/$major/$cluster" account uid gid name directory file port digest after primary staged
    lemper_panel_postgres_cluster_target "postgres-$major-$cluster" >/dev/null &&
        account=$(lemper_panel_postgres_account) || return 1
    IFS=: read -r name _ uid gid _ _ _ <<< "$account"
    [[ "$name" == postgres && "$uid" =~ ^[1-9][0-9]{0,9}$ && "$gid" =~ ^[1-9][0-9]{0,9}$ ]] &&
        lemper_directory_trusted "$tree/etc" && lemper_directory_trusted "$tree/var/lib" || return 1
    for directory in "$root" "$root/$major" "$conf" "$conf/conf.d" "$storage" "$storage/$major" "$data"; do
        lemper_panel_postgres_service_path "$directory" "$uid" "$gid" dir || return 1
    done
    case "$(stat -c '%u:%a' -- "$data")" in "$uid:700"|"$uid:750") ;; *) return 1 ;; esac
    for file in "$data"/{standby.signal,recovery.signal,recovery.conf} "$conf/log"; do
        [[ ! -e "$file" && ! -L "$file" ]] || return 1
    done
    local -a base=("$conf"/{postgresql.conf,pg_hba.conf,pg_ident.conf,pg_ctl.conf,environment,start.conf})
    local -a kinds=(primary auth auth control environment start)
    local -a dropins=("$conf/conf.d/"*.conf)
    (("${#dropins[@]}" <= 120)) || return 1
    local auto="$data/postgresql.auto.conf"
    local -a files=("${base[@]}" "${dropins[@]}" "$auto" "$data/PG_VERSION")
    for file in "${files[@]}"; do
        lemper_panel_postgres_service_path "$file" "$uid" "$gid" file || return 1
    done
    cmp -s -- "$data/PG_VERSION" <(printf '%s\n' "$major") && lemper_panel_postgres_service_environment || return 1
    digest=$(lemper_panel_postgres_service_stamp "$conf" "$data" "${files[@]}") || return 1
    # The postgres account can revise option files while the panel is reading.
    # Give the privileged option reader only private copies with checked includes.
    [[ -n "$scratch" ]] && staged=$(lemper_exec mktemp -d -- "$scratch/postgres.XXXXXXXX") &&
        lemper_exec mkdir -m 0700 -- "$staged/conf.d" || return 1
    local index
    for index in "${!base[@]}"; do
        file="${base[$index]}"
        lemper_panel_postgres_option_copy "$file" "$staged/${file##*/}" "${kinds[$index]}" || return 1
    done
    for file in "${dropins[@]}"; do
        [[ "${file##*/}" =~ ^[a-zA-Z0-9_-][a-zA-Z0-9._-]*[.]conf$ ]] &&
            lemper_panel_postgres_option_copy "$file" "$staged/conf.d/${file##*/}" options || return 1
    done
    lemper_panel_postgres_option_copy "$auto" "$staged/postgresql.auto.conf" options || return 1
    # Check the primary paths separately, then check the effective values.
    primary=$(lemper_panel_postgres_service_options "$tree" "$staged/postgresql.conf") &&
        lemper_panel_postgres_service_profile "$major" "$cluster" <<< "$primary" >/dev/null || return 1
    port=$({ printf '%s\n' "$primary" && lemper_panel_postgres_service_options "$tree" "$staged/postgresql.auto.conf"; } |
        lemper_panel_postgres_service_profile "$major" "$cluster") || return 1
    local -a current_dropins=("$conf/conf.d/"*.conf)
    { [[ $# == 4 ]] || [[ "$(lemper_panel_postgres_service_major "$tree")" == "$major" ]]; } &&
        after=$(lemper_panel_postgres_service_stamp "$conf" "$data" "${base[@]}" "${current_dropins[@]}" "$auto" "$data/PG_VERSION") &&
        [[ "$digest" == "$after" ]] || return 1
    if [[ $# == 4 ]]; then
        local mode
        mode=$(lemper_panel_postgres_start_mode "$staged/start.conf") || mode=unknown
        printf '%s %s %s\n' "$port" "${digest%% *}" "$mode"
    else
        printf '%s %s\n' "$port" "${digest%% *}"
    fi
)

function lemper_panel_postgres_service_probe() {
    local binary=/usr/local/lib/lemper-panel/lemper-panel
    lemper_panel_root_file "$binary" && timeout -k 1s 4s "$binary" probe-postgres-peer "$1" "$2"
}

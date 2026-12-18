#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel MariaDB Service Evidence                                  |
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

function lemper_panel_mariadb_service_proof() {
    local tree="$1" fragment="$2" dropins="$3" version="$4" unit package
    [[ -z "$dropins" ]] || return 1
    case "$fragment" in /lib/systemd/system/mariadb.service|/usr/lib/systemd/system/mariadb.service) ;; *) return 1 ;; esac
    unit=$(realpath -e -- "$tree$fragment") &&
        [[ "$unit" == "$tree/usr/lib/systemd/system/mariadb.service" || "$unit" == "$tree/lib/systemd/system/mariadb.service" ]] || return 1
    # Versioned option groups must be interpreted by the matching parser.
    for package in mariadb-client-core mariadb-server-core; do
        [[ "$(lemper_panel_runtime_service_package "$package")" == "install ok installed"$'\t'"$version"$'\t'mariadb ]] ||
            return 1
    done
    [[ -x "$tree/usr/sbin/mariadbd" && -x "$tree/usr/bin/my_print_defaults" && -x "$tree/etc/mysql/debian-start" ]] &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/mariadb-server.md5sums" \
            "$unit" "$tree/usr/bin/galera_recovery" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/mariadb-server-core.md5sums" "$tree/usr/sbin/mariadbd" &&
        lemper_panel_service_package_files "$tree" "$tree/var/lib/dpkg/info/mariadb-client-core.md5sums" "$tree/usr/bin/my_print_defaults"
}

# The package unit can use a manager or account setting outside my.cnf.
# Exclude alternate startup arguments, option sources, and socket activation.
function lemper_panel_mariadb_service_environment() {
    local tree="$1" account name uid home sockets
    account=$(timeout -k 1s 3s getent passwd mysql) || return 1
    IFS=: read -r name _ uid _ _ home _ <<< "$account"
    [[ "$name" == mysql && "$uid" =~ ^[1-9][0-9]*$ && "$home" =~ ^(/nonexistent|/var/lib/mysql)$ ]] || return 1
    [[ ! -e "$tree$home/.my.cnf" && ! -L "$tree$home/.my.cnf" &&
        ! -e "$tree/run/mariadb-wsrep-new-cluster" && ! -L "$tree/run/mariadb-wsrep-new-cluster" ]] || return 1
    sockets=$(timeout -k 1s 3s /usr/bin/systemctl list-units --no-legend --no-pager --plain \
        --state=activating,active,reloading,deactivating 'mariadb*.socket') && [[ -z "$sockets" ]] &&
        timeout -k 1s 3s /usr/bin/systemctl show-environment | awk '
            /^(HOME|MYSQLD_OPTS|MYSQL_[A-Z0-9_]+|MARIADB_[A-Z0-9_]+|_WSREP_[A-Z0-9_]+|LD_[A-Z0-9_]+)=./ {bad=1}
            END {exit bad}
        '
}

# Check inputs before the native option reader follows any include or decodes
# line breaks. Only the primary file may include the package directories and
# LEMPer's legacy backup drop-in. Emit only these fixed relative paths.
function lemper_panel_mariadb_option_file() {
    local file="$1" primary="$2"
    lemper_panel_root_file "$file" && [[ "$(stat -c %s -- "$file")" -le 262144 ]] &&
        cmp -s -- "$file" <(tr -d '\000' < "$file") || return 1
    awk -v primary="$primary" '
        {
            sub(/\r$/, "")
            if (length($0) > 1023 || $0 ~ /[\001-\010\013-\037\177]/) exit 1
            sub(/^[[:blank:]]+/, "")
            sub(/[[:blank:]]+$/, "")
            if ($0 == "" || $0 ~ /^[#;]/) next
            if ($0 !~ /^!/) {
                gsub(/\\\\/, "")
                if ($0 ~ /\\[bnrt0]/) exit 1
                next
            }
            if (!primary || split($0, parts, /[[:blank:]]+/) != 2) exit 1
            sub(/\/$/, "", parts[2])
            if (parts[1] == "!includedir" && parts[2] ~ /^\/etc\/mysql\/(conf[.]d|mariadb[.]conf[.]d)$/) path=substr(parts[2], 12)
            else if (parts[1] == "!include" && parts[2] == "/etc/mysql/mariadb.conf.d/.lemper-inline-mariabackup.cnf")
                path="mariadb.conf.d/.lemper-inline-mariabackup.cnf"
            else exit 1
            if (seen[path]++) exit 1
            print path
        }
    ' "$file"
}

function lemper_panel_mariadb_service_options() {
    local tree="$1" main="$2"
    timeout -k 1s 5s /usr/bin/env -i LC_ALL=C "$tree/usr/bin/my_print_defaults" --defaults-file="$main" --mysqld 2>/dev/null
}

# Validate the native server groups without returning any option values.
function lemper_panel_mariadb_service_profile() {
    lemper_panel_mariadb_service_options "$@" | awk '
        {
            if ($0 !~ /^--[a-zA-Z][a-zA-Z0-9_.-]*(=|$)/ || $0 ~ /[[:cntrl:]]/) {bad=1; exit}
            sep=index($0,"=")
            name=tolower(sep ? substr($0,3,sep-3) : substr($0,3))
            value=sep ? substr($0,sep+1) : ""
            gsub(/_/, "-", name)
            sub(/^loose-/, "", name)
            if (name ~ /^(skip|enable|disable)-(bind-address|socket|datadir|pid-file|port|user)$/) {bad=1; exit}
            if (name == "socket") {
                if (value !~ /^\/(var\/)?run\/mysqld\/mysqld[.]sock$/) {bad=1; exit}
                socket=1
            }
            if (name == "bind-address") {
                if (value != "127.0.0.1" && value != "::1") {bad=1; exit}
                bind=1
            }
            if ((name == "user" && value != "mysql") ||
                (name == "port" && value != "3306") ||
                (name == "datadir" && value !~ /^\/var\/lib\/mysql\/?$/) ||
                (name == "pid-file" && value !~ /^\/(var\/)?run\/mysqld\/mysqld[.]pid$/)) {bad=1; exit}
            if (name ~ /^wsrep-/ && !((name == "wsrep-on" && tolower(value) ~ /^(0|off|no|false)$/) ||
                (name == "wsrep-provider" && value == "none"))) {bad=1; exit}
            if (name ~ /^(skip-wsrep|enable-wsrep|disable-wsrep|wsrep$|master-info|relay-log|replicat|log-slave-updates|log-replica-updates|slave-|replica-)/ ||
                name ~ /^(bootstrap|chroot|init-file|skip-grant-tables|extra-port|version|defaults.*|no-defaults)$/) {bad=1; exit}
        }
        END {exit (bad || !socket || !bind)}
    '
}

function lemper_panel_mariadb_service_config() (
    set -o pipefail
    shopt -s nullglob dotglob
    local tree="$1" root="$1/etc/mysql" data="$1/var/lib/mysql" includes entry file target
    local main="$root/my.cnf" alternate="$tree/etc/alternatives/my.cnf"
    [[ ! -e "$tree/etc/my.cnf" && ! -L "$tree/etc/my.cnf" && -d "$data" && ! -L "$data" ]] &&
        lemper_directory_trusted "$root" && lemper_directory_trusted "${data%/*}" || return 1
    for file in "$data"/{master*.info,relay-log*.info,grastate.dat,gvwstate.dat,galera.cache}; do
        [[ ! -e "$file" && ! -L "$file" ]] || return 1
    done
    # MariaDB creates an empty channel index even on a standalone instance.
    file="$data/multi-master.info"
    if [[ -e "$file" || -L "$file" ]]; then
        [[ -f "$file" && ! -L "$file" && ! -s "$file" ]] || return 1
    fi

    if [[ -L "$main" ]]; then
        [[ "$(stat -c %u -- "$main")" == 0 ]] && target=$(readlink -- "$main") || return 1
        case "$target" in
            /etc/alternatives/my.cnf|../alternatives/my.cnf)
                lemper_directory_trusted "${alternate%/*}" &&
                    [[ -L "$alternate" && "$(stat -c %u -- "$alternate")" == 0 &&
                        "$(readlink -- "$alternate")" == /etc/mysql/mariadb.cnf ]] || return 1 ;;
            /etc/mysql/mariadb.cnf|mariadb.cnf) ;;
            *) return 1 ;;
        esac
        main="$root/mariadb.cnf"
    fi
    local -a files=("$main" "$root/debian-start")
    lemper_panel_root_file "$root/debian-start" && includes=$(lemper_panel_mariadb_option_file "$main" 1) || return 1
    while IFS= read -r entry; do
        case "$entry" in
            conf.d|mariadb.conf.d)
                [[ -d "$root/$entry" ]] && lemper_directory_trusted "$root/$entry" || return 1
                files+=("$root/$entry/"*.cnf) ;;
            mariadb.conf.d/.lemper-inline-mariabackup.cnf)
                [[ "$(stat -c %a -- "$root/$entry")" == 600 ]] || return 1
                files+=("$root/$entry") ;;
        esac
    done <<< "$includes"
    (("${#files[@]}" <= 128)) || return 1
    for file in "${files[@]:2}"; do
        lemper_panel_mariadb_option_file "$file" 0 >/dev/null || return 1
    done
    lemper_panel_mariadb_service_environment "$tree" && lemper_panel_mariadb_service_profile "$tree" "$main" || return 1
    sha256sum -- "${files[@]}" | sha256sum | cut -d ' ' -f 1
)

function lemper_panel_mariadb_service_probe() {
    local binary=/usr/local/lib/lemper-panel/lemper-panel
    lemper_panel_root_file "$binary" && timeout -k 1s 4s "$binary" probe-mariadb-peer "$1"
}

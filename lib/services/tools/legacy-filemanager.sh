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

# The optional server include is also the persistent retirement decision. Nginx
# package upgrades preserve this directory and panel removal does not own it.
function lemper_legacy_route_policy() {
    # Nginx evaluates $uri on each request.
    # shellcheck disable=SC2016
    printf '%s\n' 'if ($uri ~ "^/lcp/filemanager(/|$)") { return 404; }'
}

function lemper_legacy_regular_file() {
    local file="$1" mode
    [[ -f "$file" && ! -L "$file" && "$(stat -c '%u:%h' -- "$file")" == 0:1 ]] || return 1
    mode=$(stat -c %a -- "$file") && (( (8#$mode & 07022) == 0 ))
}

function lemper_legacy_remove_account_helper() {
    local plugins="$1/etc/lemper/cli-plugins"
    lemper_directory_trusted "$plugins" || return 1
    # Older releases derived this privileged executable from the web tree.
    # Unlink its directory entry, including a stale link, without opening it.
    [[ ! -e "$plugins/lemper-tfm" && ! -L "$plugins/lemper-tfm" ]] || lemper_exec rm -f -- "$plugins/lemper-tfm"
}

function lemper_legacy_entrypoint_verified() {
    local path="$1" digest
    lemper_directory_trusted "${path%/*}" && lemper_legacy_regular_file "$path" && [[ $(stat -c %s -- "$path") -le 175000 ]] &&
        digest=$(sha256sum < "$path") || return 1
    case "${digest%% *}" in
        43f3f9b64e5e2c9413f68ee334193bd56c0ca9a4ac0ffad226f81c4c5bc5f976) [[ $# == 1 ]] ;;
        d1e34b290a2c970b6e0f1cb7d718f69520683b750be06c6130d73a7fba0ab9b2) [[ $# == 1 || ${2:-} == hardened ]] ;;
        *) return 1 ;;
    esac
}

# Called while the enclosing installer holds the operation lock. TREE is empty
# on installed hosts. Never run PHP, Git, or an account utility in the web tree.
function lemper_legacy_filemanager_install() (
    local tree="$1" app="$1/usr/share/nginx/html/lcp/filemanager" parent marker
    local commit=3f0435dfe4463a7d025bf53726ef6096031ca807
    local digest=f9482ecc446e858a205de53c839a5e255020303d599b1b075b2d8c81af01b310
    local source archive stage root existing=false file
    [[ "${DRYRUN:-false}" != true ]] || return 0
    lemper_legacy_remove_account_helper "$tree" || return 1
    marker="$tree/etc/nginx/lemper-admin.d/filemanager-retired.conf"
    lemper_directory_trusted "${marker%/*}" || return 1
    if [[ -e "$marker" || -L "$marker" ]]; then
        lemper_legacy_regular_file "$marker" && cmp -s -- "$marker" <(lemper_legacy_route_policy)
        return
    fi
    parent="${app%/*}"
    lemper_directory_trusted "$app" && [[ -d "$parent" ]] || return 1
    if [[ -d "$app" ]]; then
        existing=true
        parent="$app"
        # Configuration is opaque. Never follow an installed PHP link or
        # borrow files from the served tree for privileged helper installation.
        lemper_directory_trusted "$app/config" || return 1
        for file in auth directories readonly exclude; do
            if [[ "$file" == readonly || "$file" == exclude ]]; then
                [[ -e "$app/config/$file.php" || -L "$app/config/$file.php" ]] || continue
            fi
            lemper_legacy_regular_file "$app/config/$file.php" || return 1
        done
        if [[ -e "$app/index.php" || -L "$app/index.php" ]]; then
            lemper_legacy_entrypoint_verified "$app/index.php" || {
                printf 'Unrecognized legacy entrypoint. Reconcile its configuration and accounts before refreshing.\n' >&2
                return 1
            }
        fi
    fi
    source=$(realpath -e -- "${BASH_SOURCE[0]}") || return 1
    archive="${source%/*}/../../../share/tools/tinyfilemanager-$commit.tar.gz"
    umask 077
    stage=$(lemper_exec mktemp -d -- "$parent/.lemper-filemanager.XXXXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    root="$stage/app"
    # git archive --format=tar COMMIT -- LICENSE config/directories.php
    # config/exclude.php config/readonly.php index.php translation.json | gzip -n -9
    if ! lemper_exec cp -- "$archive" "$stage/source" ||
        ! (cd -- "$stage" && printf '%s  source\n' "$digest" | sha256sum --check --status); then
        printf 'Pinned legacy file manager artifact failed verification.\n' >&2
        return 1
    fi
    lemper_exec mkdir -- "$root" &&
        lemper_exec tar --no-same-owner --no-same-permissions -xzf "$stage/source" -C "$root" || return 1
    # Upstream silently switches off authentication when its account map is
    # empty. The reviewed pin gets one change, including on upgraded hosts.
    # The expression matches literal PHP variable names.
    # shellcheck disable=SC2016
    sed '/^if (empty(\$auth_users)) {$/,+1{s/^    \$use_auth = false;/    http_response_code(403); exit;/;}' \
        "$root/index.php" > "$stage/index.php" || return 1
    lemper_exec mv -T -- "$stage/index.php" "$root/index.php" && lemper_legacy_entrypoint_verified "$root/index.php" hardened || return 1
    if [[ "$existing" == true ]]; then
        if [[ -f "$app/index.php" ]]; then
            cmp -s -- "$app/index.php" "$root/index.php" && return 0
            lemper_exec chown --reference="$app/index.php" -- "$root/index.php" &&
                lemper_exec chmod --reference="$app/index.php" -- "$root/index.php" || return 1
        else
            lemper_exec chmod 0644 -- "$root/index.php" || return 1
        fi
        lemper_exec mv -T -- "$root/index.php" "$app/index.php"
        return
    fi
    printf '%s\n' '<?php' 'return [' '];' > "$root/config/auth.php" || return 1
    lemper_exec chmod 0755 -- "$root" "$root/config" &&
        lemper_exec chmod 0644 -- "$root/index.php" "$root/LICENSE" "$root/translation.json" &&
        lemper_exec chgrp www-data -- "$root"/config/*.php &&
        lemper_exec chmod 0640 -- "$root"/config/*.php &&
        lemper_exec mv -T -- "$root" "$app"
)

# Nginx lists each file from its effective include graph. Only retain names of
# files that use LEMPer's admin credential file. Never persist the config dump.
function lemper_legacy_admin_files() (
    set -o pipefail
    lemper_legacy_nginx "$1" dump | LC_ALL=C awk '
        /^# configuration file .*:$/ { file=substr($0,22,length($0)-22); next }
        /^[ \t]*auth_basic_user_file[ \t]+["\047]?\/etc\/nginx\/lemper-admin\.htpasswd["\047]?[ \t]*;[ \t]*(#.*)?$/ {
            if (file=="" || ++count>512) exit 1
            if (!seen[file]++) print file
        }
    '
)

# Recognize the server-level root and credentials of the generated legacy
# vhost. Preserve every other line, including public servers in the same file.
function lemper_legacy_render_admin() {
    LC_ALL=C awk '
        BEGIN { include="include /etc/nginx/lemper-admin.d/filemanager-*.conf;" }
        {
            lines[NR]=$0
            stmt=$0; sub(/^[ \t]+/,"",stmt); sub(/[ \t]*(#.*)?$/,"",stmt)
            credential=(stmt ~ /^auth_basic_user_file[ \t]+["\047]?\/etc\/nginx\/lemper-admin\.htpasswd["\047]?[ \t]*;$/)
            if (stmt ~ /^server[ \t]*\{[ \t]*$/) {
                server=depth+1; root=""; anchor=0; nested=0; hooked=0; redirect=0; listener=0
            } else if (server && depth==server) {
                if (stmt ~ /^root[ \t]/) {
                    root=stmt; sub(/^root[ \t]+["\047]?/,"",root); sub(/\/?["\047]?[ \t]*;$/,"",root)
                }
                if (credential) anchor=NR
                if (stmt==include) hooked=1
                if (stmt ~ /^listen[ \t]+(127\.0\.0\.1:)?8082;$/) listener=NR
            }
            if (credential && (!server || depth!=server)) {if (server) nested=1; else ambiguous=1}
            if (server && stmt=="return 301 https://$server_name:8083$request_uri;") redirect=1
            # Ignore quoted/escaped braces (including regexes) and comments.
            syntax=$0
            gsub(/"([^"\\]|\\.)*"|\047([^\047\\]|\\.)*\047|\\./,"",syntax)
            sub(/#.*/,"",syntax)
            opens=gsub(/\{/,"",syntax); closes=gsub(/\}/,"",syntax); depth+=opens-closes
            if (server && depth<server) {
                if ((anchor || nested) && (root=="" || (nested && root=="/usr/share/nginx/html"))) ambiguous=1
                if (anchor && root=="/usr/share/nginx/html") {
                    found++; if (!hooked) insert[anchor]=1
                }
                if (redirect && listener && !hooked) insert[listener]=1
                server=0
            }
        }
        END {
            if (ambiguous) exit 1
            if (!found) exit 3
            for (i=1; i<=NR; i++) {
                print lines[i]
                if (insert[i]) print "    " include
            }
        }
    ' "$1"
}

function lemper_legacy_nginx_workers() {
    # Exclude draining workers. They may finish requests from before cutover.
    ps -o pid=,args= --ppid "$1" | awk 'NF==4 && $2=="nginx:" && $3=="worker" && $4=="process" {print $1}'
}

# Pin the root master across discovery, native validation and activation. The
# process title alone cannot establish the identity or authority of a service.
function lemper_legacy_nginx_instance() {
    local master ticks image binary=/usr/sbin/nginx
    master=$(systemctl show --property=MainPID --value nginx.service) && [[ "$master" =~ ^[1-9][0-9]*$ ]] &&
        lemper_directory_trusted /usr/sbin && lemper_legacy_regular_file "$binary" && [[ -x "$binary" ]] &&
        awk '$1=="Uid:" && NF==5 && $2=="0" && $3=="0" && $4=="0" && $5=="0" {root=1} END {exit !root}' "/proc/$master/status" &&
        [[ "/proc/$master/exe" -ef "$binary" ]] &&
        ticks=$(awk '$2=="(nginx)" && $22 ~ /^[0-9]+$/ {print $22}' "/proc/$master/stat") && [[ -n "$ticks" ]] &&
        image=$(stat -c '%d:%i' -- "$binary") || return 1
    printf '%s:%s:%s\n' "$master" "$ticks" "$image"
}

# Translate only supported process settings and protected service paths.
# Never pass free-form Nginx directives from a process title to a root parser.
function lemper_legacy_nginx_options() {
    local tree="$1" title="$2" config=/etc/nginx/nginx.conf prefix='' global='' arg value
    local -n result="$3"
    local -a argv
    [[ "$title" == 'nginx: master process '* ]] || return 1
    title=${title#nginx: master process }
    if [[ "$title" == *' -g '* ]]; then
        global="${title#* -g }"
        title=${title%% -g *}
        case "$global" in
            'daemon on; master_process on;'|'daemon off; master_process on;'|'daemon on;'|'daemon off;'|'master_process on;') ;;
            *) return 1 ;;
        esac
    fi
    read -r -a argv <<< "$title"
    [[ "${argv[0]:-}" == nginx || "${argv[0]:-}" == /usr/sbin/nginx ]] || return 1
    set -- "${argv[@]:1}"
    while (($#)); do
        arg="$1"; shift
        case "$arg" in
            -q) continue ;;
            -c/*|-p/*) value="${arg:2}"; arg="${arg:0:2}" ;;
            -c|-p) [[ $# -gt 0 ]] || return 1; value="$1"; shift ;;
            *) return 1 ;;
        esac
        if [[ "$arg" == -c ]]; then config="$value"; else prefix="${value%/}"; [[ -n "$prefix" ]] || return 1; fi
    done
    [[ "$config" == /etc/nginx/* ]] && lemper_directory_trusted "$tree${config%/*}" &&
        lemper_legacy_regular_file "$tree$config" || return 1
    result=(-c "$config")
    if [[ -n "$prefix" ]]; then
        case "$prefix" in /usr/share/nginx|/usr/share/nginx/*|/etc/nginx|/etc/nginx/*) ;; *) return 1 ;; esac
        lemper_directory_trusted "$tree$prefix" && [[ -d "$tree$prefix" ]] || return 1
        result+=(-p "$prefix")
    fi
    if [[ -n "$global" ]]; then result+=(-g "$global"); fi
}

function lemper_legacy_nginx_validate() {
    local option="$1" master="${route_instance%%:*}" title
    local -a flags=()
    [[ "$(lemper_legacy_nginx_instance)" == "$route_instance" ]] &&
        IFS= read -r -d '' title < "/proc/$master/cmdline" && lemper_legacy_nginx_options '' "$title" flags &&
        [[ "$(lemper_legacy_nginx_instance)" == "$route_instance" ]] || return 1
    /usr/sbin/nginx "$option" -q "${flags[@]}"
}

function lemper_legacy_nginx_reload() {
    local master="${route_instance%%:*}" previous current worker overlap attempt
    [[ "$(lemper_legacy_nginx_instance)" == "$route_instance" ]] &&
        previous=$(lemper_legacy_nginx_workers "$master") && [[ -n "$previous" ]] || return 1
    [[ "$(lemper_legacy_nginx_instance)" == "$route_instance" ]] || return 1
    lemper_exec systemctl reload nginx.service || return 1
    # ExecReload normally returns after sending HUP. Require the same master
    # to replace its accepting workers, including when repairing a prior cutover.
    for ((attempt=0; attempt<100; attempt++)); do
        if ! current=$(lemper_legacy_nginx_workers "$master"); then
            [[ -d "/proc/$master" ]] || return 1
            current=''
        fi
        overlap=false
        for worker in $current; do
            if [[ $'\n'"$previous"$'\n' == *$'\n'"$worker"$'\n'* ]]; then overlap=true; break; fi
        done
        if [[ -n "$current" && "$overlap" == false ]]; then
            [[ "$(lemper_legacy_nginx_instance)" == "$route_instance" ]] || return 1
            return 0
        fi
        sleep 0.1
    done
    return 1
}

function lemper_legacy_nginx() {
    [[ -z "$1" ]] || return 1
    case "$2" in
        dump) lemper_legacy_nginx_validate -T 2>/dev/null ;;
        test) lemper_legacy_nginx_validate -t >/dev/null 2>&1 ;;
        reload) lemper_legacy_nginx_reload ;;
        *) return 1 ;;
    esac
}

# Write in the same directory as the real file, including for an enabled
# symlink to a separately mounted sites-available directory.
function lemper_legacy_replace_config() (
    local source="$1" target="$2" temp
    temp=$(lemper_exec mktemp -- "${target%/*}/.lemper-admin.XXXXXXXX") || return 1
    trap 'rm -f -- "$temp"' EXIT
    lemper_exec cp --preserve=all -- "$target" "$temp" &&
        cat -- "$source" > "$temp" && lemper_exec mv -Tf -- "$temp" "$target"
)

# Called from the cohort transaction under the same shared operation lock.
# A killed process leaves either an inert include or a complete, approved deny
# file. Retrying validates and reloads even if that file is already present.
function lemper_panel_migration_retire_route() (
    set -o pipefail
    umask 077
    local tree="$1" state="$1/etc/nginx/lemper-admin.d" marker="$1/etc/nginx/lemper-admin.d/filemanager-retired.conf"
    local stage path file id rc route_instance='' found=0 created=false reloading=false
    local -a changed=() configs=()
    local -A seen=()
    [[ "$EUID" == 0 && "${DRYRUN:-false}" != true ]] && declare -F lemper_panel_migration_ready >/dev/null &&
        lemper_panel_migration_ready "$tree" || return 1
    if [[ -z "$tree" ]]; then
        route_instance=$(lemper_legacy_nginx_instance) || { printf 'Unable to verify the running Nginx service.\n' >&2; return 1; }
    fi
    lemper_directory_trusted "$state" && [[ -d "${state%/*}" ]] || return 1
    [[ -d "$state" ]] || lemper_exec mkdir -m 0755 -- "$state" || return 1
    if [[ -e "$marker" || -L "$marker" ]]; then
        lemper_legacy_regular_file "$marker" && cmp -s -- "$marker" <(lemper_legacy_route_policy) || return 1
    fi
    # An uncatchable interruption can leave private copies of the old vhosts.
    # Reclaim only our marked workspace, under the same operation lock.
    stage="$state/.filemanager-retirement"
    lemper_directory_trusted "$stage" || return 1
    if [[ -d "$stage" ]]; then
        [[ "$(stat -c '%u:%g:%a' -- "$stage")" == 0:0:700 ]] || return 1
        if ! rmdir -- "$stage" 2>/dev/null; then
            lemper_legacy_regular_file "$stage/.lemper-transaction-v1" && [[ ! -s "$stage/.lemper-transaction-v1" ]] &&
                lemper_exec rm -rf --one-file-system -- "$stage" || return 1
        fi
    fi
    lemper_exec mkdir -m 0700 -- "$stage" || return 1
    trap '
        rc=$?
        if ((rc != 0)); then
            if [[ "$created" == true ]]; then lemper_exec rm -f -- "$marker" || rc=1; fi
            for id in "${changed[@]}"; do
                lemper_legacy_replace_config "$stage/$id.before" "${configs[id]}" || rc=1
            done
            if [[ "$reloading" == true ]]; then
                lemper_legacy_nginx "$tree" test && lemper_legacy_nginx "$tree" reload ||
                    printf "Previous Nginx configuration restored; check the Nginx service before retrying.\n" >&2
            fi
        fi
        rm -rf -- "$stage"
        exit "$rc"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    lemper_exec touch -- "$stage/.lemper-transaction-v1" || return 1
    lemper_legacy_admin_files "$tree" > "$stage/files" || return 1
    while IFS= read -r path; do
        [[ "$path" == /etc/nginx/* ]] && lemper_directory_trusted "$tree${path%/*}" || return 1
        file=$(realpath -e -- "$tree$path") && [[ "$file" == "$tree/etc/nginx/"* ]] &&
            lemper_directory_trusted "${file%/*}" && lemper_legacy_regular_file "$file" || return 1
        [[ -z "${seen["$file"]+known}" ]] || continue
        seen[$file]=1
        id=${#configs[@]}
        if lemper_legacy_render_admin "$file" > "$stage/$id.after"; then
            ((++found))
        else
            rc=$?
            [[ "$rc" == 3 ]] && continue
            printf 'Cannot determine the scope of the active Nginx administration credentials.\n' >&2
            return 1
        fi
        cmp -s -- "$file" "$stage/$id.after" && continue
        lemper_exec cp -- "$file" "$stage/$id.before" || return 1
        configs+=("$file")
    done < "$stage/files"
    ((found > 0)) || { printf 'No active LEMPer administration server was recognized.\n' >&2; return 1; }
    for id in "${!configs[@]}"; do
        changed+=("$id")
        lemper_legacy_replace_config "$stage/$id.after" "${configs[id]}" || return 1
    done
    if [[ ! -e "$marker" ]]; then
        lemper_legacy_route_policy > "$stage/deny" || return 1
        created=true
        lemper_exec chmod 0644 -- "$stage/deny" && lemper_exec mv -T -- "$stage/deny" "$marker" || return 1
    fi
    lemper_legacy_nginx "$tree" test || { printf 'Nginx rejected the retirement configuration.\n' >&2; return 1; }
    reloading=true
    lemper_legacy_nginx "$tree" reload || return 1
)

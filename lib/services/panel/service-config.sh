#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Nginx Configuration Includes                               |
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

function lemper_panel_service_loopback() {
    local port="$1" unit="$2" action="$3" listeners
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -le 65535 && "$unit" =~ ^[a-z0-9-]+[.]service$ &&
        "$action" =~ ^(start|restart|active)$ ]] || return 1
    listeners=$(timeout -k 1s 2s /usr/bin/ss -H -lntO --cgroup "sport = :$port") || return 1
    if [[ -z "$listeners" ]]; then [[ "$action" != active ]]; return; fi
    [[ "$action" != start ]] && awk -v endpoint="127.0.0.1:$port" -v owner="cgroup:/system.slice/$unit" '
        NR != 1 || NF != 6 || $1 != "LISTEN" || $4 != endpoint || $6 != owner {exit 1}
    ' <<< "$listeners"
}

function lemper_panel_service_tls_file() {
    local tree="$1" path="$2" mode="$3" file="$1$2" host stem resolved
    if [[ "${4:-}" == mail ]]; then
        [[ "$path" =~ ^/[A-Za-z0-9._/-]+/(fullchain|privkey)\.pem$ ]] || return 1
    else
        [[ "$path" =~ ^/etc/(ssl|lemper/ssl|letsencrypt/live)/[A-Za-z0-9._/-]+$ ]] || return 1
    fi
    [[ "$(realpath -ms -- "$file")" == "$file" ]] || return 1
    if [[ -L "$file" && "$path" =~ ^/etc/letsencrypt/live/([A-Za-z0-9.-]+)/(fullchain|privkey)\.pem$ ]]; then
        host="${BASH_REMATCH[1]}" stem="${BASH_REMATCH[2]}"
        lemper_directory_trusted "${file%/*}" && [[ "$(stat -c %u -- "$file")" == 0 ]] || return 1
        resolved=$(realpath -e -- "$file") &&
            [[ "${resolved%/*}" == "$tree/etc/letsencrypt/archive/$host" &&
                "${resolved##*/}" =~ ^${stem}[0-9]+\.pem$ ]] || return 1
        file="$resolved"
    fi
    lemper_panel_root_file "$file" "$mode" && [[ "$(stat -c %s -- "$file")" -le 262144 ]] && printf '%s\n' "$file"
}

function lemper_panel_service_tls_leaf() {
    local cert="$1" key="$2" leaf="$3" certpub keypub
    timeout -k 1s 2s openssl x509 -in "$cert" -out "$leaf" &&
        timeout -k 1s 2s openssl verify -partial_chain -trusted "$leaf" -purpose sslserver "$leaf" > /dev/null &&
        certpub=$(timeout -k 1s 2s openssl x509 -in "$leaf" -pubkey -noout) &&
        keypub=$(timeout -k 1s 2s openssl pkey -in "$key" -passin pass: -pubout) &&
        [[ -n "$certpub" && "$certpub" == "$keypub" ]]
}

# Extract literal include arguments without evaluating Nginx configuration.
# Connector removal also inventories module loads and rejects WAF directives.
function lemper_panel_service_include_names() {
    LC_ALL=C awk -v check_modsec="${2:-0}" '
        BEGIN {directive=1}
        function fail(code) {failed=code; exit code}
        function word() {
            if (!started) return
            if (want!="") {
                if (!length(token) || length(token)>4095 || token !~ /^[a-zA-Z0-9_.+*?\/-]+$/) fail(3)
                if (++paths>512) fail(1)
                if (want=="include") print token
                else print want " " token
                want=""
            } else if (token=="include" && (!check_modsec || directive)) want="include"
            else if (check_modsec && directive && token=="load_module") want="load_module"
            else if (check_modsec && directive && token ~ /^modsecurity($|_)/) fail(6)
            directive=0
            token=""; started=0
        }
        function append(c) {if (length(token)<(want!="" ? 4096 : (check_modsec ? 12 : 8))) token=token c}
        length($0)>65536 || /[\000-\010\013\014\016-\037\177]/ {fail(3)}
        !check_modsec && !want && !quote && !escaped && !index($0,"include") && $0 !~ /["\047\\]/ {next}
        {
            # Preserve quote state across lines, including unrelated quoted strings.
            for (i=1; i<=length($0); i++) {
                c=substr($0,i,1)
                if (escaped) {append(c); escaped=0; continue}
                if (c=="\\") {append(c); escaped=1; started=1; continue}
                if (quote!="") {
                    if (c==quote) quote=""; else append(c)
                    continue
                }
                if (!started && c=="#") break
                if (!started && (c=="\"" || c=="\047")) {quote=c; started=1; continue}
                # Nginx keeps a closing brace inside an unquoted token and a
                # variable opening brace, as in ${name}, inside the argument.
                if (c ~ /[[:space:];]/ || (c=="{" && (i==1 || substr($0,i-1,1)!="$")) || (c=="}" && !started)) {
                    word()
                    if (c ~ /[{};]/) {
                        if (want!="") fail(4)
                        directive=1
                    }
                    continue
                }
                started=1; append(c)
            }
            if (quote!="" || escaped) {append("\n"); escaped=0} else word()
        }
        END {
            if (failed) exit failed
            if (want!="" || (check_modsec && quote!="")) exit 4
        }
    ' "$1"
}

# Packaged Nginx resolves relative module paths under /usr/share/nginx.
# Reject unverified module aliases while checking whether the connector can go.
function lemper_panel_service_check_module() {
    local tree="$1" path="$2" file
    [[ "$path" =~ ^(modules/|/usr/(lib|share)/nginx/modules/)([A-Za-z0-9_.+-]+[.]so)$ ]] || return 3
    file="$tree/usr/lib/nginx/modules/${BASH_REMATCH[3]}"
    [[ "${file##*/}" != ngx_http_modsecurity_module.so ]] || return 6
    if [[ "$path" == modules/* ]]; then path="/usr/share/nginx/$path"; fi
    [[ "$(realpath -e -- "$tree$path")" == "$file" ]] && lemper_panel_root_file "$file" || return 3
}

# Validate each path component/selector in the gateway's shared configuration
# trees, including absent globs. A glob under PrivateTmp could expand to a
# different set for systemd's host master even if the native test succeeds.
# The connector check also walks saved sites and returns 6 for a known reference.
function lemper_panel_service_config_graph() (
    set -o pipefail
    local tree="$1" scratch="$2" item file dir name target pattern entry size sum=0 idx links deadline=$((SECONDS + 10))
    local main="$1/etc/nginx/nginx.conf" check_modsec=0 load_dir="$1/etc/nginx/modules-enabled"
    local loader="$1/etc/nginx/modules-enabled/50-mod-http-modsecurity.conf"
    local packaged_loader="$1/usr/share/nginx/modules-available/mod-http-modsecurity.conf"
    local -a queue=("$main")
    local -A seen=() dirs=() stock_paths=()
    shift 2
    if [[ "${1:-}" == --check-modsec ]]; then
        check_modsec=1
        queue+=("$tree/etc/nginx/sites-available/*" "$tree/etc/nginx/sites-enabled/*")
        shift
    fi
    : > "$scratch/graph" || return 1
    for ((idx=0; idx<${#queue[@]}; idx++)); do
        ((SECONDS <= deadline && ${#queue[@]} <= 1024)) || return 1
        item="${queue[idx]}" file="$item"
        for ((links=0; ; links++)); do
            ((links <= 8)) || return 3
            case "$file" in "$tree/etc/nginx/"*|"$tree/usr/share/nginx/"*|"$tree/etc/letsencrypt/"*) ;;
                *) return 3 ;;
            esac
            dir="${file%/*}" name="${file##*/}"
            if [[ ! -v 'dirs[$dir]' ]]; then
                lemper_directory_trusted "$dir" || return 3
                dirs[$dir]=1
            fi
            # dpkg renames the stock loader to .removed. A selector for that
            # name would read the renamed link even when it is absent now.
            # shellcheck disable=SC2053 # The selector is a glob.
            if ((check_modsec)) && [[ "$dir" == "$load_dir" && "${loader##*/}.removed" == $name ]]; then return 6; fi
            if [[ "$name" == *'*'* || "$name" == *'?'* ]]; then
                [[ -d "$dir" ]] || continue 2
                find "$dir" -mindepth 1 -maxdepth 1 ! -name '.*' -name "$name" -printf '%f\0' |
                    head -c 131073 > "$scratch/matched" || return 1
                [[ "$(stat -c %s "$scratch/matched")" -le 131072 ]] || return 1
                LC_ALL=C sort -z -o "$scratch/matched" "$scratch/matched" || return 1
                while IFS= read -r -d '' entry; do
                    [[ "$entry" =~ ^[a-zA-Z0-9_.+~-]+$ ]] && ((${#queue[@]} < 1024)) || return 3
                    if [[ -v 'stock_paths[$idx]' && "$dir/$entry" == "$loader" ]]; then stock_paths[${#queue[@]}]=1; fi
                    queue+=("$dir/$entry")
                done < "$scratch/matched"
                continue 2
            fi
            [[ -L "$file" ]] || break
            [[ "$(stat -c %u -- "$file")" == 0 ]] && IFS= read -r -d '' target < <(readlink -z -- "$file") &&
                [[ "$target" =~ ^[a-zA-Z0-9_./+-]+$ && ! "$target" =~ [^./]/\.\./ ]] || return 3
            if [[ "$target" == /* ]]; then target="$tree$target"; else target="$dir/$target"; fi
            # Reject ambiguous symlink/.. resolution through an intermediate selector.
            file=$(realpath -ms -- "$target") && [[ "$(realpath -m -- "${target%/*}")" == "${file%/*}" ]] || return 3
        done
        if ((check_modsec)); then
            if [[ "$item" == "$loader" || "$file" == "$loader" || "$file" == "$packaged_loader" ]]; then
                [[ "$item" == "$loader" && "$file" == "$packaged_loader" && -L "$item" && -v 'stock_paths[$idx]' ]] || return 6
                lemper_panel_publication_root_file "$file" || return 3
                continue
            fi
            case "$file" in
                "$tree/usr/share/nginx/docs/modsecurity/"*|"$tree/usr/share/nginx/modsecurity/"*|\
                "$tree/etc/nginx/modsecurity.conf"|"$tree/etc/nginx/modsecurity_includes.conf") return 6 ;;
            esac
        fi
        [[ -e "$file" ]] || return 4
        lemper_panel_publication_root_file "$file" || return 3
        printf '%s\0' "$item" "$file" >> "$scratch/graph" || return 1
        [[ ! -v 'seen[$file]' ]] || continue
        seen[$file]=1
        size=$(stat -c %s -- "$file") && (( (sum += size) <= 8388608 )) || return 1
        sha256sum < "$file" >> "$scratch/graph" || return 1
        lemper_panel_service_include_names "$file" "$check_modsec" > "$scratch/includes" || return "$?"
        while IFS= read -r pattern; do
            if [[ "$pattern" == 'load_module '* ]]; then
                lemper_panel_service_check_module "$tree" "${pattern#load_module }" || return "$?"
                continue
            fi
            # Absolute and relative Nginx includes resolve against its fixed
            # conf_prefix. Preserve which form the operator actually specified.
            case "$pattern" in
                /etc/nginx/*|/etc/letsencrypt/*|/usr/share/nginx/*) pattern="$tree$pattern" ;;
                /*) return 3 ;;
                *) pattern="$tree/etc/nginx/$pattern" ;;
            esac
            [[ "$pattern" != *'/../'* && "$pattern" != *'/./'* && "$pattern" != *'//'* &&
                "${pattern%/*}" != *'*'* && "${pattern%/*}" != *'?'* && "${pattern##*/}" != .* &&
                "${pattern##*/}" != '' ]] && ((${#queue[@]} < 1024)) || return 3
            if ((check_modsec)) && [[ "$file" == "$main" && "$pattern" == "$load_dir/*.conf" ]]; then
                stock_paths[${#queue[@]}]=1
            fi
            queue+=("$pattern")
        done < "$scratch/includes"
    done
    for file; do [[ -v 'seen[$file]' ]] || return 3; done
    sha256sum < "$scratch/graph" | cut -d ' ' -f 1
)

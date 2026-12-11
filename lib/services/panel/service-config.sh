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

# Extract literal include arguments without evaluating Nginx configuration.
# The native parser still validates syntax. Treat an ambiguous include as
# unsupported, including one inside an embedded language or a multiline path.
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

function lemper_panel_service_include_names() {
    LC_ALL=C awk '
        function word() {
            if (!started) return
            if (want) {
                want=0
                if (!length(token) || length(token)>4095 || token !~ /^[a-zA-Z0-9_.+*?\/-]+$/) exit 3
                if (++paths>512) exit 1
                print token
            } else if (token=="include") want=1
            token=""; started=0
        }
        function append(c) {if (length(token)<(want ? 4096 : 8)) token=token c}
        length($0)>65536 || /[\000-\010\013\014\016-\037\177]/ {exit 3}
        !want && !quote && !escaped && !index($0,"include") && $0 !~ /["\047\\]/ {next}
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
                    if (want && c ~ /[{};]/) exit 4
                    continue
                }
                started=1; append(c)
            }
            if (quote!="" || escaped) {append("\n"); escaped=0} else word()
        }
        END {if (want) exit 4}
    ' "$1"
}

# Validate each path component/selector in the gateway's shared configuration
# trees, including absent globs. A glob under PrivateTmp could expand to a
# different set for systemd's host master even if the native test succeeds.
function lemper_panel_service_config_graph() (
    set -o pipefail
    local tree="$1" scratch="$2" item file dir name target pattern entry size sum=0 idx links deadline=$((SECONDS + 10))
    local -a queue=("$1/etc/nginx/nginx.conf")
    local -A seen=() dirs=()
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
            if [[ "$name" == *'*'* || "$name" == *'?'* ]]; then
                [[ -d "$dir" ]] || continue 2
                find "$dir" -mindepth 1 -maxdepth 1 ! -name '.*' -name "$name" -printf '%f\0' |
                    head -c 131073 > "$scratch/matched" || return 1
                [[ "$(stat -c %s "$scratch/matched")" -le 131072 ]] || return 1
                LC_ALL=C sort -z -o "$scratch/matched" "$scratch/matched" || return 1
                while IFS= read -r -d '' entry; do
                    [[ "$entry" =~ ^[a-zA-Z0-9_.+-]+$ ]] && ((${#queue[@]} < 1024)) || return 3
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
        [[ -e "$file" ]] || return 4
        lemper_panel_publication_root_file "$file" || return 3
        printf '%s\0' "$item" "$file" >> "$scratch/graph" || return 1
        [[ ! -v 'seen[$file]' ]] || continue
        seen[$file]=1
        size=$(stat -c %s -- "$file") && (( (sum += size) <= 8388608 )) || return 1
        sha256sum < "$file" >> "$scratch/graph" || return 1
        lemper_panel_service_include_names "$file" > "$scratch/includes" || return "$?"
        while IFS= read -r pattern; do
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
            queue+=("$pattern")
        done < "$scratch/includes"
    done
    for file in "${@:3}"; do [[ -v 'seen[$file]' ]] || return 3; done
    sha256sum < "$scratch/graph" | cut -d ' ' -f 1
)

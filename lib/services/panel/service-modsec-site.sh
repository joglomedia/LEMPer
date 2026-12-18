#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer ModSecurity Site Enrollment                                      |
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

# Read one managed virtual host and report whether it loads the LEMPer
# ModSecurity include. The supported shape is one primary server block and an
# optional redirect-only block, each naming only the requested domain.
function lemper_modsec_site_scan() {
    local file="$1" domain="$2"
    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
    [[ "$domain" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ && ${#domain} -le 253 ]] || return 1
    awk -v domain="$domain" '
        function code(line,    out, i, c, quote, escape) {
            out = ""
            quote = ""
            escape = 0
            for (i = 1; i <= length(line); i++) {
                c = substr(line, i, 1)
                if (quote != "") {
                    if (escape) escape = 0
                    else if (c == "\\") escape = 1
                    else if (c == quote) quote = ""
                    out = out " "
                    continue
                }
                if (c == "#") break
                if (c == "\"" || c == "\047") {
                    quote = c
                    out = out " "
                    continue
                }
                out = out c
            }
            return out
        }
        BEGIN {
            depth = 0
            blocks = 0
            running = 0
            bad = 0
            modsec = 0
        }
        {
            if (index($0, "\r") || index($0, "\000")) { bad = 1; exit }
            if (++lines > 20000) { bad = 1; exit }
            text = code($0)
            before = depth
            for (i = 1; i <= length(text); i++) {
                c = substr(text, i, 1)
                if (c == "{") depth++
                else if (c == "}") {
                    depth--
                    if (depth < 0) { bad = 1; exit }
                }
            }
            if (before == 0 && text ~ /^[[:space:]]*server[[:space:]]*\{/) {
                blocks++
                if (blocks > 2) { bad = 1; exit }
                running = blocks
                next
            }
            if (running > 0 && before == 1) {
                if (text ~ /^[[:space:]]*server_name[[:space:]]/) {
                    if (++names[running] > 1) { bad = 1; exit }
                    namespec = text
                    sub(/^[[:space:]]*server_name[[:space:]]+/, "", namespec)
                    sub(/[[:space:]]*;[[:space:]]*$/, "", namespec)
                    if (split(namespec, field, /[[:space:]]+/) != 1) { bad = 1; exit }
                    if (tolower(field[1]) != domain && tolower(field[1]) != "*." domain) { bad = 1; exit }
                    if (running == 1) insert_after = NR
                }
                if (text ~ /^[[:space:]]*listen[[:space:]]/) listens[running]++
                if (text ~ /^[[:space:]]*root[[:space:]]/) roots[running]++
                if (text ~ /^[[:space:]]*return[[:space:]]/) returns[running]++
                if (text ~ /^[[:space:]]*include[[:space:]]+/) {
                    include = text
                    sub(/^[[:space:]]*include[[:space:]]+/, "", include)
                    sub(/[[:space:]]*;.*$/, "", include)
                    includes[running]++
                    if (include == "/etc/nginx/includes/modsec.conf") {
                        modsec++
                        modsec_block[running]++
                    }
                }
            }
            if (depth == 0) running = 0
        }
        END {
            if (bad || depth != 0 || blocks < 1 || blocks > 2) exit 1
            if (names[1] != 1 || listens[1] < 1 || insert_after < 1) exit 1
            if (blocks == 2 && (names[2] != 1 || returns[2] < 1 || roots[2] > 0 || includes[2] > 0)) exit 1
            if (modsec_block[2] > 0 || modsec > 1) exit 1
            if (modsec == 1) print "enrolled\t" insert_after
            else print "absent\t" insert_after
        }
    ' "$file"
}

function lemper_modsec_site_render() {
    local file="$1" action="$2" insert_after="$3"
    case "$action" in
        enroll)
            [[ "$insert_after" =~ ^[1-9][0-9]*$ ]] || return 1
            awk -v at="$insert_after" '{ print } NR == at { print "    include /etc/nginx/includes/modsec.conf;" }' "$file" ;;
        unenroll)
            awk '!(/^[[:space:]]*include[[:space:]]+\/etc\/nginx\/includes\/modsec[.]conf;[[:space:]]*(#.*)?$/)' "$file" ;;
        *) return 1 ;;
    esac
}

function lemper_modsec_site_plan() (
    set -o pipefail
    local tree="$1" action="$2" site="$3" subject="$4" scratch="$5"
    local policy generation directory instance health=unknown master='' connector='' source='' ownership=external
    local enrollment='' validation=unchecked revision='' observed pending=false evidence vhost enabled scan insert_after=''
    local baseline='' candidate='' before='' rc=0
    [[ "$action" =~ ^(enroll|unenroll)$ && "$site" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ && ${#site} -le 253 ]] || return 3
    policy=$(lemper_panel_service_authority "$tree" "$subject" "service.modsec.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    directory="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION"
    if [[ -e "$directory/pending" || -L "$directory/pending" ||
        -e "$directory/modsec-packages/pending" || -L "$directory/modsec-packages/pending" ]]; then pending=true; fi
    if instance=$(lemper_panel_service_instance "$tree"); then read -r health master _ <<< "$instance"; fi
    lemper_load_module services/apt/component-package || return 1
    connector=$(lemper_apt_component_installed libnginx-mod-http-modsecurity) || return 1
    if [[ -z "$connector" ]]; then
        health=absent ownership=absent
    else
        source=libnginx-mod-http-modsecurity
        if evidence=$(lemper_panel_modsec_profile "$tree"); then
            ownership=verified
            if vhost=$(lemper_panel_publication_vhost "$tree" "$site") &&
                [[ "$vhost" == "$tree"/etc/nginx/sites-available/* && "$(stat -c %s -- "$vhost")" -le 524288 ]] &&
                enabled="$tree/etc/nginx/sites-enabled/$site.conf" &&
                [[ -L "$enabled" && "$(realpath -e -- "$enabled")" == "$vhost" ]] &&
                lemper_panel_service_sites "$tree" "$scratch" | jq -e --arg site "$site" 'index($site) != null' >/dev/null &&
                scan=$(lemper_modsec_site_scan "$vhost" "$site"); then
                read -r enrollment insert_after <<< "$scan"
                if [[ "$pending" == false && "$health" == active &&
                    ( ( "$action" == enroll && "$enrollment" == absent ) ||
                      ( "$action" == unenroll && "$enrollment" == enrolled ) ) ]]; then
                    before=$(lemper_panel_service_workers "$master" | LC_ALL=C sort) && [[ -n "$before" ]] || return 1
                    baseline=$(lemper_panel_service_candidate "$tree" "$scratch") || rc=$?
                    case "$rc" in
                        0) ;;
                        4) validation=invalid ;;
                        *) return "$rc" ;;
                    esac
                    if [[ "$validation" != invalid ]]; then
                        candidate=$(lemper_modsec_site_render "$vhost" "$action" "$insert_after" | sha256sum) || return 1
                        candidate="${candidate%% *}"
                        [[ "$candidate" =~ ^[a-f0-9]{64}$ ]] || return 1
                        revision=$(printf '%s\0' "$LEMPER_PANEL_INSTALLATION" "$policy" "$action" "$site" "$vhost" \
                            "$(stat -c '%d:%i:%s:%y' -- "$vhost")" "$(sha256sum < "$vhost")" "$enabled" "$instance" \
                            "$before" "$baseline" "$candidate" "$connector" "$evidence" | sha256sum) || return 1
                        revision="${revision%% *}" validation=valid
                    fi
                fi
            else
                enrollment=unknown
            fi
        else
            enrollment=unknown
        fi
    fi
    observed=$(date -u +'%Y-%m-%dT%H:%M:%SZ') || return 1
    jq -ncS --arg action "$action" --argjson generation "$generation" --arg site "$site" --arg revision "$revision" \
        --arg validation "$validation" --arg health "$health" --arg enrollment "$enrollment" --arg ownership "$ownership" \
        --arg version "$connector" --arg source "$source" --arg observed_at "$observed" --argjson pending "$pending" \
        '{service:"modsec",$action,$generation,$revision,$validation,$health,sites:[$site],$enrollment,$ownership,
            version:$version,$source,$observed_at,$pending}' > "$scratch/modsec-site-review.json" || return 1
    jq -ncS --arg vhost "${vhost:-}" --arg insert_after "$insert_after" --arg enrollment "$enrollment" \
        --arg baseline "$baseline" --arg candidate "$candidate" --arg before "$before" --arg instance "$instance" \
        --arg master "$master" --argjson policy "$policy" \
        '{vhost:$vhost,insert_after:$insert_after,$enrollment,$baseline,$candidate,$before,$instance,$master,$policy}' \
        > "$scratch/modsec-site-plan.json" || return 1
    cat -- "$scratch/modsec-site-review.json"
)

function lemper_modsec_site_transaction() (
    set -o pipefail
    local tree="$1" directory="$2" claim="$3" request_id="$4" action="$5" site="$6" scratch="$7"
    local plan="$scratch/modsec-site-plan.json" vhost insert_after baseline candidate before instance master
    local snapshot="$directory/$request_id.modsec-site-before" draft="$scratch/modsec-site-candidate"
    local permissions scan graph rc=0 outcome=unconfirmed health=unknown live draft_digest target=enrolled
    IFS=$'\t' read -r vhost insert_after baseline candidate before instance master < <(jq -er \
        '[.vhost,.insert_after,.baseline,.candidate,.before,.instance,.master] | @tsv' "$plan") || return 1
    [[ -n "$vhost" && "$insert_after" =~ ^[1-9][0-9]*$ && "$candidate" =~ ^[a-f0-9]{64}$ ]] || return 1
    permissions=$(stat -c %a -- "$vhost") || return 1
    lemper_modsec_site_render "$vhost" "$action" "$insert_after" > "$draft" || return 1
    draft_digest=$(sha256sum < "$draft") && [[ "${draft_digest%% *}" == "$candidate" ]] || return 1
    [[ "$action" == enroll ]] || target=absent
    lemper_exec cp -p -- "$vhost" "$snapshot" && lemper_exec sync -- "$snapshot" "$directory" || return 1
    lemper_panel_service_begin "$directory" "$request_id" "$claim" || return "$?"
    lemper_panel_service_phase applying
    if ! lemper_panel_modsec_replace "$draft" "$vhost" "$permissions" ||
        ! scan=$(lemper_modsec_site_scan "$vhost" "$site"); then
        scan=''
    fi
    graph=$(lemper_panel_service_candidate "$tree" "$scratch") || rc=$?
    if [[ "$rc" == 0 && -n "$scan" && "${scan%%$'\t'*}" == "$target" && "$graph" != "$baseline" ]] &&
        cmp -s -- "$draft" "$vhost"; then
        if lemper_panel_service_signal '' >/dev/null 2>&1 &&
            lemper_panel_service_phase verifying &&
            lemper_panel_service_confirm "$tree" "$master" "$before" "$instance" && cmp -s -- "$draft" "$vhost"; then
            outcome=reloaded health=active
            lemper_panel_service_finish "$directory" "$request_id" "$claim" "$outcome" || return 1
        else
            lemper_panel_modsec_replace "$snapshot" "$vhost" "$permissions" || true
        fi
    elif cmp -s -- "$vhost" "$draft"; then
        # The candidate was rejected before the running master was signalled.
        if lemper_panel_modsec_replace "$snapshot" "$vhost" "$permissions" &&
            lemper_panel_service_finish "$directory" "$request_id" "$claim" reverted; then
            outcome=reverted
        fi
    fi
    if [[ "$outcome" == reloaded ]]; then
        :
    elif live=$(lemper_panel_service_instance "$tree"); then
        health="${live%% *}"
    fi
    lemper_panel_service_result "$request_id" "$outcome" "$health" modsec "$action" '' "$site"
)

function lemper_modsec_site_locked() (
    local tree="$1" verb="$2" request="$3" scratch="$4" action="${2##*-}" review=false
    local subject site policy generation directory instance health=unknown request_id claim rc=0 current
    case "$action" in enroll|unenroll) ;; *) return 3 ;; esac
    [[ "$verb" == modsec-review-* ]] && review=true
    subject=$(jq -er .subject <<< "$request") && site=$(jq -er .site <<< "$request") || return 3
    policy=$(lemper_panel_service_authority "$tree" "$subject" "service.modsec.$action") || return 3
    generation=$(jq -er .generation <<< "$policy") || return 1
    if [[ "$review" == true ]]; then
        lemper_modsec_site_plan "$tree" "$action" "$site" "$subject" "$scratch"
        return
    fi
    [[ "$generation" == "$(jq -er .generation <<< "$request")" ]] || return 4
    if instance=$(lemper_panel_service_instance "$tree"); then health="${instance%% *}"; fi
    directory="$tree/var/lib/lemper-panel-services/$LEMPER_PANEL_INSTALLATION"
    lemper_panel_service_state_dir "$directory" || return 1
    request_id=$(jq -er .request_id <<< "$request") || return 1
    claim=$(jq -c --arg action "$action" --argjson policy "$policy" \
        '. + {$action} + ($policy | {login,uid,stack:.id})' <<< "$request") || return 1
    lemper_panel_service_replay "$directory/$request_id.json" "$claim" "$request_id" "$health" modsec reloaded "$action" '' "$site" || rc=$?
    [[ "$rc" == 2 ]] || return "$rc"
    [[ ! -e "$directory/pending" && ! -L "$directory/pending" &&
        ! -e "$directory/modsec-packages/pending" && ! -L "$directory/modsec-packages/pending" ]] || return 4
    current=$(lemper_modsec_site_plan "$tree" "$action" "$site" "$subject" "$scratch") || return "$?"
    [[ "$(jq -er .revision <<< "$current")" == "$(jq -er .revision <<< "$request")" ]] || return 4
    lemper_modsec_site_transaction "$tree" "$directory" "$claim" "$request_id" "$action" "$site" "$scratch"
)

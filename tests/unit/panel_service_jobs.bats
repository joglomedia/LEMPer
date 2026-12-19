#!/usr/bin/env bats
# Bats isolates tests and invokes these fixture replacements from sourced modules.
# shellcheck disable=SC2030,SC2031,SC2317,SC2329

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'requires disposable Linux and root'
    base="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=lib/core/security.sh
    . "$base/lib/core/security.sh"
    # shellcheck source=lib/core/validation.sh
    . "$base/lib/core/validation.sh"
    # shellcheck source=lib/core/config.sh
    . "$base/lib/core/config.sh"
    # shellcheck source=lib/core/execution.sh
    . "$base/lib/core/execution.sh"
    # shellcheck source=lib/core/registry.sh
    . "$base/lib/core/registry.sh"
    local module
    for module in lifecycle publication inventory site-status service-authority service-config service-nginx service-php \
        service-dns service-cache service-memcached service-mariadb service-postgres service-postgres-lifecycle \
        service-mongodb service-ftp service-mail \
        service-mail-filter service-fail2ban service-crowdsec service-monit service-modsec service-modsec-site \
        service-firewall service-runtime service-jobs service-package; do
        lemper_load_module "services/panel/$module"
    done
    lemper_load_module services/monitoring/monit
    tree="$BATS_TEST_TMPDIR/host"
    store="$tree/run/lemper-panel-inventory/current"
    inputs="$tree/etc/lemper/panel"
    lock="$tree/run/lemper/operation.lock"
    state="$tree/var/lib/lemper-panel-services"
    marker="$tree/etc/lemper/installed/nginx"
    nginx_dir="$tree/etc/nginx"
    snapshot="$store/admin/oncall.json"
    private="$store/account-operators/oncall.json"
    export LEMPER_PANEL_INSTALLATION
    LEMPER_PANEL_INSTALLATION=$(printf '%064d' 1)
    request_id=$(printf '%064d' 2)
    install -d -m 0700 "$state" "$inputs" "$store/account-operators" "$store/admin" "${lock%/*}" \
        "${marker%/*}" "$nginx_dir"/{sites-enabled,sites-available} "$tree/etc/lemper/sites"
    printf '%s\n' "$LEMPER_PANEL_INSTALLATION" > "$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    touch "$marker"
    printf 'pid /run/nginx.pid;\n' > "$nginx_dir/nginx.conf"
    printf 'synthetic private config\n' > "$nginx_dir/included"
    fixture_site bravo.example
    fixture_site alpha.example
    fixture_site disabled.example
    rm -- "$nginx_dir/sites-enabled/disabled.example.conf"
    ln -s ../sites-available/default "$nginx_dir/sites-enabled/default"
    admin_uid=$(id -u daemon)
    jq -n --argjson uid "$admin_uid" '
        {version:1,subjects:[{id:"oncall",role:"operator",login:"daemon",$uid}],
         resources:[{id:"actual-stack-72",owner:"oncall",key:"localhost",kind:"stack",generation:7,
                     actions:["health.read","service.nginx.reload"]}]}' > "$inputs/enrollments.json"
    jq '{version, identities:[.subjects[]|{subject:.id,login,uid}], resources:[.resources[]|{id,owner,key,kind}]}' \
        "$inputs/enrollments.json" > "$inputs/current-bindings.json"
    jq '.identities[0]' "$inputs/current-bindings.json" > "$private"
    chmod 0600 "$private" "$inputs"/*.json
    lemper_panel_inventory "$inputs/enrollments.json" <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    chgrp 22001 "$snapshot"
    chmod 0640 "$snapshot"
    printf '100:1\n' > "$tree/workers"
    touch "$tree/signals"
    # Only external observations and the installed package receipt are replaced.
    lemper_panel_publication_installed() { [[ "$1" == "$tree" && ! -e "$tree/uninstalled" ]]; }
    lemper_panel_publication_gid() { [[ "$1" == admin ]] && echo 22001; }
}

@test "service refresh skips reviews and waits for the isolated publisher on receipts" {
    local receipt='{"state":"started","request_id":"fixture","health":"active"}'
    lemper_exec() {
        [[ "$1" == /usr/bin/systemd-run && " $* " == *" --wait "* ]] || return 1
        printf '%s\n' "${!#}" >> "$tree/published"
        [[ ! -e "$tree/fail" ]]
    }
    lemper_panel_service_refresh "$tree" '{"validation":"valid","health":"stopped"}'
    [[ ! -e "$tree/published" ]]
    lemper_panel_service_refresh "$tree" "$receipt"
    [[ "$(cat "$tree/published")" == "$tree/scripts/panel_publish_inventory.sh" ]]
    touch "$tree/fail"
    run lemper_panel_service_refresh "$tree" "$receipt"
    [[ "$status" == 1 ]]
}

function ftp_fixture() {
    local target="$1" unit package fragment manifest="$tree/var/lib/dpkg/info" cert="$tree/etc/ssl/private/ftp-test.pem"
    unit=$(lemper_panel_runtime_service_unit_name "$target")
    install -d "$tree/usr/sbin" "$manifest" "${cert%/*}" "$tree/etc/pam.d" "$tree/etc/default" "$tree/sys/fs/cgroup" "$tree/proc/92"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=ftp.fixture.test \
        -keyout "$tree/test-ftp-key" -out "$tree/test-ftp-cert" >/dev/null 2>&1
    cat "$tree/test-ftp-cert" "$tree/test-ftp-key" > "$cert"
    chmod 0600 "$cert"
    touch "$tree/etc/lemper/installed/$target" "$tree/sys/fs/cgroup/cgroup.controllers"
    printf '0::/system.slice/%s\n' "$unit" > "$tree/proc/92/cgroup"
    printf 'stopped\n' > "$tree/ftp-state"
    if [[ "$target" == pureftpd ]]; then
        package=pure-ftpd fragment="/run/systemd/generator.late/$unit"
        install -d "$tree/etc/init.d" "$tree/etc/pure-ftpd/"{conf,auth} "$tree/run/pure-ftpd" "$tree${fragment%/*}"
        printf 'ExecStart=/etc/init.d/pure-ftpd start\nExecStop=/etc/init.d/pure-ftpd stop\n' > "$tree$fragment"
        printf 'fixture init\n' > "$tree/etc/init.d/pure-ftpd"
        md5sum < "$tree/etc/init.d/pure-ftpd" | awk '{print $1}' > "$tree/ftp-init-digest"
        printf 'fixture wrapper\n' > "$tree/usr/sbin/pure-ftpd-wrapper"
        (cd "$tree" && md5sum usr/sbin/pure-ftpd-wrapper > "$manifest/$package-common.md5sums")
        printf 'STANDALONE_OR_INETD=standalone\n' > "$tree/etc/default/pure-ftpd-common"
        printf 'yes\n' | tee "$tree/etc/pure-ftpd/conf/"{ChrootEveryone,NoAnonymous,PAMAuthentication} >/dev/null
        printf 'no\n' > "$tree/etc/pure-ftpd/conf/UnixAuthentication"
        printf '3\n' > "$tree/etc/pure-ftpd/conf/TLS"
        ln -s ../conf/UnixAuthentication "$tree/etc/pure-ftpd/auth/65unix"
        ln -s ../conf/PAMAuthentication "$tree/etc/pure-ftpd/auth/70pam"
        cp "$cert" "$tree/etc/ssl/private/pure-ftpd.pem"
    else
        package=vsftpd fragment="/usr/lib/systemd/system/$unit"
        install -d "$tree${fragment%/*}"
        printf 'fixture unit\n' > "$tree$fragment"
        printf 'ftp-user\n' > "$tree/etc/vsftpd.userlist"
        cat > "$tree/etc/vsftpd.conf" <<'VSFTPD'
listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
chroot_local_user=YES
pam_service_name=vsftpd
userlist_enable=YES
userlist_deny=NO
userlist_file=/etc/vsftpd.userlist
ssl_enable=YES
force_local_logins_ssl=YES
force_local_data_ssl=YES
ssl_tlsv1=NO
ssl_sslv2=NO
ssl_sslv3=NO
ssl_ciphers=HIGH+TLSv1.2:!aNULL:!MD5
rsa_cert_file=/etc/ssl/private/ftp-test.pem
rsa_private_key_file=/etc/ssl/private/ftp-test.pem
VSFTPD
    fi
    printf '%s\n' "$package" > "$tree/proc/92/comm"
    touch "$tree/etc/pam.d/$package"
    printf 'fixture daemon\n' > "$tree/usr/sbin/$package"
    (cd "$tree" && md5sum "usr/sbin/$package" > "$manifest/$package.md5sums")
    if [[ "$target" == vsftpd ]]; then
        (cd "$tree" && md5sum "${fragment#/}" >> "$manifest/$package.md5sums")
    fi
    printf '%s\n' "$unit" "$package" "$fragment" > "$tree/ftp-unit"
    lemper_panel_pureftpd_init_digest() { cat "$tree/ftp-init-digest"; }
    lemper_panel_pureftpd_options() { return 0; }
    lemper_panel_vsftpd_config_test() { return 0; }
    lemper_panel_runtime_service_package() {
        [[ "$1" == "$(sed -n '2p' "$tree/ftp-unit")" ]] || return 1
        printf 'install ok installed\t1.0.50-test\t%s\n' "$1"
    }
    lemper_panel_runtime_service_unit() {
        local source='' boot=enabled sub=dead active=inactive pid=0 invocation pkg
        [[ "$1" == "$(head -1 "$tree/ftp-unit")" ]] || return 1
        pkg=$(sed -n '2p' "$tree/ftp-unit") sub=$(cat "$tree/ftp-state")
        if [[ "$pkg" == pure-ftpd ]]; then source=/etc/init.d/pure-ftpd boot=generated; fi
        invocation=$(printf '%032d' "$(wc -l < "$tree/signals")")
        if [[ "$sub" == stopped ]]; then sub=dead; else
            active=active
            if [[ "$pkg" == vsftpd ]]; then pid=92; fi
        fi
        printf '%s\n' "Id=$1" LoadState=loaded "ActiveState=$active" "SubState=$sub" "MainPID=$pid" \
            "UnitFileState=$boot" "FragmentPath=$(tail -1 "$tree/ftp-unit")" DropInPaths= NeedDaemonReload=no \
            "InvocationID=$invocation" "SourcePath=$source"
    }
    lemper_panel_ftp_service_listeners() {
        local group
        if [[ -e "$tree/foreign-listener" ]]; then group=other.service
        elif [[ "$(<"$tree/ftp-state")" != stopped ]]; then group=$(head -1 "$tree/ftp-unit")
        else return 0; fi
        printf 'LISTEN 0 9 0.0.0.0:21 0.0.0.0:* cgroup:/system.slice/%s\n' "$group"
    }
    lemper_panel_runtime_service_change() {
        printf '%s\n' "$3" >> "$tree/signals"
        printf 'running\n' > "$tree/ftp-state"
    }
    lemper_panel_ftp_service_probe() { [[ ! -e "$tree/no-handshake" && -s "$6/ftp-leaf.pem" ]]; }
}

@test "vsftpd start requires its own grant, an exclusive port and the reviewed FTPS profile" {
    ftp_fixture vsftpd
    local preview='{"subject":"oncall"}' revision submission conf="$tree/etc/vsftpd.conf"
    run job vsftpd-review-start "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.vsftpd.start"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.vsftpd.start"]'
    run job vsftpd-stop '{"subject":"oncall"}'
    [[ "$status" == 3 ]]
    touch "$tree/foreign-listener"
    run job vsftpd-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.validation == "invalid" and .revision == "" and .health == "stopped"' <<< "$output"
    rm "$tree/foreign-listener"
    run job vsftpd-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "vsftpd" and .ownership == "verified" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    sed -i 's/force_local_data_ssl=YES/force_local_data_ssl=NO/' "$conf"
    run job vsftpd-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    sed -i 's/force_local_data_ssl=NO/force_local_data_ssl=YES/' "$conf"
    run job vsftpd-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "vsftpd" and .state == "started" and .health == "active"' <<< "$output"
    run job vsftpd-start "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    run job pureftpd-review-start "$preview"
    [[ "$status" == 3 ]]
}

@test "Pure-FTPd requires the generated unit PID and holds an unconfirmed restart" {
    ftp_fixture pureftpd
    local preview='{"subject":"oncall"}' revision submission
    local dir="$state/$LEMPER_PANEL_INSTALLATION/pureftpd" pidfile="$tree/run/pure-ftpd/pure-ftpd.pid"
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.pureftpd.restart"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.pureftpd.restart"]'
    printf 'exited\n' > "$tree/ftp-state"
    printf '93\n' > "$pidfile"
    run job pureftpd-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.health == "unknown" and .revision == ""' <<< "$output"
    printf '92\n' > "$pidfile"
    touch "$tree/foreign-listener"
    run job pureftpd-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.health == "unknown" and .revision == ""' <<< "$output"
    rm "$tree/foreign-listener"
    run job pureftpd-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "pureftpd" and .health == "active" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    touch "$tree/no-handshake"
    run job pureftpd-restart "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed" and .health == "unknown"' <<< "$output"
    run job pureftpd-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    run lemper_panel_service_acknowledge "$tree" "$request_id" pureftpd
    [[ "$status" == 0 && ! -e "$dir/pending" && -s "$dir/$request_id.json" ]]
    run job pureftpd-restart "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "Postfix reviews only the primary instance and pins the committed mail generation and dependencies" {
    local unit=postfix@-.service fragment=/usr/lib/systemd/system/postfix@.service root="$tree/etc/lemper-mail"
    local maps="$root/generations/.mail-v1.before" spool="$tree/var/spool/postfix" preview='{"subject":"oncall"}' revision submission
    local file
    install -d "$tree${fragment%/*}" "$tree/usr/sbin" "$tree/usr/lib/postfix/sbin" "$tree/var/lib/dpkg/info" \
        "$spool/pid" "$tree/proc/91" "$maps" "$root/tls" "$tree/etc/postfix" "$tree/sys/fs/cgroup"
    for file in "$fragment" /usr/sbin/{postconf,postmulti,postfix} /usr/lib/postfix/sbin/master; do
        printf 'stock %s\n' "$file" > "$tree$file"
        (cd "$tree" && md5sum "${file#/}") >> "$tree/var/lib/dpkg/info/postfix.md5sums"
    done
    touch "$root/managed" "$tree/sys/fs/cgroup/cgroup.controllers" "$tree/etc/postfix/"{main,master}.cf
    touch "$maps/"{passwd,domains.db,mailboxes.db,sender_login.db,virtual_aliases.db}
    ln -s "$maps" "$root/current"
    printf 'mail.fixture.test\n' > "$root/hostname"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=mail.fixture.test \
        -keyout "$root/tls/privkey.pem" -out "$root/tls/fullchain.pem" >/dev/null 2>&1
    printf '     91\n' > "$spool/pid/master.pid"
    printf 'master\n' > "$tree/proc/91/comm"
    printf '0::/system.slice/system-postfix.slice/%s\n' "$unit" > "$tree/proc/91/cgroup"
    lemper_panel_runtime_service_package() {
        [[ "$1" == postfix ]] && printf 'install ok installed\t3.7.11-1\tpostfix\n'
    }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == postfix@-.service ]] || return 1
        local fragment=/usr/lib/systemd/system/postfix@.service invocation
        if [[ -e "$tree/use-umbrella" ]]; then fragment=/usr/lib/systemd/system/postfix.service; fi
        invocation=$(printf '%032d' "$(wc -l < "$tree/signals")")
        printf '%s\n' "Id=$1" LoadState=loaded ActiveState=active SubState=running MainPID=0 UnitFileState=enabled-runtime \
            "FragmentPath=$fragment" DropInPaths= NeedDaemonReload=no "InvocationID=$invocation"
    }
    lemper_panel_mail_listeners() {
        printf 'LISTEN 0 10 127.0.0.1:%s 0.0.0.0:* cgroup:/system.slice/system-postfix.slice/postfix@-.service\n' 25 587
    }
    lemper_panel_mail_postfix_profile() { printf '/etc/lemper-mail/tls\n'; }
    lemper_panel_mail_postfix_dependencies() { [[ ! -e "$tree/dependency-stopped" ]] && printf 'ready\n'; }
    lemper_panel_runtime_service_change() { [[ "$2" == postfix && "$3" == restart ]] && echo "$3" >> "$tree/signals"; }
    lemper_panel_mail_service_probe() { [[ "$1:$2:$3:$4" == postfix:running:0:91 && -s "$5/mail-leaf.pem" ]]; }

    run job postfix-review-restart "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.postfix.restart"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.postfix.restart"]'
    touch "$tree/use-umbrella"
    run job postfix-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    rm "$tree/use-umbrella"
    touch "$tree/dependency-stopped"
    run job postfix-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.validation == "invalid" and .revision == ""' <<< "$output"
    rm "$tree/dependency-stopped"
    run job postfix-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "verified" and .health == "active" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    cp -a "$maps" "$root/generations/.mail-v1.after"
    ln -sfn "$root/generations/.mail-v1.after" "$root/current"
    run job postfix-restart "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run job postfix-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job postfix-restart "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "postfix" and .state == "restarted" and .health == "active"' <<< "$output"
    run job postfix-restart "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "Submission filter rejects foreign unit evidence and stale mail maps, and fences an unconfirmed restart" {
    local unit=lemper-mail-author.service fragment=/etc/systemd/system/lemper-mail-author.service
    local root="$tree/etc/lemper-mail" maps="$tree/etc/lemper-mail/generations/.mail-v1.filter"
    local dir="$state/$LEMPER_PANEL_INSTALLATION/lemper-mail-author" preview='{"subject":"oncall"}' revision submission
    install -d "$tree${fragment%/*}" "$tree/usr/bin" "$tree/var/lib/dpkg/info" "$tree/sys/fs/cgroup" "$tree/proc/92" "$maps"
    sed 's|@ROOT@|/etc/lemper-mail|g' "$base/etc/mail/submission-author.service" > "$tree$fragment"
    sed 's|@ROOT@|/etc/lemper-mail|g' "$base/etc/mail/submission-author.conf" > "$root/submission-author.conf"
    sed 's|@ROOT@|/etc/lemper-mail|g' "$base/etc/mail/submission-author.lua" > "$root/submission-author.lua"
    printf 'fixture binary\n' | tee "$tree/usr/bin/rspamd" "$tree/usr/bin/rspamadm" > /dev/null
    (cd "$tree" && md5sum usr/bin/{rspamd,rspamadm} > var/lib/dpkg/info/rspamd.md5sums)
    touch "$root/managed" "$root/submission-author-user" "$tree/sys/fs/cgroup/cgroup.controllers"
    touch "$maps/"{passwd,domains.db,mailboxes.db,sender_login,sender_login.db,virtual_aliases.db}
    ln -s "$maps" "$root/current"
    printf 'rspamd\n' > "$tree/proc/92/comm"
    printf '0::/system.slice/%s\n' "$unit" > "$tree/proc/92/cgroup"
    lemper_panel_runtime_service_package() {
        [[ "$1" == rspamd ]] && printf 'install ok installed\t3.8.1-1\trspamd\n'
    }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == lemper-mail-author.service ]] || return 1
        if [[ -s "$tree/signals" ]]; then
            printf 'MainPID=93\nInvocationID=%032d\n' 2
        else
            printf 'MainPID=92\nInvocationID=%032d\n' 1
        fi
        printf '%s\n' "Id=$1" LoadState=loaded ActiveState=active SubState=running UnitFileState=enabled \
            "FragmentPath=/etc/systemd/system/$1" DropInPaths= NeedDaemonReload=no
    }
    lemper_panel_mail_filter_endpoint() { [[ "$2:$3" == lemper-mail-author:restart ]]; }
    lemper_panel_mail_filter_author_identity() { :; }
    lemper_panel_mail_filter_native_config() { [[ "$2" == lemper-mail-author ]]; }
    lemper_panel_mail_filter_probe() { [[ "$1:$2" == lemper-mail-author:93 && ! -e "$tree/no-handshake" ]]; }
    lemper_panel_runtime_service_change() { [[ "$2:$3" == lemper-mail-author:restart ]] && echo "$3" >> "$tree/signals"; }

    run job lemper-mail-author-review-restart "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.lemper-mail-author.restart"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.lemper-mail-author.restart"]'
    cp "$tree$fragment" "$tree/stock-unit"
    printf '\n# custom unit\n' >> "$tree$fragment"
    run job lemper-mail-author-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    cp "$tree/stock-unit" "$tree$fragment"

    run job lemper-mail-author-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "verified" and .health == "active" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    printf 'sender@fixture.test\tsender@fixture.test\n' > "$maps/sender_login"
    run job lemper-mail-author-restart "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]

    run job lemper-mail-author-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    touch "$tree/no-handshake"
    run job lemper-mail-author-restart "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "lemper-mail-author" and .state == "unconfirmed" and .health == "unknown"' <<< "$output"
    run job lemper-mail-author-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    run lemper_panel_service_acknowledge "$tree" "$request_id" lemper-mail-author
    [[ "$status" == 0 && ! -e "$dir/pending" && -s "$dir/$request_id.json" ]]
    run job lemper-mail-author-restart "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "Fail2ban reload rejects unsafe or stale configuration and fences an unexpected replacement daemon" {
    local fragment=/usr/lib/systemd/system/fail2ban.service root="$tree/etc/fail2ban" preview='{"subject":"oncall"}'
    local dir="$state/$LEMPER_PANEL_INSTALLATION/fail2ban" revision submission
    install -d "$tree${fragment%/*}" "$tree/usr/"{bin,sbin} "$tree/var/lib/dpkg/info" "$tree/run/fail2ban" "$root/jail.d"
    ln -s ../run "$tree/var/run"
    printf 'stock unit\n' > "$tree$fragment"
    printf 'stock executable\n' | tee "$tree/usr/bin/fail2ban-server" "$tree/usr/bin/fail2ban-client" >/dev/null
    (cd "$tree" && md5sum "${fragment#/}" usr/bin/fail2ban-{client,server} > var/lib/dpkg/info/fail2ban.md5sums)
    printf '[Definition]\nsocket = /var/run/fail2ban/fail2ban.sock\n' > "$root/fail2ban.conf"
    printf '[INCLUDES]\nbefore = paths-debian.conf\n' > "$root/jail.conf"
    printf '[sshd]\nenabled = true\n' > "$root/jail.d/sshd.local"
    touch "$root/paths-debian.conf" "$tree/etc/lemper/installed/fail2ban"
    lemper_panel_runtime_service_package() { [[ "$1" == fail2ban ]] && printf 'install ok installed\t1.0.2-3\tfail2ban\n'; }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == fail2ban.service ]] || return 1
        if [[ -s "$tree/signals" ]]; then
            printf 'MainPID=96\nInvocationID=%032d\n' 2
        else
            printf 'MainPID=95\nInvocationID=%032d\n' 1
        fi
        printf '%s\n' "Id=$1" LoadState=loaded ActiveState=active SubState=running UnitFileState=enabled \
            'FragmentPath=/usr/lib/systemd/system/fail2ban.service' DropInPaths= NeedDaemonReload=no
    }
    lemper_panel_fail2ban_native() {
        case "$2" in
            -t) return 0 ;;
            -d) printf "['set', 'sshd', 'addaction', 'nftables']\n['start', 'sshd']\n" ;;
            *) return 1 ;;
        esac
    }
    lemper_panel_fail2ban_probe() { [[ "$2" == 95 && "$(<"$3")" == sshd ]]; }
    lemper_panel_fail2ban_ready() { [[ "$(<"$2")" == sshd ]]; }
    lemper_panel_runtime_service_change() { [[ "$2:$3" == fail2ban:reload ]] && echo reload >> "$tree/signals"; }

    run job fail2ban-review-reload "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.fail2ban.reload"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.fail2ban.reload"]'
    run job fail2ban-review-restart "$preview"
    [[ "$status" == 3 ]]

    run job fail2ban-review-reload "$preview"
    [[ "$status" == 0 ]]
    jq -e '.validation == "invalid" and .revision == ""' <<< "$output"
    install -m 0755 /dev/null "$tree/usr/sbin/nft"

    # An include inherited from DEFAULT must use the same protected tree.
    printf '[DEFAULT]\nbefore = ../outside.conf\n[INCLUDES]\n' > "$root/jail.d/unsafe.local"
    run job fail2ban-review-reload "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "verified" and .validation == "invalid" and .revision == ""' <<< "$output"
    rm "$root/jail.d/unsafe.local"
    run job fail2ban-review-reload "$preview"
    [[ "$status" == 0 ]]
    jq -e '.health == "active" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    printf 'maxretry = 4\n' >> "$root/jail.d/sshd.local"
    run job fail2ban-reload "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]

    run job fail2ban-review-reload "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job fail2ban-reload "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "fail2ban" and .action == "reload" and .state == "unconfirmed"' <<< "$output"
    run job fail2ban-review-reload "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    run lemper_panel_service_acknowledge "$tree" "$request_id" fail2ban
    [[ "$status" == 0 && ! -e "$dir/pending" && -s "$dir/$request_id.json" ]]
    run job fail2ban-reload "$submission"
    [[ "$status" == 0 && "$(<"$tree/signals")" == reload ]]
}

@test "Monit start uses its dedicated generated unit and binds the configured loopback port" {
    local fragment=/etc/systemd/system/lemper-monit.service root="$tree/etc/lemper/monitoring" preview='{"subject":"oncall"}'
    local revision submission password
    install -d "$tree${fragment%/*}" "$tree/usr/bin" "$tree/var/lib/dpkg/info" \
        "$tree/var/lib/lemper-monit" "$tree/sys/fs/cgroup" "$root"
    printf -v password '%048d' 1
    printf '%s\n' "$password" > "$root/password"
    lemper_monit_render_config 12813 "$password" monitor@fixture.test localhost true > "$root/monitrc"
    chmod 0600 "$root/"{password,monitrc}
    lemper_monit_render_unit > "$tree$fragment"
    touch "$tree/etc/lemper/installed/monit" "$tree/sys/fs/cgroup/cgroup.controllers" "$root/managed"
    printf 'stock executable\n' > "$tree/usr/bin/monit"
    (cd "$tree" && md5sum usr/bin/monit > var/lib/dpkg/info/monit.md5sums)
    lemper_panel_runtime_service_package() { [[ "$1" == monit ]] && printf 'install ok installed\t1:5.33.0-1\tmonit\n'; }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == lemper-monit.service ]] || return 1
        if [[ -s "$tree/signals" ]]; then
            printf 'ActiveState=active\nSubState=running\nMainPID=96\nInvocationID=%032d\n' 2
        else
            printf 'ActiveState=inactive\nSubState=dead\nMainPID=0\nInvocationID=\n'
        fi
        printf '%s\n' "Id=$1" LoadState=loaded UnitFileState=enabled \
            'FragmentPath=/etc/systemd/system/lemper-monit.service' DropInPaths= NeedDaemonReload=no
    }
    lemper_panel_monit_native() { [[ "$1:$2" == "$tree:-t" ]]; }
    lemper_panel_service_loopback() { [[ "$1:$2:$3" == 1281[34]:lemper-monit.service:start ]]; }
    lemper_panel_monit_ready() { [[ "$1:$2" == 96:12814 ]]; }
    lemper_panel_runtime_service_change() { [[ "$2:$3" == monit:start ]] && printf 'start\n' >> "$tree/signals"; }
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.monit.start"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.monit.start"]'
    printf '# custom\n' >> "$tree$fragment"
    run job monit-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    lemper_monit_render_unit > "$tree$fragment"

    run job monit-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.health == "stopped" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    lemper_monit_render_config 12814 "$password" monitor@fixture.test localhost true > "$root/monitrc"
    run job monit-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run job monit-review-start "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job monit-start "$submission"
    [[ "$status" == 0 && "$(<"$tree/signals")" == start ]]
    jq -e '.service == "monit" and .state == "started" and .health == "active"' <<< "$output"
}

@test "CrowdSec rejects remote API credentials and pins the referenced hub configuration" {
    local fragment=/usr/lib/systemd/system/crowdsec.service root="$tree/etc/crowdsec" hub="$tree/var/lib/crowdsec/hub"
    local preview='{"subject":"oncall"}' revision submission
    install -d "$tree${fragment%/*}" "$tree/usr/bin" "$tree/var/lib/dpkg/info" "$tree/var/lib/crowdsec/data" \
        "$tree/sys/fs/cgroup" "$root/parsers" "$hub"
    touch "$root/config.yaml" "$hub/.index.json" "$tree/etc/lemper/installed/crowdsec" "$tree/sys/fs/cgroup/cgroup.controllers"
    printf 'parser fixture\n' > "$hub/parser.yaml"
    ln -s "$hub/parser.yaml" "$root/parsers/fixture.yaml"
    printf 'stock unit\n' > "$tree$fragment"
    printf 'stock executable\n' | tee "$tree/usr/bin/crowdsec" "$tree/usr/bin/cscli" >/dev/null
    (cd "$tree" && md5sum "${fragment#/}" usr/bin/{crowdsec,cscli} > var/lib/dpkg/info/crowdsec.md5sums)
    cat > "$tree/crowdsec-native.json" <<'JSON'
{
  "FilePath":"/etc/crowdsec/config.yaml",
  "Common":{"LogMedia":"file"},
  "ConfigPaths":{"ConfigDir":"/etc/crowdsec","DataDir":"/var/lib/crowdsec/data","HubDir":"/var/lib/crowdsec/hub",
    "HubIndexFile":"/var/lib/crowdsec/hub/.index.json","SimulationFilePath":"/etc/crowdsec/simulation.yaml"},
  "Crowdsec":{"AcquisitionFilePath":"/etc/crowdsec/acquis.yaml","AcquisitionDirPath":"/etc/crowdsec/acquis.d"},
  "DbConfig":{"Type":"sqlite","DbPath":"/var/lib/crowdsec/data/crowdsec.db"},
  "API":{"Server":{"ListenURI":"127.0.0.1:8080","ProfilesPath":"/etc/crowdsec/profiles.yaml"},
    "Client":{"CredentialsFilePath":"/etc/crowdsec/local_api_credentials.yaml"}},
  "Prometheus":{"Enabled":true,"ListenAddr":"127.0.0.1","ListenPort":6060}
}
JSON
    lemper_panel_runtime_service_package() { [[ "$1" == crowdsec ]] && printf 'install ok installed\t1.4.6-6\tcrowdsec\n'; }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == crowdsec.service ]] || return 1
        printf '%s\n' CanStop=yes RefuseManualStop=no RequiredBy= BoundBy= ConsistsOf= PropagatesStopTo= "TriggeredBy=${trigger:-}"
        if [[ -e "$tree/stopped" ]]; then
            printf '%s\n' "Id=$1" LoadState=loaded ActiveState=inactive SubState=dead MainPID=0 UnitFileState=enabled
            return
        fi
        if [[ -s "$tree/signals" ]]; then
            printf 'MainPID=97\nInvocationID=%032d\n' 2
        else
            printf 'MainPID=96\nInvocationID=%032d\n' 1
        fi
        printf '%s\n' "Id=$1" LoadState=loaded ActiveState=active SubState=running "UnitFileState=$(cat "$tree/boot" 2>/dev/null || echo enabled)" \
            'FragmentPath=/usr/lib/systemd/system/crowdsec.service' DropInPaths= NeedDaemonReload=no
    }
    lemper_panel_crowdsec_native() {
        case "$2" in
            config)
                if [[ $# == 3 ]]; then
                    jq --arg file "$3" --arg db "${3%/*}/check.db" \
                        '.FilePath = $file | .DbConfig.DbPath = $db | .Common.LogMedia = "stdout"' "$tree/crowdsec-native.json"
                else cat "$tree/crowdsec-native.json"; fi ;;
            check) [[ "$3" == */config.yaml && -f "$3" ]] ;;
            *) return 1 ;;
        esac
    }
    lemper_panel_service_loopback() { [[ "$1" =~ ^(8080|6060)$ && "$2:$3" == crowdsec.service:restart ]]; }
    lemper_panel_crowdsec_ready() { [[ "$(<"$1")" == '8080 6060' ]]; }
    lemper_panel_runtime_service_change() { [[ "$2:$3" == crowdsec:restart ]] && printf 'restart\n' >> "$tree/signals"; }
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.crowdsec.restart"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.crowdsec.restart"]'
    printf 'url: http://elsewhere.fixture.test:8080\nlogin: fixture\npassword: synthetic\n' > "$root/local_api_credentials.yaml"
    chmod 0600 "$root/local_api_credentials.yaml"
    run job crowdsec-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "verified" and .validation == "invalid" and .revision == ""' <<< "$output"
    sed -i 's/elsewhere.fixture.test/127.0.0.1/' "$root/local_api_credentials.yaml"
    install -d -m 0700 "$state/$LEMPER_PANEL_INSTALLATION" "$state/$LEMPER_PANEL_INSTALLATION/crowdsec-packages"
    touch "$state/$LEMPER_PANEL_INSTALLATION/crowdsec-packages/pending"
    run job crowdsec-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    rm "$state/$LEMPER_PANEL_INSTALLATION/crowdsec-packages/pending"
    run job crowdsec-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.health == "active" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    printf 'changed parser fixture\n' > "$hub/parser.yaml"
    run job crowdsec-restart "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run job crowdsec-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job crowdsec-restart "$submission"
    [[ "$status" == 0 && "$(<"$tree/signals")" == restart ]]
    jq -e '.service == "crowdsec" and .state == "restarted" and .health == "active"' <<< "$output"

    lemper_panel_service_loopback() { [[ "$2:$3" == crowdsec.service:active ]]; }
    lemper_panel_runtime_service_change() { [[ "$2:$3" == crowdsec:reload ]]; }
    lemper_panel_service_set_boot() { [[ "$2" == crowdsec.service ]] && echo "${1}d" > "$tree/boot"; }
    for action in reload disable enable stop; do
        run job "crowdsec-review-$action" "$preview"
        [[ "$status" != 0 ]]
        replace_json "$inputs/enrollments.json" ".resources[0].actions += [\"service.crowdsec.$action\"]"
        replace_json "$snapshot" ".grants[0].actions += [\"service.crowdsec.$action\"]"
        run job "crowdsec-review-$action" "$preview"
        [[ "$status" == 0 ]]
        revision=$(jq -er 'select(.validation=="valid")|.revision' <<< "$output")
        submission=$(jq --arg revision "$revision" '.revision = $revision | .request_id = $revision' <<< "$submission")
        if [[ "$action" == stop ]]; then
            trigger=other.socket
            run job crowdsec-stop "$submission"
            [[ "$status" == 4 && ! -e "$state/$LEMPER_PANEL_INSTALLATION/crowdsec/$revision.json" ]]
            trigger=''
            lemper_panel_runtime_service_change() {
                [[ "$2:$3" == crowdsec:stop ]] && echo stop >> "$tree/signals" && touch "$tree/stopped"
            }
        fi
        run job "crowdsec-$action" "$submission"
        [[ "$status" == 0 ]]
        if [[ "$action" == stop ]]; then
            jq -e '.state=="stopped" and .health=="stopped"' <<< "$output"
            run job crowdsec-stop "$submission"
            [[ "$status" == 0 && "$(grep -cx stop "$tree/signals")" == 1 ]]
            run job crowdsec-review-stop "$preview"
            jq -e '.revision=="" and .health=="stopped"' <<< "$output"
        elif [[ "$action" == reload ]]; then
            jq -e '.state=="reloaded" and .health=="active"' <<< "$output"
        else
            jq -e --arg boot "${action}d" '.state==$boot and .boot==$boot and .health=="active"' <<< "$output"
        fi
    done
}

@test "PHP 8.3 start requires current authority, stock package files and a fresh review" {
    local php="$tree/etc/php/8.3" fragment="$tree/usr/lib/systemd/system/php8.3-fpm.service" revision submission
    install -d "$php/fpm/"{pool.d,conf.d} "$php/mods-available" "$tree/usr/sbin" "${fragment%/*}" "$tree/var/lib/dpkg/info"
    printf 'include=/etc/php/8.3/fpm/pool.d/*.conf\n' > "$php/fpm/php-fpm.conf"
    printf '[www]\nlisten = /run/php/php8.3-fpm.sock\n' > "$php/fpm/pool.d/www.conf"
    touch "$php/fpm/php.ini" "$tree/etc/lemper/installed/php-8.3"
    printf 'fixture unit\n' > "$fragment"
    printf '#!/bin/sh\nexit 0\n' > "$tree/usr/sbin/php-fpm8.3"
    chmod 0755 "$tree/usr/sbin/php-fpm8.3"
    ln -s usr/lib "$tree/lib"
    (cd "$tree" && md5sum usr/sbin/php-fpm8.3 lib/systemd/system/php8.3-fpm.service > var/lib/dpkg/info/php8.3-fpm.md5sums)
    printf 'fastcgi_pass unix:/run/php/php8.3-fpm.sock;\n' > "$nginx_dir/sites-available/alpha.example.conf"
    lemper_panel_php_package() { printf 'install ok installed\t8.3.6-0ubuntu1\tphp8.3\n'; }
    lemper_panel_php_unit() {
        printf 'Id=php8.3-fpm.service\nLoadState=loaded\nUnitFileState=enabled\n'
        printf 'FragmentPath=/usr/lib/systemd/system/php8.3-fpm.service\nDropInPaths=\nNeedDaemonReload=no\n'
        if [[ -s "$tree/signals" ]]; then
            printf 'ActiveState=active\nSubState=running\nMainPID=50\n'
        else
            printf 'ActiveState=inactive\nSubState=dead\nMainPID=0\n'
        fi
    }
    lemper_panel_php_validate() { :; }
    lemper_panel_php_change() { [[ "$2" == start ]] && echo start >> "$tree/signals"; }
    lemper_panel_php_confirm() { :; }
    run job php-review '{"subject":"oncall"}'
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.php83.start"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.php83.start"]'
    run job php-review '{"subject":"oncall"}'
    [[ "$status" == 0 ]]
    jq -e '.health == "stopped" and .ownership == "verified" and .validation == "valid" and .sites == ["alpha.example"]' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    printf 'edited\n' >> "$fragment"
    run job php-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    printf 'fixture unit\n' > "$fragment"
    run job php-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "php83" and .state == "started" and .health == "active"' <<< "$output"
    run job php-start "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    : > "$tree/signals"
    local next_id
    next_id=$(printf '%064d' 3)
    submission=$(jq -c --arg id "$next_id" '.request_id = $id' <<< "$submission")
    lemper_panel_php_change() { echo uncertain >> "$tree/signals"; return 1; }
    run job php-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    run job php-review '{"subject":"oncall"}'
    jq -e '.pending == true and .revision == ""' <<< "$output"
    lemper_panel_service_acknowledge "$tree" "$next_id" php83
    run job php-start "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "PHP 8.4 boot changes preserve its invocation and use a branch-specific recovery fence" {
    local fragment="$tree/usr/lib/systemd/system/php8.4-fpm.service" reply revision enable disable restart
    install -d "${fragment%/*}"
    touch "$fragment" "$tree/etc/lemper/installed/php-8.4"
    printf 'enabled\n' > "$tree/boot"
    lemper_panel_service_authority() {
        [[ "$3" =~ ^service[.]php84[.](restart|stop|enable|disable)$ ]] || return 3
        printf '{"id":"actual-stack-72","generation":7,"login":"daemon","uid":1}\n'
    }
    lemper_panel_php_vendor() { :; }
    lemper_panel_php_config() { printf 'supported-config\n'; }
    lemper_panel_php_package() { [[ "$1" == 8.4 ]] || return 1; printf 'install ok installed\t8.4.1-1\tphp8.4\n'; }
    lemper_panel_php_unit() {
        [[ "$1" == 8.4 ]] || return 1
        printf '%s\n' CanStop=yes RefuseManualStop=no RequiredBy= BoundBy= ConsistsOf= PropagatesStopTo= TriggeredBy=
        printf 'Id=php8.4-fpm.service\nLoadState=loaded\nUnitFileState=%s\n' "$(< "$tree/boot")"
        printf 'FragmentPath=/usr/lib/systemd/system/php8.4-fpm.service\nDropInPaths=\nNeedDaemonReload=no\n'
        printf 'ActiveState=active\nSubState=running\nMainPID=50\nInvocationID=%032d\n' "${fixture_invocation:-1}"
    }
    lemper_panel_php_change() {
        [[ "$3" == 8.4 ]] || return 1
        printf '%s\n' "$2" >> "$tree/signals"
        case "$2" in
            disable|enable) printf '%sd\n' "$2" > "$tree/boot" ;;
        esac
    }
    lemper_panel_php_confirm() { [[ "$2" == 00000000000000000000000000000001 ]] && return 1; }
    php_form() {
        reply=$(job "php84-review-$1" '{"subject":"oncall"}') || return 1
        revision=$(jq -er '.revision | select(length == 64)' <<< "$reply") || return 1
        jq -nc --arg revision "$revision" --arg request_id "$(printf '%064d' "$2")" \
            '{subject:"oncall",generation:7,$revision,$request_id}'
    }
    run job php-review-disable '{"subject":"oncall"}'
    [[ "$status" == 3 ]]
    disable=$(php_form disable 1)
    printf 'fastcgi_pass unix:/run/php/php8.4-fpm.sock;\n' > "$nginx_dir/sites-available/alpha.example.conf"
    run job php84-review-disable '{"subject":"oncall"}'
    [[ "$status" == 0 ]]
    jq -e '.sites == ["alpha.example"] and .revision == ""' <<< "$output"
    run job php84-review-stop '{"subject":"oncall"}'
    [[ "$status" == 0 ]]
    jq -e '.sites == ["alpha.example"] and .revision == ""' <<< "$output"
    run job php84-disable "$disable"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    : > "$nginx_dir/sites-available/alpha.example.conf"
    run job php84-enable "$disable"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run job php84-disable "$disable"
    [[ "$status" == 0 ]]
    jq -e '.action == "disable" and .state == "disabled" and .health == "active" and .boot == "disabled"' <<< "$output"
    enable=$(php_form enable 2)
    restart=$(php_form restart 3)
    run job php84-restart "$restart"
    [[ "$status" == 0 ]]
    jq -e '.action == "restart" and .state == "unconfirmed"' <<< "$output"
    run job php84-enable "$enable"
    [[ "$status" == 4 && "$(< "$tree/boot")" == disabled ]]
    run lemper_panel_service_acknowledge "$tree" "$(printf '%064d' 3)" php83
    [[ "$status" != 0 ]]
    lemper_panel_service_acknowledge "$tree" "$(printf '%064d' 3)" php84
    run job php84-enable "$enable"
    [[ "$status" == 0 ]]
    jq -e '.action == "enable" and .state == "enabled" and .health == "active" and .boot == "enabled"' <<< "$output"
    run job php84-enable "$enable"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 3 ]]
    lemper_panel_runtime_service_unit() { lemper_panel_php_unit 8.4; }
    run job php84-stop "$(php_form stop 4)"
    [[ "$status" == 0 ]]
    jq -e '.action=="stop" and .state=="unconfirmed"' <<< "$output"
    [[ -e "$state/$LEMPER_PANEL_INSTALLATION/php84/pending" ]]
}

fixture_site() {
    local domain="$1" file="$tree/etc/lemper/sites/$1.conf"
    printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=%s\nOWNER=daemon\nWEBROOT=/site\n' "$domain" > "$file"
    chmod 0600 "$file"
    touch "$nginx_dir/sites-available/$domain.conf"
    ln -s "../sites-available/$domain.conf" "$nginx_dir/sites-enabled/$domain.conf"
}

fixture_host() {
    lemper_panel_service_instance() {
        lemper_panel_root_file "$1/etc/lemper/installed/nginx" && [[ ! -s "$1/etc/lemper/installed/nginx" ]] || return 3
        printf '%s\n' "${fixture_instance:-active 96 unit-digest}"
    }
    lemper_panel_service_dump() {
        [[ ! -e "$tree/invalid" ]] || { echo 'private diagnostic' >&2; return 1; }
        cat -- "$nginx_dir/nginx.conf" "$nginx_dir/included"
    }
    lemper_panel_service_workers() { cat -- "$tree/workers"; }
    lemper_panel_service_signal() {
        echo reload >> "$tree/signals"
        [[ ! -e "$tree/fail" ]] || return 1
        [[ ! -e "$tree/retain" ]] || return 0
        echo '200:2' > "$tree/workers"
    }
}

job() { lemper_panel_service_job "$tree" "$lock" "$1" <<< "$2"; }
review() { job review '{"subject":"oncall"}'; }
submit() { job reload "$submission"; }

form() {
    revision=$(set -o pipefail; review | jq -er '.revision|select(length == 64)') && [[ "$revision" =~ ^[0-9a-f]{64}$ ]] || return 1
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" \
        '{subject:"oncall",generation:7,$revision,$request_id}')
}

replace_json() {
    local file="$1" filter="$2"
    jq "$filter" "$file" > "$file.next" && cat "$file.next" > "$file" && rm -- "$file.next"
}

modsec_fixture() {
    local etc="$tree/etc/modsecurity" share="$tree/usr/share"
    install -d "$etc/crs" "$nginx_dir/includes" "$share/nginx/modules-available" \
        "$share/nginx/docs/modsecurity" "$share/modsecurity-crs/rules" "$tree/usr/lib/nginx/modules"
    cat > "$etc/modsecurity.conf" <<'CONF'
# Generated by LEMPer Stack
Include /etc/modsecurity/crs/crs-setup.conf
Include /etc/modsecurity/lemper-tuning.conf
Include /usr/share/modsecurity-crs/rules/*.conf
SecUnicodeMapFile /usr/share/nginx/docs/modsecurity/unicode.mapping 20127
SecAuditLog /var/log/modsecurity/modsec_audit.log
CONF
    printf '%s\n' '# LEMPer ModSecurity tuning' 'SecRuleEngine DetectionOnly' \
        'SecAction "id:1000001,phase:1,nolog,pass,t:none,setvar:tx.paranoia_level=2"' > "$etc/lemper-tuning.conf"
    printf '%s\n' 'modsecurity on;' 'modsecurity_rules_file /etc/modsecurity/modsecurity.conf;' > "$nginx_dir/includes/modsec.conf"
    printf 'load_module modules/ngx_http_modsecurity_module.so;\n' > "$share/nginx/modules-available/mod-http-modsecurity.conf"
    touch "$etc/crs/crs-setup.conf" "$share/modsecurity-crs/rules/baseline.conf" \
        "$share/nginx/docs/modsecurity/unicode.mapping" "$tree/usr/lib/nginx/modules/ngx_http_modsecurity_module.so"
    cat > "$nginx_dir/nginx.conf" <<'CONF'
pid /run/nginx.pid;
include /usr/share/nginx/modules-available/mod-http-modsecurity.conf;
http {
    include /etc/nginx/includes/modsec.conf;
}
CONF
    fixture_host
    timeout() {
        if [[ "${4:-}" == dpkg-query && "${!#}" == libnginx-mod-http-modsecurity ]]; then
            printf 'install ok installed\t1.0.3-1build3\n'
        else
            command timeout "$@"
        fi
    }
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.modsec.enforce"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
}

modsec_site_fixture() {
    modsec_site="${1:-alpha.example}"
    local vhost="$nginx_dir/sites-available/$modsec_site.conf"
    modsec_fixture
    cat > "$vhost" <<CONF
server {
    listen 80;
    server_name $modsec_site;
    root /srv/$modsec_site;
    # include /etc/nginx/includes/modsec.conf;
}
server {
    listen 80;
    server_name $modsec_site;
    return 301 https://\$host\$request_uri;
}
CONF
    chmod 0644 "$vhost"
    # A native Nginx dump includes the selected vhost; the fixture mirrors that
    # so the transaction can distinguish the candidate from its baseline.
    lemper_panel_service_dump() {
        cat -- "$nginx_dir/nginx.conf" "$nginx_dir/included" "$nginx_dir/sites-available/$modsec_site.conf"
    }
    lemper_panel_service_signal() {
        echo reload >> "$tree/signals"
        printf '2%03d:2\n' "$(wc -l < "$tree/signals")" > "$tree/workers"
    }
}

modsec_site_grants() {
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.modsec.enroll","service.modsec.unenroll"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.modsec.enroll","service.modsec.unenroll"]'
}

@test "ModSecurity review binds the loaded policy and exact mode to its own grant and receipt" {
    local actor='{"subject":"oncall"}' offered submission jobs="$state/$LEMPER_PANEL_INSTALLATION"
    local profile="$tree/etc/modsecurity/lemper-tuning.conf" rule="$tree/usr/share/modsecurity-crs/rules/baseline.conf"
    modsec_fixture
    run job modsec-review-detect "$actor"
    [[ "$status" == 3 ]]
    sed -i '/include .*modsec.conf;/d' "$nginx_dir/nginx.conf"
    run job modsec-review-enforce "$actor"
    [[ "$status" == 0 ]] && jq -e '.waf_mode == "DetectionOnly" and .revision == ""' <<< "$output"
    printf 'include /etc/nginx/includes/modsec.conf;\n' >> "$nginx_dir/nginx.conf"
    offered=$(job modsec-review-enforce "$actor")
    jq -e '.validation == "valid" and .waf_mode == "DetectionOnly" and .action == "enforce"' <<< "$offered"
    submission=$(jq -c --arg request_id "$request_id" '{subject:"oncall",generation,revision,$request_id}' <<< "$offered")
    printf '# Changed by the host operator\n' >> "$rule"
    run job modsec-enforce "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    offered=$(job modsec-review-enforce "$actor")
    submission=$(jq -c --arg request_id "$request_id" '{subject:"oncall",generation,revision,$request_id}' <<< "$offered")
    cp -p -- "$profile" "$tree/before"
    run job modsec-enforce "$submission"
    [[ "$status" == 0 ]] && jq -e '.service == "modsec" and .state == "reloaded" and .action == "enforce"' <<< "$output"
    cmp -s "$tree/before" "$jobs/$request_id.modsec-before"
    cmp -s "$profile" <(sed 's/^SecRuleEngine DetectionOnly$/SecRuleEngine On/' "$tree/before")
    run job modsec-enforce "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 && ! -e "$jobs/pending" ]]
    run job modsec-review-enforce "$actor"
    [[ "$status" == 0 ]] && jq -e '.waf_mode == "On" and .revision == ""' <<< "$output"
}

@test "ModSecurity restores the prior policy on validation failure and shares the Nginx reload fence" {
    local actor='{"subject":"oncall"}' offered modsec_input jobs="$state/$LEMPER_PANEL_INSTALLATION"
    local profile="$tree/etc/modsecurity/lemper-tuning.conf"
    modsec_fixture
    lemper_panel_service_dump() {
        if [[ -f "$tree/reject-candidate" ]] && grep -Fxq 'SecRuleEngine On' "$profile"; then return 1; fi
        cat -- "$nginx_dir/nginx.conf" "$nginx_dir/included"
    }
    cp -p -- "$profile" "$tree/before"
    offered=$(job modsec-review-enforce "$actor")
    modsec_input=$(jq -c --arg request_id "$request_id" '{subject:"oncall",generation,revision,$request_id}' <<< "$offered")
    touch "$tree/reject-candidate"
    run job modsec-enforce "$modsec_input"
    [[ "$status" == 0 && ! -s "$tree/signals" && ! -e "$jobs/pending" ]]
    jq -e '.state == "reverted"' <<< "$output"
    cmp -s "$profile" "$tree/before"
    run job modsec-enforce "$modsec_input"
    [[ "$status" == 0 ]] && jq -e '.state == "reverted"' <<< "$output"

    rm -- "$tree/reject-candidate"
    touch "$tree/fail"
    request_id=$(printf '%064d' 3)
    offered=$(job modsec-review-enforce "$actor")
    modsec_input=$(jq -c --arg request_id "$request_id" '{subject:"oncall",generation,revision,$request_id}' <<< "$offered")
    run job modsec-enforce "$modsec_input"
    [[ "$status" == 0 && "$(<"$jobs/pending")" == "$request_id" && "$(wc -l < "$tree/signals")" == 1 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    cmp -s "$profile" "$tree/before"
    run job modsec-review-enforce "$actor"
    [[ "$status" == 0 ]] && jq -e '.pending and .revision == ""' <<< "$output"
    local modsec_id="$request_id"
    request_id=$(printf '%064d' 4)
    form
    run submit
    [[ "$status" == 4 && "$(wc -l < "$tree/signals")" == 1 ]]
    run lemper_panel_service_acknowledge "$tree" "$modsec_id"
    [[ "$status" == 0 && ! -e "$jobs/pending" && -f "$jobs/$modsec_id.modsec-before" ]]
}

@test "ModSecurity site scan accepts only the managed vhost shape and preserves unrelated bytes" {
    local file="$BATS_TEST_TMPDIR/vhost.conf" enrolled unenrolled insert
    cat > "$file" <<'CONF'
server {
    listen 80;
    server_name first.example;
    root /srv/first;
    include /etc/nginx/includes/common.conf;
}
server {
    listen 80;
    server_name first.example;
    return 301 https://$host$request_uri;
}
CONF
    run lemper_modsec_site_scan "$file" first.example
    [[ "$status" == 0 && "$output" == absent$'\t'* ]]
    insert="${output#*$'\t'}"
    [[ "$insert" == 3 ]]
    lemper_modsec_site_render "$file" enroll "$insert" > "$BATS_TEST_TMPDIR/enrolled.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/enrolled.conf" first.example
    [[ "$status" == 0 && "$output" == enrolled$'\t'* ]]
    lemper_modsec_site_render "$BATS_TEST_TMPDIR/enrolled.conf" unenroll 0 > "$BATS_TEST_TMPDIR/unenrolled.conf"
    cmp -s "$file" "$BATS_TEST_TMPDIR/unenrolled.conf"

    cp -- "$file" "$BATS_TEST_TMPDIR/extra.conf"
    printf 'server {\n    listen 80;\n    server_name first.example;\n}\n' >> "$BATS_TEST_TMPDIR/extra.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/extra.conf" first.example
    [[ "$status" != 0 ]]
    sed '0,/server_name first.example;/s//server_name other.example;/' "$file" > "$BATS_TEST_TMPDIR/wrong.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/wrong.conf" first.example
    [[ "$status" != 0 ]]
    sed '0,/server_name first.example;/s//server_name first.example other.example;/' "$file" > "$BATS_TEST_TMPDIR/multiple.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/multiple.conf" first.example
    [[ "$status" != 0 ]]
    sed '/return 301/i\    include /etc/nginx/includes/modsec.conf;' "$file" > "$BATS_TEST_TMPDIR/redirect.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/redirect.conf" first.example
    [[ "$status" != 0 ]]
    cp -- "$file" "$BATS_TEST_TMPDIR/braces.conf"
    printf 'server {\n' >> "$BATS_TEST_TMPDIR/braces.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/braces.conf" first.example
    [[ "$status" != 0 ]]
    sed 's/$/\r/' "$file" > "$BATS_TEST_TMPDIR/cr.conf"
    run lemper_modsec_site_scan "$BATS_TEST_TMPDIR/cr.conf" first.example
    [[ "$status" != 0 ]]
}

@test "ModSecurity site enrollment binds its grant and revision to one registered vhost" {
    local actor='{"subject":"oncall","site":"alpha.example"}' offered submission jobs="$state/$LEMPER_PANEL_INSTALLATION"
    local vhost="$nginx_dir/sites-available/alpha.example.conf"
    modsec_site_fixture
    run job modsec-review-enroll "$actor"
    [[ "$status" == 3 ]]
    modsec_site_grants
    run job modsec-review-enroll "$actor"
    [[ "$status" == 0 ]]
    jq -e '.service == "modsec" and .action == "enroll" and .sites == ["alpha.example"] and
        .enrollment == "absent" and .ownership == "verified" and .validation == "valid" and
        (.revision | test("^[0-9a-f]{64}$"))' <<< "$output"
    offered="$output"
    cp -p -- "$vhost" "$tree/site-before"
    submission=$(jq -c --arg request_id "$request_id" --arg site alpha.example \
        '{subject:"oncall",generation,revision,$request_id,$site}' <<< "$offered")
    printf '# changed after review\n' >> "$vhost"
    run job modsec-enroll "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    cp -p -- "$tree/site-before" "$vhost"
    offered=$(job modsec-review-enroll "$actor")
    submission=$(jq -c --arg request_id "$request_id" --arg site alpha.example \
        '{subject:"oncall",generation,revision,$request_id,$site}' <<< "$offered")
    run job modsec-enroll "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "modsec" and .action == "enroll" and .site == "alpha.example" and .state == "reloaded"' <<< "$output"
    grep -Fxq '    include /etc/nginx/includes/modsec.conf;' "$vhost"
    cmp -s "$tree/site-before" "$jobs/$request_id.modsec-site-before"
    [[ "$(wc -l < "$tree/signals")" == 1 ]]
    run job modsec-enroll "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    run job modsec-review-enroll "$actor"
    [[ "$status" == 0 ]] && jq -e '.enrollment == "enrolled" and .revision == ""' <<< "$output"
    run job modsec-review-enroll '{"subject":"oncall","site":"missing.example"}'
    [[ "$status" == 0 ]] && jq -e '.enrollment == "unknown" and .revision == ""' <<< "$output"
}

@test "ModSecurity site enrollment restores a rejected vhost and unenroll removes only its include" {
    local actor='{"subject":"oncall","site":"alpha.example"}' offered submission jobs="$state/$LEMPER_PANEL_INSTALLATION"
    local vhost="$nginx_dir/sites-available/alpha.example.conf"
    modsec_site_fixture
    modsec_site_grants
    cp -p -- "$vhost" "$tree/site-before"
    lemper_panel_service_dump() {
        local candidate="$nginx_dir/sites-available/$modsec_site.conf"
        [[ ! -e "$tree/invalid-current" ]] || return 1
        if [[ -e "$tree/reject-site" ]] && grep -Fxq '    include /etc/nginx/includes/modsec.conf;' "$candidate"; then
            return 1
        fi
        cat -- "$nginx_dir/nginx.conf" "$nginx_dir/included" "$candidate"
    }
    touch "$tree/invalid-current"
    run job modsec-review-enroll "$actor"
    [[ "$status" == 0 ]] && jq -e '.validation == "invalid" and .revision == ""' <<< "$output"
    rm -- "$tree/invalid-current"
    offered=$(job modsec-review-enroll "$actor")
    submission=$(jq -c --arg request_id "$request_id" --arg site alpha.example \
        '{subject:"oncall",generation,revision,$request_id,$site}' <<< "$offered")
    touch "$tree/reject-site"
    run job modsec-enroll "$submission"
    [[ "$status" == 0 && ! -s "$tree/signals" ]]
    jq -e '.state == "reverted" and .site == "alpha.example"' <<< "$output"
    cmp -s "$tree/site-before" "$vhost"
    [[ -f "$jobs/$request_id.modsec-site-before" ]]

    rm -- "$tree/reject-site"
    request_id=$(printf '%064d' 3)
    offered=$(job modsec-review-enroll "$actor")
    submission=$(jq -c --arg request_id "$request_id" --arg site alpha.example \
        '{subject:"oncall",generation,revision,$request_id,$site}' <<< "$offered")
    run job modsec-enroll "$submission"
    [[ "$status" == 0 ]] && jq -e '.state == "reloaded"' <<< "$output"
    grep -Fxq '    include /etc/nginx/includes/modsec.conf;' "$vhost"

    request_id=$(printf '%064d' 4)
    offered=$(job modsec-review-unenroll "$actor")
    jq -e '.action == "unenroll" and .enrollment == "enrolled" and .validation == "valid"' <<< "$offered"
    submission=$(jq -c --arg request_id "$request_id" --arg site alpha.example \
        '{subject:"oncall",generation,revision,$request_id,$site}' <<< "$offered")
    run job modsec-unenroll "$submission"
    [[ "$status" == 0 ]]
    jq -e '.action == "unenroll" and .site == "alpha.example" and .state == "reloaded"' <<< "$output"
    ! grep -Fxq '    include /etc/nginx/includes/modsec.conf;' "$vhost"
    grep -Fxq '    # include /etc/nginx/includes/modsec.conf;' "$vhost"
    [[ "$(wc -l < "$tree/signals")" == 2 ]]
    run job modsec-unenroll "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 2 ]]
}

@test "ModSecurity package installation accepts only new dependencies on the current Nginx ABI" {
    local changes changed
    lemper_load_module services/security/modsec_package
    changes='[
        {"name":"libnginx-mod-http-ndk","action":"install","candidate":"1:0.3.3-1","arch":"arm64"},
        {"name":"libnginx-mod-http-modsecurity","action":"install","candidate":"1.0.3-1","arch":"arm64"},
        {"name":"modsecurity-crs","action":"install","candidate":"3.3.5-2","arch":"all"}
    ]'
    run lemper_modsec_package_install_changes "$changes" 1.0.3-1 3.3.5-2 arm64
    [[ "$status" == 0 ]]
    changed=$(jq -c '. + [{name:"nginx",action:"install",candidate:"1.26.1",arch:"arm64"}]' <<< "$changes")
    run lemper_modsec_package_install_changes "$changed" 1.0.3-1 3.3.5-2 arm64
    [[ "$status" != 0 ]]
    changed=$(jq -c '.[0] = {name:"libmodsecurity3",action:"update",candidate:"3.0.12",arch:"arm64"}' <<< "$changes")
    run lemper_modsec_package_install_changes "$changed" 1.0.3-1 3.3.5-2 arm64
    [[ "$status" != 0 ]]
    run lemper_modsec_package_install_changes "$changes" 1.0.3-2 3.3.5-2 arm64
    [[ "$status" != 0 ]]
}

@test "ModSecurity package review distinguishes the shipped include from a host policy or disabled connector" {
    lemper_load_module services/security/modsec_package
    install -d "$tree/etc/modsecurity" "$nginx_dir/includes" "$nginx_dir/modules-enabled"
    cp -- "$base/etc/nginx/includes/modsec.conf" "$nginx_dir/includes/modsec.conf"
    run lemper_modsec_package_fresh_profile "$tree"
    [[ "$status" == 0 && "$output" =~ ^[a-f0-9]{64}$ ]]
    printf '# Existing host policy\n' > "$tree/etc/modsecurity/modsecurity.conf"
    run lemper_modsec_package_fresh_profile "$tree"
    [[ "$status" != 0 ]]
    grep -Fxq '# Existing host policy' "$tree/etc/modsecurity/modsecurity.conf"
    rm -- "$tree/etc/modsecurity/modsecurity.conf"
    ln -s /usr/share/nginx/modules-available/mod-http-modsecurity.conf \
        "$nginx_dir/modules-enabled/50-mod-http-modsecurity.conf.removed"
    run lemper_modsec_package_fresh_profile "$tree"
    [[ "$status" != 0 ]]
}

@test "ModSecurity update pins the current ABI and CRS major version" {
    local changes changed filter
    lemper_load_module services/security/modsec_package
    changes='[
        {"name":"libmodsecurity3t64","action":"update","installed":"3.0.12-1","candidate":"3.0.12-2","arch":"arm64"},
        {"name":"libnginx-mod-http-modsecurity","action":"update","installed":"1.0.3-1","candidate":"1.0.3-2","arch":"arm64"},
        {"name":"modsecurity-crs","action":"update","installed":"3.3.4-1","candidate":"3.3.5-2","arch":"all"}
    ]'
    run lemper_modsec_package_update_changes "$changes" libmodsecurity3t64 1.0.3-2 1.0.3-1 arm64
    [[ "$status" == 0 ]]
    for filter in '.[0].name="libmodsecurity3"' '.[0].action="install"' \
        '.[0].candidate="3.0.11-1"' '.[0].arch="amd64"' '.[2].candidate="4.0.0-1"' '.[1].name="nginx"'; do
        changed=$(jq -c "$filter" <<< "$changes")
        run lemper_modsec_package_update_changes "$changed" libmodsecurity3t64 1.0.3-2 1.0.3-1 arm64
        [[ "$status" != 0 ]]
    done
    changed=$(jq -c '.[2:]' <<< "$changes")
    run lemper_modsec_package_update_changes "$changed" libmodsecurity3t64 1.0.3-1 1.0.3-1 arm64
    [[ "$status" == 0 ]]
}

@test "ModSecurity CRS maintenance accepts a single same-major rules package update" {
    local installed=1:3.3.4-1 candidate=1:3.3.5-2 simulated outcome
    lemper_load_module services/security/modsec_package
    lemper_apt_transaction_simulate() {
        [[ "$*" == "arm64 --no-remove install --only-upgrade modsecurity-crs=$candidate" ]] &&
            printf '%s\n' "$simulated"
    }
    timeout() {
        [[ "$*" == '-k 1s 5s dpkg --audit' ]] || return 1
        if [[ -e "$tree/pending-dpkg" ]]; then printf 'A package needs configuration.\n'; fi
    }

    simulated='[{"name":"modsecurity-crs","action":"update","installed":"1:3.3.4-1","candidate":"1:3.3.5-2","arch":"all"}]'
    run lemper_modsec_package_simulate_crs_update arm64 "$candidate" "$installed"
    [[ "$status" == 0 ]]
    jq -e 'length == 1 and .[0].name == "modsecurity-crs"' <<< "$output"
    touch "$tree/pending-dpkg"
    run lemper_modsec_package_simulate_crs_update arm64 "$candidate" "$installed"
    [[ "$status" != 0 ]]
    rm -- "$tree/pending-dpkg"

    local stock_plan="$simulated"
    for outcome in '.[0].arch="arm64"' '.[0].installed="1:3.3.4-2"' '.[0].candidate="1:3.3.5-3"' \
        '. + [{name:"libmodsecurity3t64",action:"update",installed:"3.0.12-1",candidate:"3.0.12-2",arch:"arm64"}]'; do
        simulated=$(jq -c "$outcome" <<< "$stock_plan")
        run lemper_modsec_package_simulate_crs_update arm64 "$candidate" "$installed"
        [[ "$status" != 0 ]]
    done
    for candidate in 1:4.0.0-1 1:3.3.3-1; do
        simulated=$(jq -c --arg candidate "$candidate" '.[0].candidate=$candidate' <<< "$stock_plan")
        run lemper_modsec_package_simulate_crs_update arm64 "$candidate" "$installed"
        [[ "$status" != 0 ]]
    done
    candidate="$installed" simulated='[]'
    run lemper_modsec_package_simulate_crs_update arm64 "$candidate" "$installed"
    [[ "$status" == 0 && "$output" == '[]' ]]
}

@test "ModSecurity CRS maintenance detects local edits, additions, and missing packaged rules" {
    local rules="$tree/usr/share/modsecurity-crs/rules" manifest="$tree/var/lib/dpkg/info/modsecurity-crs.md5sums"
    lemper_load_module services/security/modsec_package
    install -d "$rules" "${manifest%/*}"
    printf '# Packaged rules fixture\n' > "$rules/example.conf"
    (cd "$tree" && md5sum usr/share/modsecurity-crs/rules/example.conf) > "$manifest"
    run lemper_modsec_package_stock_crs "$tree"
    [[ "$status" == 0 ]]

    touch "$rules/custom.conf"
    run lemper_modsec_package_stock_crs "$tree"
    [[ "$status" != 0 ]]
    rm -- "$rules/custom.conf"
    printf '# Local change\n' >> "$rules/example.conf"
    run lemper_modsec_package_stock_crs "$tree"
    [[ "$status" != 0 ]]
    mv -- "$rules/example.conf" "$rules/custom.conf"
    run lemper_modsec_package_stock_crs "$tree"
    [[ "$status" != 0 ]]
}

@test "ModSecurity removal checks nested active and saved configuration and permits the stock loader only" {
    local scratch="$BATS_TEST_TMPDIR/graph" share="$tree/usr/share/nginx" installed="$tree/var/lib/dpkg/info"
    local loader="$nginx_dir/modules-enabled/50-mod-http-modsecurity.conf" baseline
    local saved="$nginx_dir/sites-available/disabled.example.ssl-conf" nested="$nginx_dir/includes/fixture.conf"
    modsec_fixture
    lemper_load_module services/security/modsec_package
    install -d "$scratch" "$installed" "$nginx_dir/modules-enabled" "$nginx_dir/conf.d"
    ln -s /usr/share/nginx/modules-available/mod-http-modsecurity.conf "$loader"
    ln -s ../../lib/nginx/modules "$share/modules"
    touch "$tree/usr/lib/nginx/modules/ndk_http_module.so"
    printf 'load_module modules/ndk_http_module.so;\n' > "$nginx_dir/modules-enabled/10-ndk.conf"
    (cd "$tree" && md5sum usr/{lib/nginx/modules/ngx_http_modsecurity_module.so,share/nginx/modules-available/mod-http-modsecurity.conf}) \
        > "$installed/libnginx-mod-http-modsecurity.md5sums"
    cat > "$nginx_dir/nginx.conf" <<'CONF'
pid /run/nginx.pid;
include modules-enabled/*.conf;
http {
    include sites-enabled/*;
    include conf.d/*.conf;
}
CONF
    touch "$nginx_dir/sites-available/default"
    printf '# modsecurity on;\nserver { return 200 "modsecurity"; }\n' > "$saved"
    baseline=$(lemper_modsec_package_remove_dependencies "$tree" "$scratch")
    [[ "$baseline" =~ ^[a-f0-9]{64}$ ]]

    printf 'include includes/fixture.conf;\n' > "$nginx_dir/conf.d/active.conf"
    printf 'include includes/modsec.conf;\n' > "$nested"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 6 ]]
    rm -- "$nginx_dir/conf.d/active.conf"

    printf 'server { "include"\n"includes/fixture.conf"; }\n' >> "$saved"
    printf "'modsecurity_rules_file' /etc/modsecurity/modsecurity.conf;\n" > "$nested"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 6 ]]
    printf 'load_module modules/ngx_http_modsecurity_module.so;\n' > "$nested"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 6 ]]
    printf 'include /tmp/unverified/*.conf;\n' > "$nested"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 3 ]]

    printf '# modsecurity on;\nserver { return 200 "modsecurity"; }\n' > "$saved"
    printf 'include modules-enabled/50-mod-http-modsecurity.conf;\n' >> "$saved"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 6 ]]
    printf 'include modules-enabled/*;\n' > "$saved"
    run lemper_modsec_package_remove_dependencies "$tree" "$scratch"
    [[ "$status" == 6 ]]

    printf '# modsecurity on;\nserver { return 200 "modsecurity"; }\n' > "$saved"
    mv -- "$loader" "$loader.removed"
    rm -- "$share/modules-available/mod-http-modsecurity.conf"
    run lemper_panel_service_config_graph "$tree" "$scratch" --check-modsec
    [[ "$status" == 0 && "$output" == "$baseline" ]]
}

@test "ModSecurity removal requires one exact native package and a clean dpkg state" {
    local installed=1.0.3-1build3 changes rows
    lemper_load_module services/security/modsec_package
    lemper_load_module services/apt/component-transaction
    changes='[{"name":"libnginx-mod-http-modsecurity","action":"remove","installed":"1.0.3-1build3","candidate":"","arch":""}]'
    rows='[{"name":"libnginx-mod-http-modsecurity","arch":"arm64","status":"install ok installed","version":"1.0.3-1build3"}]'
    lemper_apt_transaction_simulate() { [[ "$*" == 'arm64 remove libnginx-mod-http-modsecurity' ]] && printf '%s\n' "$changes"; }
    lemper_apt_transaction_packages() { printf '%s\n' "$rows"; }
    timeout() {
        [[ "$*" == '-k 1s 5s dpkg --audit' ]] || return 1
        if [[ -e "$tree/pending-dpkg" ]]; then printf 'A package needs configuration.\n'; fi
    }

    run lemper_modsec_package_simulate_remove arm64 "$installed"
    [[ "$status" == 0 ]] && jq -e 'length == 1 and .[0].arch == "arm64"' <<< "$output"
    touch "$tree/pending-dpkg"
    run lemper_modsec_package_simulate_remove arm64 "$installed"
    [[ "$status" != 0 ]]
    rm -- "$tree/pending-dpkg"
    run lemper_modsec_package_simulate_remove arm64 1.0.3-1build2
    [[ "$status" != 0 ]]

    changes=$(jq -c '. + [{name:"nginx-extras",action:"remove",installed:"1.24.0-2",candidate:"",arch:""}]' <<< "$changes")
    rows=$(jq -c '. + [{name:"nginx-extras",arch:"arm64",status:"install ok installed",version:"1.24.0-2"}]' <<< "$rows")
    run lemper_modsec_package_simulate_remove arm64 "$installed"
    [[ "$status" != 0 ]]
}

@test "An unresolved ModSecurity package job fences panel Nginx reload and policy changes" {
    local job_dir="$state/$LEMPER_PANEL_INSTALLATION/modsec-packages"
    modsec_fixture
    form
    install -d -m 0700 "${job_dir%/*}" "$job_dir"
    printf '%s\n' "$request_id" > "$job_dir/pending"
    run submit
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run job modsec-review-enforce '{"subject":"oncall"}'
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
}

@test "Knot lifecycle binds the selected action to the committed zone set and fences uncertain operations" {
    local dns="$tree/etc/knot/lemper" domain=fixture.example zone hash review revision submission stop_review
    zone="$dns/zones/$domain"
    install -d "$dns/published" "$zone"
    touch "$tree/etc/lemper/installed/dns"
    printf 'server:\n    listen: 127.0.0.1@53\ninclude: "/etc/knot/lemper/published/*.conf"\n' > "$dns/knot.conf"
    lemper_panel_dns_service_package() { printf 'install ok installed\t3.2.6-1\tknot\n'; }
    lemper_panel_dns_service_verified() { :; }
    lemper_panel_dns_service_validate() { :; }
    lemper_panel_dns_service_change() { printf '%s\n' "$2" >> "$tree/signals"; }
    lemper_panel_dns_service_confirm() { [[ ! -e "$tree/fail" ]]; }
    lemper_panel_dns_service_unit() {
        printf '%s\n' Id=knot.service LoadState=loaded NeedDaemonReload=no MainPID=30 UnitFileState=enabled \
            ActiveState=active SubState=running InvocationID=00000000000000000000000000000001 \
            FragmentPath=/lib/systemd/system/knot.service DropInPaths=/etc/systemd/system/knot.service.d/lemper.conf
    }
    review='{"subject":"oncall"}'
    run job dns-review-reload "$review"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.dns.reload","service.dns.stop","service.dns.disable"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.dns.reload","service.dns.stop","service.dns.disable"]'
    stop_review=$(job dns-review-stop "$review")
    jq -e '.validation == "valid" and .sites == []' <<< "$stop_review"

    printf '%s. 60 IN SOA ns.%s. admin.%s. 42 60 60 60 60\n' "$domain" "$domain" "$domain" > "$zone/content"
    hash=$(sha256sum "$zone/content")
    hash="${hash%% *}"
    mv -- "$zone/content" "$zone/$hash.zone"
    printf '%s\n' "$hash" > "$zone/committed"
    printf 'zone:\n  - domain: %s\n    file: "/etc/knot/lemper/zones/%s/%s.zone"\n' "$domain" "$domain" "$hash" \
        > "$dns/published/$domain.conf"
    run job dns-review-stop "$review"
    [[ "$status" == 0 ]]
    jq -e '.revision == "" and .sites == ["fixture.example"]' <<< "$output"
    run job dns-review-disable "$review"
    [[ "$status" == 0 ]]
    jq -e '.revision == "" and .boot == "enabled" and .sites == ["fixture.example"]' <<< "$output"
    submission=$(jq -c --arg request_id "$request_id" '{subject:"oncall",$request_id,generation,revision}' <<< "$stop_review")
    run job dns-stop "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]

    run job dns-review-reload "$review"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg request_id "$request_id" --arg revision "$revision" '{subject:"oncall",$request_id,generation:7,$revision}')
    touch "$zone/pending"
    run job dns-reload "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    rm "$zone/pending"
    touch "$tree/fail"
    run job dns-reload "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "dns" and .action == "reload" and .state == "unconfirmed"' <<< "$output"
    run job dns-reload "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    lemper_panel_service_acknowledge "$tree" "$request_id" dns
    run job dns-review-reload "$review"
    jq -e '.pending == false and .validation == "valid"' <<< "$output"
}

@test "Knot boot reviews pin the boot state and confirm that the running invocation stays the same" {
    local dns="$tree/etc/knot/lemper" preview='{"subject":"oncall"}' revision disable enable next_id
    install -d "$dns/published"
    touch "$tree/etc/lemper/installed/dns"
    printf 'server:\n    listen: 127.0.0.1@53\ninclude: "/etc/knot/lemper/published/*.conf"\n' > "$dns/knot.conf"
    printf 'enabled\n' > "$tree/boot"
    printf '%032d\n' 1 > "$tree/invocation"

    lemper_panel_dns_service_package() { printf 'install ok installed\t3.2.6-1\tknot\n'; }
    lemper_panel_dns_service_verified() { :; }
    lemper_panel_dns_service_validate() { :; }
    lemper_panel_dns_service_unit() {
        printf '%s\n' Id=knot.service LoadState=loaded NeedDaemonReload=no MainPID=30 \
            ActiveState=active SubState=running "InvocationID=$(< "$tree/invocation")" "UnitFileState=$(< "$tree/boot")" \
            FragmentPath=/lib/systemd/system/knot.service DropInPaths=/etc/systemd/system/knot.service.d/lemper.conf
    }
    lemper_panel_dns_service_change() {
        printf '%s\n' "$2" >> "$tree/signals"
        printf '%sd\n' "$2" > "$tree/boot"
        if [[ -e "$tree/fail" ]]; then printf '%032d\n' 2 > "$tree/invocation"; fi
    }

    run job dns-review-disable "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.dns.enable","service.dns.disable"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.dns.enable","service.dns.disable"]'
    run job dns-review-disable "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er 'select(.boot == "enabled" and .validation == "valid") | .revision' <<< "$output")
    disable=$(jq -nc --arg request_id "$request_id" --arg revision "$revision" '{subject:"oncall",$request_id,generation:7,$revision}')
    printf 'enabled-runtime\n' > "$tree/boot"
    run job dns-disable "$disable"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    printf 'enabled\n' > "$tree/boot"
    run job dns-disable "$disable"
    [[ "$status" == 0 ]]
    jq -e '.action == "disable" and .state == "disabled" and .boot == "disabled" and .health == "active"' <<< "$output"
    run job dns-disable "$disable"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]

    next_id=$(printf '%064d' 42)
    run job dns-review-enable "$preview"
    revision=$(jq -er 'select(.boot == "disabled" and .validation == "valid") | .revision' <<< "$output")
    enable=$(jq -nc --arg request_id "$next_id" --arg revision "$revision" '{subject:"oncall",$request_id,generation:7,$revision}')
    touch "$tree/fail"
    run job dns-enable "$enable"
    [[ "$status" == 0 ]]
    jq -e '.action == "enable" and .state == "unconfirmed"' <<< "$output"
    run job dns-review-disable "$preview"
    jq -e '.pending and .revision == ""' <<< "$output"
    lemper_panel_service_acknowledge "$tree" "$next_id" dns
    run job dns-enable "$enable"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 2 ]]
    jq -e '.state == "unconfirmed" and .boot == "enabled"' <<< "$output"
}

@test "managed cache review binds the backend, pins protected settings, and verifies the replacement process" {
    local backend=redis config="$tree/etc/redis/redis.conf" auth=fixture-password-only preview='{"subject":"oncall"}'
    local request revision
    install -d "${config%/*}"
    touch "$tree/etc/lemper/installed/redis" "$tree/etc/lemper/installed/valkey"
    printf '%s\n' 'bind 127.0.0.1 -::1' 'protected-mode yes' 'port 6379' '# BEGIN LEMPer cache configuration' \
        "requirepass $auth" '# END LEMPer cache configuration' > "$config"
    chmod 0640 "$config"
    stat() {
        if [[ "$*" == "-c %G:%a -- $config" ]]; then echo redis:640; else command stat "$@"; fi
    }
    lemper_panel_runtime_service_package() { printf 'install ok installed\t7.2.0-1\t%s\n' "${1%-server}"; }
    lemper_panel_cache_service_proof() { :; }
    lemper_panel_runtime_service_unit() {
        local invocation=1 pid=10
        if [[ -s "$tree/signals" ]]; then invocation=2 pid=20; fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "MainPID=$pid" UnitFileState=enabled \
            ActiveState=active SubState=running "InvocationID=$(printf '%032d' "$invocation")" \
            "FragmentPath=/lib/systemd/system/$1" DropInPaths=
    }
    lemper_panel_runtime_service_change() { printf '%s:%s\n' "$2" "$3" >> "$tree/signals"; }
    lemper_panel_cache_service_probe() { [[ "$1:$2:$3" == "redis:20:$auth" ]]; }

    run job redis-review-restart "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.redis.restart","service.valkey.restart"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.redis.restart","service.valkey.restart"]'
    run job redis-review-restart "$preview"
    [[ "$status" == 0 && "$output" != *"$auth"* ]]
    revision=$(jq -er 'select(.service == "redis" and .validation == "valid") | .revision' <<< "$output")
    request=$(jq -nc --arg request_id "$request_id" --arg revision "$revision" '{subject:"oncall",$request_id,generation:7,$revision}')
    run job valkey-restart "$request"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    cp "$config" "$config.original"
    printf 'include /etc/redis/extra.conf\n' >> "$config"
    run job redis-restart "$request"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    cat "$config.original" > "$config"
    run job redis-restart "$request"
    [[ "$status" == 0 && "$output" != *"$auth"* && "$(< "$tree/signals")" == "$backend:restart" ]]
    jq -e '.action == "restart" and .state == "restarted" and .health == "active"' <<< "$output"
    run job redis-restart "$request"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "Memcached actions bind a managed socket profile and receipt to one exact instance" {
    local preview='{"subject":"oncall"}' instance reply revision request drop
    local state_root="$state/$LEMPER_PANEL_INSTALLATION"
    install -d "$tree/usr/bin" "$tree/usr/local/lib/lemper/memcached" "$tree/var/lib/dpkg/info" "$tree/etc/systemd/system"
    printf 'packaged fixture\n' > "$tree/usr/bin/memcached"
    (cd "$tree" && md5sum usr/bin/memcached > var/lib/dpkg/info/memcached.md5sums)
    cp "$base/etc/systemd/memcached@.service" "$tree/etc/systemd/system/"
    cp "$base/share/memcached/scripts/"{systemd-memcached-wrapper,config.bash} "$tree/usr/local/lib/lemper/memcached/"
    touch "$tree/etc/lemper/installed/memcached"
    for instance in memcache www-data; do
        drop="$tree/etc/systemd/system/memcached@$instance.service.d"
        install -d "$drop"
        cp "$base/etc/systemd/memcached-runtime.conf" "$drop/10-lemper-endpoints.conf"
        cp "$base/etc/memcached/$instance.conf" "$tree/etc/memcached_$instance.conf"
    done
    lemper_panel_runtime_service_package() { [[ "$1" == memcached ]] && printf 'install ok installed\t1.6.24-1\tmemcached\n'; }
    lemper_panel_runtime_service_unit() {
        local instance="${1#*@}" state=inactive sub=dead pid=0 invocation=0
        instance="${instance%.service}"
        if grep -Fxq "memcached-$instance:start" "$tree/signals"; then state=active sub=running pid=15 invocation=1; fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "MainPID=$pid" UnitFileState=enabled \
            "ActiveState=$state" "SubState=$sub" "InvocationID=$(printf '%032d' "$invocation")" \
            'FragmentPath=/etc/systemd/system/memcached@.service' \
            "DropInPaths=/etc/systemd/system/$1.d/10-lemper-endpoints.conf"
    }
    lemper_panel_runtime_service_change() { printf '%s:%s\n' "$2" "$3" >> "$tree/signals"; }
    lemper_panel_memcached_service_probe() { [[ "$1:$2" == www-data:15 ]]; }

    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.memcached-memcache.start","service.memcached-www-data.start"]'
    replace_json "$snapshot" '.grants[0].actions += ["service.memcached-memcache.start","service.memcached-www-data.start"]'
    reply=$(job memcached-memcache-review-start "$preview")
    revision=$(jq -er 'select(.service == "memcached-memcache" and .validation == "valid") | .revision' <<< "$reply")
    request=$(jq -nc --arg request_id "$request_id" --arg revision "$revision" '{subject:"oncall",generation:7,$revision,$request_id}')
    run job memcached-www-data-start "$request"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    printf '%s\n' '-p 11211' >> "$tree/etc/memcached_memcache.conf"
    run job memcached-memcache-start "$request"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    cp "$base/etc/memcached/memcache.conf" "$tree/etc/memcached_memcache.conf"
    run job memcached-memcache-start "$request"
    [[ "$status" == 0 && "$(< "$tree/signals")" == memcached-memcache:start ]]
    jq -e '.service == "memcached-memcache" and .state == "unconfirmed"' <<< "$output"
    [[ -f "$state_root/memcached-memcache/pending" ]]
    run lemper_panel_service_acknowledge "$tree" "$request_id" memcached-www-data
    [[ "$status" != 0 ]]

    reply=$(job memcached-www-data-review-start "$preview")
    revision=$(jq -er 'select(.service == "memcached-www-data" and .pending == false and .validation == "valid") | .revision' <<< "$reply")
    request=$(jq -c --arg revision "$revision" '.revision = $revision' <<< "$request")
    run job memcached-www-data-start "$request"
    [[ "$status" == 0 ]]
    jq -e '.service == "memcached-www-data" and .state == "started" and .health == "active"' <<< "$output"
    lemper_panel_service_acknowledge "$tree" "$request_id" memcached-memcache
    [[ ! -e "$state_root/memcached-memcache/pending" && -f "$state_root/memcached-memcache/$request_id.json" ]]
}

@test "review covers a sorted set of enabled registered sites and never returns native output" {
    fixture_host
    run review
    [[ "$status" == 0 && "$output" != *'private'* ]]
    jq -e '.validation == "valid" and .health == "active" and .generation == 7 and
        (.revision|test("^[a-f0-9]{64}$")) and .sites == ["alpha.example","bravo.example"]' <<< "$output"
    rm "$nginx_dir/sites-enabled/"*.conf
    run review
    [[ "$status" == 0 ]]
    jq -e '.sites == []' <<< "$output"
    local inactive
    lemper_panel_service_dump() { touch "$tree/tested"; return 1; }
    for inactive in stopped failed unknown; do
        fixture_instance="$inactive"
        run review
        [[ "$status" == 0 && ! -e "$tree/tested" ]]
        jq -e --arg health "$inactive" '.health == $health and .validation == "unchecked" and .revision == ""' <<< "$output"
    done
}

function mariadb_fixture() {
    local mysql="$tree/etc/mysql" unit=usr/lib/systemd/system/mariadb.service path
    install -d "$mysql/mariadb.conf.d" "$tree/etc/alternatives" "$tree/var/lib/"{mysql,dpkg/info} \
        "$tree/${unit%/*}" "$tree/usr/"{bin,sbin}
    ln -s usr/lib "$tree/lib"
    ln -s /etc/alternatives/my.cnf "$mysql/my.cnf"
    ln -s /etc/mysql/mariadb.cnf "$tree/etc/alternatives/my.cnf"
    printf '[client-server]\nsocket=/run/mysqld/mysqld.sock\n!includedir /etc/mysql/mariadb.conf.d/\n' > "$mysql/mariadb.cnf"
    printf '[mariadbd]\nbind-address=127.0.0.1\n' > "$mysql/mariadb.conf.d/50-server.cnf"
    printf '%s\n' '--socket=/run/mysqld/mysqld.sock' '--bind-address=127.0.0.1' > "$tree/mariadb-options"
    printf '[Service]\nUser=mysql\n' > "$tree/$unit"
    for path in usr/bin/{galera_recovery,my_print_defaults} usr/sbin/mariadbd etc/mysql/debian-start; do
        printf '#!/bin/bash\nexit 0\n' > "$tree/$path"
        chmod 0755 "$tree/$path"
    done
    (
        cd "$tree" || return 1
        md5sum "lib/systemd/system/${unit##*/}" usr/bin/galera_recovery > var/lib/dpkg/info/mariadb-server.md5sums
        md5sum usr/sbin/mariadbd > var/lib/dpkg/info/mariadb-server-core.md5sums
        md5sum usr/bin/my_print_defaults > var/lib/dpkg/info/mariadb-client-core.md5sums
    )
    lemper_panel_mariadb_service_options() { cat "$tree/mariadb-options"; }
    lemper_panel_mariadb_service_environment() { :; }
    lemper_panel_runtime_service_package() {
        local version=1:10.11.19-0+deb12u1
        if [[ "$1" == mariadb-client-core && -e "$tree/outdated-parser" ]]; then version=1:10.11.18-0+deb12u1; fi
        printf 'install ok installed\t%s\tmariadb\n' "$version"
    }
    lemper_panel_runtime_service_unit() {
        local invocation pid=0 active=inactive sub=dead
        invocation=$(wc -l < "$tree/signals")
        if ((invocation > 0)); then pid=$((47 + invocation)) active=active sub=running; fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "MainPID=$pid" UnitFileState=enabled \
            "ActiveState=$active" "SubState=$sub" "InvocationID=$(printf '%032d' "$invocation")" \
            "FragmentPath=/lib/systemd/system/$1" DropInPaths=
    }
    lemper_panel_runtime_service_change() {
        [[ "$2" == mariadb ]] && printf '%s\n' "$3" >> "$tree/signals"
    }
    lemper_panel_mariadb_service_probe() { [[ "$1" == 48 ]]; }
}

@test "MariaDB requires a current review of the packaged local instance and fences a failed readiness check" {
    mariadb_fixture
    local preview='{"subject":"oncall"}' revision submission
    local unit="$tree/usr/lib/systemd/system/mariadb.service" tuning="$tree/etc/mysql/mariadb.conf.d/99-tuning.cnf"
    run job mariadb-review-start "$preview"
    [[ "$status" == 3 ]]
    local grants='["service.mariadb.start","service.mariadb.restart"]'
    replace_json "$inputs/enrollments.json" ".resources[0].actions += $grants"
    replace_json "$snapshot" ".grants[0].actions += $grants"
    run job mariadb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "external" and .revision == ""' <<< "$output"

    touch "$tree/etc/lemper/installed/mariadb"
    cp "$unit" "$unit.original"
    printf 'changed\n' >> "$unit"
    run job mariadb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    mv "$unit.original" "$unit"
    touch "$tree/outdated-parser"
    run job mariadb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    rm "$tree/outdated-parser"

    run job mariadb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "mariadb" and .action == "start" and .health == "stopped" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    printf '[mariadbd]\nmax_connections=100\n' > "$tuning"
    run job mariadb-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    rm "$tuning"
    run job mariadb-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "mariadb" and .state == "started" and .health == "active"' <<< "$output"
    run job mariadb-start "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 1 ]]

    run job mariadb-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    request_id=$(printf '%064d' 3)
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    run job mariadb-restart "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 2 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    run job mariadb-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    run lemper_panel_service_acknowledge "$tree" "$request_id" mariadb
    [[ "$status" == 0 && ! -e "$state/$LEMPER_PANEL_INSTALLATION/mariadb/pending" ]]
    run job mariadb-restart "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 2 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
}

@test "MariaDB rejects writable options, extra includes and replicated profiles" {
    mariadb_fixture
    local conf="$tree/etc/mysql/mariadb.conf.d" legacy
    legacy="$conf/.lemper-inline-mariabackup.cnf"
    printf '[mariabackup]\npassword="synthetic-backup-secret"\n' > "$legacy"
    chmod 0600 "$legacy"
    touch "$tree/var/lib/mysql/multi-master.info"
    printf '!include /etc/mysql/mariadb.conf.d/.lemper-inline-mariabackup.cnf\n' >> "$tree/etc/mysql/mariadb.cnf"
    run lemper_panel_mariadb_service_config "$tree"
    [[ "$status" == 0 && "$output" =~ ^[a-f0-9]{64}$ ]]
    local stamp="$output"
    printf '[mariabackup]\npassword="rotated-synthetic-backup-secret"\n' > "$legacy"
    run lemper_panel_mariadb_service_config "$tree"
    [[ "$status" == 0 && "$output" =~ ^[a-f0-9]{64}$ && "$output" != "$stamp" ]]

    chmod 0664 "$conf/50-server.cnf"
    run lemper_panel_mariadb_service_config "$tree"
    [[ "$status" != 0 && -z "$output" ]]
    chmod 0644 "$conf/50-server.cnf"
    printf '!include /etc/mysql/debian.cnf\n' > "$conf/99-extra.cnf"
    run lemper_panel_mariadb_service_config "$tree"
    [[ "$status" != 0 && -z "$output" ]]
    rm "$conf/99-extra.cnf"

    printf 'fixture-channel\n' > "$tree/var/lib/mysql/multi-master.info"
    run lemper_panel_mariadb_service_config "$tree"
    [[ "$status" != 0 && -z "$output" ]]
    rm "$tree/var/lib/mysql/multi-master.info"
    local option
    for option in '--wsrep_on=ON' '--relay-log-info-file=replica.info' '--bind-address=0.0.0.0' '--socket=/tmp/mysql.sock'; do
        cp "$tree/mariadb-options" "$tree/mariadb-options.original"
        printf '%s\n' "$option" >> "$tree/mariadb-options"
        run lemper_panel_mariadb_service_config "$tree"
        [[ "$status" != 0 && -z "$output" ]]
        mv "$tree/mariadb-options.original" "$tree/mariadb-options"
    done
}

function postgres_fixture() {
    local conf="$tree/etc/postgresql/16/main" cluster_data="$tree/var/lib/postgresql/16/main" path
    local unit=usr/lib/systemd/system/postgresql@.service
    local uid gid
    uid=$(id -u daemon)
    gid=$(id -g daemon)
    install -d -m 0755 "$conf/conf.d" "$tree/${unit%/*}" "$tree/usr/bin" "$tree/usr/share/perl5" \
        "$tree/usr/lib/postgresql/16/bin" "$tree/var/lib/dpkg/info"
    install -d -m 0700 -o "$uid" -g "$gid" "$cluster_data"
    ln -s usr/lib "$tree/lib"
    cat > "$conf/postgresql.conf" <<'OPTIONS'
data_directory = '/var/lib/postgresql/16/main'
hba_file = '/etc/postgresql/16/main/pg_hba.conf'
ident_file = '/etc/postgresql/16/main/pg_ident.conf'
external_pid_file = '/var/run/postgresql/16-main.pid'
port = 5432
unix_socket_directories = '/var/run/postgresql'
include_dir = 'conf.d'
OPTIONS
    printf 'local all all peer\n' > "$conf/pg_hba.conf"
    printf 'auto\n' > "$conf/start.conf"
    printf "pg_ctl_options = ''\n" > "$conf/pg_ctl.conf"
    touch "$conf/pg_ident.conf" "$conf/environment"
    printf '16\n' > "$cluster_data/PG_VERSION"
    printf 'port = 5544\n' > "$cluster_data/postgresql.auto.conf"
    chown "$uid:$gid" "$cluster_data/PG_VERSION" "$cluster_data/postgresql.auto.conf"
    printf '[Service]\nType=forking\n' > "$tree/$unit"
    for path in usr/bin/{pg_conftool,pg_ctlcluster} usr/lib/postgresql/16/bin/{postgres,pg_ctl}; do
        printf '#!/bin/bash\nexit 0\n' > "$tree/$path"
        chmod 0755 "$tree/$path"
    done
    touch "$tree/usr/share/perl5/PgCommon.pm"
    (
        cd "$tree" || return 1
        md5sum "lib/systemd/system/${unit##*/}" usr/bin/{pg_conftool,pg_ctlcluster} > var/lib/dpkg/info/postgresql-common.md5sums
        md5sum usr/share/perl5/PgCommon.pm > var/lib/dpkg/info/postgresql-client-common.md5sums
        md5sum usr/lib/postgresql/16/bin/{postgres,pg_ctl} > var/lib/dpkg/info/postgresql-16.md5sums
    )
    lemper_panel_postgres_account() { printf 'postgres:x:%s:%s::/var/lib/postgresql:/bin/bash\n' "$(id -u daemon)" "$(id -g daemon)"; }
    lemper_panel_postgres_service_environment() { :; }
    lemper_panel_postgres_service_options() {
        if [[ -e "$tree/change-during-review" && "${2##*/}" == postgresql.conf ]]; then
            printf 'max_connections = 150\n' > "$tree/etc/postgresql/16/main/conf.d/99-late.conf"
        fi
        awk '/^[a-z_]+ = / && $1 !~ /^include/ {print}' "$2"
    }
    lemper_panel_runtime_service_package() {
        case "$1" in
            postgresql-16) printf 'install ok installed\t16.15-1.pgdg24.04+1\tpostgresql-16\n' ;;
            postgresql-common|postgresql-client-common) printf 'install ok installed\t257build1.1\tpostgresql-common\n' ;;
        esac
    }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == postgresql@16-main.service ]] || return 1
        local invocation pid=0 active=inactive sub=dead
        invocation=$(wc -l < "$tree/signals")
        if ((invocation > 0)); then pid=$((70 + invocation)) active=active sub=running; fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "MainPID=$pid" UnitFileState=enabled-runtime \
            "ActiveState=$active" "SubState=$sub" "InvocationID=$(printf '%032d' "$invocation")" \
            FragmentPath=/lib/systemd/system/postgresql@.service DropInPaths=
    }
    lemper_panel_runtime_service_change() {
        [[ "$2:$4" == postgres:16 ]] && printf '%s\n' "$3" >> "$tree/signals"
    }
    lemper_panel_postgres_service_probe() { [[ "$1:$2" == 71:5544 ]]; }
}

@test "PostgreSQL binds reviewed operations to one managed main cluster and its effective port" {
    postgres_fixture
    local preview='{"subject":"oncall"}' grants='["service.postgres.start","service.postgres.restart"]' revision submission
    local config="$tree/etc/postgresql/16/main/conf.d/98-tuning.conf" receipt
    run job postgres-review-start "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" ".resources[0].actions += $grants"
    replace_json "$snapshot" ".grants[0].actions += $grants"
    run job postgres-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "external" and .revision == ""' <<< "$output"

    touch "$tree/etc/lemper/installed/postgres"
    run job postgres-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "postgres" and .health == "stopped" and .ownership == "verified" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    mkdir "$tree/etc/postgresql/16/analytics"
    run job postgres-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    rmdir "$tree/etc/postgresql/16/analytics"

    printf 'max_connections = 150\n' > "$config"
    run job postgres-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    rm "$config"
    run job postgres-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "postgres" and .state == "started" and .health == "active"' <<< "$output"
    run job postgres-start "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 1 ]]

    run job postgres-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    request_id=$(printf '%064d' 3)
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    run job postgres-restart "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    receipt="$state/$LEMPER_PANEL_INSTALLATION/postgres"
    [[ "$(<"$receipt/pending")" == "$request_id" ]]
    run lemper_panel_service_acknowledge "$tree" "$request_id" postgres
    [[ "$status" == 0 && ! -e "$receipt/pending" ]]
    run job postgres-restart "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 2 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
}

function postgres_fixture_identity() {
    local cluster_data="$tree/var/lib/postgresql/16/$1" control="$tree/usr/lib/postgresql/16/bin/pg_controldata"
    local uid gid
    uid=$(id -u daemon)
    gid=$(id -g daemon)
    install -d -m 0700 -o "$uid" -g "$gid" "$cluster_data/global"
    printf '7393844248492725181\n' > "$cluster_data/global/pg_control"
    chown "$uid:$gid" "$cluster_data/global/pg_control"
    cat > "$control" <<'CONTROL'
#!/bin/bash
IFS= read -r identifier < "$1/global/pg_control" || exit 1
printf 'Database system identifier: %s\n' "$identifier"
CONTROL
    chmod 0755 "$control"
    (cd "$tree" && md5sum usr/lib/postgresql/16/bin/pg_controldata >> var/lib/dpkg/info/postgresql-16.md5sums)
}

@test "An explicitly registered PostgreSQL cluster is isolated from its sibling and from a same-name replacement" {
    postgres_fixture
    local conf="$tree/etc/postgresql/16/analytics" cluster_data="$tree/var/lib/postgresql/16/analytics"
    local preview='{"subject":"oncall"}' revision submission
    cp -a "$tree/etc/postgresql/16/main" "$conf"
    cp -a "$tree/var/lib/postgresql/16/main" "$cluster_data"
    sed -i 's|16/main|16/analytics|g; s|16-main.pid|16-analytics.pid|' "$conf/postgresql.conf"
    postgres_fixture_identity analytics
    lemper_panel_runtime_service_unit() {
        [[ "$1" == postgresql@16-analytics.service ]] || return 1
        if [[ -s "$tree/signals" ]]; then
            printf 'ActiveState=active\nSubState=running\nMainPID=71\nInvocationID=%032d\n' 1
        else
            printf 'ActiveState=inactive\nSubState=dead\nMainPID=0\nInvocationID=\n'
        fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no UnitFileState=enabled-runtime \
            FragmentPath=/lib/systemd/system/postgresql@.service DropInPaths=
    }
    lemper_panel_runtime_service_change() {
        [[ "$2:$3" == postgres-16-analytics:start ]] && printf '%s\n' "$2" >> "$tree/signals"
    }
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.postgres-16-analytics.start"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    run job postgres-16-main-review-start "$preview"
    [[ "$status" == 3 ]]
    run job postgres-16-analytics-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "external" and .revision == ""' <<< "$output"

    run lemper_panel_postgres_register_cluster "$tree" 16 analytics false
    [[ "$status" == 0 ]]
    run job postgres-16-analytics-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "verified" and .validation == "valid" and .health == "stopped"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    local legacy="$state/$LEMPER_PANEL_INSTALLATION/postgres"
    install -d -m 0700 "${legacy%/*}" "$legacy"
    touch "$legacy/pending"
    run job postgres-16-analytics-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e --arg revision "$revision" '(.pending | not) and .revision == $revision' <<< "$output"
    rm "$legacy/pending"

    mv "$cluster_data" "$cluster_data.previous"
    cp -a "$cluster_data.previous" "$cluster_data"
    run job postgres-16-analytics-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    run lemper_panel_postgres_register_cluster "$tree" 16 analytics false
    [[ "$status" != 0 ]]
    run lemper_panel_postgres_register_cluster "$tree" 16 analytics true
    [[ "$status" == 0 ]]
    run job postgres-16-analytics-review-start "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job postgres-16-analytics-start "$submission"
    [[ "$status" == 0 && "$(<"$tree/signals")" == postgres-16-analytics ]]
    jq -e '.service == "postgres-16-analytics" and .state == "started" and .health == "active"' <<< "$output"
    run job postgres-16-analytics-start "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 1 ]]
    local receipt_dir="${legacy%/*}/postgres-16-analytics"
    printf '%s\n' "$request_id" > "$receipt_dir/pending"
    chmod 0600 "$receipt_dir/pending"
    run lemper_panel_service_acknowledge "$tree" "$request_id" postgres-16-analytics
    [[ "$status" == 0 && ! -e "$receipt_dir/pending" ]]
    mv "$cluster_data" "$cluster_data.replacement"
    mv "$cluster_data.previous" "$cluster_data"
    run lemper_panel_postgres_register_cluster "$tree" 16 analytics true
    [[ "$status" == 0 ]]
    run job postgres-16-analytics-start "$submission"
    [[ "$status" == 4 && $(wc -l < "$tree/signals") == 1 ]]
}

@test "PostgreSQL stop and boot deactivation require fresh complete workload and client checks" {
    postgres_fixture
    postgres_fixture_identity main
    local preview='{"subject":"oncall"}' revision submission old_start="$tree/etc/postgresql/16/main/start.conf"
    local pg_unit=postgresql@16-main.service template="$tree/usr/lib/systemd/system/postgresql@.service"
    local wanted="$tree/run/systemd/generator/postgresql.service.wants/$pg_unit"
    local enabled="$tree/etc/systemd/system/multi-user.target.wants/$pg_unit"
    local receipt_dir="$state/$LEMPER_PANEL_INSTALLATION/postgres-16-main"
    install -d "${wanted%/*}" "${enabled%/*}"
    ln -s "$template" "$wanted"
    ln -s "$template" "$enabled"
    printf '# Policy note\n  auto  # stock mode\n' > "$old_start"
    touch "$tree/pg-active"
    lemper_panel_runtime_service_unit() {
        local state_file=disabled
        [[ "$1" == "$pg_unit" ]] || return 1
        if [[ -L "$enabled" ]]; then state_file=enabled
        elif [[ -L "$wanted" ]]; then state_file='enabled-runtime'; fi
        if [[ -e "$tree/pg-active" ]]; then
            printf 'ActiveState=active\nSubState=running\nMainPID=71\nInvocationID=%032d\n' 1
        else
            printf 'ActiveState=inactive\nSubState=dead\nMainPID=0\nInvocationID=\n'
        fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "UnitFileState=$state_file" \
            FragmentPath=/lib/systemd/system/postgresql@.service DropInPaths=
    }
    lemper_panel_postgres_unit_dependencies() {
        [[ "$1" == "$pg_unit" ]] || return 1
        if [[ -e "$tree/pg-dependant" ]]; then return 4; fi
    }
    lemper_panel_postgres_clients_idle() {
        [[ "$1:$2" == 71:5544 ]] || return 1
        if [[ -e "$tree/pg-client" ]]; then return 4; fi
    }
    lemper_panel_runtime_service_change() {
        [[ "$2:$3:$4" == postgres-16-main:stop:16 ]] &&
            printf 'stop\n' >> "$tree/signals" && rm -- "$tree/pg-active"
    }
    lemper_panel_postgres_disable_boot() {
        [[ "$1" == "$pg_unit" && "$2" =~ ^enabled(-runtime)?$ ]] &&
            lemper_panel_postgres_write_start "$3" "$4" "$5" "$6/start.before" &&
            rm -f -- "$wanted" "$enabled" && printf 'disable\n' >> "$tree/signals"
    }
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.postgres-16-main.stop","service.postgres-16-main.disable"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    lemper_panel_postgres_register_cluster "$tree" 16 main false
    run job postgres-16-main-review-stop "$preview"
    [[ "$status" == 0 ]]
    jq -e '.impact.inventory == "absent" and .revision == ""' <<< "$output"
    lemper_panel_postgres_workload_command "$tree" set 16 main site:alpha.example
    run job postgres-16-main-review-disable "$preview"
    [[ "$status" == 0 ]]
    jq -e '.impact.inventory == "incomplete" and .impact.bindings == ["site:alpha.example"] and .revision == ""' <<< "$output"
    run lemper_panel_postgres_workload_command "$tree" set 16 main --complete site:unregistered.example
    [[ "$status" != 0 && ! -s "$tree/signals" ]]
    lemper_panel_postgres_workload_command "$tree" set 16 main --complete
    touch "$tree/pg-dependant"
    run job postgres-16-main-review-stop "$preview"
    [[ "$status" == 0 ]]
    jq -e '.impact.links == "blocked" and .revision == ""' <<< "$output"
    rm "$tree/pg-dependant"
    touch "$tree/pg-client"
    run job postgres-16-main-review-disable "$preview"
    [[ "$status" == 0 ]]
    jq -e '.impact.clients == "busy" and .revision == ""' <<< "$output"
    rm "$tree/pg-client"
    run job postgres-16-main-review-stop "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    lemper_panel_postgres_workload_command "$tree" set 16 main --complete external:backup
    lemper_panel_postgres_workload_command "$tree" set 16 main --complete
    run job postgres-16-main-stop "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]

    cp -- "$old_start" "$tree/start.backup"
    run job postgres-16-main-review-disable "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er 'select(.boot == "enabled" and .impact.clients == "idle") | .revision | select(length == 64)' <<< "$output")
    submission=$(jq -c --arg revision "$revision" '.revision = $revision' <<< "$submission")
    run job postgres-16-main-disable "$submission"
    [[ "$status" == 0 && -e "$tree/pg-active" && ! -L "$wanted" && ! -L "$enabled" ]]
    jq -e '.state == "disabled" and .boot == "disabled" and .health == "active"' <<< "$output"
    cmp -- "$tree/start.backup" "$receipt_dir/$request_id.start.conf"
    [[ "$(stat -c '%a' -- "$receipt_dir/$request_id.start.conf")" == 600 ]]
    grep -Fx '  manual  # stock mode' "$old_start"
    run job postgres-16-main-disable "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    jq -e '.state == "disabled" and .boot == "disabled"' <<< "$output"

    run job postgres-16-main-review-stop "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -c --arg revision "$revision" --arg request_id "$(printf '%064d' 3)" \
        '. + {$revision,$request_id}' <<< "$submission")
    run job postgres-16-main-stop "$submission"
    [[ "$status" == 0 && ! -e "$tree/pg-active" && "$(wc -l < "$tree/signals")" == 2 ]]
    jq -e '.state == "stopped" and .health == "stopped"' <<< "$output"

    cp -- "$tree/start.backup" "$old_start"
    ln -s "$template" "$wanted"
    local runtime_link="$tree/run/systemd/system/multi-user.target.wants/$pg_unit"
    install -d "${runtime_link%/*}"
    ln -s "$template" "$runtime_link"
    run job postgres-16-main-review-disable "$preview"
    [[ "$status" == 0 ]]
    jq -e '.boot == "enabled" and .validation == "invalid" and .revision == ""' <<< "$output"
    rm -- "$runtime_link"
    run job postgres-16-main-review-disable "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er 'select(.boot == "enabled" and .health == "stopped") | .revision | select(length == 64)' <<< "$output")
    submission=$(jq -c --arg revision "$revision" --arg request_id "$(printf '%064d' 4)" \
        '. + {$revision,$request_id}' <<< "$submission")
    run job postgres-16-main-disable "$submission"
    [[ "$status" == 0 && ! -e "$tree/pg-active" && ! -L "$wanted" ]]
    jq -e '.state == "disabled" and .boot == "disabled" and .health == "stopped"' <<< "$output"
}

@test "Package status never counts a polling gap as interrupted runtime" {
    local record
    record=$(jq -nc --argjson created "$((EPOCHSECONDS - 10323))" \
        '{service:"crowdsec",action:"install",request:{request_id:"fixture"},created_at:$created,state:"running",phase:"applying"}')
    lemper_panel_package_unit_live() { return 2; }
    run lemper_panel_package_result "$record" /fixture crowdsec
    [[ "$status" != 0 ]]
    lemper_panel_package_unit_live() { return 1; }
    lemper_panel_package_receipt() { echo "$record"; }
    run lemper_panel_package_result "$record" /fixture crowdsec
    [[ "$status" == 0 ]]
    jq -e '.state=="interrupted" and .elapsed_seconds==null and .phase==null' <<< "$output"
    record=$(jq -c '.state="succeeded" | .finished_at=(.created_at+48)' <<< "$record")
    run lemper_panel_package_result "$record" /fixture crowdsec
    jq -e '.state=="succeeded" and .elapsed_seconds==48' <<< "$output"
}

@test "Restic package jobs recheck queued reviews and expose durable receipts without the mutation lock" {
    local preview='{"subject":"oncall"}' submission revision status_request receipt fd
    local adapter=/opt/lemper/current/scripts/panel_service_job.sh
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.restic.install"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    printf '0.16.1\n' > "$tree/candidate"
    package_fixture_review() {
        [[ "$1:$2" == "$tree:install" ]] || return 1
        jq -ncS --arg candidate "$(<"$tree/candidate")" --arg sha "$(printf '%064d' 5)" \
            '{distro:"ubuntu", release:"24.04", arch:"arm64", installed:"", $candidate, reason:"ready",owner:"unmarked",$sha}'
    }
    lemper_panel_package_launch() {
        [[ "$1" == "$adapter" && -s "$state/$LEMPER_PANEL_INSTALLATION/restic-packages/$2.json" ]] &&
            printf '%s\n' "$2" >> "$tree/signals"
    }
    lemper_component_apply() {
        if [[ "$1:$2" == package-review:restic ]]; then package_fixture_review "$3" "$4"; return; fi
        lemper_package_phase applying
        local receipt_file="$state_dir/$request_id.json"
        jq -e '.state == "running" and .phase == "applying"' "$receipt_file" >/dev/null || return 1
        lemper_panel_package_result "$(cat "$receipt_file")" "$receipt_file" restic > "$tree/progress" || return 1
        [[ "$1:$2:$3" == package:restic:install && -d "$5" ]] &&
            jq -e '.candidate == "0.16.2"' <<< "$4" >/dev/null &&
            printf '%s\n' applied >> "$tree/transactions"
    }
    lemper_panel_package_unit_live() { [[ ! -e "$tree/exited" ]]; }
    package_job() { lemper_panel_package_job "$tree" "$lock" "$1" "$adapter" <<< "$2"; }

    run package_job restic-install-status '{"subject":"oncall","request_id":""}'
    [[ "$status" == 6 ]]
    run package_job restic-review-install "$preview"
    [[ "$status" == 0 ]]
    jq -e '.package == {distro:"ubuntu",release:"24.04",arch:"arm64",installed:"",candidate:"0.16.1",reason:"ready"}' <<< "$output"
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    status_request='{"subject":"oncall","request_id":""}'
    run package_job restic-install "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "queued" and .health == "unknown"' <<< "$output"
    receipt="$state/$LEMPER_PANEL_INSTALLATION/restic-packages/$request_id.json"
    local state_dir="${receipt%/*}"
    [[ "$(stat -c '%a' "$receipt")" == 600 ]]
    exec {fd}>>"$lock"
    flock -n "$fd"
    run package_job restic-install-status "$status_request"
    [[ "$status" == 0 ]]
    jq -e --arg id "$request_id" '.request_id == $id and .state == "queued"' <<< "$output"
    run package_job restic-install "$submission"
    [[ "$status" == 5 ]]
    flock -u "$fd"
    exec {fd}>&-

    printf '0.16.2\n' > "$tree/candidate"
    lemper_panel_refresh_after_job() {
        [[ "$1" == "$tree" ]] && flock -n "$lock" true && flock -n "$tree/run/lemper-panel-inventory" true &&
            printf 'refresh\n' >> "$tree/publications"
        return 1
    }
    logger() { printf '%s\n' "$*" >> "$tree/messages"; }
    run lemper_panel_package_worker "$tree" "$lock" "$request_id" restic "$tree"
    [[ ! -e "$tree/publications" && ! -e "$tree/messages" ]]
    [[ "$status" == 0 && ! -e "$tree/transactions" && ! -e "${receipt%/*}/pending" ]]
    run package_job restic-install "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    jq -e '.state == "rejected"' <<< "$output"

    run package_job restic-review-install "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    request_id=$(printf '%064d' 3)
    submission=$(jq -c --arg revision "$revision" --arg request_id "$request_id" '. + {$revision,$request_id}' <<< "$submission")
    run package_job restic-install "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 2 ]]
    run lemper_panel_package_operator "$tree" acknowledge "$request_id"
    [[ "$status" != 0 ]]
    run lemper_panel_package_worker "$tree" "$lock" "$request_id" restic "$tree"
    [[ "$status" == 0 && "$(<"$tree/transactions")" == applied ]]
    jq -e '.phase == "applying" and .state == "running" and (.elapsed_seconds | type == "number")' "$tree/progress"
    [[ "$(<"$tree/publications")" == refresh && -s "$tree/messages" ]]
    run package_job restic-install-status "$status_request"
    [[ "$status" == 0 ]]
    jq -e --arg id "$request_id" '.state == "succeeded" and .health == "active" and .request_id == $id' <<< "$output"
    run package_job restic-update-status "$status_request"
    [[ "$status" == 3 ]]
    run package_job restic-install "$submission"
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 2 ]]

    run package_job restic-review-install "$preview"
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    request_id=$(printf '%064d' 4)
    submission=$(jq -c --arg revision "$revision" --arg request_id "$request_id" '. + {$revision,$request_id}' <<< "$submission")
    run package_job restic-install "$submission"
    [[ "$status" == 0 ]]
    lemper_component_apply() { [[ "$1:$2" == package-review:restic ]] && package_fixture_review "$3" "$4"; }
    run lemper_panel_package_worker "$tree" "$lock" "$request_id"
    [[ "$status" != 0 && -f "${receipt%/*}/pending" ]]
    run lemper_panel_package_operator "$tree" show "$request_id"
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    touch "$tree/exited"
    run lemper_panel_package_operator "$tree" acknowledge "$request_id"
    [[ "$status" == 0 && ! -e "${receipt%/*}/pending" ]]
}

@test "Bun submission and worker reuse the approved release without fetching metadata again" {
    local preview='{"subject":"oncall"}' submission revision fixture_checksum job_dir
    local adapter=/opt/lemper/current/scripts/panel_service_job.sh
    fixture_checksum=$(printf '%064d' 5)
    job_dir="$state/$LEMPER_PANEL_INSTALLATION/bun-packages"
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.bun.install"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    lemper_component_apply() {
        case "$1:$2" in
            package-review:bun)
                [[ "$3:$4" == "$tree:install" ]] || return 1
                if [[ $# == 4 ]]; then
                    [[ ! -e "$tree/upstream-unavailable" ]] || return 1
                else
                    [[ "$#:$5:$6" == "6:1.4.5:$fixture_checksum" ]] || return 1
                fi
                jq -ncS --arg checksum "$fixture_checksum" '{distro:"ubuntu",release:"24.04",arch:"arm64",
                    installed:"",candidate:"1.4.5",archive:"bun-linux-aarch64.zip",$checksum,
                    selection:"latest",owner:"",reason:"ready"}' ;;
            package:bun)
                [[ "$3" == install && -d "$5" ]] && jq -e --arg checksum "$fixture_checksum" \
                    '.candidate == "1.4.5" and .checksum == $checksum' <<< "$4" >/dev/null &&
                    printf '%s\n' applied >> "$tree/transactions" ;;
            *) return 1 ;;
        esac
    }
    lemper_panel_package_launch() { [[ "$1:$3" == "$adapter:bun" && -s "$job_dir/$2.json" ]]; }
    package_job() { lemper_panel_package_job "$tree" "$lock" "$1" "$adapter" <<< "$2"; }

    run package_job bun-review-install "$preview"
    [[ "$status" == 0 && "$(stat -c '%a' -- "$job_dir/last-install-oncall-review")" == 600 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    touch "$tree/upstream-unavailable"
    run package_job bun-install "$(jq -c --arg wrong "$(printf '%064d' 9)" '.revision=$wrong' <<< "$submission")"
    [[ "$status" == 4 && ! -e "$job_dir/pending" ]]
    run package_job bun-install "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "queued"' <<< "$output"
    rm -- "$job_dir/last-install-oncall-review"
    run lemper_panel_package_worker "$tree" "$lock" "$request_id" bun
    [[ "$status" == 0 && "$(<"$tree/transactions")" == applied ]]
    jq -e --arg checksum "$fixture_checksum" '.state == "succeeded" and .reviewed.checksum == $checksum' "$job_dir/$request_id.json"
}

@test "Reviewed APT simulations refuse changes to other packages" {
    lemper_load_module services/apt/component-package
    timeout() { cat "$tree/apt-plan"; }
    printf 'Inst restic (0.16.4 repo [arm64])\nConf restic (0.16.4 repo [arm64])\n' > "$tree/apt-plan"
    run lemper_apt_component_simulate restic install 0.16.4 arm64
    [[ "$status" == 0 ]]
    printf 'Conf dpkg (1.22 repo [arm64])\n' >> "$tree/apt-plan"
    run lemper_apt_component_simulate restic install 0.16.4 arm64
    [[ "$status" != 0 ]]
    printf 'Remv quota [4.06-1build6]\nRemv quota-client [1]\n' > "$tree/apt-plan"
    run lemper_apt_component_simulate quota remove '' arm64
    [[ "$status" != 0 ]]
}

@test "Quota removal requires current authority and rechecks hosting, filesystem and RPC quota usage" {
    local preview='{"subject":"oncall"}' submission revision
    local adapter=/opt/lemper/current/scripts/panel_service_job.sh
    local assignments="$tree/etc/lemper/hosting/assignments" mounts="$tree/proc/1/mountinfo" fstab="$tree/etc/fstab"
    local plain_mount='134 55 7:0 / /home rw,relatime - ext4 /dev/loop0 rw'
    local receipt="$state/$LEMPER_PANEL_INSTALLATION/quota-packages/$request_id.json"
    install -d -m 0700 "$assignments" "${mounts%/*}" "$tree/etc/lemper/optional" "$tree/usr/sbin"
    touch "$tree/etc/lemper/"{optional,installed}/quota
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "$tree/etc/os-release"
    printf '%s\n' "$plain_mount" > "$mounts"
    printf 'UUID=x /home ext4 defaults 0 2\n' > "$fstab"
    timeout() {
        local limit="$3"
        shift 3
        case "$1" in
            dpkg) [[ "$2" == --print-architecture ]] && printf 'arm64\n' ;;
            dpkg-query) [[ "$*" == *' quota' ]] && printf 'install ok installed\t4.06-1build6\n' ;;
            apt-get) [[ "$*" == *' remove quota' ]] && printf 'Remv quota [4.06-1build6]\n' ;;
            pgrep) return 1 ;;
            *) command timeout -k 1s "$limit" "$@" ;;
        esac
    }
    lemper_load_module runtime/components/lifecycle
    lemper_panel_package_launch() { [[ "$3" == quota && -f "$receipt" ]]; }
    package_job() { lemper_panel_package_job "$tree" "$lock" "$1" "$adapter" <<< "$2"; }

    run package_job quota-review-remove "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.quota.remove", "service.restic.remove"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"

    printf 'UUID=x /home ext4 defaults,usrjquota=aquota.user,jqfmt=vfsv0 0 2\n' > "$fstab"
    run package_job quota-review-remove "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "quota" and .package.reason == "in-use" and .revision == ""' <<< "$output"
    printf 'UUID=x /home ext4 defaults 0 2\n' > "$fstab"
    printf '%s,quota,grpquota\n' "$plain_mount" > "$mounts"
    run package_job quota-review-remove "$preview"
    [[ "$status" == 0 ]]
    jq -e '.package.reason == "in-use" and .revision == ""' <<< "$output"
    printf '%s\n' "$plain_mount" > "$mounts"
    install -m 0755 /dev/null "$tree/usr/sbin/rpcbind"
    run package_job quota-review-remove "$preview"
    [[ "$status" == 0 ]]
    jq -e '.package.reason == "in-use" and .revision == ""' <<< "$output"
    rm -- "$tree/usr/sbin/rpcbind"

    run package_job quota-review-remove "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    run package_job quota-remove "$submission"
    [[ "$status" == 0 && -f "$receipt" ]]
    jq -e '.state == "queued"' <<< "$output"
    run package_job restic-remove-status "{\"subject\":\"oncall\",\"request_id\":\"$request_id\"}"
    [[ "$status" == 3 ]]
    touch "$assignments/customer.conf"
    run lemper_panel_package_worker "$tree" "$lock" "$request_id" quota
    [[ "$status" == 0 && ! -e "${receipt%/*}/pending" ]]
    jq -e '.state == "rejected"' "$receipt"
    run lemper_panel_package_operator "$tree" show "$request_id" quota
    [[ "$status" == 0 ]]
    jq -e '.service == "quota" and .action == "remove" and .state == "rejected"' <<< "$output"
}

@test "Quota package apply verifies the installed quota tools after an update" {
    local package_plan version arch
    lemper_load_module services/apt/component-package
    lemper_load_module services/hosting/quota-package
    version=$(lemper_apt_component_installed quota)
    arch=$(dpkg --print-architecture)
    [[ -n "$version" ]]
    package_plan=$(jq -ncS --arg candidate "$version" --arg arch "$arch" --arg sha "$(printf '%064d' 5)" \
        '{reason:"ready",$candidate,$arch,$sha}')
    # Keep the native dpkg and binary observations. Replace only the staged
    # download, reviewed plan and mutating dpkg command.
    lemper_load_module() { [[ "$1" == services/apt/component-package ]]; }
    lemper_apt_component_download() { printf '%s/fixture.deb\n' "$5"; }
    lemper_quota_package_plan() { [[ "$2" == update ]] && printf '%s\n' "$package_plan"; }
    lemper_exec() {
        if [[ "$1" == dpkg ]]; then
            [[ "$2 $3" == '--force-confold --install' && "$4" == "$tree"/quota.*/fixture.deb ]] || return 1
            touch "$tree/transaction"
        else
            "$@"
        fi
    }
    run lemper_quota_package_apply update "$package_plan" "$tree"
    [[ "$status" == 0 && -f "$tree/transaction" ]]
}

@test "PostgreSQL rejects unsafe configuration inputs, recovery mode and remote listeners" {
    postgres_fixture
    local conf="$tree/etc/postgresql/16/main" cluster_data="$tree/var/lib/postgresql/16/main"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" == 0 && "$output" =~ ^5544[[:blank:]][a-f0-9]{64}$ ]]
    touch "$tree/change-during-review"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" && -f "$conf/conf.d/99-late.conf" ]]
    rm "$tree/change-during-review" "$conf/conf.d/99-late.conf"
    printf 'port = 8073\n' > "$cluster_data/postgresql.auto.conf"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" == 0 && "$output" =~ ^8073[[:blank:]][a-f0-9]{64}$ ]]
    printf 'port = 123456\n' > "$cluster_data/postgresql.auto.conf"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" ]]
    printf 'port = 5544\n' > "$cluster_data/postgresql.auto.conf"
    chmod 0664 "$conf/pg_ident.conf"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" ]]
    chmod 0644 "$conf/pg_ident.conf"

    printf "include = '/etc/postgresql/custom.conf'\n" > "$conf/conf.d/99-extra.conf"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" ]]
    rm "$conf/conf.d/99-extra.conf"

    touch "$cluster_data/standby.signal"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" ]]
    rm "$cluster_data/standby.signal"

    printf "listen_addresses = '*'\n" >> "$cluster_data/postgresql.auto.conf"
    run lemper_panel_postgres_service_config "$tree" 16 "$BATS_TEST_TMPDIR"
    [[ "$status" != 0 && -z "$output" ]]
}

function mongodb_fixture() {
    local unit=usr/lib/systemd/system/mongod.service storage="$tree/var/lib/mongodb" digest
    local dropin="$tree/etc/systemd/system/mongod.service.d/90-lemper-security.conf"
    local enrollment="$tree/var/lib/lemper/mongodb"
    install -d "$tree/${unit%/*}" "$tree/usr/bin" "$tree/var/lib/dpkg/info" "$tree/sys/fs/cgroup" \
        "${dropin%/*}" "$storage"
    install -d -m 0700 "$enrollment"
    ln -s usr/lib "$tree/lib"
    printf '[Service]\nUser=mongodb\n' > "$tree/$unit"
    printf '#!/bin/bash\nexit 0\n' > "$tree/usr/bin/mongod"
    cp "$tree/usr/bin/mongod" "$tree/usr/bin/ss"
    chmod 0755 "$tree/usr/bin/"{mongod,ss}
    touch "$tree/sys/fs/cgroup/cgroup.controllers"
    printf 'storage:\n  dbPath: /var/lib/mongodb\n' > "$tree/etc/mongod.conf"
    digest=$(md5sum < "$tree/etc/mongod.conf")
    printf ' /etc/mongod.conf %s\n' "${digest%% *}" > "$tree/mongodb-conffiles"
    (
        cd "$tree" || return 1
        md5sum lib/systemd/system/mongod.service usr/bin/mongod > var/lib/dpkg/info/mongodb-org-server.md5sums
    )
    lemper_load_module services/mongodb/install
    lemper_mongodb_security_unit_contents normal > "$dropin"
    stat() {
        if [[ "$*" == "-c %U:%a -- $tree/var/lib/mongodb" ]]; then
            printf '%s\n' mongodb:750
        else
            command stat "$@"
        fi
    }
    lemper_panel_mongodb_service_conffiles() { cat "$tree/mongodb-conffiles"; }
    lemper_panel_mongodb_service_environment() { [[ ! -e "$tree/manager-overrides" ]]; }
    lemper_panel_runtime_service_package() {
        [[ "$1" == mongodb-org-server ]] && printf 'install ok installed\t8.0.38\tmongodb-org\n'
    }
    lemper_panel_runtime_service_unit() {
        [[ "$1" == mongod.service ]] || return 1
        local invocation pid=0 active=inactive sub=dead
        invocation=$(wc -l < "$tree/signals")
        if ((invocation > 0)); then pid=$((90 + invocation)) active=active sub=running; fi
        printf '%s\n' "Id=$1" LoadState=loaded NeedDaemonReload=no "MainPID=$pid" UnitFileState=enabled \
            "ActiveState=$active" "SubState=$sub" "InvocationID=$(printf '%032d' "$invocation")" \
            FragmentPath=/lib/systemd/system/mongod.service \
            DropInPaths=/etc/systemd/system/mongod.service.d/90-lemper-security.conf
    }
    lemper_panel_runtime_service_change() {
        [[ "$2" == mongodb ]] && printf '%s\n' "$3" >> "$tree/signals"
    }
    lemper_panel_mongodb_service_probe() { [[ "$1" == 91 ]]; }
}

@test "MongoDB requires completed secure enrollment and package defaults, and fences unconfirmed operations" {
    mongodb_fixture
    local preview='{"subject":"oncall"}' grants='["service.mongodb.start","service.mongodb.restart"]' revision submission
    local enrollment="$tree/var/lib/lemper/mongodb" storage="$tree/var/lib/mongodb"
    local dropin="$tree/etc/systemd/system/mongod.service.d/90-lemper-security.conf"
    run job mongodb-review-start "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" ".resources[0].actions += $grants"
    replace_json "$snapshot" ".grants[0].actions += $grants"
    run job mongodb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "external" and .revision == ""' <<< "$output"

    install -m 0600 /dev/null "$enrollment/configured"
    touch "$enrollment/pending"
    run job mongodb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    rm "$enrollment/pending"
    lemper_mongodb_security_unit_contents bootstrap > "$dropin"
    run job mongodb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.ownership == "managed" and .revision == ""' <<< "$output"
    lemper_mongodb_security_unit_contents normal > "$dropin"

    run job mongodb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.service == "mongodb" and .ownership == "verified" and .health == "stopped" and .validation == "valid"' <<< "$output"
    revision=$(jq -er .revision <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    cp "$tree/etc/mongod.conf" "$tree/mongod.conf.saved"
    printf 'replication:\n  replSetName: demo\n' >> "$tree/etc/mongod.conf"
    run job mongodb-review-start "$preview"
    [[ "$status" == 0 ]]
    jq -e '.validation == "invalid" and .revision == ""' <<< "$output"
    run job mongodb-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    mv "$tree/mongod.conf.saved" "$tree/etc/mongod.conf"
    mv "$storage" "$storage.saved"
    mkdir "$storage"
    run job mongodb-start "$submission"
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    rmdir "$storage"
    mv "$storage.saved" "$storage"
    run job mongodb-start "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "mongodb" and .state == "started" and .health == "active"' <<< "$output"

    run job mongodb-review-restart "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    request_id=$(printf '%064d' 3)
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    run job mongodb-restart "$submission"
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    run job mongodb-review-restart "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    run lemper_panel_service_acknowledge "$tree" "$request_id" mongodb
    [[ "$status" == 0 && ! -e "$state/$LEMPER_PANEL_INSTALLATION/mongodb/pending" ]]
    run job mongodb-restart "$submission"
    [[ "$status" == 0 && $(wc -l < "$tree/signals") == 2 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
}

@test "named current identity, independent resource binding, installation, and publication all gate access" {
    fixture_host
    local file filter
    while IFS='|' read -r file filter; do
        cp "$file" "$file.original"
        replace_json "$file" "$filter"
        run review
        [[ "$status" == 3 && -z "$output" ]]
        cat "$file.original" > "$file"
    done <<CASES
$private|.uid += 1
$snapshot|.grants[0].actions = ["health.read"]
$snapshot|.grants[0].id = "different-stack"
$snapshot|.grants[0].generation += 1
$snapshot|.role = "hosting"
$inputs/current-bindings.json|.resources = []
$inputs/current-bindings.json|.identities[0].subject = "replacement"
$inputs/enrollments.json|.resources[0].actions = ["health.read"]
$inputs/enrollments.json|.resources[0].key = "remote"
$inputs/enrollments.json|.subjects[0].role = "hosting"
CASES
    touch "$tree/uninstalled"
    run review
    [[ "$status" == 3 ]]
    rm "$tree/uninstalled"
    LEMPER_PANEL_INSTALLATION=$(printf '%064d' 9)
    run review
    [[ "$status" == 3 ]]
    LEMPER_PANEL_INSTALLATION=$(printf '%064d' 1)
    lemper_panel_publication_account() { return 1; }
    run review
    [[ "$status" == 3 && ! -s "$tree/signals" ]]
}

@test "native validation failure and a change to included bytes, enabled sites or workers refuse a stale review" {
    fixture_host
    form
    touch "$tree/invalid"
    run review
    [[ "$status" == 0 && "$output" != *private* ]]
    jq -e '.validation == "invalid" and .revision == "" and .health == "active"' <<< "$output"
    run submit
    [[ "$status" == 4 && -z "$output" ]]
    rm "$tree/invalid"
    printf 'second private configuration\n' > "$nginx_dir/included"
    run submit
    [[ "$status" == 4 ]]
    form
    ln -s ../sites-available/disabled.example.conf "$nginx_dir/sites-enabled/disabled.example.conf"
    run submit
    [[ "$status" == 4 ]]
    form
    echo '101:2' > "$tree/workers"
    run submit
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
}

@test "a confirmed reload and its duplicate share one private receipt, and revocation still wins on replay" {
    fixture_host
    form
    run submit
    [[ "$status" == 0 ]]
    jq -e '.state == "reloaded" and .health == "active"' <<< "$output"
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    local receipt="$state/$LEMPER_PANEL_INSTALLATION/$request_id.json"
    [[ "$(stat -c '%a:%u' "$receipt")" == 600:0 ]]
    jq -e '.stack == "actual-stack-72" and .subject == "oncall" and .login == "daemon" and .outcome == "reloaded" and
        keys == ["generation","login","outcome","request_id","revision","stack","subject","uid"]' "$receipt"
    submission=$(jq -c --arg other "$(printf '%064d' 6)" '.revision = $other' <<< "$submission")
    run submit
    [[ "$status" == 4 ]]
    rm -- "$marker"
    run submit
    [[ "$status" == 3 ]]
    touch "$marker"
    replace_json "$inputs/current-bindings.json" '.resources[0].owner = "new-operator"'
    run submit
    [[ "$status" == 3 && -z "$output" && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "a successful systemctl exit retaining original workers is unconfirmed and fences subsequent requests" {
    fixture_host
    touch "$tree/retain"
    form
    run submit
    [[ "$status" == 0 ]]
    jq -e '.state == "unconfirmed" and .health == "active"' <<< "$output"
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 && -s "$state/$LEMPER_PANEL_INSTALLATION/pending" ]]
    submission=$(jq -c --arg new "$(printf '%064d' 3)" '.request_id=$new' <<< "$submission")
    run submit
    [[ "$status" == 4 && -z "$output" && "$(wc -l < "$tree/signals")" == 1 ]]
}

@test "a failed or interrupted signal has a durable uncertain result and never runs twice" {
    fixture_host
    form
    # Kill the locked transaction after its durable pre-signal receipt and fence.
    lemper_panel_service_signal() { echo interrupted >> "$tree/signals"; kill -KILL "$BASHPID"; }
    run submit
    [[ "$status" != 0 ]]
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
    # Operator reconciliation clears only the hold and preserves the old request.
    LEMPER_OPERATION_LOCK="$lock" lemper_with_lock lemper_panel_service_acknowledge "$tree" "$request_id"
    fixture_host
    request_id=$(printf '%064d' 3)
    touch "$tree/fail"
    form
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 2 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
}

@test "offline acknowledgement checks the installation, exact fence and protected receipt, and never reloads" {
    fixture_host
    form
    touch "$tree/fail"
    run submit
    [[ "$status" == 0 ]]
    local dir="$state/$LEMPER_PANEL_INSTALLATION" receipt="$state/$LEMPER_PANEL_INSTALLATION/$request_id.json" digest
    digest=$(sha256sum -- "$receipt")
    lemper_load_module runtime/panel/commands
    info() { printf '%s\n' "$*"; }
    run lemper_panel_command acknowledge-nginx ../pending
    [[ "$status" == 2 ]]
    DRYRUN=true run lemper_panel_command acknowledge-nginx "$request_id"
    [[ "$status" == 0 && -f "$dir/pending" ]]
    run lemper_panel_service_acknowledge "$tree" "$(printf '%064d' 42)"
    [[ "$status" != 0 && -f "$dir/pending" ]]
    touch "$tree/uninstalled"
    run lemper_panel_service_acknowledge "$tree" "$request_id"
    [[ "$status" != 0 && -f "$dir/pending" ]]
    rm "$tree/uninstalled"
    chmod 0644 "$receipt"
    run lemper_panel_service_acknowledge "$tree" "$request_id"
    [[ "$status" != 0 && -f "$dir/pending" ]]
    chmod 0600 "$receipt"
    cp "$receipt" "$receipt.saved"
    replace_json "$receipt" '.request_id = "another"'
    run lemper_panel_service_acknowledge "$tree" "$request_id"
    [[ "$status" != 0 && -f "$dir/pending" ]]
    mv -f "$receipt.saved" "$receipt"
    LEMPER_OPERATION_LOCK="$lock" lemper_with_lock lemper_panel_service_acknowledge "$tree" "$request_id"
    [[ ! -e "$dir/pending" && "$(sha256sum -- "$receipt")" == "$digest" && "$(wc -l < "$tree/signals")" == 1 ]]
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
    jq -e '.state == "unconfirmed"' <<< "$output"
}

@test "fixed service adapter rejects malformed, duplicate and oversized submissions and respects the CLI lock" {
    fixture_host
    form
    local payload fd
    for payload in '{"subject":"oncall","subject":"other"}' '{"subject":"oncall","path":"/tmp"}' \
        '{"subject":"../oncall"}' "$(printf '%2048s%s' '' '{"subject":"oncall"}')"; do
        run job review "$payload"
        [[ "$status" == 3 && -z "$output" ]]
    done
    for payload in "${submission/7,/7.0,}" "${submission/7,/7e0,}"; do
        run job reload "$payload"
        [[ "$status" == 3 ]]
    done
    exec {fd}>>"$lock"
    flock -n "$fd"
    run submit
    [[ "$status" == 5 && ! -s "$tree/signals" ]]
}

@test "unit evidence alone cannot qualify an unmanaged service, another unit, drop-in or nonstandard reload command" {
    install -d "$tree/usr/lib/systemd/system" "$tree/usr/sbin"
    local unit="$tree/usr/lib/systemd/system/nginx.service"
    cp "$base/etc/systemd/nginx.service" "$unit"
    cp /bin/true "$tree/usr/sbin/nginx"
    lemper_panel_service_show() {
        printf '%s\n' Id=nginx.service LoadState=loaded ActiveState=inactive SubState=dead NeedDaemonReload=no \
            "DropInPaths=${drop:-}" PIDFile=/run/nginx.pid FragmentPath=/usr/lib/systemd/system/nginx.service
    }
    run lemper_panel_service_instance "$tree"
    [[ "$status:$output" == 0:stopped ]]
    rm "$marker"
    run lemper_panel_service_instance "$tree"
    [[ "$status" == 3 ]]
    touch "$marker"
    drop=/etc/other.conf
    run lemper_panel_service_instance "$tree"
    [[ "$status" == 3 ]]
    unset drop
    sed -i 's/ -s reload/ -c other.conf -s reload/' "$unit"
    run lemper_panel_service_instance "$tree"
    [[ "$status" == 3 ]]
}

@test "oversized native dumps and ambiguous pid targets fail closed" {
    fixture_host
    lemper_panel_service_dump() { head -c 8388609 /dev/zero; }
    run review
    [[ "$status" == 1 && -z "$output" ]]
    fixture_host
    printf 'pid /run/another.pid;\n' > "$nginx_dir/nginx.conf"
    run review
    [[ "$status" == 3 && -z "$output" ]]
}

@test "nested configuration bytes and glob membership participate in a review; private or writable includes are refused" {
    fixture_host
    install -d "$nginx_dir/conf.d"
    local top="$nginx_dir/conf.d/review.conf" child="$nginx_dir/conf.d/first.inc"
    printf 'pid /run/nginx.pid;\ninclude conf.d/*.conf;\n' > "$nginx_dir/nginx.conf"
    printf 'include\n "/etc/nginx/conf.d/*.inc";\n' > "$top"
    echo '# reviewed' > "$child"
    form
    echo '# changed nested input' > "$child"
    run submit
    [[ "$status" == 4 ]]
    form
    touch "$nginx_dir/conf.d/second.inc"
    run submit
    [[ "$status" == 4 && ! -s "$tree/signals" ]]
    chmod 0666 "$child"
    run review
    [[ "$status" == 3 && -z "$output" ]]
    chmod 0644 "$child"
    printf 'include "/tmp/lemper-nonexistent-*";\n' > "$top"
    run review
    [[ "$status" == 3 && -z "$output" ]]
    rm "$top"
    ln -s /tmp/alternate-config "$top"
    run review
    [[ "$status" == 3 && -z "$output" ]]
}

@test "native nginx keeps serving the original content with the same workers on invalid and stale reviews" {
    command -v nginx >/dev/null && command -v curl >/dev/null || skip 'needs nginx and curl'
    native=$(mktemp -d /tmp/lemper-native.XXXXXXXX)
    chmod 0755 "$native"
    local conf="$native/nginx.conf" route="$native/route.conf" socket="$native/http.sock" pidfile="$native/nginx.pid"
    printf 'pid %s;\nworker_processes 1;\nerror_log %s/error.log;\nevents {}\nhttp { access_log off; server { listen unix:%s; include %s; } }\n' \
        "$pidfile" "$native" "$socket" "$route" > "$conf"
    echo 'location / { return 200 original; }' > "$route"
    /usr/sbin/nginx -p "$native" -c "$conf" 3>&-
    local master_pid
    read -r master_pid < "$pidfile"
    lemper_panel_service_instance() { printf 'active %s fixture-unit\n' "$master_pid"; }
    lemper_panel_service_dump() { timeout 3s /usr/sbin/nginx -p "$native" -T -q -c "$conf"; }
    lemper_panel_service_signal() { echo reload >> "$tree/signals"; kill -HUP "$master_pid"; }
    local prior
    prior=$(lemper_panel_service_workers "$master_pid")
    form
    echo 'fixture_invalid_syntax;' > "$route"
    run submit
    [[ "$status" == 4 && "$(lemper_panel_service_workers "$master_pid")" == "$prior" ]]
    [[ "$(curl -fsS --max-time 2 --unix-socket "$socket" http://localhost/)" == original ]]
    echo 'location / { return 200 replaced; }' > "$route"
    run submit
    [[ "$status" == 4 && "$(lemper_panel_service_workers "$master_pid")" == "$prior" ]]
    [[ "$(curl -fsS --max-time 2 --unix-socket "$socket" http://localhost/)" == original ]]
    form
    run submit
    [[ "$status" == 0 && "$(jq -er .state <<< "$output")" == reloaded ]]
    [[ "$(curl -fsS --max-time 2 --unix-socket "$socket" http://localhost/)" == replaced ]]
    run submit
    [[ "$status" == 0 && "$(wc -l < "$tree/signals")" == 1 ]]
}

teardown() {
    local pid title
    if [[ -n "${native:-}" && -d "$native" ]]; then
        # A failing test may have left an invalid on-disk candidate.
        if [[ -f "$native/nginx.pid" ]] && IFS= read -r pid < "$native/nginx.pid" &&
            [[ "$pid" =~ ^[1-9][0-9]*$ ]] && IFS= read -r -d '' title < "/proc/$pid/cmdline" &&
            [[ "$title" == "nginx: master process /usr/sbin/nginx -p $native -c $native/nginx.conf" ]]; then
            kill -QUIT "$pid"
        fi
        rm -rf -- "$native"
    fi
}

firewall_grant() {
    replace_json "$inputs/enrollments.json" \
        '.resources[0].actions = ((.resources[0].actions + ["security.read","firewall.review"]) | unique)'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    chgrp 22001 "$snapshot"
    chmod 0640 "$snapshot"
}

firewall_review() { lemper_panel_firewall_job "$tree" "$lock" review <<< "$1"; }

@test "firewall review binds proposed SSH ports to the localhost grant and observed evidence" {
    firewall_grant
    lemper_panel_firewall_ssh_current_ports() { printf '22\n2222\n'; }
    lemper_panel_firewall_ssh_sockets() {
        [[ "$1" == "22,2222" ]] || return 1
        printf '0.0.0.0\t22\n'
    }
    run firewall_review '{"subject":"oncall","ports":[2222,22]}'
    [ "$status" -eq 0 ]
    jq -e '.service == "firewall" and .action == "ssh-review" and .generation == 7 and
        .proposed_ports == [22,2222] and .current_ports == [22,2222] and
        .current_ports_state == "available" and .listener_state == "complete" and
        .listeners == [{address:"0.0.0.0",port:22}] and .validation == "valid" and
        (.revision | test("^[a-f0-9]{64}$")) and (.warnings | length >= 1) and
        (.observed_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))' <<< "$output"
    [[ "$output" != *private* ]]
}

@test "firewall review reports unavailable probes as incomplete evidence" {
    firewall_grant
    lemper_panel_firewall_ssh_current_ports() { return 1; }
    lemper_panel_firewall_ssh_sockets() { return 1; }
    run firewall_review '{"subject":"oncall","ports":[22]}'
    [ "$status" -eq 0 ]
    jq -e '.current_ports_state == "unavailable" and .current_ports == [] and
        .listener_state == "unavailable" and .listeners == [] and .validation == "unchecked" and
        (.warnings | map(select(test("could not be verified"))) | length == 2)' <<< "$output"
}

@test "firewall review rejects ambiguous or malformed port policy" {
    firewall_grant
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    lemper_panel_firewall_ssh_sockets() { return 0; }
    local body
    for body in '' 'null' '[]' '{"subject":"oncall"}' '{"subject":"oncall","ports":[]}' \
        '{"subject":"oncall","ports":[22,22]}' '{"subject":"oncall","ports":[0]}' \
        '{"subject":"oncall","ports":[65536]}' '{"subject":"oncall","ports":["22"]}' \
        '{"subject":"oncall","ports":[22],"extra":1}' '{"subject":"bad/user","ports":[22]}' \
        '{"subject":"oncall","subject":"oncall","ports":[22]}' \
        '{"subject":"oncall","ports":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21]}'; do
        run firewall_review "$body"
        [ "$status" -eq 3 ]
    done
}

@test "firewall review requires its own current grant and the published generation" {
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    lemper_panel_firewall_ssh_sockets() { return 0; }
    run firewall_review '{"subject":"oncall","ports":[22]}'
    [ "$status" -eq 3 ]
    firewall_grant
    run firewall_review '{"subject":"oncall","ports":[22]}'
    [ "$status" -eq 0 ]
    replace_json "$snapshot" '.grants[0].actions -= ["firewall.review"]'
    run firewall_review '{"subject":"oncall","ports":[22]}'
    [ "$status" -eq 3 ]
}

@test "firewall review refuses a concurrent host operation" {
    firewall_grant
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    lemper_panel_firewall_ssh_sockets() { return 0; }
    local fd
    exec {fd}>>"$lock"
    flock -n "$fd"
    run firewall_review '{"subject":"oncall","ports":[22]}'
    flock -u "$fd"
    exec {fd}>&-
    [ "$status" -eq 5 ]
}

@test "firewall current sshd ports deduplicate, sort and fail closed" {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    printf '#!/bin/sh\nprintf "port 2222\\nport 22\\nport 22\\nport nope\\nport 70000\\n"\n' > "$bin/sshd"
    chmod +x "$bin/sshd"
    PATH="$bin:$PATH"
    run lemper_panel_firewall_ssh_current_ports
    [ "$status" -eq 0 ]
    [ "$output" == $'22\n2222' ]
    printf '#!/bin/sh\nexit 1\n' > "$bin/sshd"
    run lemper_panel_firewall_ssh_current_ports
    [ "$status" -ne 0 ]
    for port in $(seq 1 21); do printf 'port %s\n' "$port"; done > "$bin/ports"
    printf '#!/bin/sh\ncat %s\n' "$bin/ports" > "$bin/sshd"
    chmod +x "$bin/sshd"
    run lemper_panel_firewall_ssh_current_ports
    [ "$status" -ne 0 ]
}

firewall_policy() { lemper_panel_firewall_policy_job "$tree" "$lock" review <<< "$1"; }

firewall_apply_grant() {
    replace_json "$inputs/enrollments.json" \
        '.resources[0].actions = ((.resources[0].actions + ["security.read","firewall.review","firewall.apply"]) | unique)'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    chgrp 22001 "$snapshot"
    chmod 0640 "$snapshot"
}

firewall_apply() { lemper_panel_firewall_policy_job "$tree" "$lock" apply <<< "$1"; }

firewall_apply_request() {
    local policy="$1" revision="${2:-}" request="${3:-$request_id}" review
    review=$(firewall_policy "$policy") || return 1
    revision=${revision:-$(jq -er '.candidate_revision' <<< "$review")}
    jq -nc --argjson policy "$policy" --arg revision "$revision" --arg request "$request" \
        '$policy + {generation:7, request_id:$request, candidate_revision:$revision}'
}

firewall_policy_tools() {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    printf '#!/bin/sh\nprintf "port 22\\n"\n' > "$bin/sshd"
    printf '#!/bin/sh\nexit 0\n' > "$bin/nft"
    chmod +x "$bin/sshd" "$bin/nft"
    PATH="$bin:$PATH"
}

@test "firewall policy review previews typed IPv4 and IPv6 rules for only inet lemper" {
    firewall_grant
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() {
        printf 'tcp\t0.0.0.0\t22\tsshd\nudp\t0.0.0.0\t443\tnginx\n'
    }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0","::/0"]},{"protocol":"udp","port":443,"sources":["203.0.113.0/24"]}]}'
    run firewall_policy "$policy"
    [ "$status" -eq 0 ]
    jq -e '.service == "firewall" and .action == "policy-review" and .generation == 7 and
        .validation == "valid" and .ruleset_state == "valid" and .listener_state == "complete" and
        .current_ports == [22] and .current_ports_state == "available" and .management_covered == true and
        .rules[0].protocol == "tcp" and .rules[0].port == 22 and
        .rules[0].reachability == {ipv4:"any",ipv6:"any"} and
        .rules[0].listeners == [{address:"0.0.0.0",port:22,service:"sshd"}] and
        .rules[1].protocol == "udp" and .rules[1].port == 443 and
        .rules[1].reachability == {ipv4:"restricted",ipv6:"blocked"} and
        .rules[1].listeners == [{address:"0.0.0.0",port:443,service:"nginx"}] and
        (.ruleset | contains("table inet lemper") and contains("ip saddr") and contains("ip6 saddr") and
            contains("ct state established,related accept") and contains("ipv6-icmp") and
            (contains("flush ruleset") | not) and (contains("table inet other") | not)) and
        (.revision | test("^[a-f0-9]{64}$")) and (.candidate_revision | test("^[a-f0-9]{64}$")) and
        (.warnings | length >= 1) and
        (.observed_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))' <<< "$output"
    [[ "$output" != *private* ]]
    local candidate_revision
    candidate_revision=$(jq -er '.candidate_revision' <<< "$output")
    run firewall_policy "$policy"
    [ "$status" -eq 0 ]
    [ "$(jq -er '.candidate_revision' <<< "$output")" == "$candidate_revision" ]
    run firewall_policy '{"subject":"oncall","rules":[{"protocol":"tcp","port":2222,"sources":["0.0.0.0/0"]}]}'
    [ "$status" -eq 0 ]
    [ "$(jq -er '.candidate_revision' <<< "$output")" != "$candidate_revision" ]
}

@test "firewall policy review marks missing probes and nft checks as incomplete" {
    firewall_grant
    command() {
        if [[ "$1" == -v && "$2" == nft ]]; then return 1; fi
        builtin command "$@"
    }
    lemper_panel_firewall_ssh_current_ports() { return 1; }
    lemper_panel_firewall_policy_sockets() { return 1; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'
    run firewall_policy "$policy"
    [ "$status" -eq 0 ]
    jq -e '.validation == "unchecked" and .ruleset_state == "unchecked" and
        .current_ports_state == "unavailable" and .current_ports == [] and
        .listener_state == "unavailable" and .management_covered == false and
        (.warnings | map(select(test("could not be verified"))) | length == 2) and
        (.warnings | map(select(test("could not be checked by nft"))) | length == 1)' <<< "$output"
}

@test "firewall policy review rejects ambiguous typed policy and invalid CIDRs" {
    firewall_grant
    firewall_policy_tools
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    lemper_panel_firewall_policy_sockets() { return 0; }
    local body
    for body in '' 'null' '[]' '{"subject":"oncall"}' '{"subject":"oncall","rules":[]}' \
        '{"subject":"oncall","rules":[{"protocol":"sctp","port":22,"sources":["0.0.0.0/0"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":0,"sources":["0.0.0.0/0"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":"22","sources":["0.0.0.0/0"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["private"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/33"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["::/129"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0","0.0.0.0/0"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]},{"protocol":"tcp","port":22,"sources":["::/0"]}]}' \
        '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"],"extra":1}]}' \
        '{"subject":"bad/user","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}' \
        '{"subject":"oncall","subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'; do
        run firewall_policy "$body"
        [ "$status" -eq 3 ]
    done
    local many
    many=$(jq -nc '{subject:"oncall",rules:[range(1;34) | {protocol:"tcp",port:.,sources:["0.0.0.0/0"]}]}')
    run firewall_policy "$many"
    [ "$status" -eq 3 ]
    many=$(jq -nc '{subject:"oncall",rules:[{protocol:"tcp",port:22,sources:[range(0;9) | "192.0.2.\(.)/32"]}]}')
    run firewall_policy "$many"
    [ "$status" -eq 3 ]
}

@test "firewall policy review requires its own current grant and respects the shared lock" {
    firewall_policy_tools
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    lemper_panel_firewall_policy_sockets() { return 0; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'
    run firewall_policy "$policy"
    [ "$status" -eq 3 ]
    firewall_grant
    run firewall_policy "$policy"
    [ "$status" -eq 0 ]
    replace_json "$snapshot" '.grants[0].actions -= ["firewall.review"]'
    run firewall_policy "$policy"
    [ "$status" -eq 3 ]
    firewall_grant
    local fd
    exec {fd}>>"$lock"
    flock -n "$fd"
    run firewall_policy "$policy"
    flock -u "$fd"
    exec {fd}>&-
    [ "$status" -eq 5 ]
}

@test "firewall policy review refuses a candidate nft rejects and warns when sshd is dropped" {
    firewall_grant
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    printf '#!/bin/sh\nexit 1\n' > "$bin/nft"
    printf '#!/bin/sh\nprintf "port 22\\n"\n' > "$bin/sshd"
    chmod +x "$bin/nft" "$bin/sshd"
    PATH="$bin:$PATH"
    lemper_panel_firewall_policy_sockets() { return 0; }
    run firewall_policy '{"subject":"oncall","rules":[{"protocol":"tcp","port":2222,"sources":["0.0.0.0/0"]}]}'
    [ "$status" -eq 1 ]
    printf '#!/bin/sh\nexit 0\n' > "$bin/nft"
    chmod +x "$bin/nft"
    run firewall_policy '{"subject":"oncall","rules":[{"protocol":"tcp","port":2222,"sources":["0.0.0.0/0"]}]}'
    [ "$status" -eq 0 ]
    jq -e '.management_covered == false and
        (.warnings | map(select(test("sshd port.*22.*not in the proposed policy"))) | length == 1)' <<< "$output"
}

FIREWALL_APPLY_RC=0
firewall_apply_driver() {
    FIREWALL_APPLY_RC="${1:-0}"
    lemper_load_module() { return 0; }
    lemper_nft_apply_reviewed() {
        cp -- "$1" "$BATS_TEST_TMPDIR/candidate" 2>/dev/null || true
        printf '%s\n' "$2" "$3" "$4" "$5" > "$BATS_TEST_TMPDIR/apply-args"
        return "$FIREWALL_APPLY_RC"
    }
}

@test "firewall policy apply requires its own current grant" {
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() { return 0; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'
    firewall_grant
    local request
    request=$(firewall_apply_request "$policy")
    firewall_apply_driver 0
    run firewall_apply "$request"
    [ "$status" -eq 3 ]
    firewall_apply_grant
    run firewall_apply "$request"
    [ "$status" -eq 0 ]
    replace_json "$snapshot" '.grants[0].actions -= ["firewall.apply"]'
    run firewall_apply "$request"
    [ "$status" -eq 3 ]
}

@test "firewall policy apply binds the reviewed revision and current generation" {
    firewall_apply_grant
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() { return 0; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'
    local request revision
    request=$(firewall_apply_request "$policy")
    revision=$(jq -er '.candidate_revision' <<< "$request")
    firewall_apply_driver 0
    run firewall_apply "$request"
    [ "$status" -eq 0 ]
    jq -e --arg revision "$revision" --arg request "$request_id" \
        '.service == "firewall" and .action == "policy-apply" and .state == "pending" and
         .request_id == $request and .generation == 7 and .revision == $revision' <<< "$output"
    run firewall_apply "$(jq -c '.candidate_revision = ("d" * 64)' <<< "$request")"
    [ "$status" -eq 4 ]
    run firewall_apply "$(jq -c '.generation = 6' <<< "$request")"
    [ "$status" -eq 4 ]
}

@test "firewall policy apply keeps current sshd ports covered and nft-valid" {
    firewall_apply_grant
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() { return 0; }
    local request
    request=$(firewall_apply_request '{"subject":"oncall","rules":[{"protocol":"tcp","port":2222,"sources":["0.0.0.0/0"]}]}')
    firewall_apply_driver 0
    run firewall_apply "$request"
    [ "$status" -eq 4 ]
    request=$(firewall_apply_request '{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}')
    lemper_panel_firewall_ssh_current_ports() { return 1; }
    run firewall_apply "$request"
    [ "$status" -eq 4 ]
    firewall_policy_tools
    lemper_panel_firewall_ssh_current_ports() { printf '22\n'; }
    printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/nft"
    run firewall_apply "$request"
    [ "$status" -eq 4 ]
}

@test "firewall policy apply passes only the canonical inet lemper candidate" {
    firewall_apply_grant
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() { return 0; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0","::/0"]},{"protocol":"udp","port":443,"sources":["203.0.113.0/24"]}]}'
    local request revision
    request=$(firewall_apply_request "$policy")
    revision=$(jq -er '.candidate_revision' <<< "$request")
    firewall_apply_driver 0
    run firewall_apply "$request"
    [ "$status" -eq 0 ]
    [[ "$(sed -n '1p' "$BATS_TEST_TMPDIR/apply-args")" == "$revision" ]]
    [[ "$(sed -n '2p' "$BATS_TEST_TMPDIR/apply-args")" == "$request_id" ]]
    [[ "$(sed -n '3p' "$BATS_TEST_TMPDIR/apply-args")" == oncall ]]
    [[ "$(sed -n '4p' "$BATS_TEST_TMPDIR/apply-args")" == 7 ]]
    grep -q '^table inet lemper {$' "$BATS_TEST_TMPDIR/candidate"
    grep -q 'ip saddr { 0.0.0.0/0 } tcp dport 22 accept' "$BATS_TEST_TMPDIR/candidate"
    grep -q 'ip6 saddr { ::/0 } tcp dport 22 accept' "$BATS_TEST_TMPDIR/candidate"
    grep -q 'ip saddr { 203.0.113.0/24 } udp dport 443 accept' "$BATS_TEST_TMPDIR/candidate"
    run ! grep -q 'flush ruleset' "$BATS_TEST_TMPDIR/candidate"
    run ! grep -q 'table inet other' "$BATS_TEST_TMPDIR/candidate"
}

@test "firewall policy apply reconciles replay states and rejects malformed requests" {
    firewall_apply_grant
    firewall_policy_tools
    lemper_panel_firewall_policy_sockets() { return 0; }
    local policy='{"subject":"oncall","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}'
    local request
    request=$(firewall_apply_request "$policy")
    firewall_apply_driver 6
    run firewall_apply "$request"
    [ "$status" -eq 0 ]
    jq -e '.state == "pending"' <<< "$output"
    firewall_apply_driver 7
    run firewall_apply "$request"
    [ "$status" -eq 0 ]
    jq -e '.state == "confirmed"' <<< "$output"
    firewall_apply_driver 4
    run firewall_apply "$request"
    [ "$status" -eq 4 ]
    local body
    for body in '' 'null' '[]' '{"subject":"oncall"}' \
        '{"subject":"oncall","generation":7,"request_id":"'$request_id'","candidate_revision":"'$(printf '%064d' 3)'","rules":[]}' \
        '{"subject":"oncall","generation":7,"request_id":"'$request_id'","candidate_revision":"'$(printf '%064d' 3)'","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}],"extra":1}' \
        '{"subject":"oncall","generation":7,"request_id":"bad","candidate_revision":"'$(printf '%064d' 3)'","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}' \
        '{"subject":"oncall","generation":7,"request_id":"'$request_id'","candidate_revision":"'$(printf '%064d' 3)'","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]},{"protocol":"tcp","port":22,"sources":["::/0"]}]}'; do
        run firewall_apply "$body"
        [ "$status" -eq 3 ]
    done
    local fd
    exec {fd}>>"$lock"
    flock -n "$fd"
    run firewall_apply "$request"
    flock -u "$fd"
    exec {fd}>&-
    [ "$status" -eq 5 ]
}

@test "CrowdSec install checks grants and runtime fences and rejects stale reviews before creating a receipt" {
    local preview='{"subject":"oncall"}' submission revision
    local dir="$state/$LEMPER_PANEL_INSTALLATION" candidate=1.0
    lemper_load_module runtime/components/lifecycle
    lemper_load_module services/security/crowdsec_package
    lemper_load_module() { return 0; }
    lemper_apt_component_plan() {
        [[ "$2:$3" == install:crowdsec ]] || return 1
        jq -ncS --arg candidate "$candidate" --arg sha "$(printf '%064d' 5)" \
            '{distro:"debian",release:"12",arch:"arm64",installed:"",$candidate,reason:"ready",owner:"unmarked",$sha}'
    }
    lemper_panel_package_launch() { [[ "$3" == crowdsec ]] && printf '%s\n' "$2" >> "$tree/signals"; }
    lemper_panel_package_unit_live() { return 0; }
    crowdsec_job() { lemper_panel_package_job "$tree" "$lock" "$1" /fixture <<< "$2"; }
    run crowdsec_job crowdsec-review-install "$preview"
    [[ "$status" == 3 ]]
    replace_json "$inputs/enrollments.json" '.resources[0].actions += ["service.crowdsec.install"]'
    lemper_panel_inventory "$inputs/enrollments.json" \
        <(jq '.+{aliases:[]}' "$inputs/current-bindings.json") oncall > "$snapshot"
    install -d -m 0700 "$dir" "$dir/crowdsec"
    touch "$dir/crowdsec/pending"
    run crowdsec_job crowdsec-review-install "$preview"
    [[ "$status" == 0 ]]
    jq -e '.pending and .revision == ""' <<< "$output"
    rm "$dir/crowdsec/pending"
    run crowdsec_job crowdsec-review-install "$preview"
    [[ "$status" == 0 ]]
    revision=$(jq -er '.revision | select(length == 64)' <<< "$output")
    submission=$(jq -nc --arg revision "$revision" --arg request_id "$request_id" '{subject:"oncall",generation:7,$revision,$request_id}')
    candidate=2.0
    run crowdsec_job crowdsec-install "$submission"
    [[ "$status" == 4 && ! -e "$dir/crowdsec-packages/$request_id.json" && ! -s "$tree/signals" ]]
    candidate=1.0
    run crowdsec_job crowdsec-install "$submission"
    [[ "$status" == 0 ]]
    jq -e '.service == "crowdsec" and .state == "queued"' <<< "$output"
    run crowdsec_job crowdsec-install "$submission"
    [[ "$status" == 0 && "$(cat "$tree/signals")" == "$request_id" ]]
}

#!/usr/bin/env bats

setup() {
    [[ "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] || skip 'needs Bash 5 on Linux'
    base="$BATS_TEST_DIRNAME/../.."
    set -o pipefail
    # shellcheck source=/dev/null
    . "$base/lib/core/security.sh"
    # shellcheck source=/dev/null
    . "$base/lib/core/execution.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/lifecycle.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/tls-authority.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/tls-lineage.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/panel/tls.sh"
    # shellcheck source=/dev/null
    . "$base/lib/services/ssl/certificates.sh"
    export LC_ALL=C
    umask 077
    domain=site.example
    live="$BATS_TEST_TMPDIR/live/$domain"
    archive="$BATS_TEST_TMPDIR/archive/$domain"
    renewal="$BATS_TEST_TMPDIR/renewal"
    private="$BATS_TEST_TMPDIR/private"
    enrollment="$BATS_TEST_TMPDIR/enrollment"
    bindings="$BATS_TEST_TMPDIR/bindings"
    primary=a123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    advanced=b123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
}

authority_fixture() {
    printf '%s\n' \
        '{"version":1,"actor":"operator-01","targets":[{"site":"site-main","generation":3,"domain":"site.example","owner":"customer-01","login":"tenant","uid":1001,"root":"/var/www/site/public"}]}' \
        >"$private"
    printf '%s\n' \
        '{"version":1,"subjects":[{"id":"operator-01","role":"operator","login":"operator","uid":1002},{"id":"customer-01","role":"hosting","login":"tenant","uid":1001}],"resources":[{"id":"site-main","kind":"site","key":"site.example","owner":"customer-01","root":"/var/www/site/public","generation":3}],"tls_renewals":[{"actor":"operator-01","site":"site-main","generation":3}]}' \
        >"$enrollment"
    printf '%s\n' \
        '{"identities":[{"subject":"operator-01","login":"operator","uid":1002},{"subject":"customer-01","login":"tenant","uid":1001}],"resources":[{"id":"site-main","kind":"site","key":"site.example","owner":"customer-01","root":"/var/www/site/public"}]}' \
        >"$bindings"
}

@test "TLS authority requires the live opt-in, generation, operator and independently bound tenant" {
    authority_fixture
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment" <"$bindings"
    [[ "$status" == 0 && "$(jq -r '.[0].actor_login' <<< "$output")" == operator ]]

    jq '.tls_renewals = []' "$enrollment" >"$enrollment.next"
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment.next" <"$bindings"
    [[ "$status:$output" == '0:[]' ]]

    jq '.resources[0].generation += 1' "$enrollment" >"$enrollment.next"
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment.next" <"$bindings"
    [[ "$status:$output" == '0:[]' ]]

    jq '.identities[0].uid = 1003' "$bindings" >"$bindings.next"
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment" <"$bindings.next"
    [[ "$status:$output" == '0:[]' ]]

    jq '.identities[1].uid = 1003' "$bindings" >"$bindings.next"
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment" <"$bindings.next"
    [[ "$status:$output" == '0:[]' ]]

    jq '.tls_renewals += .tls_renewals' "$enrollment" >"$enrollment.next"
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment.next" <"$bindings"
    [[ "$status" != 0 ]]
}

@test "tenant renewal requires the current owner, site.read, generation and an explicit grant" {
    authority_fixture
    local snapshot="$BATS_TEST_TMPDIR/snapshot" expr
    jq '.tls_renewals[0].actor = "customer-01" | .resources[0].actions = ["site.read"]' "$enrollment" >"$enrollment.tenant"
    jq '.actor = "customer-01"' "$private" >"$private.tenant"
    printf '%s\n' '{"version":1,"subject":"customer-01","role":"hosting","grants":[{"kind":"site","id":"site-main","generation":3,"name":"site.example","actions":["site.read"]}]}' >"$snapshot"
    run lemper_panel_tls_authority customer-01 "$private.tenant" "$enrollment.tenant" hosting "$snapshot" <"$bindings"
    [[ "$status" == 0 && $(jq -r '.[0].actor_login' <<<"$output") == tenant ]]
    for expr in '.resources[0].owner = "other"' '.resources[0].actions = []' '.tls_renewals = []' '.resources[0].generation = 4'; do
        jq "$expr" "$enrollment.tenant" >"$enrollment.next"
        run lemper_panel_tls_authority customer-01 "$private.tenant" "$enrollment.next" hosting "$snapshot" <"$bindings"
        [[ "$status:$output" == '0:[]' ]]
    done
    for expr in '.grants = []' '.grants[0].actions = []' '.subject = "other"' '.role = "operator"'; do
        jq "$expr" "$snapshot" >"$snapshot.next"
        run lemper_panel_tls_authority customer-01 "$private.tenant" "$enrollment.tenant" hosting "$snapshot.next" <"$bindings"
        [[ "$status:$output" == '0:[]' ]]
    done
    # Even a matching grant, snapshot and private target for a different
    # enrolled hosting subject cannot delegate a site owned by customer-01.
    jq '.subjects += [{id:"other",role:"hosting",login:"other",uid:1003}] | .tls_renewals[0].actor = "other"' \
        "$enrollment.tenant" >"$enrollment.other"
    jq '.identities += [{subject:"other",login:"other",uid:1003}]' "$bindings" >"$bindings.other"
    jq '.actor = "other"' "$private.tenant" >"$private.other"
    jq '.subject = "other"' "$snapshot" >"$snapshot.other"
    run lemper_panel_tls_authority other "$private.other" "$enrollment.other" hosting "$snapshot.other" <"$bindings.other"
    [[ "$status:$output" == '0:[]' ]]

    run lemper_panel_tls_authority customer-01 "$private.tenant" "$enrollment.tenant" operator <"$bindings"
    [[ "$status:$output" == '0:[]' ]]
    run lemper_panel_tls_authority operator-01 "$private" "$enrollment" hosting "$snapshot" <"$bindings"
    [[ "$status:$output" == '0:[]' ]]
}

@test "TLS global Certbot settings allow package defaults and reject other renewal behavior" {
    [[ "$EUID" == 0 ]] || skip 'needs root-owned fixture files'
    local file="$BATS_TEST_TMPDIR/cli.ini"
    lemper_panel_tls_global_config "$file"
    printf '%s\n' '# Distro defaults' '' 'max-log-backups = 0' 'preconfigured-renewal = True' >"$file"
    lemper_panel_tls_global_config "$file"
    printf 'dry-run = true\n' >>"$file"
    run lemper_panel_tls_global_config "$file"
    [[ "$status" != 0 ]]
    printf 'max-log-backups = 0\n' >"$file"
    ln -s "$file" "$file.link"
    run lemper_panel_tls_global_config "$file.link"
    [[ "$status" != 0 ]]
}

renewal_fixture() {
    printf '%s\n' \
        'version = 2.1.0' "archive_dir = $archive" "cert = $live/cert.pem" "chain = $live/chain.pem" \
        "fullchain = $live/fullchain.pem" "privkey = $live/privkey.pem" \
        '[renewalparams]' 'authenticator = webroot' 'webroot_path = /var/lib/letsencrypt,' \
        'server = https://acme-v02.api.letsencrypt.org/directory' \
        '[[webroot_map]]' "$domain = /var/lib/letsencrypt" >"$renewal"
}

@test "TLS renewal config limits Certbot to the existing production lineage and protected webroot" {
    renewal_fixture
    run lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive"
    [[ "$status" == 0 ]]

    sed -i '/^authenticator/a renew_hook = /usr/bin/false' "$renewal"
    run lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive"
    [[ "$status" != 0 ]]

    renewal_fixture
    sed -i "s|$domain = /var/lib/letsencrypt|$domain = /var/www/site/public|" "$renewal"
    run lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive"
    [[ "$status" != 0 ]]

    renewal_fixture
    printf 'other.example = /var/lib/letsencrypt\n' >>"$renewal"
    run lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive"
    [[ "$status" != 0 ]]

    renewal_fixture
    sed -i 's/acme-v02/acme-staging-v02/' "$renewal"
    run lemper_panel_tls_renewal_config "$domain" "$renewal" "$live" "$archive"
    [[ "$status" != 0 ]]
}

@test "TLS lineage links require one archive revision with no symlink or alternate path" {
    [[ "$EUID" == 0 ]] || skip 'needs root-owned fixture files'
    mkdir -p "$archive" "$live"
    local stem
    for stem in cert chain fullchain privkey; do
        printf 'fixture\n' >"$archive/${stem}1.pem"
        ln -s "../../archive/$domain/${stem}1.pem" "$live/$stem.pem"
    done
    run lemper_panel_tls_lineage_links "$domain" "$live" "$archive"
    [[ "$status" == 0 ]]

    cp -- "$archive/fullchain1.pem" "$archive/fullchain2.pem"
    ln -sfn "../../archive/$domain/fullchain2.pem" "$live/fullchain.pem"
    run lemper_panel_tls_lineage_links "$domain" "$live" "$archive"
    [[ "$status" == 4 ]]

    ln -sfn "../../archive/$domain/fullchain1.pem" "$live/fullchain.pem"
    mv "$archive/fullchain1.pem" "$archive/file.pem"
    ln -s file.pem "$archive/fullchain1.pem"
    run lemper_panel_tls_lineage_links "$domain" "$live" "$archive"
    [[ "$status" == 4 ]]
}

leaf_fixture() {
    local san="$1" days="$2"
    printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' \
        "$san" >"$BATS_TEST_TMPDIR/ext"
    openssl x509 -req -days "$days" -set_serial 1 -extfile "$BATS_TEST_TMPDIR/ext" \
        -in "$BATS_TEST_TMPDIR/leaf.csr" -CA "$live/chain.pem" -CAkey "$BATS_TEST_TMPDIR/ca.key" \
        -out "$live/cert.pem" 2>/dev/null
    cat "$live/cert.pem" "$live/chain.pem" >"$live/fullchain.pem"
}

@test "TLS leaf verification checks DER fingerprint, exact DNS SAN and matching fullchain" {
    mkdir -p "$live"
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=Fixture \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign \
        -keyout "$BATS_TEST_TMPDIR/ca.key" -out "$live/chain.pem" 2>/dev/null
    openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$domain" \
        -keyout "$live/privkey.pem" -out "$BATS_TEST_TMPDIR/leaf.csr" 2>/dev/null

    leaf_fixture "DNS:$domain" 89
    local expected
    expected=$(openssl x509 -in "$live/cert.pem" -outform DER | sha256sum | cut -d ' ' -f1)
    run lemper_panel_tls_disk_leaf "$domain" "$live" "$live/chain.pem" current
    [[ "$status" == 0 && "$output" == "$expected "* ]]

    cp "$live/fullchain.pem" "$BATS_TEST_TMPDIR/old"
    leaf_fixture "DNS:$domain,DNS:other.example" 89
    run lemper_panel_tls_disk_leaf "$domain" "$live" "$live/chain.pem" current
    [[ "$status" == 3 ]]

    mv "$BATS_TEST_TMPDIR/old" "$live/fullchain.pem"
    run lemper_panel_tls_disk_leaf "$domain" "$live" "$live/chain.pem" current
    [[ "$status" == 4 ]]
}

parse_nginx() {
    local enabled="/etc/nginx/sites-enabled/$domain.conf"
    LEMPER_TLS_CHECK_ROOT=/var/www/site/public awk -v domain="$domain" \
        -v live="/etc/letsencrypt/live/$domain" -v enabled="$enabled" \
        -v resolved="/etc/nginx/sites-available/$domain.conf" -f "$base/lib/services/panel/tls-nginx.awk"
}

nginx_fixture() {
    printf '%s\n' '# configuration file /etc/nginx/nginx.conf:' \
        'events {}' 'http { include /etc/nginx/sites-enabled/*; }' \
        "# configuration file /etc/nginx/sites-enabled/$domain.conf:" \
        "server { listen 80; server_name $domain; return 301 https://\$server_name\$request_uri; }" \
        "server {" '  listen [::]:443 ssl;' "  server_name '$domain';" \
        "  set \$root_path \"/var/www/site/public\";" "  root \$root_path;" \
        "  ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;" \
        "  ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;" '}' >"$BATS_TEST_TMPDIR/nginx"
}

@test "TLS nginx discovery binds a single named TLS server and rejects defaults and aliases" {
    nginx_fixture
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" == 0 && "${output##*$'\n'}" == 2 ]]

    sed -i "s/server_name '$domain'/server_name $domain other.example/" "$BATS_TEST_TMPDIR/nginx"
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" != 0 ]]

    nginx_fixture
    sed -i 's/:443 ssl;/:443 ssl default_server;/' "$BATS_TEST_TMPDIR/nginx"
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" != 0 ]]

    nginx_fixture
    sed -i '/ssl_certificate_key/a \  ssl_certificate /etc/letsencrypt/live/other.example/fullchain.pem;' "$BATS_TEST_TMPDIR/nginx"
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" != 0 ]]

    nginx_fixture
    printf '%s\n' '# configuration file /etc/nginx/includes/optional-certificate.conf:' \
        'ssl_certificate /etc/letsencrypt/live/other.example/fullchain.pem;' >>"$BATS_TEST_TMPDIR/nginx"
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" != 0 ]]

    nginx_fixture
    sed -i 's|/var/www/site/public|/var/www/other/public|' "$BATS_TEST_TMPDIR/nginx"
    run parse_nginx <"$BATS_TEST_TMPDIR/nginx"
    [[ "$status" != 0 ]]
}

@test "TLS renewal shares the CLI lock, with a distinct busy result" {
    local lock="$BATS_TEST_TMPDIR/core.lock" pid
    function lemper_panel_tls_locked() { printf '[]\n'; }
    function hold_core_lock() {
        touch "$BATS_TEST_TMPDIR/held"
        while [[ ! -e "$BATS_TEST_TMPDIR/release" ]]; do sleep 0.05; done
    }
    LEMPER_OPERATION_LOCK="$lock" DRYRUN=false lemper_with_lock hold_core_lock 3>&- &
    pid=$!
    local attempt
    for ((attempt=0; attempt<50; attempt++)); do
        [[ ! -f "$BATS_TEST_TMPDIR/held" ]] || break
        sleep 0.02
    done
    run lemper_panel_tls_entry "$lock" list operator-01
    touch "$BATS_TEST_TMPDIR/release"
    wait "$pid"
    [[ "$status" == 5 && -z "$output" ]]

    run lemper_panel_tls_entry "$lock" list operator-01
    [[ "$status:$output" == '0:[]' ]]

    run lemper_panel_tls_entry "$lock" renew operator-01 site-main 2147483648 "$primary"
    [[ "$status" == 3 ]]
}

mock_renewal() {
    local remaining="$1" now="$EPOCHSECONDS"
    row=$'site-main\t3\tsite.example\tcustomer-01\ttenant\t1001\t/var/www/site/public\toperator\t1002'
    printf '%s %s %s\n' "$primary" "$((now - 86400))" "$((now + remaining))" >"$BATS_TEST_TMPDIR/disk"
    printf '%s\n' "$primary" >"$BATS_TEST_TMPDIR/served"
    function lemper_panel_publication_account() { return 0; }
    function lemper_panel_tls_site() { printf '%s\n' /etc/nginx/sites-available/site.example.conf; }
    function lemper_panel_tls_lineage() { return 0; }
    function lemper_panel_tls_nginx() { return 0; }
    function lemper_panel_tls_disk_leaf() { cat "$BATS_TEST_TMPDIR/disk"; }
    function lemper_panel_tls_served_leaf() { cat "$BATS_TEST_TMPDIR/served"; }
    function lemper_panel_tls_reload() {
        cut -d ' ' -f1 "$BATS_TEST_TMPDIR/disk" >"$BATS_TEST_TMPDIR/served"
    }
    function lemper_panel_tls_renew_lineage() {
        touch "$BATS_TEST_TMPDIR/invoked"
        if [[ -f "$BATS_TEST_TMPDIR/next" ]]; then
            mv "$BATS_TEST_TMPDIR/next" "$BATS_TEST_TMPDIR/disk"
            return 1
        fi
    }
}

@test "TLS renewal rejects a stale baseline and distinguishes healthy and due unchanged results" {
    mock_renewal 7000000
    run lemper_panel_tls_target renew "$row" "$advanced"
    [[ "$status" == 4 && ! -e "$BATS_TEST_TMPDIR/invoked" ]]

    run lemper_panel_tls_target renew "$row" "$primary"
    [[ "$status" == 0 && "$(jq -r '.fingerprint' <<< "$output")" == "$primary" ]]

    mock_renewal 3600
    run lemper_panel_tls_target renew "$row" "$primary"
    [[ "$status" == 4 && -z "$output" ]]

    mock_renewal -3600
    run lemper_panel_tls_target renew "$row" "$primary"
    [[ "$status" == 4 && -z "$output" ]]
}

@test "TLS renewal reconciles an advanced disk leaf after the renewal command fails" {
    mock_renewal 3600
    printf '%s %s %s\n' "$advanced" "$EPOCHSECONDS" "$((EPOCHSECONDS + 7000000))" >"$BATS_TEST_TMPDIR/next"
    run lemper_panel_tls_target renew "$row" "$primary"
    [[ "$status" == 0 && "$(jq -r '.fingerprint' <<< "$output")" == "$advanced" ]]
    [[ "$(cat "$BATS_TEST_TMPDIR/served")" == "$advanced" ]]

    printf '%s\n' "$primary" >"$BATS_TEST_TMPDIR/served"
    run lemper_panel_tls_target inspect "$row" ''
    [[ "$status" == 4 && -z "$output" ]]
}

@test "shared TLS renewal command retains the legacy CLI dry-run invocation" {
    function redact_secrets() { printf '%s ' "$@"; }
    DRYRUN=true run lemper_ssl_renew_lineage lemper_exec "$domain"
    [[ "$status" == 0 && "$output" == *"certbot renew --cert-name $domain"* ]]
}

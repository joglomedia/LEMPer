# Read the flattened list of source files from nginx -T. Each source file
# has balanced blocks. Require certificate directives to use literal, absolute
# paths because the caller must be able to resolve aliases before renewal.
BEGIN { expected_root = ENVIRON["LEMPER_TLS_CHECK_ROOT"] }

function fail() { invalid = 1; exit 1 }
function end_token() {
    if (present) args[++count] = token
    present = 0
    token = ""
}
function statement(delimiter, i, kind) {
    end_token()
    kind = args[1]
    if (delimiter == "{") {
        if (!count) fail()
        depth++
        if (kind == "server" && count == 1 && !server_depth) {
            server_depth = depth
            server = ++servers
            names = is_named = distinct_name = port443 = tls = is_default = certs = keys = exact_cert = exact_key = 0
            roots = root_sets = 0
            direct_root = configured_root = ""
        }
    } else if (delimiter == "}") {
        if (count || depth < 1) fail()
        if (depth == server_depth) {
            if (port443 && is_named) {
                if (!selected || names != 1 || !distinct_name || !tls || is_default || certs != 1 || keys != 1 ||
                    !exact_cert || !exact_key || valid_server) fail()
                if (roots != 1 || !(direct_root == expected_root && root_sets == 0 ||
                    direct_root == "$root_path" && root_sets == 1 && configured_root == expected_root)) fail()
                valid_server = server
            }
            server_depth = 0
        }
        depth--
    } else if (count) {
        # An inherited pair or a pair loaded through an include can add a
        # second certificate outside the selected server's visible block.
        if (kind ~ /^ssl_certificate(_key)?$/ && !(server_depth && depth == server_depth)) fail()
        if (kind == "ssl_conf_command" && args[2] ~ /^(Certificate|PrivateKey)$/) fail()
        if (server_depth && depth == server_depth) {
            if (kind == "server_name") {
                names++
                distinct_name = count == 2 && args[2] == domain
                for (i = 2; i <= count; i++) {
                    name = tolower(args[i])
                    sub(/\.$/, "", name)
                    if (name == domain) is_named = 1
                }
            }
            if (kind == "listen" && args[2] ~ /(^|:)443$/) {
                port443 = 1
                for (i = 3; i <= count; i++) {
                    if (args[i] == "ssl") tls = 1
                    if (args[i] == "default_server" || args[i] == "default") is_default = 1
                }
            }
            if (kind == "root" && count == 2) {
                roots++
                direct_root = args[2]
            }
            if (kind == "set" && count == 3 && args[2] == "$root_path") {
                root_sets++
                configured_root = args[3]
            }
            if (kind == "ssl_certificate") {
                certs++
                exact_cert = args[2] == live "/fullchain.pem"
            }
            if (kind == "ssl_certificate_key") {
                keys++
                exact_key = args[2] == live "/privkey.pem"
            }
        }
        if (kind ~ /^(ssl_(certificate(_key)?|trusted_certificate|client_certificate)|[a-z_]+_ssl_certificate(_key)?)$/) {
            if (count != 2 || args[2] !~ /^\/[a-zA-Z0-9_.\/-]+$/) fail()
            print file "\t" kind "\t" args[2] "\t" ((server_depth && depth == server_depth) ? server : 0)
        }
    }
    for (i = 1; i <= count; i++) delete args[i]
    count = 0
}
/^# configuration file .*:$/ && !quote && !depth && !count && !present {
    file = substr($0, 22, length($0)-22)
    if (file !~ /^\/[a-zA-Z0-9_.\/-]+$/ || sources[file]++) fail()
    selected = file == enabled || file == resolved
    next
}
{
    if (!file) fail()
    for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (escaped) {
            # Escaped spellings are not accepted for certificate directives or
            # paths, whose exact literal identity is used for authorization.
            token = token "\\" c
            escaped = 0
        } else if (c == "\\") {
            present = escaped = 1
        } else if (quote) {
            if (c == quote) quote = ""
            else token = token c
        } else if (c == "\"" || c == "'") {
            quote = c
            present = 1
        } else if (c == "#" && !present) {
            break
        } else if (c ~ /[[:space:]]/) {
            end_token()
        } else if (c == "{" && token ~ /\$$/) {
            variable = 1
            token = token c
        } else if (c == "}" && variable) {
            variable = 0
            token = token c
        } else if (c == ";" || c == "{" || c == "}") {
            statement(c)
        } else {
            token = token c
            present = 1
        }
    }
    if (escaped || variable) fail()
    if (quote) token = token "\n"
    else end_token()
}
END {
    if (invalid || depth || count || quote || !valid_server) exit 1
    print valid_server
}

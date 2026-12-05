# Stack features and configuration

Use the [installation guide](INSTALLATION.md) to choose services in a private
profile. The public [.env.dist](../.env.dist) lists configuration keys and
defaults; minimal installation skips optional components.

## Nginx

`NGINX_INSTALLER="repo"` selects MyGuard's community packages and module
packages. The retired Ondřej Nginx archive is no longer used. ARM64 currently
requires `NGINX_INSTALLER="source"`; see [platform choices](UBUNTU_26_04.md).

Source installation supports Brotli, Lua/LuaJIT, FastCGI cache purge and custom
OpenSSL, LibreSSL or BoringSSL builds. Module and TLS choices are configured in
the profile; see the [architecture](ARCHITECTURE.md) for installer boundaries.
The maintained custom OpenSSL baseline is selected by
`NGINX_WITH_CUSTOMSSL` and `NGINX_CUSTOMSSL_VERSION`.

Nginx includes application-specific vhosts, security headers, compression,
FastCGI caching and per-site CORS. HTTP/2 is configured for TLS sites. HTTP/3 is
opt-in through `NGINX_HTTP3` and requires a build with `--with-http_v3_module`;
its UDP listener and `Alt-Svc` header are enabled only when supported.

### FastCGI caching for ad landing pages

On a site with FastCGI caching enabled, anonymous GET and HEAD requests share
the clean permalink's cache entry when every query parameter is one of
`gclid`, `gclsrc`, `gad_source`, `gad_campaignid`, `gbraid`, `wbraid`, `dclid`,
`fbclid`, `msclkid`, `ttclid`, `_gl`, `srsltid`, `utm_source`, `utm_medium`,
`utm_campaign`, `utm_term`, `utm_content` or `utm_id`. Use lowercase
`name=value` pairs joined by `&`. The browser keeps the full URL for analytics.
A HEAD request can read a warm entry. Only GET fills an empty entry.
On a cold click PHP receives the clean permalink and an empty query string so
the shared page can also serve the next visitor. Sites that render different
content or require server-side attribution for these parameters should retain
a query bypass for those requests.

Search, preview, mixed or unknown queries, WordPress system routes and
WordPress login or WooCommerce session cookies bypass the cache. PHP receives
their original arguments. A clean permalink and its tracking variants are
invalidated together. Legacy sites use the Nginx Helper purge endpoint.
Dedicated sites use the CLI commands below.

Generated vhosts append three timing fields to their `lp_cache` access logs.
`request_time` measures the full request at Nginx in seconds.
`upstream_header_time` and `upstream_response_time` measure the time to the
upstream response headers and complete response. A cache hit normally shows
`-` for both upstream fields. Group requests by `HIT`, `MISS` and `BYPASS`
when comparing p95 timings.

### Browser and reverse-proxy caching

Public static files have a one-hour browser lifetime. A filename ending in an
8–64 character hexadecimal fingerprint, optionally followed by `.min`, can use a
one-year immutable lifetime. The token must include a letter so numeric photo
dates and IDs keep the shorter lifetime. Publish a new fingerprint when the content changes.
For example, `theme.a1b2c3d4.css` qualifies and `theme.css?ver=2` keeps the
one-hour lifetime. JSON, feeds and manifests also keep the shorter lifetime.
For JS, CSS, fonts and images with stable filenames, an application can publish
`?asset_rev=<digest>.<etag>`. Use the first 16 lowercase hex characters of
the file’s SHA-256 digest and Nginx’s static file ETag without quotes (hex
modification time and byte length joined by a hyphen). A matching URL has a
one-year browser lifetime. Regenerate the revision when publishing changed
bytes. Stable filenames with stale validators or ordinary WordPress `?ver=`
queries keep the one-hour lifetime.
The shared static-file rules send `Cache-Control: no-store` on errors. When
Nginx rejects an unsatisfiable range after adding headers, the 416 can also
carry the original freshness directive. The `no-store` directive takes precedence.

The optional reverse proxy uses fallback lifetimes of one hour for 200/302,
one day for 301 and one minute for 404. Origin cache controls still apply.
Server errors cannot populate the proxy cache. An expired successful entry
can still be served during an upstream outage.

### Updating existing managed virtual hosts

Package updates preserve the active Nginx configuration. Back up the current
configuration and merge the following changes from this release into existing
managed sites. Review custom and adopted virtual hosts individually. For sites
with both HTTP and HTTPS configurations, update both variants before reloading.

1. Merge the shipped default or default-SSL template into the active default
   configuration. Preserve the hostname and certificate paths. Deny `/lcp` on
   the public content server and bind the no-certificate fallback to loopback.
   [Enroll each verified administrator](CLI.md#web-administration-accounts)
   before switching the active administration server to
   `/etc/nginx/lemper-admin.htpasswd`. Preserve `/srv/.htpasswd` for unrelated
   hosting authentication and enroll management identities individually.
2. In hosted sites, place access and error logs under the service-controlled
   `/var/log/nginx` directory, using `<domain>.access.log` and
   `<domain>.error.log`. Use `flush=5s` if buffering the access log. Apply
   `disable_symlinks if_not_owner;` to managed site blocks and review deliberate
   symlinks whose owners differ. Merge the shipped logrotate pattern and update
   any log consumers that followed the former per-account paths.
3. For legacy WordPress Multisite media routing, point the hostname map at
   `/etc/nginx/wpms/<domain>/*.conf`. Create that directory under root ownership
   with no tenant write access. If legacy media depends on the map, create a
   root-owned `sites.conf` using one verified hostname and numeric site ID per
   line, such as `site.example.test 2;`. Consult the site's administrator for
   the current mapping and maintain it as sites change. The Nginx Helper plugin's
   tenant-owned uploads output is no longer a live configuration source.
4. For an explicitly enabled reverse-proxy cache, merge both shipped proxy
   cache files. Check any custom bypass rules and disable shared caching on
   routes that use additional kinds of authentication.
5. To adopt tracking-aware FastCGI caching on an existing installation, make
   a timestamped backup of `/etc/nginx/fastcgi_cache`, `fastcgi_https_map`,
   `fastcgi_params`, `includes/fastcgi_cache.conf` and
   `includes/rules_fastcgi_cache.conf` (all under `/etc/nginx/`).
   Load `includes/static_cache_map.conf` in the `http` block for the HSTS
   variable used by cache locations. Merge the templates together, preserving
   local bypass rules and purge allow addresses.
6. For the static policy, load `includes/static_cache_map.conf` in the
   `http` block and merge `includes/cache_static.conf` and
   `includes/rules_staticfiles.conf` together. Merge the HSTS setting in
   `includes/ssl.conf` to carry the site's TLS policy into cache locations.
   Clients with earlier long-lived asset responses may need a new asset URL
   to see a replacement immediately.
7. Run `sudo nginx -t` before reloading. After Nginx has opened the new access
   log, update each existing Fail2ban jail to read the matching daemon-owned
   log and reload Fail2ban. Use `sudo lemperctl site update --enable-fail2ban
   <domain>` for a managed site with a supported filter. A site created with
   an optional jail request stays installed if the jail could not be enabled.

`SERVER_PROFILE` selects `micro`, `small`, `medium`, `large` or automatic sizing
from RAM. The installer sets the shared FastCGI metadata zone and disk ceiling
to 8 MiB / 128 MiB for micro, 16 MiB / 256 MiB for small, and 100 MiB / 1 GiB
for medium and large. Existing hosts can adjust `keys_zone` and `max_size` in
`/etc/nginx/includes/fastcgi_cache_path.conf` for their active page count,
page sizes and available disk. Installation also tunes PHP-FPM and MariaDB. See
[resource sizing](ARCHITECTURE.md) and [site feature commands](CLI.md#site-features).

### Dedicated FastCGI and reverse-proxy caches

Use an enabled vhost with the stock FastCGI cache hooks, or a reverse-proxy
vhost with a standalone `#include /etc/nginx/includes/proxy_cache.conf;`
inside the location that contains `proxy_pass`. A vhost can enroll one
backend. Use its registered lowercase filename domain. Aliases share that
site's zone and retain separate cache keys.

```bash
sudo lemperctl site cache enable shop.example.com fastcgi --dry-run
sudo lemperctl site cache enable shop.example.com fastcgi
sudo lemperctl site cache enable app.example.com proxy
sudo lemperctl site cache status shop.example.com
sudo lemperctl site cache purge-url shop.example.com '/caf%C3%A9/'
sudo lemperctl site cache purge app.example.com
sudo lemperctl site cache disable shop.example.com
```

The command tests the full candidate configuration, atomically replaces the
site file and confirms replacement Nginx workers. It restores the previous
file on a failed reload. `purge-url` changes the key for the supplied escaped
path, its query variants and its aliases. It accepts a local path of up to
2,048 bytes with slashes, unreserved ASCII or well-formed percent escapes.
Use the exact escape spelling sent by clients. Each site has room for 64
distinct URL overrides. `purge` changes the default key for the whole site
and clears those overrides. Existing requests can finish with their old key.
These commands leave old cache files to Nginx's expiration while the zone is
active.

Each enrolled vhost reserves a 2 MiB key zone with a 64 MiB disk target.
Micro, small and larger hosts admit up to 4, 8 and 32 vhosts respectively.
Temporarily disabled sites retain their reservation. Disabling dedicated
caching or removing the vhost unloads its zone and retains the dedicated
cache directory under `/var/cache/lemper/nginx-sites/` for new zones. Existing
vhosts retain the cache path declared in their configuration. Clean up retired
directories separately after old workers exit. Nginx enforces `max_size`
asynchronously. Legacy zones use their existing budgets.

Dedicated enrollment does not add an HTTP purge handler. Perform TLS enable, disable and
removal with dedicated caching disabled, then enroll the active vhost again.
Certificate renewal can run with caching enabled. Operators rolling back to
legacy caching should refresh the site's legacy entries before reusing them.
The shared proxy policy now bypasses and declines to store authenticated,
cookie-bearing and client no-store or no-cache requests. It uses the origin
identity in its key and ignores `X-Cache-Purge`. Merge the updated proxy
include on existing shared-zone installations to opt into that behavior.
[Cache implementation and rollout](FASTCGI_CACHE_ISOLATION_PROPOSAL.md)

The optional worker can queue and verify these operations across a restart.
Install and enroll it separately from the hosting panel. Single-site WordPress
installations can opt into Nginx Helper and Autoptimize integration over a
dedicated PHP-account socket. [Operator cache worker](panel/FASTCGI_CACHE_HANDOFF.md#operator-cache-worker) ·
[WordPress MU plugin](panel/FASTCGI_CACHE_HANDOFF.md#wordpress-mu-plugin)

## PHP

LEMPer installs multiple PHP 8.2–8.5 runtimes, with 8.5 as the profile default.
The maintained Sury archive serves supported Debian/Ubuntu releases through its
managed signing-key package. Installation/update share source migration;
[the Resolute guide](UBUNTU_26_04.md) explains trust, backups and rollback.

Each runtime user has isolated FPM pools and Unix sockets. Pool temporary/session
directories remain outside public web roots. PHP 8.5 includes OPcache in its
binary. Optional loaders include ionCube and SourceGuardian.

Extensions use APT packages, with the OpenSwoole PPA when selected. PECL/PEAR is
not bundled; abandoned `geoip` and `mcrypt` extensions are excluded. Missing
extension packages are reported for deliberate upstream installation, such as
through [PIE](https://github.com/php/pie). Enable prerequisites in both CLI and
FPM before deploying an application.

PHP 8.1 is EOL and has no PHP2Shell vendor patch. See
[security updates and EOL migration](MAINTENANCE.md#php-security-updates-and-eol-migration),
[runtime defaults and Laravel](PHP_RUNTIME_LARAVEL.md), and
[application capabilities](APPLICATIONS.md).

## Optional services

| Component | Selection | Further guidance |
|---|---|---|
| MariaDB | `INSTALL_MYSQL`, `MYSQL_VERSION` | [Database accounts and backups](DATABASE.md); [native Resolute 11.8](UBUNTU_26_04.md) |
| PostgreSQL | `INSTALL_POSTGRES` | Profile options in [.env.dist](../.env.dist) |
| MongoDB | `INSTALL_MONGODB` | Profile options in [.env.dist](../.env.dist) |
| Redis/Valkey | `INSTALL_REDIS`, `REDIS_BACKEND` | Choose `redis` or `valkey` |
| Memcached | `INSTALL_MEMCACHED` | Profile options in [.env.dist](../.env.dist) |
| Bun.js | `INSTALL_BUNJS`, `BUNJS_VERSION` | Official amd64/arm64 binaries with published checksums; npm-compatible tooling |
| VSFTPD/Pure-FTPd | `INSTALL_FTP_SERVER`, `FTP_SERVER_NAME` | Select the server and its repository/source installer in the profile |
| Postfix/Dovecot | `INSTALL_MAILER` | [Mail accounts, domains and TLS](MAIL.md) |
| Knot authoritative DNS | `INSTALL_DNS`, `DNS_ROLE` | [DNS zones, transfers and verification](DNS.md) |
| Hosting panel | `INSTALL_PANEL`, `PANEL_ADMIN_HOST`, `PANEL_TENANT_HOST` | [Signed bundle and HTTPS setup](panel/PACKAGING.md) |
| Restic | `INSTALL_RESTIC` | [Encrypted data backups](DATA_BACKUP.md) |
| Monit | `INSTALL_MONITORING` | [Health checks and alerts](MONITORING.md) |
| Filesystem quotas | `INSTALL_QUOTA` | [Hosting plans](HOSTING.md) |

Use [service lifecycle commands](CLI.md#service-lifecycle) to install, update,
control or remove individual components. Bun's `source` installer selects the
official binary path; legacy `repo` selects the same path. It does not compile
Bun from source.

LEMPer-managed Memcached installations give the `memcache` and `www-data`
service accounts separate private sockets at
`/run/lemper-memcached-memcache/memcached.sock` and
`/run/lemper-memcached-www-data/memcached.sock`. With `MEMCACHED_SASL=true`,
the `memcache` instance instead accepts authenticated binary-protocol clients
on `127.0.0.1:11211`. Give each hosting tenant its own cache instance and
credentials when tenant applications need cache access.

Existing managed installations retain their listeners during a tooling update.
After preparing each client for the appropriate new endpoint, run
`sudo lemperctl stack install memcached --force`
to switch the two instances. The migration restarts the managed instances,
starts with empty caches, and saves the old configuration next to each instance
file with the suffix `.lemper-before-endpoints`. Existing SASL setups need
`sasl2-bin` and their saved credentials to retain the authenticated listener.

## Security

The stack supports Let's Encrypt certificates, Fail2ban, optional CrowdSec
(`INSTALL_CROWDSEC`) and ModSecurity v3 with OWASP CRS (`INSTALL_MODSEC`).
CrowdSec can enable WordPress/PHP scenarios; `lemperctl modsec` provides status,
reporting and tuning. These choices depend on the installed components and
profile; they do not guarantee an external security-test grade.

TLS uses RFC 7919 `ffdhe2048` defaults. Optional rate limiting, archive-deny rules
and secure session cookies supplement private-file and PHP execution restrictions.
Nginx/FPM status endpoints bind to loopback for local monitoring.

Wildcard certificates support Cloudflare or DigitalOcean DNS-01 for issuance
and renewal. Configure `ACME_DNS_PROVIDER` and `ACME_DNS_API_TOKEN`; unattended
issuance also requires a server hostname. Provider credentials are stored in a
root-only file. Certificate issuance needs a reachable domain/provider setup;
local tests do not validate public ACME challenges.

`ENCRYPT_CONFIG_AT_REST` enables encrypted LEMPer credentials with a root-only
key at `/etc/lemper/.config_key`. The current encryption format uses
AES-256-CBC/PBKDF2; it is not an authenticated-encryption format. Protect both
keys and backups and retain an offline recovery copy.

Accounts use restricted administration and key-only SSH defaults. See
[installation prerequisites](INSTALLATION.md), [account credentials](CLI.md#configuration-and-credentials),
and [native firewall recovery/UFW migration](FIREWALL.md).

## Web administration

The optional hosting panel uses separate administrator and tenant HTTPS origins.
Named MFA-protected operators can inspect stack health, manage hosting accounts and
run granted TLS and Nginx operations. Hosting users can browse or write files on an
enrolled site and use granted application, certificate, mailbox and DNS actions.
[Install the panel](panel/PACKAGING.md) · [Panel task status](panel/TASKS.md)

`INSTALL_WEB_ADMIN` enables the optional `/lcp/` tools; minimal profiles skip
them. The administration vhost uses HTTP Basic authentication with a dedicated
administrator verifier at `/etc/nginx/lemper-admin.htpasswd`. Normal hosting
credentials grant access only where hosting authentication is intentionally
configured. Use the configured HTTPS endpoint or a protected SSH tunnel before
entering management credentials.

The fallback listener binds to loopback. Forward port 8082 over SSH and open `http://127.0.0.1:8082/lcp/`. With TLS configured, use the administration hostname on port 8083.

| Tool | Path |
|---|---|
| Adminer SQL manager | `/lcp/dbadmin/` |
| TinyFileManager (during migration) | `/lcp/filemanager/` |
| OPcache status | `/lcp/opcache.php` |
| phpMemcachedAdmin | `/lcp/memcadmin/` |
| phpRedisAdmin | `/lcp/redisadmin/` |

Available tools also depend on installed services and PHP. The CLI and
[TUI](CLI.md) provide administration without web panels. Credentials remain in
protected local configuration; do not expose raw profiles or backup archives.

Operators can migrate hosting customers to the tenant panel one cohort at a
time. After every legacy login is accounted for, the cutover retires the file
route and preserves the sibling administration tools. [File-manager migration](panel/MIGRATION.md)

# Podman UAT report

## Standalone OWASP CRS updates on 2026-12-11

Tested tree `85c6e91f8457ed11fc64764e2e039a12dcf3575d` used a signed Panel
0.16.0 bundle and distribution-packaged Nginx. The Debian 12 and Ubuntu 24.04
ARM64 fixtures offered version-suffixed copies of the distribution packages
through a disposable signed APT repository.

| Case | Observed result on both distributions |
|---|---|
| Authorization and local rules | The dedicated grant allowed the CRS review. Locally edited packaged rules blocked the review. |
| Independent APT offers | With newer connector and engine packages available, the review and receipt contained only `modsecurity-crs`. Replacing the candidate after review caused the old confirmation to be rejected before queueing. |
| Rules activation | The original Nginx master started new workers. The connector and engine versions, local policy, and audit file were retained. The test site and both HTTPS panel origins responded. |
| Invalid rules and recovery | Native validation failed, the existing workers continued serving, and the job recorded an unconfirmed receipt. Host recovery restored the previous signed rules, validated and reloaded Nginx, and cleared the pending job. |

The signed bundle contained AMD64 and ARM64 binaries. Runtime verification
used ARM64. [ModSecurity package actions and recovery](panel/SERVICE_CONTROLS.md)

## Reviewed ModSecurity connector removal on 2026-12-11

Tested tree `4b6230e3db4acc7cfa7d959b2176b7afea94476b` used a signed Panel
0.16.0 bundle with distribution-packaged Nginx. Debian 12 ARM64 exercised
connector version `1.0.3-1+b2` and Ubuntu 24.04 ARM64 exercised `1.0.3-1build3`.

| Case | Observed result on both distributions |
|---|---|
| Access and configuration checks | The removal grant was required. Active policy, nested saved-site references, explicit loader references, and an unverifiable include blocked the review. |
| APT dependencies and stale confirmation | An installed reverse dependency blocked removal. Editing a saved include after review caused the gateway to reject the old confirmation. |
| Connector removal | The package receipt matched the one-package review. The existing Nginx master started new workers. The test site and both HTTPS panel origins responded, and the engine, CRS, policy files, audit log and saved configurations matched the originals. The recovery snapshot included the original Unicode map. |
| Validation failure and recovery | A fixture hook moved the test site's log directory during package removal. Native validation failed before dpkg processed the reload trigger. The original workers kept serving the site, and the receipt was unconfirmed. Restoring the directory allowed host validation, trigger processing, a graceful reload and acknowledgement. |

The signed bundle contained AMD64 and ARM64 binaries. Runtime verification
used ARM64. [ModSecurity package actions and recovery](panel/SERVICE_CONTROLS.md)

## Reviewed ModSecurity updates on 2026-12-11

Tested tree `b943350e8ca6cf05ac87d15b2933a1186de7c77c` used a signed Panel 0.16.0
bundle. The Debian 12 and Ubuntu 24.04 ARM64 fixtures used a disposable signed
APT repository with version-suffixed copies of the distribution packages.
Ubuntu exercised `libmodsecurity3t64` and Debian exercised `libmodsecurity3`.

| Case | Observed result on both distributions |
|---|---|
| CRS-only upgrade | New Nginx workers served the test site under the original master. The package receipt matched the review. |
| Connector and engine upgrade | A new Nginx master served the site. Both HTTPS panel origins responded, and the Nginx binary and backed-up policy files matched the originals. |
| Invalid CRS candidate | Native validation stopped activation, the package reload trigger stayed pending, and the existing workers kept serving the site. The host restored the previous signed fixture packages, validated Nginx, and acknowledged the unconfirmed request. |

The signed build produced AMD64 and ARM64 binaries. Runtime checks used ARM64.
[ModSecurity package actions and recovery](panel/SERVICE_CONTROLS.md)

## Reviewed ModSecurity installation on 2026-12-11

The signed Panel 0.16.0 fixture installed the reviewed connector and OWASP CRS
on distribution-packaged Nginx in Ubuntu 24.04 and Debian 12 ARM64 containers.
The job receipt matched the package review. The fixture verified the site
response, the existing Nginx binary and master PID, the detection-only starter
policy, and both panel origins after the job. After a test site enrolled the
policy, the enforcement review returned a valid revision.

| Runtime fixture | Connector | CRS | Engine |
|---|---|---|---|
| Ubuntu 24.04 ARM64 | `1.0.3-1build3` | `3.3.5-2` | `libmodsecurity3t64` |
| Debian 12 ARM64 | `1.0.3-1+b2` | `3.3.4-1+deb12u3` | `libmodsecurity3` |

The signed build produced Linux AMD64 and ARM64 binaries. The shared live UAT
runs source-built Nginx 1.30.8 and reports the connector as absent. The two
distribution fixtures provide the runtime evidence for the package action.
[ModSecurity service controls](panel/SERVICE_CONTROLS.md#modsecurity-policy)

## Hosting panel and stack on 2026-12-01

The local full-profile UAT used `5ece52e` on Ubuntu 24.04 arm64 with systemd.
It bootstrapped the core 4.0.0 CLI from the checkout archive and installed a locally
signed Panel 0.16.0 bundle. The Mac accessed separate admin and tenant HTTPS origins
through loopback port 9443 using a local CA. Nginx 1.30.8 served the demo site with
PHP-FPM 8.5.13. MariaDB, PostgreSQL, Valkey, Memcached, Knot, Postfix, Dovecot,
Pure-FTPd and Fail2ban were active. Bun 1.4.5 and Restic were installed.

| Verification | Observed result |
|---|---|
| Panel access | The admin redeemed an invitation, signed in with MFA, and opened the stack overview and hosting plans. A separate tenant redeemed an invitation and signed in on the tenant origin. |
| Hosting resources | The tenant browsed and downloaded a file from its enrolled PHP site, saw its assigned mailbox aliases, and opened its Knot zone. The fixture published a writable workspace and DNS-edit grant. This smoke run covered read paths for those two resources. |
| Local DNS and quotas | Knot returned authoritative answers over UDP and TCP for the fixture zone. An ext4 `/home` volume verified user quotas and supplied two hosting plans. |

The install used a pinned source Nginx version, an alternate signed MariaDB mirror,
component-level recovery after a profile reset, and container-specific HTTPS and
Memcached unit overrides. Public delegation, public mail delivery, ACME issuance,
browser UX review and production upgrades have separate acceptance scopes.
[Panel packaging](panel/PACKAGING.md) · [Production UAT](PRODUCTION_UAT.md)

Separate fixture-signed cache runs passed on Debian 12 and Ubuntu 24.04 arm64. They
covered the operator worker and the real WordPress bridge, including old stylesheet
retrieval and unchanged neighboring cache hits. The Ubuntu 24.04 pre-commit Bats run
reported 822 passing tests for this change. These results describe the implementation
revision and were reviewed as existing evidence during the documentation audit.
[Cache platform and plugin versions](panel/FASTCGI_CACHE_HANDOFF.md#wordpress-mu-plugin)

## Nginx application profiles on 2026-11-29

The working tree on `fix/nginx-cache-policy` at base `181689b` ran in a
disposable Ubuntu 24.04 ARM64 container. Sites were created with `lemperctl
site create` and served through Nginx 1.24.0 and a tenant PHP 8.3.6 FPM Unix
socket. Applications used MariaDB 10.11.14 or SQLite as appropriate. The
webmail tests used a local Dovecot mailbox.

**All 22 requested CLI profiles passed across the initial run and the ownCloud
Core 11 retest.** Sendy and XenForo were excluded. The initial run covered 20
working web profiles after a PHP-FPM reload and one console application.
The ownCloud follow-up used a fresh Ubuntu 24.04 ARM64 test environment.

| CLI profile | Application behavior observed |
|---|---|
| `default` | An HTTP endpoint returned `LEMPer PHP 8.3.6 fpm-fcgi`. |
| `wordpress` | Published a post with WP-CLI and read its title and content through the WordPress REST API. |
| `wordpress-ms` | Created a subsite and fetched its homepage at `/uat/` with the title `UATSubsite`. |
| `woocommerce` | Created a product and read `E2E Batik` with price `2500` in minor units through the Store API. |
| `laravel`, `lumen`, `codeigniter`, `symfony` | Dispatched a test controller in each installed framework. Each JSON response contained route value `42` and query value `mobile`. The fresh Symfony project needed a defined route. |
| `drupal` | Initialized Drupal 11.4.14 with SQLite and fetched the site's login form. |
| `phalcon`, `phalcon-micro`, `phalcon-modules` | Generated the upstream skeletons and served their Phalcon welcome views. The modules console also ran. |
| `phalcon-cli` | Ran the generated `./run` as the tenant and received the Phalcon CLI welcome message. The project has no HTTP index. |
| `slim` | The upstream `/users` route returned five users in JSON. |
| `mybb` | Completed the installer through HTTP forms with SQLite, then opened the board and the rewritten forum URL `/forum-2.html`. |
| `snappymail`, `roundcube` | Logged into both webmail clients through Dovecot IMAP. SnappyMail read the seeded message subject and Roundcube rendered the inbox. |
| `phplist`, `ojs`, `mautic` | Installed the MariaDB schemas and logged into the web interfaces. Reached the phpList dashboard, the OJS Hosted Journals page and the Mautic dashboard. |
| `nextcloud` | Installed with `occ`, uploaded a file through authenticated WebDAV (201), downloaded it (200) and compared the bytes. |
| `owncloud` | `lemperctl site create --install-app` selected Core 11.1.0 and verified its published SHA-256. Initialized SQLite with `occ` on PHP 8.3.6. Both `occ status` and HTTP `/status.php` reported installed version 11.1.0. WebDAV required authentication (401), accepted an upload (201) and returned the identical 1,024 bytes (200). PHP 8.2 was rejected before creating a site. |

The initial ownCloud run used the legacy 10.16.0 distribution, which rejects
PHP 8. The Core 11 installer resolves the highest numeric 11.x tag and verifies
its matching release. The linked Core 11.0.1 package also passed SQLite
installation and `occ status` on PHP 8.3.6. The HTTP and WebDAV retest used
11.1.0. Nginx denied access to the config, data marker and release receipt with
HTTP 404. The 40 targeted application and Nginx template tests passed.

### Mounts and legacy includes

Added a real Laravel app at `/demo` with `lemperctl site app add`, updated
its runtime selection and removed the mount. The controller returned the
expected JSON after add and update. After removal, the old URL returned 404
and the standalone Laravel site still served the controller. The first request
immediately after add reached the old Nginx configuration during graceful reload.

| Legacy template | Result |
|---|---|
| Moodle | Installed 5.3.1, created a course, logged in through the browser form and opened that course. The theme's slash-argument URL served CSS. Moodle required MariaDB 11.4 or later, so this case used a separate MariaDB 11.4.14 instance. |
| BoxBilling | The 4.22.1.5 web installer created 63 tables. Its 32-character session columns caused an application error page with HTTP 200 under LEMPer's 48-character session IDs. Widening `session.id` and `cart.session_id` to 128 characters in the **test database** let the client area, admin login and order page render and a cart persist. Unmodified upstream schemas still need this adjustment. |
| WordPress plugin includes | Compiled Better WP Security, W3 Total Cache and WP Super Cache in real server blocks. Verified the Better WP Security login redirect and form, the WP Super Cache admin redirect with a query string, and WordPress post retrieval through the W3TC and WPSC vhosts. Plugin-specific cache generation was outside this run. |

### Fixes and test limits

The run corrected Composer bootstrap checks and Symfony package selection,
Phalcon generation into a pre-created site root and console executable modes,
ownCloud archive extraction and startup checks, and permission normalization
from a private working directory. Two legacy WordPress includes also needed
repairs before Nginx could load them. Better WP Security contained an HTTP-only
`map` inside a server block, and WP Super Cache declared `location /` twice.

CodeIgniter's Composer PSR-3 interfaces conflicted with the optional native
`php-psr` extension in the fixture. CodeIgniter and the Phalcon 5.9.3 apps
ran together after disabling that extension. The Phalcon DevTools generator
used PHP 8.2 for its own dependencies. During a later reload a Laravel PHP-FPM
worker exited with SIGSEGV and returned 502. Moving aside the test tenant's
on-disk OPcache and restarting FPM restored service. The subsequent reload and
application checks passed. The cause of that worker crash remains unconfirmed.

`nginx -t`, Bash syntax and sourced ShellCheck passed for the changed shell
sources in this run. All 50 targeted Bats cases passed across
`application_capabilities`, `plugin_conventions`, `nginx_vhost_templates`,
`application_releases` and `additional_applications`. Outbound email delivery
was outside the test scope. The fixture had no sendmail transport for Multisite
notifications.

## Earlier acceptance runs

The `9b3963e` release candidate passed 24/24 CI jobs, 534 Bats tests and
native amd64 archive acceptance on three distributions. The release and
production UAT guides record later verification and its scope.
[Retained candidate artifacts](RELEASE_V4.md#verified-candidate-9b3963e) · [Production UAT](PRODUCTION_UAT.md)

The dated results below preserve the original Podman acceptance snapshot.

Date: 2026-11-20. Target: the uncommitted `3.x.x` working tree, based on
`8e52740`. Procedure: [DEVELOPER.md §3.4.4](../DEVELOPER.md#344-real-installation-and-cli-uat).

## Results

The source-profile UAT passed all 23 real-service acceptance cases. The final
legacy installer run passed all 14 tests, and the full isolated Bats suite
passed all 308 tests. UAT-discovered defects were fixed and retested.

| Check | Result |
|---|---|
| Real CLI acceptance, source Nginx profile | 23/23 passed, exit 0 |
| Legacy installer tests, `shunit2/run_test.sh` | 14/14 passed, exit 0 |
| Full Bats suite, `bats tests/ tests/unit/` | 308/308 passed, exit 0 |
| ShellCheck 0.11.0 with sourced-file analysis | Passed |
| Bashate with the CI ignore list, including UAT scripts | Passed |
| Bash syntax | 106 shell files passed |
| Workflow YAML parsing | 2 workflows parsed |
| `git diff --check` | Passed |

An earlier CLI run finished at 21/23. CORS reload readiness and verification of
the custom checkout configuration backup were corrected before the final run.
The final checks require an actual FastCGI cache `HIT` with CORS headers, and
restore a deliberately modified synthetic configuration file before validating
Nginx and PHP HTTP again.

## Environment and provisioning

| Item | Value |
|---|---|
| Podman machine | `podman-machine-default`, running, libkrun, ARM64 |
| Machine resources | 4 CPUs, 3814 MiB memory |
| UAT container | `lemper-uat-ubuntu24`, Ubuntu 24.04 ARM64 |
| Service manager | systemd 255 as PID 1 |
| Container resources | 2 CPU quota, 3 GiB memory |
| Isolation | Privileged systemd container, private cgroup namespace, no published ports |
| Checkout | Project mounted read-only at `/source`; public code copied to `/checkout` |
| Separate unit-test container | `lemper-alignment-tests`; no LEMP provisioning |
| Nginx | 1.30.7, built natively from official source; PAM and cache-purge modules |
| Primary PHP | 8.5.13; PHP 8.4.28 installed and removed during acceptance |
| Database | MariaDB 11.4.14; PostgreSQL also provisioned |
| Certbot | 5.10.0; staging account registration passed |

Provisioning followed the guide's cleanup, dependency installer, and legacy
installer-test path. Initial failures were repaired in the disposable container
and in repository source. The final legacy run tested repeated installation on
that corrected provisioned environment. This was not a separate clean run of
the top-level `install.sh` after every fix. Fresh encrypted-configuration seeding
and preservation were also checked by isolated regression tests.

The synthetic profile uses PHP 8.5, the `small` resource profile, encrypted
installed configuration, key-only SSH on port 2269, PostgreSQL, Memcached,
Valkey, Pure-FTPd, and Fail2ban. It disables swap, firewall installation, MongoDB,
CrowdSec, mail, and public certificate issuance. The source Nginx profile also
disables ModSecurity and optional modules such as Brotli/VTS, keeping PAM and
cache-purge enabled.

## Real acceptance coverage

The acceptance script exercises 23 cases against installed packages and services:

| Cases | Evidence checked |
|---|---|
| Configuration and provisioned services | Strict installed-config schema; active Nginx, PHP-FPM, MariaDB, PostgreSQL, Memcached, Valkey, Pure-FTPd, Fail2ban |
| Database authentication and WordPress | Authenticated SQL query; installed WordPress responds over HTTP |
| PHP 8.4 install and HTTP | Real packages and per-user FPM pool; positional site creation serves PHP 8.4 |
| PHP restart, reload, status, update | All-version control and selected-version control/update |
| Batch CORS/cache and dry run | Both sites updated; PHP response carries CORS headers on a cache hit; OPTIONS returns 204; dry run preserves vhost hash |
| Site state and referenced-PHP guard | Disable/enable and repeated enable work; removal refuses PHP referenced by a managed site |
| TLS and SSH | HTTPS verifies against the generated CA; HTTPS disable returns to HTTP; strict host-key-verified SSH key login succeeds |
| Configuration backup/restore | Archive verifies; changed configuration is restored; Nginx validates and PHP serves HTTP afterward |
| Retained data and purge | Ordinary removal keeps content; explicit purge removes the owned webroot |
| Shared PHP assets and installed EOL branch | PHP 8.4 removal preserves PHP 8.5; new PHP 8.1 install is rejected; externally installed PHP 8.1 remains manageable and requires force to remove |
| WordPress database purge and surviving services | Owned database is deleted; Nginx, PHP 8.5, and MariaDB remain active |

## Fixes identified through UAT

| Observed problem | Repository change |
|---|---|
| Container-mounted `/etc/hosts` could not be replaced with a rename | In-place hosts updates retain the inode and unrelated aliases |
| Certbot could wait interactively or select the wrong account directory | Optional package-only installation; unattended account operations; configured-server account lookup |
| Sourcing installer helpers selected `/checkout/scripts` as the project root | Checkout-root default while preserving explicit overrides |
| Installed CLI configuration lacked installer settings or rejected its metadata | Validated fresh configuration seeding, immediate encryption, accepted hostname/SSH metadata, existing-config preservation |
| Source Nginx release lookup/download failed; cache-purge branch was obsolete | Explicit-version handling, official release-tag lookup and archive fallback, literal configure arguments, current cache-purge branch |
| MyGuard metadata selected incompatible binary/configuration packages | Reject repository installation when its selected Nginx binary is not supplied by MyGuard |
| Repeated site enabling and HTTPS enabling were unreliable | Idempotent site-state driver; existing certificates reused without implicit renewal |
| Ubuntu's socket-activated SSH listener did not follow updated policy | Socket-aware service-policy refresh and rollback reapplication |
| Operation-lock umask made public installer assets unreadable | Restore callback umask; executable public WP CLI asset |
| CORS directives failed at server scope or vanished in cached PHP locations | Valid server-scope snippet and per-site includes after active cache directives, preserving edited origin policy |
| Backup creation accepted a custom checkout `.env` that verification rejected | Permit the exact locally recorded/explicit legacy path after traversal and code exclusions |
| Detailed legacy command help fell back to global help | Command-specific public help before root/private-config loading |

## Limitations

- **Default MyGuard repository installation did not pass on ARM64.** Its
  `nginx-common` candidate was `3:1.31.9-1myguard2~noble`, but the Nginx binary
  candidate was Ubuntu's `1.24.0-2ubuntu7.21`. Source-profile success does not
  establish repository-profile compatibility.
- This run covers Ubuntu 24.04 ARM64. An AMD64 container probe returned
  `Exec format error`; Debian and other Ubuntu releases were not live-tested.
- TLS tests used a generated local CA with certificate verification enabled.
  Let's Encrypt staging account registration succeeded; public HTTP-01/DNS-01
  challenges and production certificates were not exercised.
- Disabled services/modules, interactive TUI flows, and externally reachable
  network/firewall behavior are not established by this run.
- Downloaded package versions reflect repositories on the test date; slow PHP
  PPA downloads affected runtime. The UAT does not pin every dependency.

## Reproduction and retained evidence

Use the container build, source-profile preparation, provisioning, and acceptance
commands in [DEVELOPER.md §3.4.4](../DEVELOPER.md#344-real-installation-and-cli-uat).
The safety guard requires root, Podman's container marker, systemd PID 1, and
`/run/lemper-uat/authorized`. Do not run this script on the workstation or a live
server. Do not run the ordinary Bats suite inside the provisioned container:
isolated unit tests may assume services are absent and remove provisioning.

Final acceptance evidence is retained in the UAT container:

```text
/var/log/lemper-uat/cli-summary-verified.log
/var/log/lemper-uat/cli/*.log
/var/log/lemper-uat/shunit-final.log
```

Unit/lint logs are retained in the separate test container:

```text
/tmp/lemper-final-bats.log
/tmp/lemper-final-shellcheck.log
/tmp/lemper-final-bashate.log
```

Logs and backups remain container-local; raw installer logs and backup archives
may contain synthetic credentials and must not be published. This report includes
no credentials, private keys, decrypted configuration, or backup contents.

After capturing results, both task containers were stopped. Other containers and
the running Podman machine were preserved. No commits or pushes were made during UAT.

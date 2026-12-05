# LEMPer command-line guide

`lemperctl` is the public command; `lemper-cli` remains a compatibility alias.
Run administration commands with sudo. Most commands provide `--help`:

```bash
lemperctl --help
lemperctl site --help
lemperctl stack --help
sudo lemperctl tui
```

The TUI provides service management, live logs, guided site creation and
benchmarks. The following examples use the same CLI handlers.

## Accounts and sites

Create a non-root runtime account before deploying its website:

```bash
sudo lemperctl account webowner
sudo lemperctl site create example.com --type=wordpress --runtime=php@8.5 \
  --runtime-user=webowner --install-skeleton
sudo lemperctl site show example.com --all
sudo lemperctl site show example.com --json
sudo lemperctl site update example.com --ssl-enable
sudo lemperctl site enable example.com
sudo lemperctl site disable example.com
```

Site creation renders the shared Nginx server stub with the selected app's
document root and routing rules. `site update` retains local vhost edits.
FastCGI caching requires both managed cache hooks in the selected profile.
See the [Nginx template layout](../etc/nginx/vhost/README.md).

Application installation is opt-in. Available types, release sources, setup
routes and manual licensed deployments are grouped in
[application capabilities](APPLICATIONS.md). Laravel root/subpath deployments
and runtime switching are covered in [PHP and Laravel](PHP_RUNTIME_LARAVEL.md).
Diagnostics redact credential-bearing fields; `--json` implies `--all`.

The Nginx default host and new sites without an installed application use the
same self-contained welcome page, with links to the v4 guides. It loads no
external fonts or scripts and asks search engines not to index the placeholder.
New-site pages display the escaped domain name. Replace the placeholder
`index.html` in the site's configured document root when publishing your content;
an existing application's entry point should be preserved. This page indicates
a placeholder response, not the health of PHP, databases or other services.

`site add` aliases `create`; `manage`/`mod` alias `update`; `delete` aliases
`remove`. Legacy creation flags remain accepted. Batch commands validate domains
and conflicting actions before mutation, return failure if any target fails,
and validate/reload Nginx after the batch.

For a local development domain, pass a private address and arrange the matching
domain/IP entry in the client machine's hosts file:

```bash
sudo lemperctl site create example.test --type=wordpress --runtime=php@8.5 \
  --runtime-user=webowner --ipv4=127.0.10.1 --install-skeleton
```

Use an address reachable from the browser's machine; loopback addresses refer to
that machine itself.

## Site features

```bash
sudo lemperctl site mod --enable-ssl example.com
sudo lemperctl site mod --enable-fastcgi-cache example.com
sudo lemperctl site cache enable example.com fastcgi
sudo lemperctl site cache purge-url example.com /article/
sudo lemperctl site mod --enable-cors example.com
sudo lemperctl site mod --disable-cors example.com
```

CORS allows every origin by default. To restrict it, edit the generated
`set $cors` line in `/etc/nginx/includes/cors-example.com.conf`, validate Nginx
and reload it. Enable caching only when appropriate for the application's
authentication and session behavior. See [web and security features](FEATURES.md).

With an enrolled cache worker, `site cache job submit SITE OPERATION REQUEST_ID [PATH]`
and `site cache job status SITE JOB_ID` submit and check durable operator jobs.
`purge_url` takes an escaped local path, and `purge_site` purges the site's cache.
[Worker enrollment and examples](panel/FASTCGI_CACHE_HANDOFF.md#operator-cache-worker)

## Site ownership and removal

```bash
sudo lemperctl site remove example.com
sudo lemperctl site remove example.com --purge
sudo lemperctl site adopt legacy.example.com --runtime-user=webowner --runtime=php@8.1
```

Removal retains application data by default. `--purge` deletes the recorded
document root and site-owned database only after ownership/reference checks.
Shared accounts, PHP pools, certificates and service packages remain. Private
siblings outside the document root need deliberate cleanup; see
[application removal limits](APPLICATIONS.md).

`--yes` skips confirmation; `--dry-run` makes no changes. Adoption checks the
configured document root and its owner and asks you to assert ownership of the
recorded database. Explicit `--webroot` must match that root. Adoption changes
metadata; it does not install or migrate PHP. Legacy EOL runtimes can be recorded
for management; new PHP installation is restricted to supported versions.

## Service lifecycle

```bash
sudo lemperctl stack status nginx
sudo lemperctl stack reload nginx
sudo lemperctl stack install php --php-version 8.5
sudo lemperctl stack restart php
sudo lemperctl stack restart php --php-version 8.5
sudo lemperctl stack update php --php-version 8.4
sudo lemperctl stack remove php --php-version 8.1 --yes
```

The Nginx reload runs `nginx -t` under the core operation lock and works while the
panel is offline. [Administrator Nginx controls and recovery](panel/SERVICE_CONTROLS.md)

On a host migrating TinyFileManager, `sudo lemperctl panel migration review`
lists the legacy logins, their reviewed roots and each owner's cutover status.
Use `panel checkpoint NAME` before a panel package update and
`panel restore-checkpoint NAME` to recover its account stores on the matching
installation and binary. [Migration and rollback procedure](panel/MIGRATION.md)

On a panel host, `sudo lemperctl panel stage-snappymail SUBJECT SITE` prepares a verified
release for a customer's enrolled webmail site. The customer reviews and activates it from
**Web apps**. [Prepare the site and grant deployment](panel/WEB_APPS.md#deploy-snappymail)

PHP installation supports 8.2–8.5. Control/update without a version targets all
installed versions; control acts on FPM instances. Multi-version removal requires
`--php-version` or `--all-versions`, and site references block removal.
EOL migration remains explicit; see [updates and recovery](MAINTENANCE.md).

Lifecycle commands use installed configuration and the deployed release under `/opt/lemper/current`. Pass `--source-dir` to explicitly select a trusted checkout. Removal
requires provisioning markers; `--force` permits deliberate removal of a
pre-existing component while retaining site-reference checks. Full-stack
installation uses `stack install --all --config FILE`; see
[installation](INSTALLATION.md).

## Configuration and credentials

```bash
sudo lemperctl config check
sudo lemperctl stack config php --default-runtime=php@8.4
```

Configuration is validated before loading. `config check` also rejects unknown
options and unsupported PHP versions; normal runtime loading preserves unknown
legacy settings for upgrades. PHP default changes preserve profile encryption
and leave existing sites' explicit runtimes intact.

For a profile encrypted with a custom passphrase, supply one line on standard
input, for example `sudo lemperctl --config-password-stdin config check < /root/lemper.pass`
from a shell with access to that file. The installed key file continues to work unattended.
Use `--dbport` for a database port. The dispatcher rejects the historical inline passphrase options.

Each new hosting account receives an independently generated password.
Hosting accounts have no sudo access by default. `account --admin` grants a new
account restricted service administration and web administration access. `account --restrict-sudo USERNAME`
deliberately migrates a recorded account away from broad sudo permissions.
Account credentials are stored privately in `/etc/lemper/accounts/USERNAME.conf`
and are not printed in installation output. See [hosting plans](HOSTING.md).

### Web administration accounts

The Nginx management listener reads `/etc/nginx/lemper-admin.htpasswd`.
Fresh web administration installations enroll the default installer account.
`lemperctl account --admin USERNAME` enrolls a newly created administrator.
Ordinary hosting accounts are excluded. Keep any `/srv/.htpasswd` used by custom
sites separate and enroll existing management users only after reviewing their role.

To enroll an existing administrator or rotate their web password, use the interactive
`htpasswd` command from `apache2-utils`. Confirm that `/etc/nginx` is root-owned
and that any existing verifier is a regular root-owned file. Initialize the file
only if it is missing, then edit it without `-c` so other administrators are retained.

```bash
if ! sudo test -e /etc/nginx/lemper-admin.htpasswd; then
    sudo install -o root -g www-data -m 0640 /dev/null /etc/nginx/lemper-admin.htpasswd
fi
sudo htpasswd -B /etc/nginx/lemper-admin.htpasswd USERNAME
sudo chown root:www-data /etc/nginx/lemper-admin.htpasswd
sudo chmod 0640 /etc/nginx/lemper-admin.htpasswd
```

Web password rotation leaves the system password unchanged. Remove a web grant
with `sudo htpasswd -D /etc/nginx/lemper-admin.htpasswd USERNAME`.

## Databases, mail and optional services

| Task | Guide |
|---|---|
| SQL accounts, domain backups, restore and retention | [Database management](DATABASE.md) |
| Multi-domain SMTP/IMAP accounts, aliases and DNS | [Mail hosting](MAIL.md) |
| Disk/inode plans and account quotas | [Hosting](HOSTING.md) |
| Restic application/mail backups | [Data backups](DATA_BACKUP.md) |
| Native nftables and UFW migration | [Firewall](FIREWALL.md) |
| Monit health checks and alerts | [Monitoring](MONITORING.md) |
| Configuration backups and package updates | [Maintenance](MAINTENANCE.md) |

## Benchmarks

```bash
sudo lemperctl bench
sudo lemperctl bench --hardware --disk
sudo lemperctl bench --network --size 100 --timeout 60
sudo lemperctl bench --disk --disk-size 1024
```

Benchmarks report hardware, disk read/write speed and network download speed.
Failed endpoints are reported as unavailable. Network tests download the selected
size from each endpoint (32 MB by default), consuming bandwidth; use
`--hardware --disk` to omit them. The TUI's Benchmark menu exposes the same tests.

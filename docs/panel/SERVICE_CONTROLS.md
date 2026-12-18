# Administrator service controls

Open **Stack overview** to see every component registered with LEMPer Stack,
including optional components that have no installation evidence on this host.
The overview is an inventory and health view: each component row has a single
**Manage** link that opens its component console at `/services/{component}/`.
The console shows detected installation and LEMPer ownership, live systemd
health and boot state, and the reviewed actions available for that component.
Its action list is derived from those observations, registered operation
support, package capabilities and the administrator's current grants. A
component without a supported panel operation—such as an absent Certbot
installation—shows an explanatory notice instead of an **Install** button; use
host tooling or `lemperctl` for operations the panel does not offer. Listed
components can have distribution, architecture or package-source requirements.
[Core service lifecycle](../CLI.md#service-lifecycle)

## Stop a managed service

Open the component console and select **Stop** for the active instance.
Each instance requires a separate grant such as `service.crowdsec.stop`
or `service.memcached-www-data.stop`. Keep the matching Start permission
available for recovery. Grant changes require a new stack generation and
inventory publication.

The console checks systemd stop capability and dependencies. Review checks
ownership, configuration and pending work again. Stop Postfix before its
mail dependencies. Move enabled sites off a PHP branch before stopping it.
Knot and named PostgreSQL clusters retain their zone and workload checks.
The generic PostgreSQL action cannot stop a cluster.

Drain clients and plan for downtime before confirming. Database and cache
clients can lose access, monitoring can stop sending alerts, and security
services can stop protecting the host. Stop preserves boot settings. The
new actions check for an inactive unit, no main process and an unchanged
boot setting. An unconfirmed stop blocks further changes until an operator
checks the host and acknowledges the receipt.

## Live service states

Each authorized **Stack overview** or component-console request reads the
listed systemd units directly as the panel administrator service account. The
overview checks again 2.5 seconds after each response while the tab is visible
and checks on return. Search by component or instance and filter by state.
Filters persist across updates. With JavaScript disabled, reload to query the
units again. Starting and stopping are transitional states. A missing or failed
probe shows **Unknown**. A connection error marks the previous display as stale.
The component console uses the same live probe for health and persistent boot
state, displays those separately from the published inventory time, and limits
state-dependent actions to the observations it can verify. Reload the console
to refresh these readings. Package-only entries have no systemd boot state.
Opening an action starts a review. The gateway checks package availability,
branch ownership and workload dependencies during review and confirmation.

Installation, ownership and newly discovered units come from published
inventory. The table shows its inventory time separately from the service
check time. Account and site details stay at their page-load values.

After a service mutation returns a receipt, the gateway waits for a separate
systemd job to publish the inventory. This lets the publisher assign file groups
without granting that permission to the gateway. If publication fails, check
`journalctl -t lemper-panel` and the service on the host. The receipt still
records the action outcome. Successful package workers use the same publisher
after releasing their locks. Rejected package reviews and status queries do
not trigger publication.

Panel installation and upgrades enable `lemper-panel-reconcile.timer`. It
checks for external changes, including service crashes and starts through
`lemperctl`, about a minute after activation and a minute after each run
finishes. A busy operation or inventory lock defers the check to the next run.
The timer updates an existing installation with published administrator grants.
It does not initialize inventory or change grants. If the operator identity
or grants no longer match, the dashboard is withdrawn until full publication.

## Following a confirmed operation

After review and confirmation, the activity log shows elapsed time, the request
ID and the steps reported by the adapter, such as applying and verifying a change.
The panel only shows known stages. A stage alone does not confirm success.
Check the final result and the service health on the component console.

For package jobs, the browser switches to the receipt URL and checks the job
1.8 seconds after each response while visible. Reload that URL to resume, or
open **Latest job** from the package review. Brief steps may finish between
checks. Without JavaScript, use **Refresh job status** on the receipt.

If the connection drops during submission, the operation may still finish.
Check the receipt or verify the host state before opening another review.
Only read requests retry automatically.

To check the inventory schedule,
run `systemctl list-timers lemper-panel-reconcile.timer`. For reconciliation
errors, check `journalctl -u lemper-panel-reconcile.service`.

## Review and reload Nginx

An operator with the local stack's `service.nginx.reload` grant can validate the
current Nginx configuration, review which registered sites share the instance and
request a graceful reload. A reload applies to **every listener and virtual host**
on that instance, including panel origins and sites outside the LEMPer registry.
Open the Nginx component console at `/services/nginx/` and choose the reload
review. The existing `/services/nginx` route remains the Nginx reload review so
existing links and bookmarks keep their meaning.

## Enable the control

1. Install panel 0.14.0 or later and enroll the named administrator for local stack health.
   Verify the operator's Unix identity and the independent `localhost` binding.
   Use a running Nginx provisioned by LEMPer. The installer records ownership in
   `/etc/lemper/installed/nginx`. It deliberately leaves a pre-existing Nginx
   under its original management. [Stack enrollment](PACKAGING.md#give-an-administrator-read-only-stack-access)
2. In the operator's existing `kind: "stack"` resource in the root-owned
   `/etc/lemper/panel/enrollments.json`, retain `health.read`, add
   `service.nginx.reload` and increment `generation`. Keep the existing owner,
   resource ID and independently verified binding. Replace the enrollment under
   the core operation lock, then publish it.

   ```bash
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   ```

3. On the administrator HTTPS origin, open the Nginx component console at
   `/services/nginx/` and choose the reload review. Review the configuration
   check, current service state and affected registered domains. Submit within
   ten minutes of administrator sign-in, using an unused authenticator code. If
   you just used a code to sign in, wait for the next one. When the configuration
   or grant changes, open a fresh review. An invalid configuration needs
   correction on the host before it can be reloaded.

To withdraw control while preserving the operator's overview, remove
`service.nginx.reload`, increment the grant generation and republish.

## Check a reload or recover at the CLI

A successful result means Nginx remained active and the adapter observed a new
worker generation. Check a hosted URL when you need to verify application
behavior. An **unconfirmed** result means the adapter could not establish that
the reviewed reload took effect. Inspect the Nginx unit and a served site before
deciding whether another reload is needed. The root-owned operation records are
under `/var/lib/lemper-panel-services/`, grouped by installation and request ID.

If the panel or its gateway is offline, use the core CLI on the hosting server.
After correcting any configuration error, reload and check the relevant site.
The CLI runs the native configuration test under the shared operation lock
before asking systemd to reload.

```bash
sudo nginx -t
sudo lemperctl stack reload nginx
sudo lemperctl stack status nginx
```

An interrupted or unconfirmed submission can leave a pending request that blocks further
panel reloads. Find its ID in the panel result or the current installation's root-owned
`pending` file. Once you have checked a served site and reconciled the running configuration,
acknowledge that exact ID at the CLI.

```bash
sudo lemperctl panel acknowledge-nginx REQUEST_ID
```

Acknowledgement clears the pending request under the core lock. It preserves the receipt
and its original outcome. It can run with the panel services stopped.

## Supported Nginx configurations

The control recognizes the stock Debian 12, Ubuntu 24.04 and bundled LEMPer
service profile with `/usr/sbin/nginx`, `/etc/nginx/nginx.conf` and
`/run/nginx.pid`. It checks root-controlled includes under `/etc/nginx`,
`/usr/share/nginx` and `/etc/letsencrypt`. The review accommodates up to
256 enabled registered sites and an 8 MiB effective configuration. A stopped
or failed service shows **Not checked** for configuration validation.

Use the host CLI for instances with systemd drop-ins, a different configuration
root or includes outside those directories. [Core service lifecycle](../CLI.md#service-lifecycle)

## Manage PHP-FPM instances

The panel supports PHP-FPM 8.2, 8.3, 8.4 and 8.5. Each branch has its own
service grants and review. For example, add `service.php84.start` to grant
startup for PHP 8.4. Keep `health.read`, advance the local stack grant generation,
and republish inventory after changing the grant.

| Grant suffix | Operation and verification |
|---|---|
| `.start` | Start a stopped instance after native validation. Verify the running process and configured Unix listeners. |
| `.stop` | Stop an active branch with no enabled registered sites using it. |
| `.restart` | Restart a running instance after native validation. Verify a new systemd invocation and listening Unix sockets. Requests across the instance's pools can be interrupted. |
| `.enable` | Enable a disabled instance at boot after native validation. Verify persistent activation and preserve the current running state. |
| `.disable` | Disable an enabled instance at boot when no enabled registered site depends on that branch. Verify persistent deactivation and preserve the current running state. |

In the **PHP** component console at `/services/php/`, choose a reported PHP-FPM branch.
Each branch has its own console at `/services/php-fpm/{branch}/`.
The existing `/services/php-fpm` route remains the PHP 8.3 start review, and
`/services/php-fpm/{branch}/{action}` remains the branch review compatibility
route.
The review shows its installed version, package source, runtime and boot
state, and registered sites with known references. Other workloads can share
its pools. Actions require the branch-specific LEMPer marker, the stock
packaged unit and binary, and a fresh administrator session with an unused
authenticator code. Start and restart also require supported Unix listeners.
Changes to the reviewed configuration, unit state or grant can invalidate the
request. Before disabling automatic startup, move the sites listed in the
review to another PHP branch and review again. Check independently configured
workloads on the host before submitting.

An unconfirmed operation fences further changes to that branch. Check running
applications and pool sockets after start or restart, or inspect persistent
boot activation after enable or disable. Acknowledge the exact request ID from
the host after reconciling it. For example, for PHP 8.4:

```bash
sudo lemperctl stack status php --php-version=8.4
sudo php-fpm8.4 -t
sudo systemctl is-enabled php8.4-fpm.service
sudo lemperctl panel acknowledge-php-fpm REQUEST_ID --php-version 8.4
```

The CLI defaults to PHP 8.3 when `--php-version` is omitted. Acknowledgement
retains the audit receipt and works with the panel offline.

## Manage Knot DNS

In the administrator's local stack grant, keep `health.read` and add the
operations the administrator needs from `service.dns.start`,
`service.dns.stop`, `service.dns.restart`, `service.dns.reload`,
`service.dns.enable` and `service.dns.disable`.
Advance the grant generation and republish inventory. Open **Manage** on the
**dns** row in **Stack overview** and choose the desired action on the Knot
component console.

The review identifies the published zones and verifies the LEMPer-managed
Knot unit, current configuration, boot activation and committed zone revisions.
Stopping and disabling at boot require an empty published zone set. When changing
boot activation, the panel verifies the persistent systemd setting and preserves
the current running or stopped state. Resolve a pending zone publication through the
DNS CLI before running other service actions. Restart can briefly interrupt
authoritative answers. After start, restart or reload, the panel verifies Knot
status, UDP and TCP listeners, and the committed SOA serial of each published
zone on the local listener. Verify secondaries separately where applicable.

An unconfirmed action leaves a private receipt and blocks further browser
actions for Knot. Check the unit and served zones on the host before clearing
the pending request. The CLI acknowledgement retains the receipt.

```bash
sudo lemperctl stack status dns
sudo systemctl is-enabled knot.service
sudo lemperctl dns check example.test 127.0.0.1
sudo lemperctl panel acknowledge-dns REQUEST_ID
```

## Start or restart Redis and Valkey

For Redis, grant `service.redis.start` or `service.redis.restart`. For Valkey,
use `service.valkey.start` or `service.valkey.restart`. Keep `health.read`,
advance the local stack grant generation, and republish inventory. The controls
appear on the corresponding Redis or Valkey component console.

The review checks the LEMPer marker, package-provided systemd unit and tools,
and LEMPer’s managed standalone configuration on local port 6379. Configuration
checks cover the loopback listener and configured authentication policy. After
start or restart, the panel checks the local cache protocol and verifies that
the responding process matches the new systemd invocation. Restart disconnects
cache clients and can cause cache misses.

An unconfirmed request blocks further panel actions for that backend. Inspect
the service and its client connections before clearing the hold.

```bash
sudo lemperctl stack status redis
sudo lemperctl panel acknowledge-cache redis REQUEST_ID
```

Use `valkey` in both commands for Valkey. Custom units, source builds, ACL
configurations and cluster deployments use the host CLI.
[Data service authentication](../DATA_SERVICE_AUTH.md)

## Start or restart a Memcached instance

The **memcached** component console exposes separate actions for the
`memcache` and `www-data` service accounts. Grant `start` or `restart` for the
required target using `service.memcached-memcache` or
`service.memcached-www-data` as the grant prefix. Keep `health.read`, advance
the local stack grant generation, and republish inventory.

The controls require the managed Debian or Ubuntu package with LEMPer’s
foreground service and private Unix socket for that instance. The adapter
checks socket ownership and mode, then matches the PID returned by Memcached
to the new systemd invocation. Restart clears the selected instance’s cache.
The SASL TCP profile, source builds, and custom service units use the host CLI.

Update older managed instances through the documented endpoint migration after
preparing their clients. Check the exact instance before clearing an unconfirmed
request. Substitute `www-data` when recovering the web administration instance.
[Memcached endpoint migration](../FEATURES.md#optional-services)

```bash
sudo systemctl status memcached@memcache.service
sudo lemperctl panel acknowledge-cache memcached-memcache REQUEST_ID
```

## Start or restart MariaDB

Grant `service.mariadb.start` or `service.mariadb.restart` alongside `health.read`,
advance the stack grant generation, then republish inventory. Open **Manage** on
the **mariadb** row in **Stack overview** and review the action on the MariaDB
component console. **Start** requires a stopped unit. **Restart** requires a
running unit and interrupts connections across the instance, including hosting
sites, jobs and mail services that use these databases. Submit with a fresh
sign-in and a new authenticator code.

The controls support a LEMPer-managed package unit with a standalone profile,
the standard `/var/lib/mysql` data directory, a loopback bind address, and the
`/run/mysqld/mysqld.sock` socket. The review checks the packaged unit and reads
root-controlled server options with MariaDB's option reader. The panel
rechecks the configuration at submission. After the operation, it matches
the socket peer to the new systemd main process and reads the MariaDB
greeting without database credentials. Custom units, socket activation,
clustered or replicated deployments, and package operations use the host CLI.

A systemd job can still be running when the panel reports an unconfirmed request.
Check the unit, its journal, and affected applications on the host before
acknowledging the request.

```bash
sudo systemctl status mariadb.service
sudo journalctl -u mariadb.service -n 50 --no-pager
sudo lemperctl panel acknowledge-mariadb REQUEST_ID
```

## Start or restart PostgreSQL

Register each cluster the operator should manage. Use the host CLI to
register a cluster such as PostgreSQL 16's `analytics`.

```bash
pg_lsclusters
sudo lemperctl panel register-postgres-cluster 16 analytics
```

Grant `service.postgres-16-analytics.start` or
`service.postgres-16-analytics.restart` alongside `health.read` on the
operator's stack resource, advance its generation and republish inventory. Open
the **PostgreSQL** component console from **Stack overview**, then choose
**Start 16/analytics** for a stopped cluster or **Restart 16/analytics** for a
running cluster. Restart disconnects its clients and applies the configuration
on disk. Submit with a fresh sign-in and a new authenticator code.

Registration requires the packaged `postgresql@MAJOR-CLUSTER.service` unit,
standard configuration and data directories, and a loopback or Unix-only
listener. Cluster names can contain up to 32 lowercase letters, digits and
underscores, starting with a letter or digit. If a cluster is replaced under
the same name, verify the replacement on the host, reconcile any pending
action, and run the registration command with `--replace`. The new cluster
requires a fresh review. Existing `service.postgres.start` and
`service.postgres.restart` grants still work for a single LEMPer-managed
`main` cluster.

The review parses a private copy of the configuration with `pg_conftool`,
including local `conf.d` files and `ALTER SYSTEM` settings. After applying
the action, LEMPer checks that a new systemd process owns the Unix socket for
the reviewed port and accepts connections. Use host tools for recovery or
standby configurations, custom units or startup settings, and nonlocal
listeners.

### Review stop and boot deactivation

Give the operator the named cluster's `.stop` and `.disable` grants as
needed. For example, use `service.postgres-16-analytics.stop` and
`service.postgres-16-analytics.disable`. Advance the stack grant generation
and republish inventory after changing the grants.

On the host, record each cluster's workloads, including paused sites,
scheduled jobs, and clients that LEMPer does not provision. Use registered
domains with `site:`, systemd unit names with `unit:`, and short names for
other workloads with `external:`. Use the `set` command to replace the
whole list and `--complete` when you have verified all assignments. Record
new consumers before connecting them to the cluster.

```bash
sudo lemperctl panel postgres-workloads set 16 analytics --complete \
    site:reports.example.com unit:rollup.service external:nightly-export
sudo lemperctl panel postgres-workloads show 16 analytics
```

Once the workloads have moved or retired, record an empty complete list.
A newly registered or replaced cluster needs its own workload review.

```bash
sudo lemperctl panel postgres-workloads set 16 analytics --complete
```

In the **PostgreSQL** component console, open **Stop 16/analytics** or
**Disable at boot 16/analytics**. The panel offers submission after it verifies
the empty complete list, systemd dependencies, and local TCP and Unix-socket
clients.
It repeats the checks when the request is submitted. Stop checks that the
cluster's process and Unix socket have gone away. Disable at boot verifies
the current runtime and moves the cluster to PostgreSQL's `manual` startup
mode, removing a direct multi-user startup link if present.

The boot operation retains a private `REQUEST_ID.start.conf` file alongside
its receipt. To restore automatic startup, set `auto` in the cluster's
`start.conf` on the host, run `sudo systemctl daemon-reload`, and verify the
cluster's boot dependencies. If the host uses direct systemd activation,
enable the exact `postgresql@MAJOR-CLUSTER.service` unit.

### Recover an unconfirmed operation

For an unconfirmed named-cluster request, check its unit, local port and
dependent applications before acknowledging the exact request ID. For
boot deactivation, check `start.conf` and the native systemd startup links.

```bash
pg_lsclusters
sudo systemctl status postgresql@16-analytics.service
pg_isready --host=/run/postgresql --port=PORT
sudo lemperctl panel acknowledge-postgres REQUEST_ID --cluster 16 analytics
```

For the single-cluster legacy actions, run the acknowledgement with the
request ID alone.

## Start or restart MongoDB

Grant `service.mongodb.start` or `service.mongodb.restart` alongside
`health.read`, advance the stack grant generation, and republish inventory. Open
the **MongoDB** component console from **Stack overview** and choose an action.
**Start** requires a stopped instance. **Restart** requires a running instance
and disconnects its clients. Submit with a fresh sign-in and a new authenticator
code.

The controls support a standalone instance with completed LEMPer administrator
enrollment, the vendor package configuration, and the LEMPer-managed systemd
drop-in. The review checks those inputs and the identity of
`/var/lib/mongodb`. After the action, the panel checks that the connection to
`127.0.0.1:27017` belongs to the new service's cgroup and MongoDB account.
It also checks that the server responds as a standalone primary and rejects
an anonymous administrative request. These checks use cgroup v2 and require
no database credentials.

Use host tools for replica sets, sharded deployments, or custom configuration
and service overrides. If the panel reports an unconfirmed request, check the
unit, journal, and affected applications on the host before acknowledging it.

```bash
sudo systemctl status mongod.service
sudo journalctl -u mongod.service -n 50 --no-pager
sudo lemperctl panel acknowledge-mongodb REQUEST_ID
```

## Start or restart Pure-FTPd and vsftpd

Retain `health.read` and grant `service.pureftpd.start` or
`service.pureftpd.restart` for Pure-FTPd, or `service.vsftpd.start` or
`service.vsftpd.restart` for vsftpd. Advance the stack grant generation
and republish inventory. Open the Pure-FTPd or vsftpd component console from
**Stack overview** and submit with a fresh sign-in and a new authenticator code.

The controls support LEMPer-managed standalone packages with explicit FTPS on
port 21. The review checks the unit, configuration and certificate. **Start**
requires a stopped service and a free port. **Restart** requires the running
service to own the port and can interrupt sessions and file transfers. After
either action, the panel checks the new systemd invocation and verifies an FTPS
handshake against the reviewed certificate on `127.0.0.1:21`. The probe runs
before FTP authentication. Use a client on the intended network to verify
public reachability, authentication and passive transfers when needed.

Use the host CLI for custom units, source builds, cleartext FTP or a different
listener. If an operation is unconfirmed, reconcile the service and its listener
on the host before acknowledging it. The acknowledgement retains the receipt.

```bash
sudo lemperctl stack status pureftpd
sudo journalctl -u pure-ftpd.service -n 50 --no-pager
sudo lemperctl panel acknowledge-ftp pureftpd REQUEST_ID
```

For vsftpd, use `vsftpd` in the CLI commands and `vsftpd.service` for the journal.
[Core service lifecycle](../CLI.md#service-lifecycle)

## Start or restart Postfix and Dovecot

Keep `health.read` and grant the operations the operator needs from
`service.postfix.start`, `service.postfix.restart`, `service.dovecot.start`,
and `service.dovecot.restart`. Advance the stack grant generation and republish
inventory. Open the **Mailer** component console from **Stack overview** and
submit with a fresh sign-in and a new authenticator code.

The controls support the managed virtual-mailbox configuration and the stock
package units for Dovecot and the primary Postfix instance. When the mail stack
is stopped, start Dovecot and the configured filters before Postfix. Postfix
depends on Dovecot's authentication and delivery sockets, the submission author
filter, and OpenDKIM when enabled. The review
checks the committed mail generation and the certificate for the configured
mail hostname.

After a change, the panel verifies the replacement systemd invocation and
checks the local protocol over TLS. Postfix is checked on ports 25 and 587,
including which listener advertises authentication. Dovecot is checked on port
993 and its local authentication and delivery sockets. Restarting may interrupt
client sessions, submissions or local delivery. These checks run before client
authentication.

Use the host CLI for custom units, additional Postfix instances, or mail
configurations outside the managed profile. For an unconfirmed action, inspect
the selected unit, mail logs, and dependent services on the host before clearing
the pending request. The acknowledgement retains the receipt.

```bash
sudo systemctl status postfix@-.service dovecot.service
sudo lemperctl mail check
sudo lemperctl panel acknowledge-mail postfix REQUEST_ID
```

Use `postfix` or `dovecot` as the acknowledgement target.
[Mail operations and recovery](../MAIL.md#operations-backup-and-recovery)

## Start or restart the mail filters

Keep `health.read` and grant the operations the operator needs from
`service.opendkim.start`, `service.opendkim.restart`,
`service.lemper-mail-author.start` and `service.lemper-mail-author.restart`.
Advance the stack grant generation and republish inventory. The controls appear
under the **Mailer** component console. Use a fresh sign-in and a new
authenticator code to submit a reviewed operation.

OpenDKIM requires signing to be enabled in the managed mailer, the stock unit
and the LEMPer key and signing tables. Its local listener is
`127.0.0.1:8891`. The submission author filter uses its dedicated LEMPer
Rspamd unit and configuration and the Unix socket at
`/var/spool/postfix/lemper-mail-author/filter.sock`. The review binds both
filters to the current committed mail generation.

A confirmed action checks the replacement systemd invocation, endpoint ownership
and Milter negotiation. The probe quits before starting a message transaction.
Restarting OpenDKIM can temporarily defer incoming mail or submissions. Restarting
the submission author filter can temporarily defer authenticated submissions.

If the operation is unconfirmed, check the affected filter and dependent
Postfix service on the host before acknowledging the request. Use the host CLI
for external or custom filters.

```bash
sudo systemctl status opendkim.service lemper-mail-author.service postfix@-.service
sudo lemperctl mail check
sudo lemperctl panel acknowledge-mail opendkim REQUEST_ID
```

Use `opendkim` or `lemper-mail-author` as the acknowledgement target.
[Mail operations and recovery](../MAIL.md#operations-backup-and-recovery)

## Start or reload Fail2ban

Keep `health.read` and grant `service.fail2ban.start` or
`service.fail2ban.reload` as needed. Advance the stack grant generation and
republish inventory. Open the **Fail2ban** component console from **Stack
overview**. Submit the review with a fresh sign-in and a new authenticator code.

The controls use the LEMPer-installed package, its stock systemd unit, the
local control socket at `/run/fail2ban/fail2ban.sock`, and protected configuration
under `/etc/fail2ban`. The review validates and binds the configuration to the
request and checks that the `nft` or `iptables` tools used by its standard
firewall actions are installed. Reload requires the configured and running jail lists to match. Use
the host CLI for changes to the jail list and to manage custom units or sockets.

After starting or reloading, the panel checks the systemd invocation, native
socket response and loaded jails. Reload keeps the same daemon process. The
panel records an unconfirmed result if it cannot verify the outcome. Check
the unit and jail status before acknowledging that request on the host.

```bash
sudo lemperctl stack status fail2ban
sudo fail2ban-client status
sudo journalctl -u fail2ban.service -n 50 --no-pager
sudo lemperctl panel acknowledge-fail2ban REQUEST_ID
```

[Site jail management](../FEATURES.md#security)

## Manage the CrowdSec package

Grant only the required actions from `service.crowdsec.install`,
`service.crowdsec.update` and `service.crowdsec.remove` alongside `health.read`.
Advance the grant generation and republish. Choose **Manage** on the CrowdSec
row and review the exact package version before confirming with fresh MFA.

The job uses the existing trusted APT indexes. The simulation must change only
`crowdsec`. Resolve dependencies on the host first. Installation requires a
clean host without residual configuration or data. It installs the engine
only. Bouncers and hub customization remain host tasks. Package scripts can
activate the daemon. Updates require a running managed engine and can interrupt
detection. The worker checks the packaged unit, configuration and authenticated
loopback API before reporting success.

Removal requires an already stopped, boot-disabled managed unit. Verify that
no other systems depend on this API before retiring it. Local bouncer files
under `/etc/crowdsec/bouncers` block removal. The job uses dpkg
removal without purge. Back up credentials, policy and SQLite data on the host
before maintenance. Retained files prevent automatic reinstallation.

For an uncertain result, inspect the package, daemon and protection on the host.
Use `sudo lemperctl panel package-job show REQUEST_ID crowdsec` and reconcile
the host before using `sudo lemperctl panel package-job acknowledge REQUEST_ID crowdsec`.
Runtime and package jobs block each other while a request is pending.

Package job times come from the host receipt. The browser checks for updates
in the background and on return to the tab. A suspended tab can miss phases.
Interrupted jobs with no recorded finish time have no final duration.

## Manage CrowdSec and Monit

Keep `health.read` and grant the operations the operator needs from
`service.crowdsec.start`, `service.crowdsec.restart`, `service.crowdsec.reload`,
`service.crowdsec.enable`, `service.crowdsec.disable`, `service.monit.start`
and `service.monit.restart`. Advance the stack grant generation and republish
inventory. Open the **CrowdSec** or **Monit** component console from **Stack
overview**. Submit a reviewed action with a fresh sign-in and a new authenticator
code.

CrowdSec uses the managed package unit with a loopback local API, local SQLite
state and the standard protected configurations and hub paths. Optional
Prometheus metrics must also bind to loopback. The review runs the native
configuration check and binds the local configuration and enabled hub files
to the request. Validation uses a temporary database and directs its logs to
standard output. Start and restart confirmation checks the new systemd invocation and verifies
authentication to the local API. Detection and local API access can be
interrupted during restart. Use host tools to manage bouncers, source
installations and remote API configurations.

Reload requires an active engine and checks that the same invocation still
serves the local API. Enable and Disable at boot change startup policy while
preserving the running or stopped state. Start is available when stopped.
Disabling startup leaves detection off after a reboot.

Monit uses the dedicated `lemper-monit.service` generated by LEMPer. The review
checks its managed configuration, including the configured loopback port.
Confirmation checks the new invocation and queries the authenticated summary
for the expected host, filesystem and configured web checks. Monitoring and
alerts can be delayed during restart.

For an unconfirmed action, inspect the unit and its service-specific status
on the host, then acknowledge the request to clear the pending operation.

```bash
sudo lemperctl stack status crowdsec
sudo cscli lapi status
sudo lemperctl panel acknowledge-crowdsec REQUEST_ID

sudo lemperctl monitor status
sudo journalctl -u lemper-monit.service -n 50 --no-pager
sudo lemperctl panel acknowledge-monit REQUEST_ID
```

[Managed monitoring](../MONITORING.md)

## Install, update, or remove a package

Give the operator `health.read` and the needed package action grants, advance
the stack grant generation, and republish inventory. Open the component console
from **Stack overview** and choose the action. Submit with a fresh administrator
session and a new authenticator code.

An absent package component shows **Install** only when the panel has a
registered install operation and the operator has its grant. Installed package
components hide **Install** and offer only the applicable update, removal or
lifecycle actions.

The review shows the host platform, installed version and candidate from the
component's package or release source. Update and removal require LEMPer
ownership. CrowdSec, Restic and quota jobs change one package at a time. Use the host CLI
to review and install any prerequisites for those components.

- **Restic** supports `service.restic.install`, `service.restic.update` and
  `service.restic.remove`. Update and removal check for active Restic processes.
  Removal also checks the LEMPer backup schedule and retains backup data,
  credential files and backup configuration. Verify independently managed
  backup schedules before removal. After installation, configure the repository
  and its protected password file before running `lemperctl data init`.
- **Quota** supports `service.quota.install`, `service.quota.update` and
  `service.quota.remove`. The distribution package can run quota hooks.
  Package actions require an empty assignment directory, clear quota options
  in the active mount table and `/etc/fstab`, and no installed `rpcbind`
  binary or running RPC quota server. The job preserves hosting plans, account
  data, quota data and package configuration. Use the host's maintenance
  procedure for existing quota deployments and filesystem setup.
  [Hosting quota setup](../HOSTING.md)
- **ImageMagick** supports `service.imagemagick.install`,
  `service.imagemagick.update` and `service.imagemagick.remove` for the native
  distribution Q16 packages. The review lists each APT package action and
  version and shows whether PHP Imagick is detected. Install and update can
  add required dependencies or upgrade ImageMagick packages. A transaction
  that changes an unrelated installed package or switches the ImageMagick
  command-line package requires host review. Removal takes out the meta and
  command-line packages and retains policy files, shared libraries and PHP
  Imagick packages. Check workloads that invoke the command-line tools before
  removal. After an update, use normal PHP-FPM maintenance for workers that
  still have the old libraries loaded.
- **Bun** supports `service.bun.install`, `service.bun.update` and
  `service.bun.remove` for the LEMPer-managed system binary. The review
  honors `BUNJS_VERSION` and shows the exact stable release, native archive
  and published SHA-256. Updates require a newer release, replace the active
  binary atomically and keep the previous one at `/opt/bun/bun.previous`.
  Each submitted job uses the archived version and checksum from its review.
  Restart Bun applications during their own maintenance window to pick up the
  new version. Removal requires that no Bun process is detected. Confirm that
  applications and scheduled jobs have moved off the shared executable first.
  Removal retains configuration, caches, accounts and application files.
- **Fail2ban** supports `service.fail2ban.install` and
  `service.fail2ban.update` for the distribution package. Install and update
  require the stock packaged unit, managed binaries and no source build under
  `/usr/local`. The host-local job applies the reviewed APT package and
  restarts Fail2ban, briefly interrupting SSH and service protection. Jails,
  filters and local policy under `/etc/fail2ban` are retained. Remove Fail2ban
  only through the core removal path because that action stops protection and
  discards managed jails.
- **Monit** supports `service.monit.install` and `service.monit.update` for the
  distribution package. The host-local job configures the loopback-only
  authenticated `lemper-monit.service` after installation, or validates the
  managed configuration and restarts the active unit after an update. Monit
  configuration, alert settings, credentials and monitoring state under
  `/etc/lemper/monitoring` and `/var/lib/lemper-monit` are retained. Remove
  Monit only through the core stack removal path so the dedicated unit is
  disabled before the package is removed.
- **ModSecurity** supports `service.modsec.install` for an initial installation
  on running LEMPer-managed distribution Nginx. The review lists the connector,
  CRS, and required new packages. The job installs the approved archives,
  validates the detection-only starter policy and confirms that Nginx has
  reloaded. Enroll a site separately to apply the policy to its traffic.
  Existing ModSecurity policies and transactions needing Nginx package changes
  require host maintenance.
- **ModSecurity updates** use `service.modsec.update`. The review lists changes
  to the connector, installed engine packages and packaged CRS on managed
  distribution Nginx. It keeps the installed Nginx ABI and CRS major version
  and accepts upgrades of installed packages in this set. The job saves the
  policy, defers package triggers until native validation succeeds, and verifies
  Nginx afterward. CRS-only updates use a graceful reload. Connector or engine
  updates restart Nginx and can briefly interrupt sites and the panel. Keep host
  access available to inspect and recover an interrupted update.
- **OWASP CRS updates** use `service.modsec.update-crs`. Open **Update OWASP CRS**
  in the **ModSecurity** component console to review the installed rules version
  and its APT candidate. The job updates only `modsecurity-crs` within its
  installed major version. The installed rule files must match the distribution
  package, and the APT review must contain a single package change. Use host
  maintenance for locally edited package rules or a major CRS upgrade.
  The job keeps the CRS setup, site configuration, tuning, and audit logs.
  It validates the updated rules against the saved policy before activation and
  confirms new Nginx workers under the existing master.
- **ModSecurity connector removal** uses `service.modsec.remove`. Open
  **Remove connector** in the **ModSecurity** component console. The review checks
  the active Nginx include tree and the saved configurations in
  `/etc/nginx/sites-available/` and `/etc/nginx/sites-enabled/`, including their
  nested includes and older TLS variants. References to the policy or connector,
  unverifiable includes, and APT plans that change additional packages block
  removal. Resolve configuration references on the host and validate and reload
  Nginx before requesting a new review.
- **ModSecurity site enrollment** uses `service.modsec.enroll` and
  `service.modsec.unenroll`. Open **Site enrollment** in the **ModSecurity**
  component console and select a registered site. Enrollment
  inserts the LEMPer include into one verified virtual host; unenrollment removes
  only that exact include. A dedicated review and result are bound to the site
  and its current virtual-host bytes.

The removal job keeps the engine, CRS, policy files, audit logs, and site
configuration. It removes `libnginx-mod-http-modsecurity`, validates Nginx before
its package triggers run, and confirms new workers under the existing Nginx
master. If you later reinstall the connector, use the host package tools for
the installed Nginx ABI and verify the retained policy before enrolling sites.

The receipt shows whether the host has queued, started, completed, or rejected
the job. Open **Latest job** from the same action after reconnecting. The
worker takes the core operation lock and rechecks the reviewed package and
the operator's grant before applying a change.

For an interrupted or unconfirmed APT job, check the package status and verify
the installed binary if present. Reconcile any partial dpkg transaction
through the host's package tools, then acknowledge the exact request ID.
Acknowledgement checks that the systemd job has exited and retains its receipt.

```bash
sudo lemperctl panel package-job show REQUEST_ID
sudo dpkg --audit
dpkg-query -W restic
sudo lemperctl panel package-job acknowledge REQUEST_ID
```

For quota tools, pass `quota` after the request ID and check the `quota`
package with `dpkg-query -W quota`. Verify the filesystem setup on the host
before treating the tools as ready for hosting plans.

For ImageMagick, pass `imagemagick` after the request ID. The root-owned
receipt at `/var/lib/lemper-panel-services/INSTALLATION/imagemagick-packages/REQUEST_ID.json`
records the reviewed package changes. Check those packages and run `dpkg --audit`
before acknowledging an interrupted or unconfirmed transaction.

For Monit, pass `monit` after the request ID. Check `dpkg-query -W monit`,
validate `/etc/lemper/monitoring/monitrc` with `lemperctl monitor check`, and
restart `lemper-monit.service` from the host after an interrupted install or
update. Acknowledge only after the systemd package job has exited.

For Bun, pass `bun` after the request ID. The receipt records the proposed
version, native archive and published checksum. Verify `/usr/local/bin/bun`
points to `/opt/bun/bun` and check its version if present. After an update,
`/opt/bun/bun.previous` holds the previous executable for host recovery.

For ModSecurity, pass `modsec` after the request ID. An unresolved package
job pauses panel Nginx reloads and policy changes. Updates and removals save
the policy files under `modsec-packages/REQUEST_ID.modsec-policy/` beside the
receipt. A removal snapshot also contains the Unicode map referenced by the
policy, since the connector can supply that file. Check the reviewed package
versions and `dpkg --audit`. Reconcile the packages and saved policy on the
host and validate with `nginx -t` before processing a deferred Nginx reload
trigger. For a removal, reconcile the LEMPer ownership marker with the final
connector state. Verify Nginx and the served sites before running
`lemperctl panel package-job acknowledge REQUEST_ID modsec`.

## ModSecurity policy

In the **ModSecurity** component console, **Detection only** applies the CRS in
audit mode and **Enforce rules** applies the configured blocking rules.
Both actions edit the shared `SecRuleEngine` directive in the generated
`/etc/modsecurity/lemper-tuning.conf`. The policy applies wherever Nginx loads
the LEMPer ModSecurity include. The review shows the configured and proposed
modes.

Grant `service.modsec.detect` and `service.modsec.enforce` separately on the
operator's localhost Stack resource alongside `health.read`. Advance the grant
generation, republish inventory, and confirm with a fresh administrator session
and authenticator code. The panel requires the distribution connector and CRS,
the LEMPer-generated policy, and a running managed Nginx instance that loads
the connector and policy. Use `lemperctl modsec status` and `nginx -t` to inspect
the installation on the host.

The worker validates the replacement policy with Nginx before sending a graceful
reload and confirms that the same master starts new workers. If validation fails,
the panel restores the previous policy before sending any reload signal. An
unconfirmed reload pauses further ModSecurity changes and Nginx reloads from
the panel. The previous tuning file is stored alongside the request receipt at
`/var/lib/lemper-panel-services/INSTALLATION/REQUEST_ID.modsec-before`. Verify
the tuning file and Nginx state on the host, validate and reload from the host
if needed, then run `lemperctl panel acknowledge-nginx REQUEST_ID`.

Per-site enrollment has separate grants: add `service.modsec.enroll` or
`service.modsec.unenroll` to the operator's localhost Stack resource alongside
`health.read`, advance the grant generation, republish inventory, and start a
fresh administrator session. The site must also appear in the administrator's
dashboard with an owner and must be a registered, enabled LEMPer site whose
selector resolves to the reviewed virtual host.

The supported virtual-host shape is one primary `server` block and an optional
redirect-only block. Each block must contain exactly one `server_name` naming the
selected FQDN or its `*.` wildcard. The primary block must have a `listen`
directive. A redirect block must have a `return` and no `root` or include. Extra
server blocks, additional hostnames, unbalanced syntax, a ModSecurity include in
the redirect block, or more than one ModSecurity include are reported as an
unsupported site and produce a read-only review. The panel does not guess how to
enroll a virtual host that serves other names.

Enrollment inserts
`    include /etc/nginx/includes/modsec.conf;` immediately after the primary
`server_name`. Unenrollment removes only that exact directive and preserves
comments and unrelated includes. The job saves the prior virtual host at
`/var/lib/lemper-panel-services/INSTALLATION/REQUEST_ID.modsec-site-before`,
validates the full Nginx candidate, sends a graceful reload, and confirms new
workers under the same master. Validation failure restores the saved virtual
host and records `reverted`. An unconfirmed result fences further panel Nginx and
ModSecurity operations until the host is reconciled and the request is
acknowledged. Use `nginx -t` and inspect the site before acknowledging.

Use `lemperctl stack install modsec` with distribution Nginx to install the
connector and CRS. If the panel service gateway was already active when
ModSecurity was installed, run `systemctl try-restart lemper-panel-services.service`
to refresh its filesystem view. Use `lemperctl modsec tune` for thresholds and
paranoia level and the panel **Site enrollment** workflow or CLI site controls
to enroll individual sites.

## Component lifecycle coverage

The component console filters these actions by installation, ownership, live
health and boot state, registered operation support and the operator's current
grants. Absent package components with a registered install operation show
**Install**; installed components hide it and offer the applicable update,
removal or lifecycle actions. Actions that depend on unavailable state evidence
are omitted or accompanied by an explanatory notice.

| Stack components | Panel actions |
|---|---|
| Nginx | Open the component console, then review and reload. |
| PHP-FPM | Review and start, stop, restart or enable at boot, per branch. Boot deactivation requires no enabled registered sites using the branch. |
| Redis and Valkey | Review and start, stop or restart managed standalone packages. |
| Memcached | Review and start, stop or restart either managed Unix-socket instance. |
| MariaDB | Review and start, stop or restart a managed standalone package. |
| PostgreSQL | Review and start or restart explicitly registered local clusters. Stop and boot deactivation require a complete, empty workload record and clear native dependency and client checks. The original start and restart actions remain available for a single LEMPer-managed `main` cluster. |
| MongoDB | Review and start, stop or restart a managed standalone package with completed administrator enrollment. |
| Knot DNS | Review and start, restart, reload or enable at boot. Stop and disable at boot require an empty zone set. DNS records use a separate panel workflow. |
| Pure-FTPd and vsftpd | Review and start, stop or restart a managed standalone package with explicit FTPS. |
| Mailer | Review and start, stop or restart managed Dovecot, the primary Postfix instance, OpenDKIM and the dedicated submission author filter. Mailbox management has a separate panel workflow. |
| Certbot | Inventory for service lifecycle. Certificate requests use their own panel workflow. |
| Fail2ban | Review and queue APT package install or update, or start, stop and reload the managed package unit. Package removal uses the core stack removal path. |
| CrowdSec | Install, update or remove the managed APT package. Start, stop, restart or reload the detection engine and change boot activation. |
| Monit | Review and queue APT package install or update, or start, stop and restart the dedicated LEMPer monitoring unit. Package removal uses the core stack removal path. |
| ModSecurity | Review and queue connector and CRS installation, combined ModSecurity updates, standalone OWASP CRS updates, or dependency-checked connector removal. Review and switch the loaded policy between detection-only and enforcement. Review per-site enrollment or removal for one registered virtual host. |
| nftables | Inventory. |
| Restic | Review and queue APT package install, update or removal. The host-local job has a durable receipt and offline recovery. |
| Quota | Review and queue APT package install, update or removal on a host without configured quotas. The host-local job has a durable receipt and offline recovery. |
| ImageMagick | Review the APT transaction and queue install, update or configuration-preserving removal for distribution Q16 packages. |
| Bun | Review the official release and queue system binary install, update or removal. |
| LEMPer tools, panel | Inventory. |

Use the host CLI for other package lifecycle actions.
The provider roadmap tracks browser actions and recovery for each component.
[Provider administration roadmap](PROVIDER_ADMIN_ROADMAP.md#services-and-stack-updates)

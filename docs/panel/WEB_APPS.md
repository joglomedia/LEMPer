# Manage a hosting user's web apps

In panel 0.8.0, **Web apps** on the tenant origin shows each granted, enabled site's
application type, public document root, mount and runtime. A site appears at `/`. A Laravel
mount such as `/shop` has its own owner and grant, even when another customer owns the
parent domain. Either owner can sign in independently. File access has its own grants and
export requirements. [File access](PACKAGING.md#give-a-customer-read-only-file-access)

## Deploy SnappyMail

Panel 0.16.0 supports one catalog deployment. A hosting user can publish the
SnappyMail webmail client at a dedicated hostname. The provider prepares the
site and stages a release. The customer chooses when to make that release live.
The mail service, mailbox credentials and aliases have their own lifecycle.
[Mailbox management](MAILBOXES.md) · [Core SnappyMail application](../APPLICATIONS.md)

1. Choose a new site ID, hostname and existing hosting account. In this example
   `webmail-main` is the site ID, `mail.example.com` is the webmail hostname,
   `customer` is the Unix login and `customer-01` is its panel subject. Provision a
   dedicated SnappyMail vhost and a PHP-FPM pool for that login. Install the
   SnappyMail PHP extensions documented by the core release driver. The panel
   installer creates the root-owned `/var/www/lemper-panel-projects` directory.
   For a **new** site, create its root-owned parent before provisioning.

   ```bash
   sudo mkdir -m 0755 /var/www/lemper-panel-projects/webmail-main
   sudo lemperctl site create mail.example.com --type=snappymail \
       --runtime=php@8.3 --runtime-user=customer \
       --webroot=/var/www/lemper-panel-projects/webmail-main/public
   ```

   The default tenant pool restricts PHP to its home and private state. In
   `/etc/php/8.3/fpm/pool.d/customer.conf`, retain its existing
   `php_admin_value[open_basedir]` entries and append
   `:/var/www/lemper-panel-projects/webmail-main/public`. Validate with
   `sudo php-fpm8.3 -t` and reload with `sudo systemctl reload php8.3-fpm`.
   The pilot accepts LEMPer's dedicated HTTP or HTTP/2 TLS SnappyMail profile.
   Sites with custom routing, wildcard hostnames or HTTP/3 need operator-managed
   deployment. If the provider changed bind mounts since the apps gateway last
   started, run `sudo systemctl try-restart lemper-panel-apps.service` so its
   filesystem view reflects the change.

   Verify the enabled vhost and pool. Inspect the document root, including hidden
   entries. Core provisioning can create a welcome page and an ACME challenge
   directory. For a new site, preserve these outside the document root after
   confirming no challenge is in progress. Deployment requires a genuinely empty
   directory. Use a fresh site ID and hostname for an existing customer's migration.

2. Add the site to the protected `/etc/lemper/panel/enrollments.json` resources.
   Use a current generation and advance it on any change in authority.

   ```json
   {"id":"webmail-main","kind":"site","key":"mail.example.com","owner":"customer-01","root":"/var/www/lemper-panel-projects/webmail-main/public","generation":1,"actions":["site.read","site.app.deploy"]}
   ```

   Independently verify the assignment and add its `id`, `kind`, `key`, `owner`
   and `root` to the resources in `current-bindings.json`. Confirm its identity
   entry matches the subject's current Unix login and UID. Publish, then prepare
   the release as root.

   ```bash
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   sudo lemperctl panel stage-snappymail customer-01 webmail-main
   ```

3. On the tenant HTTPS origin, open **Web apps**, review the hostname and the
   staged SnappyMail version, then submit the deployment. The adapter verifies
   the current grant, site, runtime and reviewed release before publishing.
   A stale review or a file added to the target blocks activation. Reopen
   **Web apps** to review the current state. When the result is uncertain, keep
   the original request ID for retry or operator recovery.

4. Visit the webmail hostname over HTTPS, complete SnappyMail's application
   setup and verify that the intended mailbox can sign in. To withdraw deployment
   authority, remove `site.app.deploy`, advance the generation and republish.
   An installed webmail application's upgrades and its data stay under the
   operator's existing application maintenance and backup procedures.

### Recover a deployment request

A hosting plan can limit managed app deployments separately from managed sites.
Staging uses no app slot. Publishing takes one slot, and an interrupted
publication holds it until the request is reconciled. When the panel reports
that the limit has been reached, the provider can review registered apps and
reservations with `lemperctl hosting app-usage USER`, remove an unused
registration, or assign a plan with more capacity. Reopen **Web apps** once
capacity is available. [Managed app limits](../HOSTING.md#limit-managed-apps)

After a lost connection, select **Retry this request** if the panel offers it.
The original request ID lets the gateway recognize a project it already published.
If the panel reports **Operator recovery required**, give the provider that ID and
leave the site and its staged files in place.

The provider can inspect the root-only `deploy.json` and `phase` under
`/var/lib/lemper-panel-apps/REQUEST_ID/`. The receipt records the approved
subject, site, generation, version and candidate directory identity. Check them
against the current site and its assignment. To replay the original request
after an interruption, run the following in a root shell.

```bash
request_id=REPLACE_WITH_REQUEST_ID
[[ $request_id =~ ^[a-f0-9]{32}$ ]] &&
    jq -ce '.request' "/var/lib/lemper-panel-apps/$request_id/deploy.json" |
    env LEMPER_PANEL_APPS_INSTALLATION="$(cat /var/lib/lemper-panel-installation)" \
        /opt/lemper/current/scripts/panel_app_job.sh deploy
```

The adapter acquires the core and inventory locks, rechecks authorization and
compares the current directory with the recorded candidate. An ambiguous result
keeps `SITE.deploy.pending` in place. Preserve that marker, journal and staged
evidence while reconciling ownership or recovering the site from backup. A new
request cannot clear an unresolved deployment.

## Enroll an existing mount

1. Verify the registered parent site and its enabled Nginx vhost. Use
   `sudo lemperctl site app list example.com` to inspect its mounts. Confirm the project's
   canonical path, the owner of its `public` directory and front controller, and the
   enrolled account's current Unix login and UID. Provision the permitted PHP-FPM pools
   through core LEMPer before offering them in the panel.
   [Core app registration](../PHP_RUNTIME_LARAVEL.md#laravel-under-an-existing-domain)

2. Add the mount to the `resources` array in `/etc/lemper/panel/enrollments.json`.
   The example grants `customer-01` access to the public root of `example.com/shop`.
   For inspection alone, use `"actions":["app.read"]` and omit `runtimes`. For runtime
   switching, list the PHP versions this customer may select. The pilot supports
   `php@8.2` through `php@8.5`. Advance the generation whenever the grant or policy changes.

   ```json
   {"id":"shop-app","kind":"app","key":"example.com/shop","owner":"customer-01","root":"/home/customer/apps/shop/public","generation":1,"actions":["app.read","app.runtime.switch"],"runtimes":["php@8.3","php@8.4"]}
   ```

3. Record the independently verified assignment in the `resources` array of
   `/etc/lemper/panel/current-bindings.json`. Its `identities` array must already bind
   this subject to the current login and UID. Grant the parent site separately to its own
   subject with `site.read`. Keep both input files root-owned, mode `0600`.

   ```json
   {"id":"shop-app","kind":"app","key":"example.com/shop","owner":"customer-01","root":"/home/customer/apps/shop/public"}
   ```

4. Run `sudo /opt/lemper/current/scripts/panel_publish_inventory.sh`. Sign in at the
   tenant HTTPS origin and open **Web apps**. The runtime selector appears when the gateway
   can verify an eligible alternative. It checks the FPM configuration, the running
   master's Unix socket and a pool worker under this account's UID.
   [Inventory publication](INVENTORY_V1.md#publish-on-an-installed-host)

## Switch runtimes

Choose a version and select **Switch runtime**. The gateway checks the reviewed revision,
the current grant and the installed pools under the core operation and inventory locks.
It verifies a successful HTTP response from the mount before changing its Nginx fragment
and registration. After testing and reloading Nginx, it waits for replacement workers and
probes the same mount before reporting success.

The probe sends an unauthenticated GET to `http://127.0.0.1:80/shop/` with the registered
hostname in the Host header. It requires a 2xx response within three seconds, follows no
redirects and limits the response to 1 MiB. A mount served exclusively over HTTPS or behind a
login redirect needs operator-managed runtime changes. The probe runs locally even when the
customer uses HTTPS to access the panel.

A stale form returns HTTP 409. Reopen **Web apps** to review the current choices. If the
connection or gateway was interrupted, use **Retry this request** when offered. The request
ID, application, reviewed revision and requested runtime carry over to the retry. The gateway
checks that the mount still responds before returning an earlier success or rollback. If the
mount is temporarily unavailable, the same retry checks it again without rewriting its Nginx
configuration. A failed candidate normally shows **Previous runtime restored** after the
gateway reloads and verifies the previous route.

## Recover a switch as the operator

If the panel reports **Operator recovery required**, get the request ID, app and requested
runtime from the customer's result page.
As root, inspect `/var/lib/lemper-panel-apps/REQUEST_ID/phase` and `request.json` for the
actor, app, old runtime and selected runtime. That private directory also contains the
original fragment and registration backups. Preserve it during recovery.

1. Check the current grant, owner, active parent vhost, serving FPM pool and mount against
   the recorded request. Inspect the Nginx and PHP-FPM service journals. If the original
   authority and files still match, correct the service failure and replay the saved
   request. Run the following in a root shell with the customer's 32-character request ID.

   ```bash
   request_id=REPLACE_WITH_REQUEST_ID
   [[ $request_id =~ ^[a-f0-9]{32}$ ]] &&
       jq -ce '.input' "/var/lib/lemper-panel-apps/$request_id/request.json" |
       env LEMPER_PANEL_APPS_INSTALLATION="$(cat /var/lib/lemper-panel-installation)" \
           /opt/lemper/current/scripts/panel_app_job.sh switch
   ```

2. If ownership or routing has changed independently, withdraw the switch grant and publish.
   Reconcile the actual mount through `lemperctl site app update` with the current owner
   and the operator-approved runtime. Verify the response at the registered hostname and
   mount and check the parent and sibling routes. Keep the independent change when it
   is the intended configuration.

3. After manual recovery, keep the switch grant withdrawn while moving the matching
   `/var/lib/lemper-panel-apps/APP_ID.pending` marker into its root-only job directory
   under the core operation lock. Keep the job directory in place for audit.
   Check that the marker contains the request ID you reconciled. Re-enroll with a new
   generation after verifying the binding and republish. The tenant can then review the
   current runtime and submit a new request.

### Retain switch records

Keep the root-only job directories with the installation that created them. The gateway uses
the stored request and phase to deduplicate submissions and uses the saved configuration to
recover interrupted switches. Keep unresolved jobs and any matching pending markers together.
The job record retains the actor, target, requested runtime, creation time and final outcome
for operator audit. There is no automatic expiry while the installation can accept retries.

After retiring the installation and completing any outstanding recovery, archive its job records
in root-only storage for the provider's audit retention period. Treat the archive as private
configuration and remove it when that period ends.

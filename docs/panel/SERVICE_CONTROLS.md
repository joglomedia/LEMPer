# Review and reload Nginx from the administrator panel

An operator with the local stack's `service.nginx.reload` grant can validate the
current Nginx configuration, review which registered sites share the instance and
request a graceful reload. A reload applies to **every listener and virtual host**
on that instance, including panel origins and sites outside the LEMPer registry.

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

3. On the administrator HTTPS origin, open the Nginx control at `/services/nginx`.
   Review the configuration check, current service state and affected registered
   domains. Submit within ten minutes of administrator sign-in, using an unused
   authenticator code. If you just used a code to sign in, wait for the next one.
   When the configuration or grant changes, open a fresh review. An invalid
   configuration needs correction on the host before it can be reloaded.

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

## Review and start PHP 8.3 FPM

Add `service.php83.start` to the administrator's local stack grant alongside
`health.read`, advance the grant generation, and republish inventory. The grant
can coexist with Nginx reload. From **Stack overview**, open **PHP 8.3 FPM** to
see the installed version, source package, boot activation, running state,
management status, observation time, and enabled registered sites with known
references to this instance. Other workloads can share these pools.

The start form requires a stopped instance with the LEMPer PHP 8.3 ownership
marker, the stock packaged unit and binary, supported Unix pool listeners, and
a passing native configuration test. A fresh administrator session and an unused
authenticator code authorize exactly the reviewed start. The result confirms that
systemd reports the unit running and its configured sockets are listening.
Boot activation can be inspected on the same page.

If the start is unconfirmed, inspect the host and verify the affected application
before acknowledging the exact request ID. The pending receipt prevents duplicate
starts and survives browser disconnection. Recovery works with the panel offline.

```bash
sudo lemperctl stack status php --php-version=8.3
sudo php-fpm8.3 -t
sudo lemperctl stack start php --php-version=8.3
sudo lemperctl panel acknowledge-php-fpm REQUEST_ID
```

The acknowledgement clears the pending request and retains the audit receipt.
This control was exercised with the Ubuntu 24.04 stock package.

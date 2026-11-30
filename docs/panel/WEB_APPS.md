# Manage a hosting user's web apps

In panel 0.8.0, **Web apps** on the tenant origin shows each granted, enabled site's
application type, public document root, mount and runtime. A site appears at `/`. A Laravel
mount such as `/shop` has its own owner and grant, even when another customer owns the
parent domain. Either owner can sign in independently. File access has its own grants and
export requirements. [File access](PACKAGING.md#give-a-customer-read-only-file-access)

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
ID identifies the original operation. A failed candidate normally shows **Previous runtime
restored** after the gateway reloads and verifies the previous route.

## Recover a switch as the operator

If the panel reports **Operator recovery required**, get the request ID from the customer.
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

3. After manual recovery, keep the switch grant withdrawn while archiving the matching
   `/var/lib/lemper-panel-apps/APP_ID.pending` marker with the root-only job record.
   Check that the marker contains the request ID you reconciled. Re-enroll with a new
   generation after verifying the binding and republish. The tenant can then review the
   current runtime and submit a new request.

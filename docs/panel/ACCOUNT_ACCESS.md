# Hosting panel account access and recovery

A provider uses `lemperctl panel` on the hosting server to issue, recover or disable access. A
customer signs in at the configured tenant hostname. A named administrator signs in at the
admin hostname using a password and a time-based one-time password (TOTP). Both sign in with
their enrolled panel subject ID. A signed-in customer can open the hosting dashboard, select a site
and browse its published file grants. A named administrator with the local stack's `health.read`
grant can choose **Open stack overview** on their account page to inspect components, managed
hosting accounts and site ownership. The observation time is shown in UTC. An administrator
with only account access can change their password and sign out.
Adding `service.nginx.reload` to the operator's stack grant enables review and reload of the managed
Nginx instance with a current authenticator code. [Nginx controls](SERVICE_CONTROLS.md)
[Grant and refresh stack access](PACKAGING.md#give-an-administrator-read-only-stack-access)
[Read-only file setup](PACKAGING.md#give-a-customer-read-only-file-access) · [Panel backlog](TASKS.md)

A hosting user with a renewal grant can open **Manage TLS certificates** on the account
page to check the hostname and expiry, request renewal, and follow the result. The
certificate must be dedicated to a site they own. An administrator with a separate grant
can renew from the admin origin within ten minutes of MFA sign-in.
[Review a certificate and follow its job](TLS_RENEWAL.md#review-and-submit)

Choose **View DNS zones** on the tenant account page to see domains enrolled to your
account. For external DNS, copy the suggested records to your provider and choose
**Check authoritative DNS**. For a local Knot zone, the page shows its last committed
revision and any pending publication. With an edit grant, open the record sets,
preview the values and TTL, then confirm the change. [How to interpret DNS results](DNS_ACCESS.md#interpret-the-results)

An enrolled account manager can provision a hosting user, change their disk and inode plan,
and revoke tenant panel access from **Hosting accounts** on the admin origin.
[Manage hosting accounts](HOSTING_ACCOUNTS.md)

## Issue access

1. Install the signed panel package, configure its two HTTPS origins, then enroll and publish
   each person's stable subject ID. Use the `hosting` inventory role for a customer and
   `operator` for an administrator. The published snapshot binds the person to the role on
   this host. [Installation](PACKAGING.md) · [Publish the inventory](INVENTORY_V1.md#publish-on-an-installed-host)
2. From an operator shell, create a private handoff directory. Substitute the actual enrolled
   IDs for `operator-01` and `customer-01`. Choose a fresh output filename for each issuance.

   ```bash
   sudo install -d -m 0700 /root/panel-handoff
   sudo lemperctl panel bootstrap-admin operator-01 --output /root/panel-handoff/operator-01
   sudo lemperctl panel invite customer-01 --output /root/panel-handoff/customer-01
   ```

3. Give the named recipient the subject ID, the correct HTTPS origin and the invitation token
   through a private channel. For the administrator, transfer the TOTP setup secret securely
   and enroll it in their authenticator. Remove the local handoff file after delivery. An invitation
   and its setup secret are credentials.
4. The recipient opens `/redeem` at their origin, supplies the subject ID and token, and sets a
   panel password. The admin supplies an authenticator code as well. Redemption consumes the
   invitation, which expires 24 hours after issuance. Subsequent visits use the sign-in form.
   Use a fresh six-digit authenticator code for each administrator sign-in. The authenticator
   uses SHA-1 and a 30-second period, and the server and authenticator need synchronized clocks.

## Check a site's database and backup

Open **Hosting dashboard** and select the site. **Assigned database** shows the
database name recorded for that site. **Last verified site backup** shows when
the site's files were backed up and when the backup was verified, in UTC.
Each field appears when the operator grants access. **Unavailable** means the
panel has no matching evidence for the current assignment. When file restore is
also granted, **Restore a verified backup** lists each verified recovery point;
choose one to copy it into isolated staging without changing live files. Ask the
operator about SQL backups or promotion of staged files.
[Operator setup](PACKAGING.md#show-database-and-backup-status-for-a-site)

## Manage site files

Open **Hosting dashboard**, select the site, then choose **Browse files**. Write controls
appear for sites where your operator enabled them. All actions work as ordinary HTML forms.

- **Upload** creates one new file, up to 32 MiB, in the current folder. If the name is in
  use, choose a different name. **Create folder** also requires a new name.
- **Edit** opens a UTF-8 text file up to 256 KiB. To publish your welcome page, open
  `index.html`, edit it, save, then visit your site's URL. Saves use LF line endings.
  If someone has changed the file, the editor keeps your draft on screen. Open the latest
  file in a new tab, review the differences and apply your changes there.
- **Manage** lets you move or rename an entry. Enter a destination relative to the site
  root, such as `images/banner.jpg`. Its parent folder must exist and the name must be free.
- **Move to Trash** keeps the item in private storage charged to your hosting account.
  Open **View Trash** to restore it to its original path. Recreate a missing parent or
  move an occupied name first. Contact your operator about retained trash if you need quota
  space or your site's access changed.

Uploads and saves need enough free disk space and inodes to stage the complete new file.
The worker also limits concurrent transfers. If the browser loses its connection, reopen
the folder and check the file before retrying. [Operator setup](PACKAGING.md#give-a-customer-writable-file-access)

## Manage site caching

Open **Site cache** and select the site. Eligible FastCGI sites show **Enable cache**
or **Disable cache**. Select a stable public PHP page when enabling so the panel can
verify a cache hit. Once enabled, use **Purge URL** for a single page or **Purge site
cache** when several pages need to refresh. If a change was interrupted, open the site
and use **Resume change**. The site view tells you when your provider needs to enable
the feature or review the site configuration.
[Cache controls and provider setup](FASTCGI_CACHE_HANDOFF.md#hosting-panel-cache-controls)

## Change a password, sign out or recover

The signed-in account page has a password-change form and a sign-out button. Changing the password
requires the current one and ends the account's existing sessions. Sign-out ends the current session.

For a lost password or authenticator, the operator issues a recovery invitation. The recipient
redeems it at the same origin and sets a fresh password. Administrator recovery also replaces the
TOTP secret. Disabling an account ends its panel sessions and outstanding invitations. Use
`recover` to re-enable an existing subject after confirming its current enrollment. The hosting
account's files and services have their own lifecycle.

```bash
sudo lemperctl panel recover tenant customer-01 --output /root/panel-handoff/customer-01-recovery
sudo lemperctl panel recover admin operator-01 --output /root/panel-handoff/operator-01-recovery
sudo lemperctl panel disable tenant customer-01
```

Each service keeps its SQLite database under `/var/lib/lemper-panel-tenant/` or
`/var/lib/lemper-panel-admin/`. Before a panel update, `lemperctl panel checkpoint NAME`
captures both role stores together. The core configuration archive excludes these directories. Protect the backups as
credentials because the admin database contains TOTP secrets. Session cookies are host-only and
require HTTPS. The server expires sessions after 12 hours and rechecks the live subject snapshot on each
authenticated request. After a reboot, republish the inventory before users sign in.
[Restore a panel account checkpoint](MIGRATION.md#checkpoint-and-recover-an-update)

A service restart retains enrolled accounts and unexpired sessions. Removing and reinstalling
the package retains accounts, ends earlier sessions and invalidates outstanding invitations.
After reinstalling, publish the current inventory and use `recover` for pending invitations.
[Inventory lifetime](INVENTORY_V1.md#publish-on-an-installed-host)

Mailbox users authenticate to IMAP and SMTP submission with a separate credential.
Hosting users can rotate it from **Manage mailboxes** when their enrollment includes
both mailbox actions. [Mailbox enrollment and recovery](MAILBOXES.md)

If your provider has prepared a webmail site, open **Web apps** on the tenant origin.
Check the hostname and version beside **Deploy SnappyMail** before submitting. Keep the
request ID if the panel asks your provider to recover the deployment. Use your mailbox
credentials when signing in to webmail. [Webmail deployment](WEB_APPS.md#deploy-snappymail)

# Hosting panel account access and recovery

A provider uses `lemperctl panel` on the hosting server to issue, recover or disable access. A
customer signs in at the configured tenant hostname. A named administrator signs in at the
admin hostname using a password and a time-based one-time password (TOTP). Both sign in with
their enrolled panel subject ID. A signed-in customer can open the hosting dashboard, select a site
and browse its published file grants. A named administrator with the local stack's `health.read`
grant can choose **Open stack overview** on their account page to inspect components, managed
hosting accounts and site ownership. The observation time is shown in UTC. An administrator
with only account access can change their password and sign out.
[Grant and refresh stack access](PACKAGING.md#give-an-administrator-read-only-stack-access)
[Read-only file setup](PACKAGING.md#give-a-customer-read-only-file-access) · [Panel backlog](TASKS.md)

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
`/var/lib/lemper-panel-admin/`. Back up each database separately using a SQLite-consistent
backup. The core configuration archive excludes these directories. Protect the backups as
credentials because the admin database contains TOTP secrets. Session cookies are host-only and
require HTTPS. The server expires sessions after 12 hours and rechecks the live subject snapshot on each
authenticated request. After a reboot, republish the inventory before users sign in.

A service restart retains enrolled accounts and unexpired sessions. Removing and reinstalling
the package retains accounts, ends earlier sessions and invalidates outstanding invitations.
After reinstalling, publish the current inventory and use `recover` for pending invitations.
[Inventory lifetime](INVENTORY_V1.md#publish-on-an-installed-host)

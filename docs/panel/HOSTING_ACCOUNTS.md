# Manage hosting accounts from the administrator panel

The administrator's **Hosting accounts** page at `/accounts` provisions a customer on
this server. It creates a locked Linux account, assigns a hosting plan, verifies the site
and issues a single-use tenant invitation. The page lists accounts provisioned through this
workflow. Search by account, login, domain or current plan. For the wider inventory,
including sites managed through the CLI, open **Stack overview**.

## Enable a named account manager

1. Install the panel, enroll the operator, publish the inventory and complete administrator
   MFA setup. Use the operator's stable panel subject ID for the next step.
   [Package installation](PACKAGING.md) · [Administrator bootstrap](ACCOUNT_ACCESS.md#issue-access)
2. Check the hosting filesystem with `sudo lemperctl hosting check`. It must have active
   ext4 user quotas and cover the customers' homes. Create the required plans from
   **Hosting plans** or with `lemperctl hosting plan put`. Plan limits apply to all files
   owned by the UID on that filesystem.
   If you replace or remount the hosting volume while the gateway is active, finish
   any pending operation and restart `lemper-panel-accounts.service` so it sees the new mount.
   [Filesystem preparation and plan examples](../HOSTING.md)
3. As root, maintain `/etc/lemper/panel/account-managers.json` as a regular file owned by
   `root:root`, mode `0600`. Make edits in a private file in the same directory and atomically
   rename it into place. Include each authorized operator once. For a single operator with
   the subject ID `operator-01`, use this file.

   ```json
   {"version":1,"operators":["operator-01"]}
   ```

Remove the operator's ID from that list to withdraw their account-management authority.
The gateway checks it and the current enrollment on every catalog read, contact read,
submission and retry.
The stack overview and certificate renewal have their own grants.

## Provision and invite a customer

Sign in at the **admin** HTTPS origin. Within ten minutes of the MFA sign-in, open **Hosting
accounts** and enter a fresh panel subject ID, an unused server login, the customer's domain
and an available plan. Verify the domain assignment and DNS with the customer before submission.
The form creates a non-sudo, password-locked account with a non-login shell. The customer
uses their panel password at the tenant HTTPS origin.

For a new static site Nginx serves HTTP from `/home/LOGIN/webapps/DOMAIN/public`. The
gateway checks the effective Nginx configuration, the registered owner and the public
directory before publishing site access. If a site is already registered for this workflow,
its existing root must pass ownership checks. The initial grant is `site.read`.
File browsing and writes require their own export and grants. When enabling writes on a
newly provisioned site, use the existing root-owned workspace and its customer-owned
`public/` and `private/` directories.
[Set up customer file access](PACKAGING.md#give-a-customer-read-only-file-access)

Give the customer their subject ID, the tenant HTTPS origin and the invitation token over a
private channel. They redeem it at `/redeem` within 24 hours. The token appears in the
successful submission response and cannot be read back from the catalog or journal.
If delivery fails, use the installed CLI and a new private handoff file. Use
`lemperctl panel recover tenant SUBJECT --output FILE` for an issued account. If issuance
was interrupted before the account was created in the tenant store, use
`lemperctl panel invite SUBJECT --output FILE`. Both require current enrollment.
[Issue and recover access](ACCOUNT_ACCESS.md)

## Edit account contact details

From **Hosting accounts**, choose **Edit contact details** on an active managed account.
Use a named account-manager session within ten minutes of MFA sign-in. Set the display
name and contact email, then choose **Save contact details**. Leave either field blank to
clear it. The display name accepts up to 120 UTF-8 bytes. Enter a single email address.
Accounts created before this feature start with blank details.

The administrator contact form reads its values from the root-owned account ledger.
Use the contact email for provider reference and the existing private handoff for
invitations and recovery. If another operator saves first, reload the form and review
the current values. Contact edits have their own revision, so plan reviews can remain
open while a manager edits contact details.

## Resume provisioning or change a plan

An interrupted request retains its original ID, submitted values and recorded stage in
`/var/lib/lemper-panel-accounts/ledger.json`. Return to **Hosting accounts** as the
submitting operator, renew the MFA sign-in if needed, and retry the pending request.
The adapter rechecks its recorded account and site against the host as it resumes.
If the CLI holds the operation lock, wait for it to finish before retrying.
An in-place panel upgrade preserves the installation identity. Removal followed by a
fresh install creates a new identity. The ledger survives removal for operator review.
The new installation excludes earlier accounts from its management catalog and refuses
requests recorded under the old identity. Use the core CLI to inspect their retained
hosting plans and sites.

For an active account, select a new plan and choose **Review plan change**. The review
shows the current plan, observed disk and inode use, and the proposed limits. Choose
**Assign plan** to apply. The adapter checks the reviewed account and plan again and
refuses a hard limit below live usage. If either changes in the meantime, open a fresh
review. An interrupted assignment can be resumed with the original request.
[Hosting quota status and recovery](../HOSTING.md#upgrade-downgrade-and-teardown)

## Manage hosting plans

Open **Hosting plans** at `/plans` from the named account manager's admin session.
Use a fresh MFA sign-in to change plans. Enter disk limits in KiB and inode limits
as counts. A soft limit of zero turns off its threshold.

- Create a plan or edit a currently unassigned, active plan.
- To change the limits of an assigned plan, create a replacement under a new name
  and review the reassignment of each account.
- Retire a plan to prevent new assignments in the panel and CLI while keeping
  existing quotas. Delete an unassigned plan when the panel shows it has no references.

The page and `lemperctl hosting` share the same protected quota plan records.
The current controls enforce disk and inode quotas on the configured filesystem.
Set **Managed site limit** for site registrations and **Managed app limit** for
managed installations and mounts. Set **Managed database limit** and **Managed
database user limit** separately for local MariaDB resources. Zero leaves that
count unlimited. For each capped resource, the assignment review shows
registrations and reservations.

**Managed mailbox limit** and **Managed mail alias limit** cap the owned
mailboxes and their assigned aliases. The review uses the selected mail
configuration and shows the current counts.
The destination limit must cover their combined count.

[Managed site usage](../HOSTING.md#limit-managed-sites) · [Managed app usage](../HOSTING.md#limit-managed-apps) · [Managed database usage](../HOSTING.md#limit-managed-databases-and-database-users) · [Managed mail usage](../HOSTING.md#limit-managed-mailboxes-and-aliases)
[Core plan commands](../HOSTING.md#create-a-plan-and-provision-an-account)

## Revoke panel access

If the managed site is paused or has an unfinished availability change, finish the
change and resume the site before revoking access.

Open **Revoke panel access**, review the subject and select the confirmation checkbox.
Revocation disables tenant sign-in, invalidates sessions and outstanding invitations,
and withdraws the subject's panel grants. The Linux account, disk and inode assignment,
files, Nginx site and mail service remain available. Suspending a public site or a mailbox
is a separate operator action. DNS and mail provisioning also have their own lifecycle.
[Site and service management](../CLI.md) · [Mail operations](../MAIL.md)

If a changed site or UID prevents the gateway from verifying ownership, root can immediately
disable the subject's credentials with `sudo lemperctl panel disable tenant SUBJECT`.
Review the inventory bindings and publish any grant withdrawals separately.
[CLI account recovery](ACCOUNT_ACCESS.md#change-a-password-sign-out-or-recover)

## Pause or resume an HTTP site

In **Hosting accounts**, open **Manage site availability** and confirm the reviewed
action. Sign in with an authenticator within ten minutes of making the change.
The control supports the standard static HTTP vhost created by panel onboarding
on a managed Nginx instance. Sites with custom vhosts, HTTPS, or an independently
disabled registration require server administration.

Pausing serves HTTP 503 for the site hostname. Files, databases, mail, DNS, quotas,
and the customer's panel access are retained. Resuming restores the original site
configuration. Resume the site before changing it with `lemperctl site update` or
removing it with `lemperctl site remove`.

If a change is pending, the administrator who started it can reopen the page and
retry the recorded request after Nginx is healthy. The panel confirms a new worker
generation before reporting the change complete. For host diagnostics, run
`sudo nginx -t` and check `sudo systemctl status nginx`. If the site changed
after review, reopen the page for a fresh review.

## Suspend or reinstate a hosting account

In **Hosting accounts**, select **Review suspension** or **Review reinstatement**
and confirm with a fresh administrator MFA session. The review shows whether the
primary site will change. A suspension pauses a standard managed HTTP site. A
site already paused, independently disabled, or running a custom vhost retains
its current delivery settings.

Suspension withdraws tenant panel grants, ends sessions, and invalidates the
password and outstanding invitations. The account keeps its Unix UID, plan, quota,
files, databases and backups. Mail delivery, mailbox login, DNS, SSH, FTP and
independent sites remain under their existing service controls.

Reinstatement restores a site pause applied by suspension, verifies the current
quota, and republishes current grants with incremented generations so old
requests expire. The provider must issue fresh credentials with
`sudo lemperctl panel recover tenant SUBJECT --output FILE`. If the account never
received any credentials, use `sudo lemperctl panel invite SUBJECT --output FILE`.
Share the resulting invitation privately. Explicit cache purge bindings that pin
a previous grant generation need a fresh operator review before tenant purges resume.
[Account recovery](ACCOUNT_ACCESS.md#change-a-password-sign-out-or-recover)

If a change is interrupted, the initiating administrator can open **Review pending
account change** and retry. During reinstatement the panel restores the managed site
before it republishes tenant access. Edit grants using the protected provider
workflow and leave the suspended subject out of the enrollment list until
reinstatement completes.

## Terminate with data retention or recover an account

Suspend the account first. In **Hosting accounts**, open **Review retained-data
termination** and confirm the listed registrations with a fresh MFA session.
The current workflow supports a single standard managed HTTP site that is already
paused or disabled. Resolve any additional bound sites before continuing.

Termination withdraws the account's panel bindings, resource grants and related
TLS renewal approvals into the root-owned account ledger. The primary site keeps
its paused or disabled response. The Linux login and UID, quota assignment,
files, databases, backups, and independently managed DNS and mail services are
retained. Use your backup inventory to review file and database recovery points.

The confirmation shows a retention deadline 30 days from acceptance. Cleanup is
a separate provider operation. Use **Review recovery** to check the retained
registrations, then restore them to a **suspended** account. Recovery checks the
original host identity, site state, quota and registration conflicts. A separate
reinstatement and fresh tenant invitation restore access.

Keep the reserved identity, quota and site intact until recovery or deliberate
cleanup. If an account change is interrupted, the initiating manager can open
**Review pending retention change** and retry after resolving the conflict.

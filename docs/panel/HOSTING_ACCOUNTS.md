# Manage hosting accounts from the administrator panel

The administrator's **Hosting accounts** page at `/accounts` provisions a customer on
this server. It creates a locked Linux account, assigns a hosting plan, verifies the site
and issues a single-use tenant invitation. The page lists accounts provisioned through this
workflow. For the wider inventory, including sites managed through the CLI, open **Stack overview**.

## Enable a named account manager

1. Install the panel, enroll the operator, publish the inventory and complete administrator
   MFA setup. Use the operator's stable panel subject ID for the next step.
   [Package installation](PACKAGING.md) · [Administrator bootstrap](ACCOUNT_ACCESS.md#issue-access)
2. Check the hosting filesystem with `sudo lemperctl hosting check`. It must have active
   ext4 user quotas and cover the customers' homes. Create the required plans with
   `lemperctl hosting plan put` and inspect them with `lemperctl hosting plan list`. Plan
   limits apply to all files owned by the UID on that filesystem.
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
The gateway checks it and the current enrollment on every catalog read, submission and retry.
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

For an active account, select a new plan and choose **Change plan**. The adapter checks
the UID, filesystem, and live disk and inode usage. A hard limit below usage is refused.
If another request has changed the account since the page was loaded, reopen the page
and review the current plan before submitting again.
[Hosting quota status and recovery](../HOSTING.md#upgrade-downgrade-and-teardown)

## Revoke panel access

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

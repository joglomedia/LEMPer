# Migrate TinyFileManager accounts and recover a panel update

Use the core CLI shipped with panel 0.15.0 on the hosting server as root. During migration the
existing administrator listener can continue serving TinyFileManager alongside the tenant
HTTPS origin. The tools installer ships the pinned fork at revision
`3f0435dfe4463a7d025bf53726ef6096031ca807`. Fresh installations have an empty account
map and deny file-manager access until configured. [Package setup](PACKAGING.md)

## Review the installed accounts

1. Verify the tenant origin, its installation receipt and the published inventory. Back up
   customer files with the host's normal backup procedure. Keep independent backups of
   customized legacy code and configuration. The migration journal backs up the legacy
   configuration and records decisions for this installation.
2. Run `sudo lemperctl panel migration review`. It reads the root-owned PHP configuration
   in `/usr/share/nginx/html/lcp/filemanager/config/` as literal data. The JSON report
   lists logins, roots and current status. Review needs both the authentication keys and
   directory map because a login can exist without a directory override. Keep the report
   private. Configuration copies in `/var/lib/lemper-panel-migration/` contain legacy
   credential verifiers. The reviewer recognizes the pinned entrypoint and its
   empty-account hardening. Reconcile any local PHP authentication changes before
   upgrading the entrypoint. A custom authentication source or executable configuration
   cannot supply a verified account list.
3. Verify each login with its hosting owner. Add its exact spelling as `legacy_login` on
   that customer's hosting subject in `/etc/lemper/panel/enrollments.json`. Independently
   verify the lifecycle subject, current Unix login and numeric UID in
   `current-bindings.json`. An in-place legacy mapping of `storage/LOGIN` or a
   canonical subdirectory can qualify when the application and storage parents are
   root-controlled, the login directory belongs to the hosting UID, and its absolute
   path passes the same independent binding and export checks. Other relative or
   missing mappings, duplicate logins, shared roots and roots belonging to another
   owner need operator review. A login using the fork's default root shares the
   application directory. Establish a dedicated root
   with the customer and reconcile the legacy map before enrolling it.
4. For a registered site use its hosting owner's existing site record, site grant and
   read-only export. For custom storage give the approved directory its own resource ID.
   Use a narrow data directory. The collector withholds whole login homes, which can
   contain SSH keys and other credentials. The worker permits same-UID dotfiles inside
   an approved root. Check what the chosen directory contains before granting downloads.
   [Configure read-only file exports](PACKAGING.md#give-a-customer-read-only-file-access)

For example, after verifying who owns `/srv/customer media`, the root operator can add
this resource to the customer's enrollment.

```json
{"id":"customer-media","kind":"directory","key":"Customer media","owner":"customer-01","root":"/srv/customer media","generation":1,"actions":["files.list","files.download"]}
```

Use `stat -c '%u %d %i' -- '/srv/customer media'` on the actual canonical directory.
In the independent binding, record the same ID, kind, key, owner and root with the observed
device and inode in decimal strings `dev` and `ino`. Provision a read-only bind at
`/srv/lemper-panel-files/LOGIN/customer-media` using the export procedure. The source
must have the verified account UID and a private worker group. Site, app and independently
bound storage roots must be disjoint. Publish the inventory and start the login's worker
socket. Restart an already active worker service after changing its mounts. The customer
can select the directory by its display name on the hosting dashboard.

Keep a legacy read-only login's file grant read-only. A nonempty global
`exclude.php` list blocks file migration because the panel cannot enforce those
per-name exclusions. Establish a narrower root or equivalent isolation with the
customer and reconcile the legacy configuration before proceeding.

## Invite and confirm one cohort

```bash
sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
sudo lemperctl panel migration review
sudo install -d -m 0700 -o root -g root /root/panel-handoff
sudo lemperctl panel migration invite customer-01 --output /root/panel-handoff/customer-01-invite
```

Use a new filename. Deliver the single-use invitation privately. The customer redeems it
on the tenant origin, sets a new password, signs in and selects the reviewed site or
directory. Ask them to browse it and download a known file. Have the customer confirm
the contents and ownership to the operator through an established channel. Record that
acknowledgment for the exact resource they checked.

```bash
sudo lemperctl panel migration confirm customer-01 customer-media
sudo lemperctl panel migration review
```

Confirmation records the operator's attestation and checks the redeemed tenant identity.
The invitation command expects an unused subject and never imports a TinyFileManager
password. For a lost token after issuance, use the protected tenant recovery command.
A changed mapping, grant or account revision requires a fresh review and owner
confirmation. Withdraw access and republish before reassigning storage. A stale or
unpublished grant blocks cutover. [Account recovery](ACCOUNT_ACCESS.md)

Keep unresolved logins in the report while other owners migrate. If a retired customer
has been verified and their legacy login removed through the hosting provider's normal
account process, record that disposition explicitly with
`sudo lemperctl panel migration review --decommission OLD_LOGIN`. An active login
cannot be decommissioned through this command. Preserve any required customer data.

## Retire the file route

Rehearse the package recovery procedure below before cutover. Once every current row
is confirmed or decommissioned, run `sudo lemperctl panel migration retire`.
The command rechecks the live grants, saved configuration and account revisions under
the operation lock, validates Nginx and reloads it. Check the authenticated administration
listener at `/lcp/filemanager`, `/lcp/filemanager/` and `/lcp/filemanager/index.php`.
Each should deny access. Confirm that an authorized administrator can still reach
`/lcp/` and the configured sibling tools such as `/lcp/dbadmin/`, and check an
existing hosted site and the migrated customer's tenant download.

The deny rule lives under `/etc/nginx/lemper-admin.d/`. A web-tools refresh or panel
removal preserves it. Legacy configuration and stored files retain their paths and
ownership. Keep them under the provider's backup and retention policy.
[Installed cutover checks](../../tests/uat/panel_package_migration.bash)

## Checkpoint and recover an update

Install the distribution's `sqlite3` package and retain the prior signed panel bundle,
its trusted public key and the matching core release. Stage the core CLI that provides
the checkpoint command while the previous panel binary is still installed. The pilot
supports checkpoints of receipt-verified 0.14.0, 0.15.0 and 0.16.0 panels with both initialized
role stores. Schedule a short maintenance window for sign-ins and hosting-account
management. Hosted sites continue serving.

```bash
sudo lemperctl panel checkpoint before-panel-update
sudo lemperctl stack install panel
```

A checkpoint name is a lowercase letter followed by up to 47 lowercase letters, digits,
underscores or hyphens. Choose a new name for each update. The CLI quiesces both account
services and their writer, then captures a SQLite-consistent pair that includes committed
WAL pages. Protect `/var/lib/lemper-panel-checkpoints/NAME/` as credential material.
Apply the provider's retention and off-host backup policy to the complete directory.

On a failed update, check the installer result, the previous binary with
`/usr/local/lib/lemper-panel/lemper-panel version`, and both HTTPS health endpoints.
The installation transaction normally restores the prior managed files and receipt.
If package rollback needs operator intervention, recover the original receipt-verified
binary and matching managed files using the retained releases before attempting
database recovery. Keep the checkpoint-capable core CLI available. During the
maintenance window run the following after the previous package is back.

```bash
sudo lemperctl panel restore-checkpoint before-panel-update
```

Restore verifies the installation identity, exact binary digest and version, original
role identities, schema, checksums and current credential history. A password reset,
disable, new account or other credential change since capture can block restore. Resolve
that discrepancy through account recovery while preserving newer revocations. Restore
invalidates sessions on both origins and cancels pending invitations. Verify that old
cookies return to sign-in, an active customer can log in, and an administrator can log
in using a fresh TOTP. Reissue any needed invitation using `lemperctl panel recover`.
Check a hosted site and the current inventory before retrying the signed update.

If recovery is interrupted, correct the reported cause and rerun the **same command and
name**. An incomplete write is rolled back as a pair. If the command reports that it
rolled back the attempt, run it once more to apply the requested operation. Leave its
`.transaction` journal and systemd conditions in place while reconciling. The checkpoint
covers the two role databases. Hosted files, system users, grants, DNS and mail state,
privileged job receipts and the Nginx retirement rule have independent lifecycles.
[Signed update rehearsal](../../tests/uat/panel_package_upgrade.bash) · [Database recovery checks](../../tests/uat/panel_package_recovery.bash)

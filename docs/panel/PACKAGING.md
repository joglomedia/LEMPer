# Install the optional hosting panel

Use core source that includes the `panel` component and supports the bundle's
version and inventory contract. The current branch-local pilot uses core 4.0.0
source after the published tag and Panel 0.16.0. The separately enrolled cache
worker has its own installation procedure.
[Source status](../ROADMAP_AUDIT.md#work-delivered-in-the-hosting-panel-branch) ·
[Cache worker setup](FASTCGI_CACHE_HANDOFF.md#operator-cache-worker)

The 0.16.0 pilot lets hosting users inspect their sites, switch an enrolled Laravel mount
to an approved PHP-FPM runtime and renew a dedicated certificate for an explicitly granted
site. Customers can deploy a staged SnappyMail release on a dedicated site with a deployment
grant. [Prepare a webmail site](WEB_APPS.md#deploy-snappymail)
Customers can also see assigned mailboxes and their live aliases and rotate a
mailbox password when granted. Operators can provision accounts, change plans, inspect stack health and renew
certificates for granted sites. A separate administrator grant enables Nginx validation and
graceful reload. [Enable Nginx controls](SERVICE_CONTROLS.md)
The DNS page lets external-provider customers check their
records. Customers with an edit grant on an enrolled Knot zone can preview and publish
record-set changes. [Enroll tenant DNS access](DNS_ACCESS.md)
[Enable web apps](WEB_APPS.md) · [Enable account management](HOSTING_ACCOUNTS.md) · [Configure TLS renewal](TLS_RENEWAL.md) · [Enroll a mailbox](MAILBOXES.md)
The tenant dashboard provides site selection, runtime, account quota, directory listings
and downloads. Operators can grant access to a site's database name and last verified
site-files backup, and enable file changes per site. Nginx serves the tenant and administrator HTTPS origins
through separate non-root Go services. The installed CLI bootstraps administrators and supports
tenant invitations and recovery.
[Migrate legacy file accounts and checkpoint panel updates](MIGRATION.md) ·
[Account access and recovery](ACCOUNT_ACCESS.md) · [Panel backlog](TASKS.md)

## Prepare a signed bundle

When changing the administrator islands, use Bun 1.4.2 from the checkout root.

```bash
(
    cd panel/web &&
    bun install --frozen-lockfile --ignore-scripts &&
    bun test src/api.test.js &&
    bun --bun run build
)
```

Include the sources, `panel/web/bun.lock` and regenerated
`panel/internal/server/assets/web/` files in the same change. CI checks that
the generated files match. Go embeds these files directly from the checkout.
Release the corresponding Bash adapters with the panel so both sides understand
the running package phase. Hosts need neither Bun nor Node.js for the panel.

The release consists of two static Linux binaries (`amd64` and `arm64`), `SHA256SUMS` and its
detached signature `SHA256SUMS.sig`. To build your own pilot bundle, run the following on a
trusted Linux build machine with the Go version in `panel/go.mod`, OpenSSL and an RSA signing
key. Use an empty or new output directory. Keep the private key on the build machine.

```bash
bash scripts/build_panel_release.sh /tmp/panel-release /secure/panel-signing.pem
openssl pkey -in /secure/panel-signing.pem -pubout -out /tmp/panel-release.pub
```

For project releases, the `panel-vX.Y.Z` tag workflow checks the tag against `panel/VERSION`,
runs the Go tests and signs both builds with the repository's `PANEL_RELEASE_SIGNING_KEY`.
Distribute the trusted public key or its verified fingerprint independently of the download.
The current core adapter accepts panel version 0.16.0 and inventory contract v1.
[Release workflow](../../.github/workflows/panel-release.yml) · [Compiler version](../../panel/go.mod)

## Install on a hosting server

1. Start with an installed LEMPer CLI, running Nginx and systemd. Configure two distinct DNS names
   that resolve to the server. Provide a valid certificate and matching private key for each under
   `/etc/letsencrypt/live/HOST/{fullchain.pem,privkey.pem}`. The installer supports the usual Certbot
   links into `archive/HOST/`. The server needs no Go or JavaScript build tools.
2. Provision the trusted public key and bundle as root. In this example, `/trusted` contains the
   independently verified public key and `/incoming` contains the four release files.

   ```bash
   sudo install -o root -g root -m 0644 /trusted/panel-release.pub /etc/lemper/panel-release.pub
   sudo install -d -o root -g root -m 0755 /var/cache/lemper/panel-release
   sudo install -o root -g root -m 0644 /incoming/{SHA256SUMS,SHA256SUMS.sig} \
       /incoming/lemper-panel-v0.16.0-linux-{amd64,arm64} /var/cache/lemper/panel-release/
   ```

3. Set the two origins in the protected LEMPer profile. Use the existing profile update procedure
   if it is encrypted. Set `INSTALL_PANEL=true` to include the component in full-stack installs.
   An explicit component install also works with the default `false`. Minimal installs skip it.

   ```ini
   PANEL_TENANT_HOST="hosting.example.com"
   PANEL_ADMIN_HOST="admin.example.com"
   ```

4. Install and check both endpoints. The expected bodies are `tenant ready` and `admin ready`.

   ```bash
   sudo lemperctl stack install panel
   sudo lemperctl stack status panel
   curl --fail https://hosting.example.com/healthz
   curl --fail https://admin.example.com/healthz
   ```

The installer checks the signature, host architecture, binary digest and embedded version before
activation. It validates the candidate Nginx configuration and probes the service sockets. Repeat
installation reconciles the managed files. A receipt under `/etc/lemper/installed/` identifies
the installed package. If a managed file has been edited outside LEMPer, reconcile it against
the receipt before repeating installation or removal.

## Show database and backup status for a site

Start with an enrolled site whose registered webroot and Linux owner match its
current binding. Add `site.database.read`, `site.backup.read`, or both to the
site's existing `actions` in the root-owned `/etc/lemper/panel/enrollments.json`.
Each requires `site.read`. Advance the site's generation and retain its other
approved actions. Replace the enrollment atomically under the core operation
lock and publish the inventory. [Site enrollment](INVENTORY_V1.md#publish-on-an-installed-host)

The database name comes from the site's marked ownership record. A static site
or one with an ambiguous database assignment shows **Unavailable**. This field
reports assignment. Testing a connection and recovering credentials are operator
operations. [Database management](../DATABASE.md)

For a site-files backup, configure the core Restic component and its repository.
Use the enrolled **site IDs** to create and verify a backup, then refresh the
dashboard. This example includes two sites in a shared snapshot.

```bash
sudo lemperctl data backup-sites site-bakery site-florist
sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
```

The hosting user sees the snapshot time and verification time for their selected
site. The times describe the last verification under the site's current grant.
Retention can subsequently remove that snapshot. A reassigned site or a changed
grant generation needs a fresh verified backup before its new owner sees backup
times. The backup needs a webroot under protected parent directories, such as
`/var/www/bakery`. A webroot below a customer's writable home uses the existing
account backup workflow and has no site-specific verification receipt.
Database dumps have their own backup and restore workflow.
[Restic configuration and source requirements](../DATA_BACKUP.md)

To let an authorized user copy that verified backup into isolated staging, also
add `site.backup.restore`. It requires `site.read` and `site.backup.read` on the
same site. New verification receipts retain up to eight verified Restic snapshots
and the page offers one restore form per recovery point. Version 2 receipts
remain readable as one recovery point; older timestamp-only receipts remain
display-only until the operator runs `lemperctl data backup-sites` again. Each
submission is bound to the reviewed site, generation, request ID and snapshot.

The tenant action checks the account's live hard block and inode quotas before
extracting, stages only the selected site root under
`/var/lib/lemper-panel-restores/<installation>/<request-id>/tree<site-root>`, and
verifies each archived node. It never replaces live files. An operator reviews
and promotes the staged copy separately. If the response is lost, retry the same
request ID; the private receipt lets an interrupted restore resume without
starting a second copy.

## Promote a verified site restore over live files

Promotion is a separate root operator action, not a tenant route. Preview the
applied restore receipt and staged tree first, then repeat with `--confirm`:

```bash
sudo lemperctl panel promote-site site-bakery REQUEST_ID
sudo lemperctl panel promote-site site-bakery REQUEST_ID --confirm
```

The preview changes nothing. Confirmation rechecks the current operator-owned
claim, the selected snapshot in the verified receipt history, the staged tree
manifest and its recorded file and byte counts. It requires the live root,
staged tree and parent directory on the same filesystem, then swaps them with
atomic renames under the shared operation lock. The previous live tree is
retained at `<site-root>.lemper-rollback-<request-id>` for a separate recovery
decision. A root-private receipt under
`/var/lib/lemper-panel-promotions/<installation>/promote-<request-id>.json`
records pending or applied state; retry the same request ID after an
interruption, and an applied replay returns the recorded result without the
staging tree. Promotion changes site files only; database archive promotion over
a live schema is a separate root action described below.

## Create a database within a site grant

To let a hosting user create one managed MariaDB schema and login, add
`site.database.create` alongside `site.read` on the enrolled site. Advance the
site generation, retain its other approved actions and publish the inventory as
above. The account's assigned plan must leave at least one database slot and
one database-user slot available. Zero means unlimited. [Plan limits](../HOSTING.md#limit-managed-databases-and-database-users)

The tenant chooses the granted site and both names in **Databases**. The panel
generates the password, reserves both slots before SQL mutation and shows the
password once with the request ID. A browser retry carries only the non-secret
names, site, generation and request ID; the root adapter returns the password
from its private receipt while the original request is pending or applied.
The catalog lists recorded database and login claims and their state, never
credentials. Existing or partially created SQL objects fail closed, so the
operator must inspect them with `lemperctl hosting db-usage USER` and reconcile
before the user retries. Deletion, credential rotation and arbitrary SQL require
their own grants. Grant `site.database.rotate` separately when a customer may
replace an active login password, and `site.database.delete` when the customer
may remove a panel-managed schema.
[Database workflow and recovery](../DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel)

### Rotate a panel-managed database login

Add `site.database.rotate` alongside `site.read` on the enrolled site, advance
its generation and publish the inventory. The account must already have an
active database-login claim. The tenant chooses the granted site and one active
login in **Databases**.

The panel generates a new password, records a private pending receipt before
the SQL change, verifies the new credential through the local socket and shows
the password once. A shared login changes every database that uses it. Retrying
the same request ID reuses the recorded password and confirms the alteration
instead of generating another one. Rotation consumes no plan capacity and does
not change database names, grants or reservations. It cannot target `root`,
`lemper` or a login outside the account's active claims.
[Rotation and recovery](../DATABASE.md#rotate-a-panel-managed-database-login)

### Delete a panel-managed database

Add `site.database.delete` alongside `site.read` on the enrolled site, advance
its generation and publish the inventory. The account must own an active
panel-created database claim. The tenant sees only those managed databases in
the deletion form, selects the granted site and must confirm the permanent
deletion.

The panel records a private pending receipt, rechecks the current site binding,
account claim and live catalog, drops the exact schema and confirms it is gone
before releasing the claim. The same request ID resumes an interrupted drop.
The login, its grants, backups and any site `DATABASE` record are not changed.
A schema that a registered site still references is refused. Because MariaDB
can retain schema grants after a drop, the existing unused-grant check still
blocks re-creating the same name until an operator reviews those grants.
[Deletion and recovery](../DATABASE.md#delete-a-panel-managed-database)

### Delete a panel-managed database login

Add `site.database.login.delete` alongside `site.read` on the enrolled site,
advance its generation and publish the inventory. The account must own an
active panel-created login claim. The tenant sees only those managed logins in
the deletion form and must confirm the permanent removal.

The panel records a private pending receipt, rechecks the current site binding
and active claim, and inspects the live grants held by the login. It refuses the
request when any schema, table, column or routine grant targets a schema that
still exists, when a global privilege beyond `USAGE` is present, or when a
registered site's legacy vhost still names the login. Otherwise it runs
`DROP USER` for the exact local account, confirms the account is gone and
releases the claim. The same request ID resumes an interrupted drop. Databases,
backups and site ownership metadata are unchanged.
[Login deletion and recovery](../DATABASE.md#delete-a-panel-managed-database-login)

### Export a panel-managed database

Add `site.database.export` alongside `site.read` on the enrolled site, advance
its generation and publish the inventory. The account must own an active
panel-created database claim. The tenant sees only those managed databases in
the export form, selects the granted site and submits a request-bound form.

The panel records a private pending receipt, rechecks the current site binding,
account claim and live schema, and dumps that exact database with a consistent
single transaction. The gzip archive is published atomically under
`/var/lib/lemper-panel-exports/<installation>/<request-id>/database.sql.gz`.
Staging directories are root-owned at mode `0700`; the archive is mode `0600`.
The browser shows the relative staging path, SHA-256 digest and byte count, but
no absolute host path and no download link. The same request ID resumes an
interrupted attempt, and an applied receipt is replayed only while the staged
file still matches its recorded digest and size. Export consumes no plan
capacity and changes no schema, login, grant, backup or site ownership record.
Protected handoff remains a reviewed operator action; download and isolated
restore have separate grants below.
[Export and recovery](../DATABASE.md#export-a-panel-managed-database)

### Download a staged database export

Add `site.database.download` alongside `site.read` on the enrolled site when
the hosting user may retrieve an archive produced by an earlier export. After a
successful export, **Databases** offers a request-bound download form only when
the current grant includes the action. The form carries the site, generation,
request ID and database; it has no filename or path input.

The page lists each applied export that still has a verified private archive
and a current site grant, newest first within a bounded set. Download and
isolated restore are marked independently, so removing one grant leaves the
other action available. A tampered or missing archive, changed generation or
revoked grant removes that recovery point from the list.

The root gateway rechecks the current site binding and generation, requires an
applied private receipt and verifies the staged archive's root ownership,
`0600` mode, byte count and SHA-256 digest. It then streams the file as an
`application/gzip` attachment with `no-store` and `nosniff`. A pending receipt,
revoked grant, changed generation, missing archive or digest mismatch fails
closed. The tenant sees no absolute host path. Download consumes no plan
capacity, changes no data and remains available after the managed schema is
deleted while the site grant stays current. Promotion remains a separate
reviewed operator action.
[Download and recovery](../DATABASE.md#export-a-panel-managed-database)

### Restore a database export to an isolated schema

Add `site.database.restore` alongside `site.read` on the enrolled site when
the hosting user may rebuild an applied archive. The form is bound to the
export request ID, site, generation and database and accepts no filename or
path. The root gateway rechecks the current site binding and generation,
requires an applied export receipt and verifies the archive's root ownership,
`0600` mode, size and SHA-256 digest again.

The adapter recreates `lemper_restore_<restore-request-id>` as a new
panel-managed schema with no login or site binding. It rewrites the dump's
`CREATE DATABASE` and `USE` statements to that target, imports with local
infile disabled and records the imported table count in a private replay
receipt. The source schema may already be deleted. Restore consumes one
database-plan slot and changes no source schema or live data. A failed import
stays pending and remains retryable under the same request ID; a genuine claim
or target conflict fails closed. Remove the isolated schema later with the
existing `site.database.delete` grant. Promoting an applied archive over the
live schema is a separate root action, not a tenant grant.
[Restore and recovery](../DATABASE.md#export-a-panel-managed-database)

### Promote a database archive over the live schema

After a verified isolated restore, root may promote one applied database export
over the live schema from the server shell. There is no tenant browser route.

```bash
sudo lemperctl panel promote-database SITE EXPORT_REQUEST_ID
sudo lemperctl panel promote-database SITE EXPORT_REQUEST_ID --confirm
```

The preview reports the site, bound database, archive digest and rollback path
without changing state. `--confirm` requires the current site generation, an
active panel-managed database claim and a live schema. It re-verifies the
archived file's root ownership, `0600` mode, size and SHA-256 digest, dumps the
existing live schema to
`/var/lib/lemper-panel-promotions/database/<installation>/<request-id>/previous/database.sql.gz`,
then drops, recreates and imports the reviewed archive with local infile
disabled.

The cutover is blocking: applications using the schema may see errors while the
schema is dropped and re-imported. A failed import restores the previous dump
and leaves the receipt pending; retry the same request ID after correcting the
cause. The imported table count and rollback facts are recorded in a
root-private receipt at
`/var/lib/lemper-panel-promotions/database/<installation>/promote-<request-id>.json`.
An applied replay checks the live table count against that receipt instead of
promoting twice.

Promotion changes only the schema contents. It does not change the database
login, database-level grants, site binding or plan capacity. Review table-level
grants and any routines or events the export did not capture before confirming.
[Database promotion](../DATA_BACKUP.md#promote-a-managed-database-archive-over-live-data)

## Give an administrator read-only stack access

1. Enroll the named operator and independently verify their non-root Unix identity. Assign the
   local stack by adding the following resource to `/etc/lemper/panel/enrollments.json`. Replace
   `operator-01` with the enrolled subject. Inventory v1 supports one owner for the local stack.

   ```json
   {"id":"stack-host","kind":"stack","key":"localhost","owner":"operator-01","generation":1,"actions":["health.read"]}
   ```

2. Record the independently confirmed assignment in the `resources` array of
   `/etc/lemper/panel/current-bindings.json`. Its `identities` array must also identify this
   operator's current login and UID. Keep both files private to root.
   [Binding file requirements](INVENTORY_V1.md#publish-on-an-installed-host)

   ```json
   {"id":"stack-host","kind":"stack","key":"localhost","owner":"operator-01"}
   ```

3. Run `sudo /opt/lemper/current/scripts/panel_publish_inventory.sh`. Bootstrap or sign in as
   the named administrator at the admin HTTPS origin, then choose **Open stack overview**.
   The page shows the UTC inventory time, while live health and boot state are probed separately.
   Each component row has a **Manage** link that opens its console at `/services/{component}/`,
   where reviewed actions are filtered by installation, ownership, live state and the current
   grants. Run the publisher again after installation or ownership changes to refresh those
   facts. Live probes refresh service state without a new publication.
   [Bootstrap and MFA sign-in](ACCOUNT_ACCESS.md)

4. To withdraw dashboard access, empty this resource's `actions`, increment its generation
   and republish. The next request in the existing admin session returns HTTP 403. To transfer
   the assignment, revoke first, verify the successor, update both records and republish.
   If the operator still has a grant but the companion is missing or invalid, the page returns
   HTTP 503. Check the trusted account and site directories, correct the input and republish.

## Give a customer read-only file access

1. Enroll the hosting subject and site with the matching independent lifecycle binding. Give the
   site the `site.read`, `files.list` and `files.download` actions. The resource's opaque ID names
   the export. On the customer dashboard, the runtime is the registered PHP runtime and quota
   reflects the last verified publication. [Inventory and lifecycle bindings](INVENTORY_V1.md)
2. Expose the enrolled webroot under `/srv/lemper-panel-files/LOGIN/SITE-ID` with a read-only
   bind. The worker's manifest requires a primary group used only by this hosting account.
   In this example `customer` owns the existing `/var/www/customer-site`
   directory, its ancestors are root-controlled, and `site-main` is the enrolled site ID. Start
   with a new, empty mountpoint. The operator owns the export parent and its ancestors. Keep the
   top-level export directory root-only so local accounts cannot use the bind to bypass the
   source's directory permissions. Systemd exposes the per-login subdirectory to the worker.
   For a source beneath a
   tenant-writable parent, first provision a stable, operator-controlled path to that root.

   ```bash
   sudo install -d -o root -g root -m 0700 /srv/lemper-panel-files
   sudo install -d -o root -g root -m 0711 /srv/lemper-panel-files/customer
   sudo mkdir -m 0755 /srv/lemper-panel-files/customer/site-main
   sudo mount --bind /var/www/customer-site /srv/lemper-panel-files/customer/site-main
   sudo mount -o remount,bind,ro /srv/lemper-panel-files/customer/site-main
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   sudo systemctl enable --now lemper-panel-worker@customer.socket
   ```

3. For an already running worker, restart `lemper-panel-worker@customer.service` after changing
   its exports. Sign in at the tenant origin and choose **Open hosting dashboard**, the site,
   **Browse files**, then **Download**. The worker checks Linux mount IDs with `statx` and serves regular files
   and directories owned by the hosting UID. Listings return up to 200 entries and indicate a
   partial result when a limit is reached. The package has no JavaScript runtime dependency.

Provision persistent mounts with the host's mount manager if needed. After reboot, restore the
mounts and republish. For reassignment, revoke the file grant and publish it before changing
ownership or mounts. Stop the former worker, retire its old export, verify the new owner,
update the independent binding and enrollment generation, then publish and activate the new
owner's worker. The former user's next download is denied. A download already in progress
can continue using its open descriptor until the worker stops.

## Give a customer writable file access

Start with a site whose registered document root is already `/var/www/customer-site/public`.
In this example the login is `customer` and the site ID is `site-main`. The customer owns
`public/` and has a private primary group. Root owns `/var/www/customer-site` (mode `0755`)
and controls its ancestors. The workspace may contain only `public/` and `private/`. Both
must reside on the same writable filesystem, outside any other site's or app's roots, with no
nested mounts. A configured LEMPer quota assignment must verify against this device. Writes
require Linux Landlock ABI 2 or newer and filesystem support for unnamed temporary files
(`O_TMPFILE`) and no-replace rename. The installed acceptance suite exercises ext4.

1. Provision the [read-only file export](#give-a-customer-read-only-file-access) for the
   site's **public directory**. Its source here is `/var/www/customer-site/public`. Keep an
   existing correct read-only bind mounted. Verify the registered site and layout before
   adding the private sibling and a new, empty workspace mountpoint. These commands assume
   `private/` and the site-specific write mountpoint do not yet exist.

   ```bash
   sudo mkdir -m 0700 /var/www/customer-site/private
   sudo chown customer /var/www/customer-site/private
   sudo install -d -o root -g root -m 0700 /srv/lemper-panel-write
   sudo install -d -o root -g root -m 0711 /srv/lemper-panel-write/customer
   sudo mkdir -m 0755 /srv/lemper-panel-write/customer/site-main
   sudo mount --bind /var/www/customer-site /srv/lemper-panel-write/customer/site-main
   ```

2. Update the site's record in the protected `enrollments.json` with
   `["site.read","files.list","files.download","files.write"]` and increment its generation.
   Verify the independent binding still names the same subject and public root. Publish,
   enable the socket and refresh an active worker to pick up the bind.

   ```bash
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   sudo systemctl enable --now lemper-panel-worker@customer.socket
   sudo systemctl try-restart lemper-panel-worker@customer.service
   ```

3. Sign in at the tenant origin and open the site's **Browse files** page. Upload a new file
   or use **Edit** on the existing `index.html` and verify the result at the hosted site.
   If write controls are absent, check the published actions, both binds, workspace ownership
   and the quota assignment. Persist both mounts and republish after reboot.
   [Customer file operations](ACCOUNT_ACCESS.md#manage-site-files) · [Worker manifest](INVENTORY_V1.md#writable-site-grants)

To withdraw writes, remove `files.write`, advance the generation and publish. Retain the
read actions and export for continued browsing. For reassignment, revoke and publish before
changing any mount or ownership, then stop the former worker and retire its exports. Trash
is scoped to the former subject, site and generation. Review or back up its private storage
before reuse. Hosting quotas continue to charge retained trash. The pilot has no automated purge.

## Remove the panel

Run `sudo lemperctl stack remove panel --yes` to disable the origins, stop web and worker
instances and remove the managed binary, units and Nginx routes. The TLS material, trust pin,
local bundle and non-login web service identities are retained for reuse. Hosting sites and
tenant files keep their existing lifecycle. The operator unmounts and retires any manually
provisioned exports. [Inventory publication](INVENTORY_V1.md)

## Verify the installed package

On a Linux build host with the pinned Go compiler, Git, OpenSSL and a working Podman systemd
environment, run these commands from the checkout. The builder creates a disposable signing key
and puts the public bundle outside the repository. Each test installs the core archive through
the bootstrap and operates the panel with the installed `lemperctl`.

```bash
artifacts=$(mktemp -d)
bash tests/uat/panel_package_build.sh "$artifacts" --working-tree
sudo env LEMPER_PANEL_UAT_QUOTA=1 bash tests/uat/panel_package_container.sh debian:12 "$artifacts"
sudo env LEMPER_PANEL_UAT_QUOTA=1 bash tests/uat/panel_package_container.sh ubuntu:24.04 "$artifacts"
sudo env LEMPER_PANEL_UAT_ROLLBACK=1 bash tests/uat/panel_package_container.sh debian:12 "$artifacts"
sudo env LEMPER_PANEL_UAT_ROLLBACK=1 bash tests/uat/panel_package_container.sh ubuntu:24.04 "$artifacts"
```

Use a checkout with the pinned 0.15.0 commit in its Git history. The builder signs the
prior and current pilot bundles with the same ephemeral key. Rollback mode tests a
failed signed update after the candidate files are installed, restores the previous
account database pair and retries the upgrade. Normal acceptance also migrates a site
and a custom directory and checks both the retired route and its siblings.
[Recovery and cutover](MIGRATION.md)

The builder verifies both Linux binaries. Each container runs the binary native to its host and
checks the two HTTPS origins, worker identity, rejection of tampered artifacts, repeated install
and removal while a separate hosted site continues serving. The account checks exercise
invitations, administrator MFA, password changes, recovery and disable through the installed
CLI and HTTPS forms. The file checks exercise two real hosting UIDs, read-only exports, nested
applications, a served welcome-page edit, a conflicting save, trash/restore, interruption
and revocation during upload. Quota mode requires rootful Podman on Linux, tmpfs at
`/dev/shm` and a free loop device. The harness allocates and detaches a disposable disk image
to check byte and inode exhaustion separately. Omit the quota variable for a run without
that fixture. The administrator checks exercise a stopped service, absent DNS and mail,
enrollment gaps, role isolation and stack-grant revocation.

The site status checks create a shared Restic snapshot for two hosting accounts,
then compare each tenant's HTTPS view with their own verification receipt. They
also exercise a missing database assignment, independent grant revocation,
stale evidence after reassignment, and continued access to live files.
[Installed site status checks](../../tests/uat/panel_package_site_status.bash)

Both containers exercise the tenant DNS page over HTTPS. Local authoritative responders
let the suite vary the TCP and UDP answers independently. A disposable Knot zone covers
pending publication, resume, retirement and re-enrollment under a fresh grant. With a
separate edit grant the fixture previews and publishes all five supported record types,
verifies served answers, races a reviewed edit with CLI publication and checks a
secondary first serving the old serial and then the current serial.
[DNS ownership checks](../../tests/uat/panel_package_dns.bash) · [Record editor checks](../../tests/uat/panel_package_dns_edit.bash)

Both containers check tenant access to the app gateway. Ubuntu installs PHP 8.3 and 8.4 and
serves a parent site and two Laravel mounts. It checks the PHP version and serving UID after
a switch and after rollback, then verifies all three routes after panel removal.
[Installed web app checks](../../tests/uat/panel_package_apps.bash)

The TLS checks use a fixture CA, a local Certbot stand-in and an actual Nginx TLS listener.
They verify both the unchanged leaf and a served replacement, replay the same form, and
exercise contention with the installed CLI. The suite kills the gateway before and after a
certificate change and verifies its recorded outcome after restart. The hosting owner
renews through the tenant origin and checks the served replacement. A second account and
the admin origin cannot read that tenant job. Withdrawing the grant denies status and
replay before republication. The root-only journal survives package removal. CI uses the
committed core archive.
[Acceptance checks](../../tests/uat/panel_package.sh) · [CI matrix](../../.github/workflows/main.yml)

Quota mode also exercises the account manager's authorization, provisioning through HTTPS,
resuming a pending site after a gateway restart, changing plans and refusing a downgrade
below usage. The customer redeems an invitation at the tenant origin. The offboarding checks
exercise session and invitation revocation and verify that the site and mailbox retain their
independent service controls. [Hosting-account checks](../../tests/uat/panel_package_onboarding.bash)

With quota mode enabled, the mail fixture assigns two customers independent mailboxes,
moves a cross-domain alias and authenticates to Dovecot over TLS before and after
rotation. It checks withdrawal, address reuse and credential-free receipts and responses.
[Installed mailbox checks](../../tests/uat/panel_package_mail.bash)

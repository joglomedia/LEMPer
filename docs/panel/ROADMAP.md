# LEMPer hosting panel delivery roadmap

**Source pilot 0.16.0.** Tasks 01–16 have implementation, and Task 17 delivers staged
SnappyMail deployment, plan-limited tenant database creation, database-login rotation,
managed database and login deletion, tenant database export, download, isolated restore,
recovery-point listing, and verified site restore to isolated staging. The remaining work covers
provider cutover, a wider action catalog and
browser and resource validation. The sections below describe the delivered milestones and their
acceptance criteria. [Task status](TASKS.md) · [Local Podman UAT](../UAT_REPORT.md#hosting-panel-and-stack-on-2026-12-01)
[Priority tasks and dependencies](TASKS.md) ·
[Product requirements](PRD.md) · [Architecture](ARCHITECTURE.md) ·
[Full-panel capability proposal](CAPABILITY_ROADMAP.md) ·
[Provider administration priorities](PROVIDER_ADMIN_ROADMAP.md) ·
[Supported platforms](../../README.md#quick-start)

## 1. Ownership contract and legacy inventory

The signed installation ships a live Bash publisher. It checks independent bindings, site records,
Unix ownership and scoped grants before producing the inventory consumed by Go. Offline fixtures
check the same v1 contract, and the installed migration tool reviews legacy mappings.
[Inventory v1](INVENTORY_V1.md) · [Legacy migration](MIGRATION.md)

Map the current site records, adopted sites, independently owned application mounts, quota
assignments, virtual mailboxes and DNS zone enrollments. Define a versioned inventory with stable
resource IDs, action grants, UID checks, grant generations and explicit revocation. Include two
tenants, two sites sharing a UID, a mount with a different owner, an unavailable quota and a
cross-domain mail alias.
Use the same fixtures for the Bash producer and Go consumer.
[Site ownership](../../lib/runtime/site/state.sh) ·
[Application mounts](../PHP_RUNTIME_LARAVEL.md#laravel-under-an-existing-domain) ·
[Mailbox routing](../MAIL.md#domains-accounts-and-addresses)

Record legacy TinyFileManager users and directory mappings as data. Include custom storage outside
registered webroots. Review ambiguous mappings with the operator, retain a protected backup and use
fresh panel invitations. The tools installer uses a verified, pinned artifact during
coexistence. [Migration procedure](MIGRATION.md) · [Legacy installer](../../lib/services/tools/install.sh) ·
[Fork account helper](https://github.com/joglomedia/tinyfilemanager/blob/3f0435dfe4463a7d025bf53726ef6096031ca807/adduser-tfm.sh)

**Exit criteria.** The inventory produced from each fixture matches the resources the panel expects
that account to see. An unverified legacy mapping stays unenrolled. Reviewers can trace exactly
which site, mount, mailbox or zone a grant permits and what account deletion or UID reuse does to it.

## 2. Read-only admin and tenant pilot

The signed package provides separate tenant and administrator sign-in pages and socket-activated
workers. The operator can issue, recover and disable accounts through the CLI. Hosting users
can select a site, see its verified runtime and account allowance, and download from an explicitly
exported root. A named operator with the local stack grant can inspect observed component
health, managed accounts, sites and ownership gaps at `/stack` on the admin origin.
[Package installation and acceptance tests](PACKAGING.md) · [Account access](ACCOUNT_ACCESS.md)

| Work | Reviewable result |
|---|---|
| Bash integration and packaging | Optional component registration, atomic inventory publication, HTTPS vhost, socket-activated workers, and verified binary install/disable. |
| Tenant service | Single-use invitation, login and revocation, site selector, quota status, directory listing and download. Workers see only their approved roots. |
| Root-admin service | CLI bootstrap of a named MFA account, separate admin origin and sessions, redacted health, account and site inventory. |
| Views and browser assets | Branded sign-in, site overview and file list. Use the canonical SVGs, welcome-page typography, buttons and focus treatment. Any JS dependency, build or test step runs under pinned Bun. |

**Exit criteria.** Install the release artifact on disposable Debian and Ubuntu hosts and exercise
both CPU architectures. Two enrolled tenants can each retrieve a known file. Neither can follow a
direct link into the other's site or download a file from an ungranted nested mount. Reassign one
site while its old owner is signed in and confirm their next download is denied. Verify that the
administrator sees a stopped service and tenant credentials cannot open either the admin panel or
the administrator's `/lcp/` route. Disable the panel and confirm hosted sites are still served.

Build the assets in a clean environment with Node.js and npm absent, then run the installed panel
without Bun. Compare sign-in and file browsing against the brand guide and welcome page at desktop
width and around 900 px and 640 px. Complete the download using only a keyboard and again with
JavaScript disabled. Record screenshots, focus behavior and any failed task. Measure idle memory and
peak memory during concurrent transfers on the `micro` profile to set documented operating limits.
[Brand guide](../BRAND.md) · [Welcome page](../../share/nginx/html/index.html) ·
[Resource profiles](../../.env.dist)

## Parallel track for per-site FastCGI caching

The core CLI provisions dedicated FastCGI and reverse-proxy zones. The Go worker journals
operator jobs independently of the panel. An opt-in single-site WordPress MU plugin submits
through a site-bound socket, and the installed fixture verifies cached HTML and retained stylesheets
with the panel absent. The tenant panel provides URL purge, site purge and job status for
operator-enrolled sites. Providers can also delegate enable and disable for managed FastCGI
sites. The gateway provisions each site's worker and purge grants. Host-level worker
package lifecycle and provider migration remain open.
[Cache handoff](FASTCGI_CACHE_HANDOFF.md) · [Contract and fixture evidence](FASTCGI_CACHE_V1.md)

## 3. Writable file manager

Implemented in the 0.5.0 pilot on explicitly enrolled sites. Customers can create folders,
upload, move or rename files, edit bounded UTF-8 text, and use quota-accounted trash and
restore. The package tests check the served welcome page, ownership and modes through Nginx.
[Operator setup](PACKAGING.md#give-a-customer-writable-file-access) · [Customer guide](ACCOUNT_ACCESS.md#manage-site-files)

**Exit criteria.** On a quota-enabled ext4 fixture, exhaust bytes and inodes separately. Interrupt
an upload, change a file after opening it in the editor, issue two simultaneous saves and revoke a
grant during a pending upload. Confirm the user sees the correct outcome, the prior file survives
failed writes, and partial files are cleaned up. Verify restore handles a name collision without
overwriting either file. Measure large uploads before setting limits for archives, search or
resumable transfers. [Quota test environment](../HOSTING.md#scope)

## 4. Hosting self-service

The 0.6.0 pilot implements the first privileged job. A named administrator reviews and
renews a dedicated site certificate through the gateway. Installed tests cover duplicate
requests, CLI contention, a verified replacement and recovery after interruption.
[Enrollment, audit and recovery](TLS_RENEWAL.md)

Hosting users can review granted sites and switch an approved Laravel mount to another installed
pool for their UID. The gateway verifies the served mount and can restore its previous runtime.
[Web app enrollment and recovery](WEB_APPS.md)

The first catalog deployment in panel 0.16.0 lets an operator stage SnappyMail for a
dedicated site. Its hosting user reviews the release and deploys it into the empty project
with a separate grant. Mailbox and alias provisioning follow their existing workflows.
[SnappyMail deployment](WEB_APPS.md#deploy-snappymail)

The next 0.16.0 action slice lets a hosting user create one MariaDB schema and login for a
site with `site.database.create`. The root gateway rechecks the current grant and generation,
reserves both plan slots before mutation, and returns a generated password once. A private
receipt makes the same request idempotent. Existing or partial SQL objects fail closed for
operator reconciliation, and the slice exposes no deletion, credential rotation or arbitrary
SQL. [Tenant database creation](../DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel)

A separate `site.database.rotate` grant lets the hosting user replace the password of an active
account-owned login. The gateway rechecks the site generation, active claim and live catalog,
records a pending receipt before `ALTER USER`, and verifies the new credential. The new password
is returned once; retries return the same recorded password. Rotation changes every database that
shares the login and consumes no plan capacity. [Database login rotation](../DATABASE.md#rotate-a-panel-managed-database-login)

A `site.database.delete` grant lets the hosting user remove one active panel-managed schema. The
gateway requires the current site binding and account claim, refuses a schema still recorded by a
registered site, drops only the exact name and releases the claim after the live catalog confirms
the deletion. A private receipt makes an interrupted drop retryable. Logins, grants, backups and
site ownership metadata are unchanged. [Managed database deletion](../DATABASE.md#delete-a-panel-managed-database)

A `site.database.login.delete` grant lets the hosting user remove one unused panel-managed login.
The gateway requires the current site binding and account claim and refuses the request while any
grant still targets a live schema, a global privilege remains, or a registered site's legacy vhost
names the login. It then drops the exact local account, confirms it is gone and releases the claim;
a private receipt makes an interrupted drop retryable. Databases, backups and site ownership
metadata are unchanged. [Login deletion](../DATABASE.md#delete-a-panel-managed-database-login)

A `site.database.export` grant lets the hosting user stage one active panel-managed schema as a
compressed SQL archive. The gateway requires the current site binding, account claim and live
schema, uses a consistent single transaction and publishes atomically under root-private staging
with a digest and size. The tenant receives no absolute path, archive content or download link.
Export consumes no plan capacity and changes no schema, login, grant, backup or site ownership
metadata. A private receipt makes an interrupted export retryable and replays only while the
staged archive still matches its recorded digest and size.
[Tenant database export](../DATABASE.md#export-a-panel-managed-database)

A separate `site.database.download` grant retrieves one applied export. The gateway requires the
current site binding and generation, verifies the staged archive's root ownership, mode, size and
digest, and streams it with no-store and nosniff headers. The request carries no filename or path,
consumes no capacity and changes no data; a pending receipt, revoked grant, missing archive or
digest mismatch fails closed. The archive remains available after the managed schema is deleted
while the site grant stays current; promoting the archive over the live schema is a separate
reviewed root action, not a tenant grant.
[Tenant database download](../DATABASE.md#export-a-panel-managed-database)

A separate `site.database.restore` grant rebuilds one applied export into
`lemper_restore_<request-id>`, a new panel-managed schema with no login or site
binding. The gateway rechecks the current site binding and generation, requires
the applied export receipt and verifies the archive again before recreating the
target and importing with local infile disabled. The source schema may already
be deleted. The copy consumes one database slot, changes no source schema or
live data and remains retryable under the same request ID after a failed
import. Promoting the applied archive over the live schema is the separate
reviewed root action described in
[database recovery](../DATA_BACKUP.md#promote-a-managed-database-archive-over-live-data).
[Tenant database restore](../DATABASE.md#export-a-panel-managed-database)

The database catalog lists the newest bounded set of applied exports that still
have a verified private archive and a current site grant. Each recovery point
selects its own site, database, request ID, digest and size, and marks download
and isolated restore independently from the current actions. A tampered or
missing archive, changed generation or revoked grant removes it from the list;
the catalog exposes no host path or archive content. It also reports the live
size of each database when the local MariaDB catalog responds, leaving sizes
unknown rather than hiding resources when the service is unavailable.
[Database recovery points](../DATABASE.md#export-a-panel-managed-database)

The tenant mail view follows current alias routing and supports password rotation for an
explicitly bound mailbox.
[Mailbox enrollment](MAILBOXES.md)

The 0.11.0 pilot shows DNS zones after the operator verifies domain control and binds the
zone to a hosting account. Customers with an external provider can check suggested apex A
and optional MX records on the approved authoritative servers. Local Knot customers can
see their committed and pending revisions. [DNS enrollment and customer checks](DNS_ACCESS.md)

The 0.12.0 pilot lets a customer with both `zone.read` and `zone.edit` preview and
publish a change to one Knot record set. The preview shows the complete old and new
sets and proposed SOA serial. A change to the base revision requires a fresh review.
The result shows primary publication and secondary confirmation separately.
[Knot editing and recovery](DNS_ACCESS.md#grant-record-set-editing-for-local-knot) ·
[P1 dependencies](TASKS.md#p1--hosting-self-service-and-day-to-day-administration)

The 0.13.0 pilot shows the assigned database name and verified site-files backup times
under separate site grants. One Restic snapshot can cover several customers. After
reassignment, the new owner's site needs its own verified backup. The 0.14.0 pilot
adds administrator review and graceful reload of the managed Nginx instance,
with configuration validation, affected registered sites and a worker-generation check.
The Task 17 staging slice lets a site with the restore grant choose one of its bounded
verified recovery points and copy that exact snapshot into root-protected staging.
The action rechecks the current binding, receipt history and live hard quota,
verifies the staged tree and never replaces live files. A later verification
retains the newest eight unique snapshots for that site. Root then previews and
promotes one applied restore with `lemperctl panel promote-site SITE REQUEST_ID`,
rechecking the claim, snapshot history and staged manifest before atomic renames.
The previous live tree is retained for rollback and a private receipt makes an
interrupted swap replayable. Reviewed promotion of a staged database archive is
the next backup slice.
[Scoped Nginx control and offline recovery](SERVICE_CONTROLS.md) ·
[Site status enrollment and staging restore](PACKAGING.md#show-database-and-backup-status-for-a-site)

**Exit criteria.** Fixtures cover an installed and absent service, a reassigned backup resource and
an alias routed between domains. Reassign the alias and verify both mailbox views update. A hosting
user cannot gain database credentials, archive contents or mail routing authority from a status
view. A staging restore cannot exceed the account quota, change live files or use another site's
snapshot, and a retry resumes its private receipt. Site promotion refuses a changed binding or a
mismatched staged tree, replays an interrupted receipt, restores the live root after a failed
swap and retains the previous tree. Switch one owned app's runtime and verify a sibling app still
serves traffic. Edit a DNS record while an operator publishes another change through the CLI.
Verify the stale edit is refused and unrelated records survive the reviewed retry.

## 5. Operator actions and migration

The account gateway lets a provider provision a hosting account and site, assign a plan, issue
an invitation and revoke panel access. Each request records the submitting administrator,
its target and the stages completed under the shared core lock. [Operator guide](HOSTING_ACCOUNTS.md)

The administrator can preview a managed Nginx reload and verify its result. The migration CLI
reviews cohorts and issues fresh invitations for verified legacy mappings. The package also supports
checkpointing and recovery of panel account stores. Provider adoption still requires each cohort to
verify its roots and recovery access before retirement of the legacy file-manager route. Further
component actions remain part of Task 17.
[Nginx controls](SERVICE_CONTROLS.md) · [Cohort review, route retirement and database rollback](MIGRATION.md)

**Exit criteria.** Test install, repeated install, compatible update, failed update, rollback and
removal on the published target matrix. Reject an incompatible inventory version or invalid release
signature before activation. Recover a pre-upgrade panel database and invalidate restored sessions.
Verify tenant files, owners and existing services across enable/disable and rollback. Only claim
support for platform and feature combinations with recorded results.
[Panel CI jobs](../../.github/workflows/main.yml) · [Panel release workflow](../../.github/workflows/panel-release.yml)

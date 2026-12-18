# LEMPer panel priority tasks

**Implementation status for the 0.16.0 source pilot.** The acceptance criteria below retain their
original task numbers. “Implemented” means source and fixture coverage exist for the stated pilot
scope. Provider rollout, manual browser review and wider platform verification have their own
acceptance gates. [Local Podman UAT](../UAT_REPORT.md#hosting-panel-and-stack-on-2026-12-01)
[Product requirements](PRD.md) · [Architecture](ARCHITECTURE.md) · [Delivery roadmap](ROADMAP.md)

## P0 — First installed pilot

The pilot includes signed packaging, account access, tenant
file browsing and opt-in writes, the administrator stack overview, TLS renewal and hosting
account management. Hosting users can review their applications and switch a granted Laravel
mount to a permitted PHP-FPM pool. Task 10 adds delegated renewal for a site's dedicated
certificate. Task 11 lets a hosting user view granted mailboxes and their live aliases
and rotate a mailbox password with a separate grant. Task 12 shows suggested records
and authoritative checks for verified external domains, and committed and pending
revisions for enrolled Knot zones. Task 13 lets an authorized hosting user preview and
publish a record-set change in a verified Knot zone and check primary and secondary status.
Task 14 shows the assigned database and last verified site-files backup under separate
grants. Task 15 lets a named administrator validate and reload managed Nginx after reviewing the
affected sites. Task 16 migrates verified TinyFileManager accounts in cohorts, including
read-only custom storage, and rehearses panel database recovery after a failed signed update.
The first Task 17 slice lets a customer deploy a provider-staged SnappyMail release to an
empty, dedicated site. A following slice creates a plan-limited MariaDB database and login for a
granted site and returns the generated password once. A separate grant rotates an active
account-owned login and returns the new password once. Another removes one active panel-managed
schema without touching its login, grants, backups or site ownership record, and a further grant
removes an unused panel-managed login after proving it has no privilege on a live schema. A verified site restore copies only
that site's recorded snapshot into root-protected staging after a live quota check; it never
promotes the copy over live files. A separate database export grant stages one active managed
schema as a compressed archive under root-private storage and returns only its relative path,
digest and size; a further download grant streams an applied archive after rechecking the site
binding and verifying its digest. A separate restore grant rebuilds an applied archive into a new
isolated panel-managed schema without changing the source schema or live data.
[Stage and deploy webmail](WEB_APPS.md#deploy-snappymail) ·
[Create a database](../DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel) ·
[Rotate a database login](../DATABASE.md#rotate-a-panel-managed-database-login) ·
[Delete a panel-managed database](../DATABASE.md#delete-a-panel-managed-database) ·
[Delete a panel-managed database login](../DATABASE.md#delete-a-panel-managed-database-login) ·
[Export a panel-managed database](../DATABASE.md#export-a-panel-managed-database) ·
[Download a staged database export](../DATABASE.md#export-a-panel-managed-database) ·
[Restore a verified site](../DATA_BACKUP.md#restore-a-verified-site-to-panel-staging)
[Migration and recovery runbook](MIGRATION.md)
[Manage DNS zones](DNS_ACCESS.md) · [Manage mailboxes](MAILBOXES.md) · [Manage web apps](WEB_APPS.md) ·
[Manage hosting accounts](HOSTING_ACCOUNTS.md) · [Tenant and administrator TLS renewal](TLS_RENEWAL.md) ·
[Inventory v1](INVENTORY_V1.md) · [Install the package](PACKAGING.md) · [Account access and recovery](ACCOUNT_ACCESS.md)

| Task | Depends on | Done when |
|---|---|---|
| 01. Define identities, ownership and grants | Start here | Bash and Go agree on the same versioned fixtures for a named operator, two hosting accounts, sites, an independently owned app mount, a mailbox with a cross-domain alias and an enrolled DNS zone. Each grant specifies a resource, permitted actions and a generation. An unknown owner, reused UID or revoked grant denies access. |
| 02. Package the optional panel | 01 | The installed Go service runs unprivileged behind Nginx. A signed binary, two HTTPS origins and systemd worker sockets install and disable cleanly on disposable Debian 12 and Ubuntu 24.04 pilot hosts. Use pinned Bun for any JS build or test. The installed panel serves its assets locally. |
| 03. Implement account access and recovery | 01 | The operator bootstraps a named MFA-protected administrator through the CLI and invites a hosting user. The user can redeem once, change their panel password and sign out. Recovery or disabling panel access invalidates existing sessions. Admin and tenant origins reject each other's sessions. |
| 04. Deliver the hosting-user dashboard and read-only files | 02, 03 | A customer can select an enrolled site, see its runtime and disk/inode allowance, then browse and download inside an approved root as its UID. Reassign the site during a session and verify the next download is denied. Test distinct owners, nested mounts, unavailable quotas and keyboard-only use against the [welcome page](../../share/nginx/html/index.html). |
| 05. Deliver the root-admin dashboard | 02, 03 | The named administrator sees installed component health, managed accounts, sites and ownership gaps. Test a stopped service and a host with optional DNS and mail absent. An ordinary hosting login cannot query this inventory or access the legacy administrator tools. |

After task 01, packaging and identity work can proceed together. Tasks 04 and 05 can share the
brand templates and the same two-tenant fixture. As part of task 01, map legacy file-manager
accounts to verified roots and set aside ambiguous mappings for operator review. Enable the pilot
only after both dashboards pass their access checks. [Pilot test matrix](ROADMAP.md#2-read-only-admin-and-tenant-pilot)

## P1 — Hosting self-service and day-to-day administration

The file worker handles customer file writes. Changes to
LEMPer-managed services go through a separate operation gateway. Each service action is enabled
only once its own acceptance case passes.

| Task | Depends on | Done when |
|---|---|---|
| 06. Ship the writable file manager | 04 | Upload, create a folder, rename, move, edit text and trash/restore work on an opted-in root. A customer replaces the welcome page. A full quota, lost connection, conflicting save or revocation during upload preserves the existing file and cleans up staging. |
| 07. Pilot audited jobs with one admin TLS renewal | 03, 05 | A named administrator reviews the target and requests renewal for one managed site. A fixed adapter rechecks authority, uses the core lock and verifies the served certificate. A duplicate submission runs once. A concurrent CLI operation respects the same lock. After interruption, reconcile the job against the actual certificate before retrying. Record actor, resource and result outside the web service's write access. [Installed renewal checks](../../tests/uat/panel_package_tls.bash) |
| 08. Let the admin onboard, change and offboard a hosting account | 07 | The admin provisions a non-sudo hosting account, assigns an available disk/inode plan, creates or enrolls its verified site and issues a panel invitation. A failed provisioning step can be resumed. A plan downgrade below usage is rejected. Revoking panel access ends sessions and queued access while retaining files. Show the separate effect of disabling site or mailbox service. |
| 09. Manage an owned web app | 04, 07 | Show each granted site's app type, document root, mount and runtime. Pilot switching a granted Laravel mount to an installed, permitted FPM pool for the same UID. Verify the app responds and the parent site and sibling mounts still use their original pools. A failed switch restores the previous routing. [Core app operations](../PHP_RUNTIME_LARAVEL.md#laravel-under-an-existing-domain) |
| 10. Delegate certificate management | 07 | Show hostname coverage, expiry and renewal outcome. An authorized customer can request renewal for a certificate dedicated to their site. A certificate covering another account's names stays operator-managed. Show “not due” separately from a newly served certificate. [Core renewal implementation](../../lib/services/ssl/site.sh) |
| 11. Manage a granted mailbox and its assigned aliases | 04, 07 | The tenant sees currently assigned aliases across domains and can rotate a password with an explicit grant. The installed tests transfer an alias between two customers, exercise real IMAP authentication, reject revoked and recreated mailboxes, and check credential secrecy. Mailbox provisioning and routing use the operator CLI. [Enroll a mailbox](MAILBOXES.md) · [Installed checks](../../tests/uat/panel_package_mail.bash) |
| 12. Show DNS ownership and provider mode | 04, 05 | For external DNS, the customer can review suggested web/mail records and run an authoritative check for the verified domain. For local Knot, show enrollment, the last committed revision and pending publication. During CLI enrollment the administrator verifies domain control and binds the zone owner to the hosting account. A site or mailbox grant alone cannot authorize a zone edit. [Core DNS modes](../DNS.md) |
| 13. Edit records in an enrolled Knot zone | 07, 12 | A customer with a zone-edit grant can add, edit and delete permitted A, AAAA, CNAME, MX and TXT record sets after preview. Rebuild from the complete committed zone, retain other records, advance the SOA serial and validate/apply against the reviewed base revision. Protect authority, delegated subtrees and provider-reserved records. A stale edit prompts a fresh review. Report primary publication separately from secondary convergence and exercise operator resume/rollback. [Zone publication and recovery](../DNS.md#enroll-and-publish-a-customer-zone) |
| 14. Show database and backup status | 04 | A user can identify their site's assigned database and last verified backup or see that status is unavailable. Test a shared snapshot and an account reassignment. The view exposes only authorized metadata. Download and restore require their own grants and adapters. [Database backups](../DATABASE.md) · [Application backups](../DATA_BACKUP.md) |
| 15. Add scoped admin service controls | 05, 07 | The administrator can validate and reload one managed service, starting with Nginx, and see affected sites and resulting health. Invalid configuration blocks reload. An unmanaged service, unauthorized operator or stale request is refused. Exercise CLI recovery when the panel is offline. [Nginx enrollment and recovery](SERVICE_CONTROLS.md) |

Task 09 retries preserve the submitted request. A completed replay checks the served mount
again. The operator runbook describes transaction and audit retention.
[Runtime switch recovery](WEB_APPS.md#recover-a-switch-as-the-operator)

## P2 — Provider rollout and expansion

| Task | Depends on | Done when |
|---|---|---|
| 16. Migrate TinyFileManager and rehearse recovery | 06 and verified legacy mappings | Migrate one cohort with fresh invitations. Each owner verifies their roots, including approved custom storage. Rehearse a failed panel update and rollback with sessions invalidated, then retire the old file route once all cohorts are accounted for. Confirm existing hosted sites and other admin tools still work. [Installed cutover checks](../../tests/uat/panel_package_migration.bash) · [Database recovery checks](../../tests/uat/panel_package_recovery.bash) |
| 17. Expand the tenant and operator action catalogs | 09, 14 or 15, by action | Prioritize the next actions from pilot demand. Delivered slices deploy one catalog web app into an empty owned project, create a scoped MariaDB database and login under a site grant, rotate an active account-owned login, delete one active panel-managed schema, delete an unused panel-managed login, export one active managed schema to root-private staging, download an applied archive through a separate grant, restore an applied database export into an isolated schema, list applied exports as grant-checked recovery points, report live database sizes, restore a tenant-filtered verified snapshot to isolated staging, promote one reviewed site restore over live files with a retained previous tree, and promote one reviewed database archive over the live schema with a previous dump. Candidate slices include, for the operator, installing or updating one component at a time with impact preview, health verification and a rehearsed recovery path. Each slice ships independently. |

**Task 17 status.** SnappyMail is the first app deployment slice because it uses the existing
webmail catalog entry and verified release asset, and serves customers already managing mail
in the panel. Plan-limited MariaDB database creation reuses the managed hosting capacity and
provisioning drivers, returns the generated password once and keeps a private replay receipt.
Credential rotation rechecks the active claim and live catalog, verifies the replacement
credential and reuses its own private receipt. Database deletion requires an active panel-managed
claim, refuses a schema bound to a registered site, drops only the exact name and releases the
claim after live catalog verification. Login deletion requires an active managed login, refuses
any privilege on a live schema and a site-bound legacy login, drops the exact local account and
releases the claim after live catalog verification. Verified site restore rechecks the same site
binding, requires an exact snapshot from the current verified receipt history, applies the live
hard quota as a pre-extraction gate, copies only the selected site root to root-protected staging
and verifies the staged tree. Verified receipts retain a bounded recovery-point list so the tenant
can choose an earlier verified snapshot. Operator promotion then rechecks the applied receipt and
current claim, verifies the staged manifest and counts, swaps the trees with atomic renames under
the shared operation lock and retains the previous live tree. A private promotion receipt makes an
interrupted swap retryable and replays an applied request without the staging tree.
Database export rechecks the active managed claim and live schema, dumps one schema with a
consistent single transaction, publishes a compressed archive atomically under root-private
staging and records its digest and size. It exposes no absolute host path or archive contents and
replays only while the staged file still matches its receipt. Download requires its own grant,
rechecks the current site binding and streams only an applied archive whose root ownership, mode,
size and digest still match. Database restore requires its own grant, requires the applied export
receipt and re-verifies the archive before recreating only an isolated panel-managed schema. It
consumes one database slot, creates no login or site binding and leaves the source schema and live
data unchanged; a failed import stays retryable under the same request ID. The database catalog
lists only applied exports whose private archive still matches its receipt and whose site grant
remains current, marking download and isolated restore independently. It also reports live schema
bytes when the local catalog responds and leaves them unknown rather than hiding resources. Reviewed
Fail2ban and Monit package install and update are implemented; package lifecycle for the remaining operator
components remains open for prioritization.
[Provider administration priorities and acceptance gates](PROVIDER_ADMIN_ROADMAP.md#operator-experience-and-implementation-order)

### Implementation evidence by task

| Task | Status | Source or installed fixture |
|---|---|---|
| 01 | Implemented | Shared Bash/Go fixtures and live ownership publication. [Inventory contract](INVENTORY_V1.md) |
| 02 | Implemented | Signed binaries, systemd sockets and separate HTTPS origins. [Lifecycle driver](../../lib/services/panel/lifecycle.sh) · [Installed matrix](../../.github/workflows/main.yml) |
| 03 | Implemented | Invitations, separate account stores, admin MFA and recovery. [Account fixture](../../tests/uat/panel_package_accounts.bash) |
| 04 | Implemented | Tenant dashboard, approved roots, browsing and downloads. [File fixture](../../tests/uat/panel_package_files.bash) |
| 05 | Implemented | Admin stack health and ownership overview. [Admin fixture](../../tests/uat/panel_package_admin.bash) |
| 06 | Implemented | Opt-in writable workspaces and trash/restore. [Write fixture](../../tests/uat/panel_package_write.bash) |
| 07, 10 | Implemented | Audited admin renewal and delegated renewal of a tenant's dedicated certificate. [TLS fixture](../../tests/uat/panel_package_tls.bash) |
| 08 | Implemented | Quota-backed onboarding, plan changes and panel revocation. [Onboarding fixture](../../tests/uat/panel_package_onboarding.bash) |
| 09 | Implemented for Laravel | Approved PHP-FPM runtime switches with retry and recovery. [App fixture](../../tests/uat/panel_package_apps.bash) |
| 11 | Implemented | Granted mailboxes, live assigned aliases and password rotation. [Mail fixture](../../tests/uat/panel_package_mail.bash) |
| 12, 13 | Implemented | External checks, Knot status and reviewed record-set edits. [DNS fixture](../../tests/uat/panel_package_dns.bash) · [DNS edit fixture](../../tests/uat/panel_package_dns_edit.bash) |
| 14 | Implemented | Assigned database name and verified site-files backup metadata. [Site status fixture](../../tests/uat/panel_package_site_status.bash) |
| 15 | Implemented for Nginx | Validation, impact review and verified graceful reload. [Service fixture](../../tests/uat/panel_package_services.bash) |
| 16 | Implemented tooling | Cohort migration and account-store rollback. Provider cutover and route retirement depend on each site's migration review. [Migration fixture](../../tests/uat/panel_package_migration.bash) · [Recovery fixture](../../tests/uat/panel_package_recovery.bash) |
| 17 | Partial | Provider-staged SnappyMail deployment, plan-limited MariaDB database creation, database-login rotation, managed schema and login deletion, managed schema export to staging, gated download of an applied archive, isolated restore of an applied database export, listing applied exports as grant-checked recovery points, live per-database size reporting, verified site restore to staging, reviewed promotion of a verified site restore over live files, and reviewed promotion of a database archive over the live schema are implemented. [Deployment fixture](../../tests/uat/panel_package_deploy.bash) · [Database adapter fixture](../../tests/unit/panel_app_jobs.bats) · [Restore fixture](../../tests/unit/panel_backup_jobs.bats) · [Site promotion fixture](../../tests/unit/panel_site_promotion.bats) · [Database promotion fixture](../../tests/unit/panel_database_promotion.bats) |

For a hosting-provider pilot, demonstrate the full handoff using tasks 08, 06, 09 and 10. Repeat
with a mail-enabled customer and a Knot-hosted zone using tasks 11–13. Providers using external
DNS can complete the same handoff with task 12. Schedule legacy cutover per cohort so migration
can proceed independently of optional service adoption.

### Parallel cache work

1. Record the binding and job contract in Bash, Go and PHP and warm two paths on each of two isolated sites. The fixture and recorded observations are available. [Contract and evidence](FASTCGI_CACHE_V1.md)
2. The core CLI manages dedicated FastCGI and reverse-proxy zones. Its fixture verifies enable, rollback, URL and site invalidation, and warm entries on the neighboring site. [Operator commands](../FEATURES.md#dedicated-fastcgi-and-reverse-proxy-caches)
3. The durable worker and CLI job commands support FastCGI and proxy freshness checks and restart recovery. Enrolled WordPress sites use a separate, UID-bound socket. Automated signed package lifecycle remains open. [Operator cache worker](FASTCGI_CACHE_HANDOFF.md#operator-cache-worker)
4. The single-site MU plugin bridges Nginx Helper and Autoptimize, persists pending events in WordPress, and can retain retired bundles. [Enrollment and rollback](FASTCGI_CACHE_HANDOFF.md#wordpress-mu-plugin)
5. **Implemented with manual enrollment.** Hosting users can check cache availability, request a separately granted URL or site purge, and follow the worker's receipt. [Panel cache controls](FASTCGI_CACHE_HANDOFF.md#hosting-panel-cache-controls)
6. **Open.** Automate cache-worker installation, updates and removal, then rehearse migration and rollback for a provider pilot. [Implementation handoff and acceptance matrix](FASTCGI_CACHE_HANDOFF.md)
7. **Implemented for eligible FastCGI sites.** Hosting users can enable or disable dedicated caching with provider policy approval. Enable provisions the site's worker. Disable retires purge access and retains the journal. [Self-service setup](FASTCGI_CACHE_HANDOFF.md#provider-setup-for-self-service)

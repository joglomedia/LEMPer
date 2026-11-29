# LEMPer hosting panel delivery roadmap

**Status — proposed sequence.** The first milestone ends when two tenants can browse their own sites
on an installed LEMPer host, a named administrator can inspect stack health in the panel, and the
operator can revoke access from the CLI. Use the priority list to pick up work and see which
tasks can proceed together. [Priority tasks and dependencies](TASKS.md) ·
[Product requirements](PRD.md) · [Architecture](ARCHITECTURE.md) ·
[Supported platforms](../../README.md#quick-start)

## 1. Ownership contract and legacy inventory

The v1 contract and legacy mapping review run against shared offline fixtures. Installation,
live ownership collection and publication begin with the pilot. [Inventory v1](INVENTORY_V1.md)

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
fresh panel invitations. Replace the legacy branch refresh with one verified, pinned artifact during
coexistence. [Legacy installer](../../lib/services/tools/install.sh) ·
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

## 3. Writable file manager

Add upload, folder creation, rename/move, bounded text editing with conflict handling, and
quota-accounted trash/restore. Start on opted-in file roots. Extend the read-only tests to check
real file ownership, permissions and content after each operation.

**Exit criteria.** On a quota-enabled ext4 fixture, exhaust bytes and inodes separately. Interrupt
an upload, change a file after opening it in the editor, issue two simultaneous saves and revoke a
grant during a pending upload. Confirm the user sees the correct outcome, the prior file survives
failed writes, and partial files are cleaned up. Verify restore handles a name collision without
overwriting either file. Measure large uploads before setting limits for archives, search or
resumable transfers. [Quota test environment](../HOSTING.md#scope)

## 4. Hosting self-service

In parallel with phase 3, pilot the privileged gateway with an operator renewing a single site's
certificate. Use the same core action for delegated renewal on a tenant-exclusive certificate.
Add app and runtime management, mailbox and assigned aliases, database and backup status, and
DNS planning for external providers. Offer a record editor for enrolled Knot zones once the
adapter can preserve the complete zone and reject stale edits. The hosting-account onboarding and
service controls in phase 5 can proceed as soon as the gateway pilot passes.
[P1 dependencies](TASKS.md#p1--hosting-self-service-and-day-to-day-administration)

**Exit criteria.** Fixtures cover an installed and absent service, a reassigned backup resource and
an alias routed between domains. Reassign the alias and verify both mailbox views update. A hosting
user cannot gain database credentials, archive contents or mail routing authority from a status
view. Switch one owned app's runtime and verify a sibling app still serves traffic. Edit a DNS
record while an operator publishes another change through the CLI. Verify the stale edit is
refused and unrelated records survive the reviewed retry.

## 5. Operator actions and migration

Extend the pilot admin dashboard so the provider can provision an account, assign a plan, enroll
its resources, issue an invitation and revoke panel access. Add impact preview and one verified
service reload before widening the component catalog. Test each operation alongside its CLI
equivalent and audit the actor, target and outcome. Migrate legacy accounts in batches using the
verified mappings from phase 1. Retire the old file-manager route after operators verify migrated
roots and recovery access.
Other administrator tools in `/lcp/` retain their own lifecycle.

**Exit criteria.** Test install, repeated install, compatible update, failed update, rollback and
removal on the published target matrix. Reject an incompatible inventory version or invalid release
signature before activation. Recover a pre-upgrade panel database and invalidate restored sessions.
Verify tenant files, owners and existing services across enable/disable and rollback. Only claim
support for platform and feature combinations with recorded results.
[LEMPer release checks](../../.github/workflows/release-acceptance.yml)

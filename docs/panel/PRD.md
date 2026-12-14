# LEMPer hosting panel product requirements

The optional, single-host panel serves the hosting provider and its customers. A named account
manager can provision a customer, assign a plan and issue a tenant invitation. With the 0.16.0
pilot, customers can publish files on opted-in sites, switch the PHP runtime for a granted
Laravel mount and request renewal of a dedicated certificate on an enrolled site they own.
The provider can grant a customer permission to deploy a staged SnappyMail release to an
empty webmail site. The customer reviews the site and version on the tenant origin.
[Catalog deployment](WEB_APPS.md#deploy-snappymail)
Customers can see a granted mailbox and its assigned aliases and rotate its password with
an explicit grant. Customers with a verified zone enrollment can check suggested external
DNS records or inspect local Knot publication status. A local customer with a separate edit
grant can review and publish changes to A, AAAA, CNAME, MX and TXT record sets.
On the site dashboard, separate grants show the assigned database name and the last
verified backup of the site's files. A separate restore grant copies that exact verified
snapshot into isolated staging while the live site keeps serving. A named administrator
with a service grant can validate
the managed Nginx configuration, see which registered sites share the instance, request a graceful
reload and see its outcome. [Administrator service controls](SERVICE_CONTROLS.md)
Providers can migrate legacy file logins in cohorts. Customers receive fresh invitations
and verify their own registered sites or approved read-only storage before cutover.
[File-manager migration](MIGRATION.md)
[DNS access](DNS_ACCESS.md) · [Mailbox access](MAILBOXES.md) · [Priority tasks](TASKS.md) · [Roadmap](ROADMAP.md) ·
[Architecture](ARCHITECTURE.md) · [Provider administration proposal](PROVIDER_ADMIN_ROADMAP.md)

## Why build it

An administrator can use TinyFileManager, Adminer and service diagnostics behind the protected
`/lcp/` route. The tools installer uses a pinned artifact from the `lemperfm_1.3.0` fork
during coexistence. Hosting customers use separate identities on the panel, where each
site, directory or service action needs its own verified grant.
[Current web tools](../FEATURES.md#web-administration) ·
[Installer](../../lib/services/tools/install.sh) ·
[Fork revision](https://github.com/joglomedia/tinyfilemanager/commit/3f0435dfe4463a7d025bf53726ef6096031ca807)

## Users and access

| User | Tasks | Access boundary |
|---|---|---|
| Provider operator | Inspect stack health and ownership, provision hosting accounts and sites, change plans, revoke panel access, renew granted certificates and review or reload managed Nginx. | A named operator uses MFA on the admin origin. Privileged adapters enforce per-operation grants. Bootstrap and recovery use the installed CLI. |
| Hosting account user | Manage their panel login, inspect quota, publish files and manage granted web apps, certificates, mailboxes and DNS records. View database and backup status. | Each action requires a grant to the affected resource. A parent site can contain an independently owned app, and one certificate can cover multiple sites. |
| Mailbox access within a hosting account | See a granted mailbox and its assigned aliases, including an alias in another hosted domain. Change that mailbox's password with a management grant. | The current target mailbox determines alias visibility. Changing a route requires separate authority over the source and permission for the destination. |

The tenant panel gets its own HTTPS hostname. Existing administrator credentials, SQL consoles, PHP
diagnostics and host-wide cache administration stay on the administrator surface. Tenant cache
actions are limited to eligible or explicitly enrolled sites. [Per-site cache handoff](FASTCGI_CACHE_HANDOFF.md)

Hosting quotas cover files
owned by the account UID on the configured filesystem. Database size and virtual mailbox storage
need their own reporting. [Hosting quotas](../HOSTING.md) ·
[Application mounts](../PHP_RUNTIME_LARAVEL.md#laravel-under-an-existing-domain) ·
[Mail accounts and aliases](../MAIL.md#domains-accounts-and-addresses)

## Release scope and acceptance

| Delivery | User experience | Acceptance example |
|---|---|---|
| Read-only pilot | An admin sees services, accounts and sites. A hosting user redeems a single-use invitation, selects an enrolled site, inspects runtime and quota status, browses directories and downloads a file. | A user with two sites sees both. A second user's files and a separately owned application are inaccessible, including by direct link. After reassignment the old session loses access on its next request. An unavailable quota is labelled “Unavailable”. |
| Writable file manager | Upload/download, create folders, rename/move, edit bounded text files, and move files to trash or restore them. Show the destination, progress and actionable errors. | A tenant can publish a replacement welcome page. An interrupted upload leaves the prior file readable. If a file changed since opening, saving reports a conflict and preserves the user's draft. Trash usage counts toward the tenant's quota. |
| Hosting self-service | Change an owned app's supported runtime, request a site certificate renewal, manage a granted mailbox, create a plan-limited database within a site grant, rotate an account-owned database login, delete one active panel-managed schema, delete an unused panel-managed login, export one active managed schema to root-private staging, download an applied archive through a separate grant, restore an applied export into an isolated panel-managed schema through another grant, view scoped database and backup status, and restore a verified site snapshot to staging. | An app change preserves sibling mounts. Removing an alias assignment removes it from the mailbox view. Database creation returns the generated password once and cannot exceed the plan. Rotation changes only an active account-owned login and returns its new password once. Schema deletion requires its own grant, refuses a schema still bound to a registered site and never removes logins, grants or backups. Login deletion refuses any privilege on a live schema. Export requires an active claim and live schema, uses a consistent single transaction and returns no absolute host path. Download requires its own grant, accepts no path, verifies the applied receipt and archive digest, and streams only that archive. Database restore requires distinct read and restore grants, re-verifies the applied export and archive, consumes one database slot and writes only a new isolated schema without changing the source or live data. Site restore fits the live hard quota, writes only verified root-protected staging and never changes live files. |
| DNS records | For external DNS, provide record suggestions and verification. For a verified, enrolled Knot zone, offer record-set editing with a preview and publication status. | An MX change preserves unrelated verification TXT records. A newer CLI revision forces a fresh review. The customer can distinguish a confirmed primary answer from a secondary that still serves the old serial. [Core DNS service](../DNS.md) |
| Operator actions | Provision a hosting account and site, assign a plan, revoke panel access, and run approved TLS or Nginx operations. Further resource enrollment uses the operator CLI or protected inventory workflow. | A provider can provision a site and later revoke panel access while retaining the customer's files. A service reload records the operator, affected service and observed outcome. An overlapping CLI operation follows the same lock policy. |

Directory search, archive operations and resumable uploads follow the writable pilot. Size limits,
concurrent transfer limits and archive expansion limits need measurements on a small host before
those features ship. The first releases cover local files on a single server. A browser shell,
unrestricted root file browsing and fleet management fall outside their scope.

## Visual and interaction requirements

Use the existing brand guide for identity and the shipped welcome page for browser behavior. The
file manager should feel familiar to someone arriving from that page. Its most prominent elements
are the active site, current path and available file actions. [Brand guide](../BRAND.md) ·
[Default welcome page](../../share/nginx/html/index.html)

| Element | Panel treatment |
|---|---|
| Logo | Use the supplied 140 px horizontal wordmark on light surfaces, with clear space around the mark. Use the L-plus icon as the favicon. [Primary wordmark](../../.github/assets/lemper-logo.svg) · [Icon](../../.github/assets/lemper-icon.svg) |
| Color | Use paper `#F7FAF3` for the canvas, white for cards, ink `#181D18` for text, forest `#166534` for primary actions and links, and `#BFC9BD` for card borders. Pair status colors with explicit labels. |
| Type and controls | Serve Archivo for headings, Commissioner for body text and controls, and Source Code Pro for paths, sizes, timestamps and technical identifiers. Primary actions use white on forest, 8 px corners and a visible 3 px keyboard focus outline. |
| Layout | Use a 240 px navigation rail at widths of 1024 px and up, with a keyboard-accessible navigation disclosure on smaller screens. Keep the site selector and breadcrumbs above the file list. Keep long filenames identifiable and row actions reachable on a phone. |
| Accessibility | Support skip-to-content, keyboard navigation, labelled controls, accessible form errors and reduced motion. Restore focus after a directory update or dialog close, and announce transfer outcomes. Review text contrast to WCAG AA and confirm that primary tasks still work with browser JavaScript disabled. |

## Pilot decision

Pilot with two real account identities in a disposable deployment. Record whether each tester can
find a site, download the intended file and identify which account their quota applies to. Capture
desktop and mobile screens for brand review and record task failures alongside isolation-test
results. Broaden access only after the read-only exit criteria in the
[roadmap](ROADMAP.md#2-read-only-admin-and-tenant-pilot) pass.

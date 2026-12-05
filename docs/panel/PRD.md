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
verified backup of the site's files. A named administrator with a service grant can validate
the managed Nginx configuration, see which registered sites share the instance, request a graceful
reload and see its outcome. [Administrator service controls](SERVICE_CONTROLS.md)
Providers can migrate legacy file logins in cohorts. Customers receive fresh invitations
and verify their own registered sites or approved read-only storage before cutover.
[File-manager migration](MIGRATION.md)
[DNS access](DNS_ACCESS.md) · [Mailbox access](MAILBOXES.md) · [Priority tasks](TASKS.md) · [Roadmap](ROADMAP.md) ·
[Architecture](ARCHITECTURE.md)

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
diagnostics and host-wide cache administration stay on the administrator surface. A planned
tenant cache action is limited to its explicitly enrolled site. [Per-site cache handoff](FASTCGI_CACHE_HANDOFF.md)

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
| Hosting self-service | Change an owned app's supported runtime, request a site certificate renewal, manage a granted mailbox and view scoped database and backup status. | An app change preserves sibling mounts. Removing an alias assignment removes it from the mailbox view. Access to backup contents or restore requires a distinct grant. |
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
| Logo | Use the supplied horizontal wordmark at 140 CSS pixels or wider, with clear space of at least one quarter of the icon height. On a compact header use the 24–32 px L-plus icon with an accessible name. Choose the light-lettered SVG for a dark surface. [Primary wordmark](../../.github/assets/lemper-logo.svg) · [Dark-surface wordmark](../../.github/assets/lemper-logo-on-dark.svg) · [Icon](../../.github/assets/lemper-icon.svg) |
| Color | Use paper `#F8F9F4` for the canvas, ink `#18382B` for text, forest `#176B49` for primary actions and links, muted `#53655C` for supporting text, and the welcome page's `#DCE3D8` for dividers. Reserve lime `#D9F39E` for accents and dark surface `#0B251C` for dark framing. Pair status colors with text such as “Quota exceeded” or “Upload complete”. |
| Type and controls | Use `-apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif`, weights 650–700 for headings, 600 for labels and 400 for body copy. Paths, sizes and technical identifiers use `ui-monospace, SFMono-Regular, Consolas, monospace`. Follow the welcome page's white-on-forest primary button, 8 px corners, darker hover and visible 3 px focus outline. |
| Layout | Give the site selector and breadcrumbs a stable position above the file list. On desktop, align names, sizes and modification times in a table. At the welcome page's 900 px and 640 px breakpoints, progressively collapse secondary controls and metadata. Long filenames must remain identifiable and row actions reachable on a phone. |
| Accessibility | Support skip-to-content, keyboard navigation, labelled controls, accessible form errors and reduced motion. Restore focus after a directory update or dialog close, and announce transfer outcomes. Review text contrast to WCAG AA and confirm that primary tasks still work with browser JavaScript disabled. |

## Pilot decision

Pilot with two real account identities in a disposable deployment. Record whether each tester can
find a site, download the intended file and identify which account their quota applies to. Capture
desktop and mobile screens for brand review and record task failures alongside isolation-test
results. Broaden access only after the read-only exit criteria in the
[roadmap](ROADMAP.md#2-read-only-admin-and-tenant-pilot) pass.

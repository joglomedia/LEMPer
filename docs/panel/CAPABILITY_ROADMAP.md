# Full-featured LEMPer panel proposal

Expand the panel so hosting customers can operate the resources included in their plan and
providers can run the hosting service from a separate administrator origin. Bring over complete
workflows from `lemperctl`, including the review, result and recovery steps an operator needs.
The proposal builds on the 0.16.0 source pilot and extends the remaining Task 17 work and parallel
cache track. [Pilot scope and implementation evidence](TASKS.md) · [Current delivery roadmap](ROADMAP.md)

## Roles and provider experience

- **Hosting account owner.** Start from the account or a selected site. See the plan, utilization
  and limits, then manage assigned domains, files, apps, caches, certificates, databases,
  backups, mail and DNS where enrolled. Add restricted team access later, with distinct users
  and grants, so subcontractors can manage assigned resources using their own identities.
- **Provider operator.** Use a named MFA-protected account on the admin origin. Start from a
  customer, site, service, job or alert. Delegate separate support-reading, hosting, DNS/mail,
  backup and stack permissions as the catalog grows. Make operator actions on tenant resources
  attributable to that operator. Give account suspension, site availability and mail
  authentication separate controls and consequences.
- **Provider workflow.** Define an offering, check host capacity, provision an account with a
  site and optional services, then issue an invitation. Track partial completion through
  onboarding, plan changes, suspension, retained-data offboarding and later recovery. Model
  billable entitlements and technical enforcement separately so a plan change can explain which
  features and limits will change before it takes effect. Billing and a customer storefront can
  integrate later through versioned provisioning operations with idempotency keys.
  [Existing account operations](HOSTING_ACCOUNTS.md) · [Core quota model](../HOSTING.md)

## Capability inventory

The pilot column describes browser coverage. The other columns describe proposed additions for
explicitly authorized actors on a host that has the corresponding service.

| Area | Browser pilot | Hosting customer | Provider administrator | Core starting point and gaps |
|---|---|---|---|---|
| Accounts and plans | Admin onboarding, account search and contact editing, disk and inode plan management, reviewed plan assignment, suspension, reinstatement, retained-data termination and recovery. Tenant quota display. | View features, usage, limits and service status. Later, invite a team member with resource-level access. | Define per-resource plan limits, extend service suspension, and review permanent cleanup. | Hosting plan and quota commands and staged panel account ledger. Add per-feature entitlements, delegated users and further managed service controls. [Hosting](../HOSTING.md) · [Account operations](HOSTING_ACCOUNTS.md) |
| Sites and domains | Owned site overview, administrator onboarding and reviewed pause/resume for standard managed HTTP sites. | Create a permitted site or subdomain under a verified domain and plan. Manage aliases, redirects and typed site settings. Preview pause and archive steps. | Create, adopt, transfer or retire sites. Review owner and dependency references, prove domain control and retain data by default. | Site create, inspect, adopt, update, enable, disable and remove exist. Add alias/domain claims and transfer reconciliation before delegation. [Site commands](../CLI.md#accounts-and-sites) · [Site availability](HOSTING_ACCOUNTS.md#pause-or-resume-an-http-site) |
| Files and storage | Browse and download. Opt-in upload, edit, move and trash/restore. | Add quota-aware search, archive creation and extraction, and resumable transfers after measuring limits. | Enroll approved roots, inspect storage usage and investigate interrupted operations without needing a customer's password. | Retain per-UID workers and explicit roots. Add bounded archive and search operations that preserve filesystem confinement and quota behavior. [File architecture](ARCHITECTURE.md#file-operations) |
| Web apps and PHP | Scoped Laravel runtime switch and provider-staged SnappyMail deployment. | Deploy supported catalog apps to eligible empty projects, choose permitted installed runtimes, and review app updates and rollback when supported. | Curate releases and supported runtimes, stage verified artifacts, and coordinate compatibility and retirement across sites. | Reuse site/app APIs and verified release staging. Prefer WordPress after SnappyMail once installation, database binding, upgrade and rollback are verified for that catalog entry. [Application catalog](../APPLICATIONS.md) · [Laravel runtimes](../PHP_RUNTIME_LARAVEL.md) |
| FastCGI and proxy cache | Tenant enable and disable for eligible managed FastCGI sites. URL and site purge for authorized FastCGI and proxy sites. | Manage cache state on eligible sites. Later, extend self-service to approved reverse proxies. | Approve accounts and cap the number of zones, inspect receipts, and manage custom layouts. | Site lifecycle provisions the existing worker. Automated host-level worker packaging is open. [Cache handoff](FASTCGI_CACHE_HANDOFF.md) |
| Certificates | Scoped renewal for dedicated certificates. | See names, expiry and issuance progress. Request certificates for verified names and repair failed renewals through a reviewed workflow. | Manage shared certificates and approved challenges. Review coverage changes and renewals due across the host. | Reuse Certbot drivers and renewal journal. Add authorization for issuance and name changes, challenge handling and rate budgeting. [TLS renewal](TLS_RENEWAL.md) |
| Databases | Assigned database metadata, creation of one MariaDB schema and login under a site grant with a one-time generated password, rotation of an active account-owned login, deletion of one active panel-managed schema, deletion of an unused panel-managed login, export of one active managed schema to root-private staging, gated download of an applied archive, live per-database size reporting, and restore of an applied export into an isolated panel-managed schema. | Promote a staged database archive over a live schema after provider review. | See dependencies and failed jobs, assign existing databases after ownership review and manage supported instance lifecycle. | MariaDB creation reuses plan capacity and managed provisioning with a private replay receipt. Rotation rechecks the active claim and live catalog, then returns a new password once. Schema deletion requires a managed claim, refuses site-bound schemas and releases the claim only after live verification. Login deletion refuses any privilege on a live schema. Export requires an active claim and live schema, uses a consistent single transaction and verifies the staged digest and size. Download rechecks the site binding, verifies the applied receipt and streams the exact archive without exposing a path. The catalog reports live schema bytes when the local MariaDB catalog responds and leaves them unknown otherwise. Isolated restore recreates only its own target with no login or site binding. Reviewed root promotion replaces the live schema from an applied archive after retaining a previous dump and leaves logins, database grants, site binding and plan capacity unchanged. Later work adds app deployment binding. [Database operations](../DATABASE.md) |
| Backups | Bounded verified site-files recovery points, a tenant-requested restore of one selected snapshot to root-protected staging, reviewed root promotion of an applied site restore over live files with the previous tree retained, and a list of applied database exports as grant-checked download or isolated-restore points. | Request a backup where permitted and review staged site or database copies. | Manage schedules, retention and repository health. Investigate failed verification and run provider recovery from the CLI. | Existing Restic and SQL backups have different restore contracts. Site restore enforces tenant filtering, live hard quota, a selected verified snapshot and post-restore verification; promotion rechecks the applied receipt and current claim, verifies the staged manifest and swaps trees atomically while retaining the previous live tree. Database export restore creates an isolated schema without changing live data. Applied database exports are listed only while their private archive and site grant remain valid. Reviewed root promotion of an applied database archive over the live schema retains a previous dump and stays outside tenant grants. [Encrypted backups](../DATA_BACKUP.md) · [SQL restore](../DATABASE.md#sql-backups-and-restoration) |
| Mail | Assigned mailboxes and live aliases, plus opt-in mailbox password rotation. | Provision mailboxes and eligible aliases in enrolled domains, manage login status and view client setup and DNS health. | Enroll mail domains, review routes including cross-domain aliases, manage provider policy and inspect redacted delivery health. | Reuse managed virtual domain/account/alias operations. Add domain grants, limits and independent authority for both ends of any delegated route before enabling it. [Core mail](../MAIL.md#domains-accounts-and-addresses) |
| DNS | External checks and reviewed publication for supported Knot record types. | Check external delegation, manage permitted local records, and see primary and secondary publication separately. | Enroll and retire zones, review delegation and approved record types, and reconcile failed publication or secondary lag. | Reuse validated Knot publication and external observations. Add provider enrollment workflows and tests for each newly delegated record type. [DNS operations](../DNS.md) · [Panel DNS grants](DNS_ACCESS.md) |
| Logs and monitoring | Admin component health and ownership overview. | View bounded, redacted logs and service alerts for the selected resource, with observed time and retention. | Filter protected host/service diagnostics, correlate events to jobs, and review Monit and component alerts. | Reuse observed health and Monit. Add scoped collection, source allowlists, redaction and retention before streaming logs. [Managed monitoring](../MONITORING.md) |
| Stack and maintenance | Admin inventory for registered components and reviewed runtime or boot controls for supported services. PostgreSQL stop and boot deactivation check workload dependencies. Restic, quota, ImageMagick, Bun, Fail2ban, Monit and ModSecurity package actions use host-local jobs with durable receipts. ModSecurity supports standalone OWASP CRS updates, policy validation before activation, per-site enrollment with vhost recovery snapshots, and active and saved Nginx dependency checks before connector removal. | See service availability and provider maintenance affecting assigned resources. | Validate, reload and roll supported services individually. Preview dependants and recovery steps before component updates. | Reuse component registry, locks and validation. Add component-specific compatibility, impact and recovery contracts. [Component boundaries](../MODULE_DECOMPOSITION.md) · [Service controls](SERVICE_CONTROLS.md) |
| Security and recovery | MFA on the admin origin, scoped grants and revocable sessions. A read-only Security view reports firewall policy, pending rollback state, public listeners and protection component evidence under a separate stack grant. CLI recovery. | View recent account activity, manage sessions and receive alerts about changes to their own account. | Review operator audit, certificate and update health, firewall status and access changes. | Add redacted projections and separate grants for read, apply and recovery. Preserve the CLI recovery path for loss of web access or firewall reachability. [Access and recovery](ACCOUNT_ACCESS.md) · [Firewall recovery](../FIREWALL.md#ssh-recovery-and-confirmation) |

For implementation, map each backlog item to its existing command family and driver. Start
with `site`, `site cache job` and `hosting`. Use `db`, `data` and `backup` for distinct
database, application-data and configuration-backup workflows. Use `mail`, `dns`,
`monitor` and `stack` for the corresponding operator views. Optional components such as
Valkey, PostgreSQL and FTP enter first through supported lifecycle and health views. Any
tenant-facing operations for those components need their own resource and isolation contracts.
[CLI guide](../CLI.md) · [Command and component registry](../../lib/core/registry.sh)

Keep unrestricted shell, SQL and configuration editing, host bootstrap, firewall recovery and
confirmation, and destructive whole-host maintenance on the operator CLI. Publish targeted actions
for recurring provider workflows with a documented effect on data and availability.
[CLI command guide](../CLI.md) · [Maintenance and removal](../MAINTENANCE.md)

## Implementation architecture

Keep the **monorepo**, independently versioned signed Panel packages and the installed runtime
of **Go templates behind Nginx**, with **systemd** for local services and **Bash** for core domain
operations. Extend the current Stitch views with existing LEMPer brand assets, shared resource
navigation and server-rendered forms. Use pinned **Bun** for any JavaScript tooling. Embed the
resulting assets and keep the installed web service independent of a JavaScript runtime.
[Current architecture](ARCHITECTURE.md) · [Brand guide](../BRAND.md) · [Welcome page](../../share/nginx/html/index.html)

1. **Publish capability and resource views.** The host publishes a minimal, versioned
   projection of installed services, stable resource IDs, bindings, grant generations and
   observations. Derive available controls from the actor's grants, resource state, plan
   entitlement and installed capability. Report when a service is absent, data is stale or the
   current plan excludes an operation. The privileged adapter makes the final authorization
   decision from authoritative records. [Current inventory contract](INVENTORY_V1.md)
2. **Give each action a typed contract.** Specify its target type, grant, normalized fields,
   preview, side effects, verification and recovery procedure. Invoke a fixed service adapter
   over a protected Unix socket, with the actor role bound to the entry point and the peer
   checked by the gateway. Share domain functions with the CLI. Where an interactive command
   currently owns the logic, extract a noninteractive operation with stable inputs and results
   before wiring the route. Preserve per-UID file workers for filesystem operations.
   [Core command and driver registry](../../lib/core/registry.sh)
3. **Review and authorize mutations.** Verify the browser session and CSRF token, then bind
   any required review to the actor, installation, action, resource incarnation, grant
   generation, normalized parameters and current revision. Use recent MFA for sensitive
   operator actions. Recheck live authority and the reviewed state when executing under the
   CLI's shared operation lock. A stale review requires a new preview. Keep secret inputs
   outside durable job payloads and audit events, using protected handoff designed for each
   secret type. [Current privileged gateways](ARCHITECTURE.md#admin-and-hosting-user-service-actions)
4. **Reuse durable job execution.** Start with a common result contract across the existing
   cache and TLS journals and account stage ledger. Accept a queued request only after
   recording it durably, then return its job ID. Deduplicate retries under the same actor and
   resource binding and reject an idempotency key reused with different parameters. Reconcile
   an interrupted mutation against observed state before retry. Keep mutation, verification
   and recovery checkpoints distinguishable, including when a change was applied but its
   postcondition remains unverified. Give operators a matching CLI recovery procedure and a
   redacted record of the actor, target, outcome and timestamps. [TLS job handling](../../panel/internal/tlsgateway/jobs.go) · [Cache journal](../../panel/internal/cacheworker/journal.go) · [Account stage ledger](../../lib/services/panel/account-ops-stages.sh)
5. **Bound work on each host.** Use paginated inventories and job histories with retention,
   separate queue and concurrency limits per tenant and host, and backpressure for expensive
   restores, installs, cache verification and log reads. Serialize shared configuration apply
   with the core lock. Where a driver can safely prepare or verify outside the lock, use a
   bounded worker and recheck relevant state on entry or before returning a result. Measure
   baseline and load behavior on the existing micro profile before setting provider limits.
   [Core operation lock](../../lib/core/execution.sh) · [Resource profiles](../../.env.dist)
6. **Expand to multiple hosts after the single-host workflows are proven.** Start with
   read-only host inventory and job summaries. A later control plane can send versioned,
   host-addressed requests to individually enrolled agents. Each host remains responsible
   for its bindings, capacity, mutation lock, jobs and verification. Define host enrollment
   and revocation, compatible protocol versions and behavior during disconnection before
   enabling remote writes or placement of new accounts.

## Delivery order

This sequence prioritizes existing contracts, dependencies and recovery coverage. Provider
pilot feedback can reorder independent slices as demand becomes clear.

Prioritize the provider administration workstream alongside cache packaging. The panel
supports plan management, reviewed assignment of existing disk and inode quotas, and
account contact edits, suspension, reinstatement and retained-data termination and
recovery. Deliver enforced limits with each resource adapter. Sequence service controls,
stack updates and firewall changes
through their own release gates. [Provider administration delivery order](PROVIDER_ADMIN_ROADMAP.md#operator-experience-and-implementation-order)

| Phase | Scope | Acceptance gate |
|---|---|---|
| 1. Cache controls and rollout | Browser status and purge are implemented for enrolled FastCGI and proxy sites, with self-service toggles for eligible FastCGI sites. Finish signed worker install, update, rollback and removal for cache-only and combined deployments before the provider pilot. | Two warmed sites retain isolation. Duplicate submissions resolve to one job. Revocation, missing workers, restart and conflicting CLI activity produce observable outcomes. Package changes retain active bindings and receipts. WordPress still submits with the panel stopped. [Cache acceptance matrix](FASTCGI_CACHE_HANDOFF.md#acceptance-matrix) |
| 2. Everyday hosting | Expand site/domain management, plan administration, file ergonomics and verified app deployment. Start with retained-data site pause and one catalog app whose provisioning stages can be reconciled. | A provider onboards a customer from a plan. The customer publishes a site and manages its own resources. Failed provisioning and quota exhaustion preserve prior data. Site transfer invalidates old access. |
| 3. Databases and backups | Site-bound MariaDB provisioning, credential rotation, managed schema and login deletion, managed schema export to root-private staging, gated download of applied archives, listing applied exports as recovery points, restore of an applied export into an isolated panel-managed schema, verified site-snapshot restore to isolated staging, bounded site-files recovery-point selection, reviewed promotion of a verified site restore over live files, and reviewed promotion of a staged database archive over the live schema are implemented. Next add app deployment binding and, for the operator, one-component install or update with impact preview and rehearsed recovery. | Two accounts sharing a host and backup repository see only eligible resources. Interrupted export or restore resumes through its private receipt; an interrupted download retries the same applied receipt. Deletion cannot release a site-bound or foreign schema or a login that still grants access to a live schema. The catalog lists only applied exports with a verified private archive and current site grant. Download streams only an applied, verified archive without a path input; database restore rebuilds a separate schema without changing the source or live data. Successful site promotion rechecks the manifest, swaps under one lock and retains the previous tree; every promotion has a rehearsed recovery procedure. |
| 4. Mail, DNS and TLS | Add mailbox provisioning and same-domain alias management first. Expand provider DNS enrollment and status, permitted DNS editing, then certificate issuance for verified names. | Scope tests cover mailbox recreation, alias reassignment, DNS revision contention, secondary lag, external DNS and challenge failures. A tenant cannot act on a shared certificate or another domain. |
| 5. Provider operations | Add role delegation, resource and service diagnostics, reviewable account suspension and offboarding, and component updates one service at a time. Complete provider cutover of the legacy file route by cohort. | A named operator can attribute each action, verify service after a failed update or rollback, and recover through the CLI with the panel offline. A support reader cannot submit a mutation. [Migration and rollback](MIGRATION.md) |
| 6. Multi-host administration | Add host inventory and capacity reporting first. Introduce placement and remote operations only after enrollment and host-local execution are proven. | A disconnected host's last observation is marked stale. A delayed or duplicate request cannot mutate the wrong host or override a newer binding. A single host remains independently operable. |

Finish cache packaging and the provider rollback rehearsal as a rollout gate. On the customer
roadmap, start with reviewed pause and resume for an owned managed site, with files, databases
and mail retained. Follow it with provider-staged WordPress deployment to an eligible empty
project. Extend cache self-service to approved reverse-proxy profiles once their upstream cache
policy is verified.
[Worker and job contract](FASTCGI_CACHE_HANDOFF.md) · [Current application workflow](WEB_APPS.md)

## Release acceptance

- Exercise each new slice through the signed installed package on the documented disposable
  Debian and Ubuntu test matrix. Record architectures built and those runtime-tested.
  Include two tenants, an operator, disabled optional services and a legacy or adopted
  resource when applicable. [Packaging](PACKAGING.md) · [CI matrix](../../.github/workflows/main.yml)
- Cover current and revoked grants, stale previews, duplicate submission, CLI contention,
  process interruption and recovery at the mutation boundary. Make data-impacting changes
  prove their postconditions and demonstrate the CLI recovery path with the panel offline.
- Test keyboard-only and narrow-screen operation, empty states, inaccessible actions, and
  progress through server-rendered pages. Measure idle memory, concurrent transfers, queue
  wait and operation latency before publishing support limits.
- Verify signed upgrade and rollback with in-flight jobs before enabling a slice in provider
  production. Show support status and the operator recovery command or runbook wherever a
  job needs intervention. [Provider migration](MIGRATION.md)

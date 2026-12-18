# LEMPer hosting panel architecture

**Implemented single-host pilot.** The panel is a Go module in the LEMPer monorepo. Nginx
serves the HTTPS origins, and systemd isolates the web services, gateways and file workers. Bash
owns installation, account provisioning and stack operations.
[Product requirements](PRD.md) · [Delivery roadmap](ROADMAP.md) · [Task status](TASKS.md)
The opt-in package implements the two web origins, worker socket activation and role-specific
account stores. The CLI bootstraps administrators. An enrolled account manager can provision
hosting users from the administrator origin. The web services check the current
published subject inventory when authenticating a request. The tenant service renders sites,
quota and file listings in Go. A socket-activated worker opens each file under its hosting UID.
The admin service renders published stack health and ownership for an explicitly granted operator.
The tenant web service calls a dedicated socket-activated root gateway for the app catalog,
runtime switch and SnappyMail deployment. The gateway authenticates the tenant service by Unix peer UID. Its fixed Bash
adapter joins published and live authority, serializes changes with the CLI and publisher, and
journals the selected mount's route and metadata in root-only storage.
For deployments, the provider stages a verified release under a root-controlled parent.
The gateway accepts a site ID and a reviewed revision. It rechecks authority and publishes
the prepared project to that site's empty document root. [Deployment contract](WEB_APPS.md#deploy-snappymail)
[Web app authorization and recovery](WEB_APPS.md)

The same tenant application gateway exposes database catalog, creation, rotation, schema deletion and
login deletion routes and
the verified site backup restore route. The fixed adapter rechecks the current site grant,
generation and binding. Creation validates both names and reserves one schema and one login slot
through the shared hosting capacity driver before mutating MariaDB. Rotation accepts only an
active account-owned login and rechecks the live catalog before changing its password. Deletion
accepts only an active panel-managed schema, refuses a registered site's database binding and
releases the claim after confirming the schema is absent. Login deletion accepts only an active
panel-managed login with no privilege on a live schema and releases the claim after confirming
the account is absent. Restore
accepts only a snapshot listed by the current version 2 or 3 site receipt, applies the live hard
quota before extraction and verifies the isolated staging copy. A root-private receipt records the one-time
password or request state so a retry is idempotent. The browser response contains a
generated password once; the catalog and inventory snapshots contain only resource names.
Existing or partially created SQL objects fail closed for operator reconciliation.
Database restore rebuilds one applied export into a new panel-managed schema
with no login or site binding. The adapter rechecks the binding, receipt and
archive digest before importing with local infile disabled; the source schema
may already be deleted. A failed import stays retryable under the same request
ID. Database promotion over the live schema is a separate reviewed root action
that rechecks the claim, archived digest and receipt before dumping and
replacing the live schema.
[Database workflow and recovery](../DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel)
[Managed database deletion](../DATABASE.md#delete-a-panel-managed-database)
[Managed database login deletion](../DATABASE.md#delete-a-panel-managed-database-login)

For mail, the tenant service connects to `/run/lemper-panel-mail/tenant.sock`.
Both peers check Unix credentials. The fixed root adapter serializes against the core
mail CLI and the inventory publisher. It rechecks the subject, mailbox incarnation
and permitted actions, then reads aliases or rotates the credential in the core mail
generation. The account's IMAP password travels through the adapter's stdin.
[Mailbox authority and recovery](MAILBOXES.md)

[Pilot installation](PACKAGING.md) · [Account access and recovery](ACCOUNT_ACCESS.md)

## Repository and technology decisions

LEMPer already defines the relationship between a site, its webroot and its runtime. Those records
will evolve as the panel gains resource grants. A monorepo lets an ownership change, its web
consumer and an end-to-end test land in one review. Give the panel its own binary releases so an
operator can apply a compatible panel fix independently. The signed build emits separate Linux
artifacts for amd64 and arm64.
[Site records](../../lib/runtime/site/state.sh) ·
[LEMPer component boundaries](../MODULE_DECOMPOSITION.md)

| Location | Responsibility |
|---|---|
| `panel/` | Go module, `net/http` handlers, `html/template` views, embedded assets, file worker and Go tests. One binary can run in different modes under distinct service identities. |
| `docs/panel/` | Product, architecture and delivery decisions, including inventory v1 and cache job contracts. |
| `lib/services/panel/`, registry, `etc/` | Bash lifecycle driver, allowed entry points, Nginx and systemd templates. Use the existing install/update/remove conventions, dry-run behavior and provisioning markers. |
| `tests/unit/` and `tests/uat/` | Bash integration and disposable Linux acceptance tests through installed entry points. |

Go keeps the panel available during changes to tenant PHP runtimes and supports directory-relative
file operations. SQLite stores panel identities and sessions locally. The cache worker and several
operation gateways maintain their own durable job state. LEMPer's protected inventory and live
host records determine resource ownership and authority. [Panel build](../../scripts/build_panel_release.sh) ·
[Account store](../../panel/internal/auth) · [Cache journal](../../panel/internal/cacheworker/journal.go)

### Browser assets and Bun

Go serves the authenticated HTML shell, standard forms and same-origin APIs. Bun builds
[Astro pages and Svelte 5 islands](../../panel/web/src) for the administrator's component
catalog and service activity. The Go binary embeds the generated fragments, local CSS and
JavaScript. The build externalizes Astro's bootstrap so these pages can keep a same-origin
script policy with no inline script exception. The server needs no JavaScript runtime.
[Build instructions](PACKAGING.md#prepare-a-signed-bundle)

Other administrator and tenant screens still use Go templates. File uploads retain their
separate progress script. From `panel/`, run `bun test internal/server/upload_progress.test.js`
to check that enhancement. Service reviews and confirmations also work without JavaScript.

### Service workflow audit

| Previous behavior | Current delivery | Limits |
|---|---|---|
| Refresh downloaded the whole stack HTML and replaced the catalog DOM. | The Stack island reads `GET /api/v1/stack` and updates keyed rows, preserving filters. Go returns only the authorized components, observations, timestamps, status and **Manage** links; lifecycle action lists live on each component console. | Systemd is sampled on demand. Installation and ownership depend on published inventory. |
| A confirmed service POST waited for the adapter's final response. | The Activity island requests `application/x-ndjson` on the existing reviewed POST. Go sends confirmation, available Bash phases and a final result or error. | A broken connection can leave the outcome unknown. The browser never resubmits automatically. |
| A queued package receipt needed manual refresh. | The island follows `GET /api/v1/services/{component}/{action}/jobs/{id}` until terminal state. The receipt page resumes tracking on reload. | This reads the current record. Short phases can pass between reads. |

CSRF, fresh authentication, review, grant and generation checks stay in the existing handlers.
The privileged service gateway still runs the registered adapter over a private Unix socket.
For opted-in submissions, the adapter emits fixed phase names on a dedicated descriptor.
The gateway accepts at most eight recognized markers and forwards them as private HTTP 102
responses. Go flushes browser events with Nginx buffering disabled for that response.
The final receipt remains authoritative. Command lines, shell diagnostics and raw stdout
stay out of the event stream. Package workers persist a bounded phase in the running record
and clear it on completion.

For subsequent migrations, keep each resource's authorization and receipt checks in Go.
Prioritize other durable jobs such as cache operations. If many open dashboards make
per-tab probes expensive, measure latency and probe counts before introducing a shared
systemd watcher with per-session event delivery and a snapshot on reconnect.

## Request and ownership boundaries

The Bash publisher and Go consumer share inventory v1. Its fixtures describe both panel roles,
resource grants, revocation and legacy root reconciliation.
[Inventory v1](INVENTORY_V1.md)

```mermaid
flowchart LR
    tenant[Hosting user] -->|HTTPS| nginx[Tenant Nginx vhost]
    nginx --> web[Unprivileged Go web service]
    web --> sessions[(Panel SQLite)]
    cli[LEMPer Bash lifecycle] -->|Publishes| inventory[Root-owned grants and site inventory]
    web -->|Checks current grant| inventory
    cli -->|Provisions| worker[Socket-activated worker under tenant UID]
    web -->|Scoped file request| worker
    worker -->|Bound directory| files[Tenant files]
    operator[Named root administrator] -->|Separate HTTPS origin and MFA| admin[Unprivileged admin service]
    admin -->|Checks current health grant and reads overview| inventory
    admin -->|Admin TLS socket| gateway[TLS renewal gateway]
    web -->|Tenant TLS socket| gateway
    admin -->|Accounts socket| accounts[Hosting account gateway]
    admin -->|Services socket| services[Nginx service gateway]
    services -->|Recheck operator and review under core lock| cli
    accounts -->|Check manager enrollment| inventory
    accounts -->|Record stages| receipts[(Root-owned account journal)]
    accounts -->|Provision and revoke under core lock| cli
    gateway -->|Resolve current owner and operation grant| inventory
    gateway -->|Fixed adapter under core lock| cli
```

1. **Enroll.** The CLI assigns a stable panel account ID and checks the current Linux identity and
   ownership of each resource. Publish an atomic, root-owned inventory containing only the fields
   the panel needs, such as resource ID, account ID, grant generation, display name, runtime and
   quota status. Keep private site records, credentials and full hosting profiles inaccessible to
   the web process. Bind each worker to its approved root through protected service configuration.
2. **Sign in.** A short-lived, single-use invitation links the person to that account. Use a vetted
   password-hashing implementation for panel credentials, rate-limit login and redemption, store
   revocable server-side sessions, and use host-only secure cookies, CSRF protection and TLS. CLI
   recovery invalidates outstanding invitations and sessions. Bootstrap named root administrators
   from the CLI. Give their web sessions a separate store, MFA and a host-only cookie scoped to
   the admin origin. The Unix root credential stays on the host.
3. **Open a resource.** The service resolves the resource ID against the current session and grant
   on every request. It selects a protected Unix socket from that mapping. The worker accepts a
   fixed operation and a relative path inside its bound root. Socket peer checks authenticate the
   connecting service. The web service is trusted across tenants because it authenticates the person
   and selects the worker. Separate UIDs are required to isolate mutually untrusted applications at
   OS level.
4. **Revoke or reassign.** Disable the old grant before changing ownership, cancel outstanding work
   and retire the old worker. Publish a fresh grant only after the new owner and roots are verified.
   Check the generation again before queued work begins or a pending write is committed. Missing or
   incompatible grants deny the request. An interrupted transfer of ownership can be reconciled
   through the CLI. Username or UID reuse requires fresh enrollment.
   [Existing ownership model](../../lib/runtime/site/state.sh) ·
   [Quota identity checks](../HOSTING.md#upgrade-downgrade-and-teardown)

### File operations

For a read request the tenant service checks the session, current site action and generation.
It reads the worker login from the root-owned companion to the same published snapshot. A
systemd bind exposes the operator's per-login export directory read-only inside the worker.
The worker checks the Unix peer UID and its own current manifest, pins the exported site's
device and inode, and opens each component with `openat`, `O_PATH` and `O_NOFOLLOW`. It checks
Linux `statx` mount IDs and the kernel path of the held descriptor. Its file API accepts
owned directories and single-link regular files. It refuses symlinks, mount crossings and
special files, holds the file descriptor, and rechecks the pathname and publication before
sending a listing or attachment. The web service streams the download from the Unix socket.
[Provision the export](PACKAGING.md#give-a-customer-read-only-file-access) · [Inventory publication](INVENTORY_V1.md)

For an opted-in site, the worker receives a second bind for a root-controlled workspace
containing the tenant's public tree and private sibling. Each mutation runs on a disposable
OS thread under a Landlock ruleset for those directories. Nginx streams a tenant upload
through the tenant service to the worker. The service validates the origin, session, CSRF
token and grant. It checks session and grant again at multipart completion. The worker
stages content in a private unnamed file on the target filesystem, with up to four staged
uploads or saves per worker. The kernel charges staged files and retained trash to the UID.

The worker serializes panel commits, checks the current publication and verifies held paths
before the filesystem mutation. New uploads and moves require a free name. Text saves
compare the submitted revision with the file's metadata and contents before atomic replacement.
Replacement retains the owner, group and ordinary permission bits except group/other write.
If the hosting UID cannot assign the original group, the save is denied and the original survives.
An independent PHP, SSH or FTP writer can still change a file between the final comparison
and rename. Those writers do not participate in the worker's lock.

Trash records bind the original relative path and inode to the subject, site and generation.
Restore requires a free original pathname. Each scope supports up to 200 trash items. Directory
moves, trash and restore check up to 4,096 entries and a depth of 64. Changing a grant generation
retires its trash from the tenant view. [Workspace provisioning](PACKAGING.md#give-a-customer-writable-file-access) · [Quota behavior](../HOSTING.md)

### Dedicated cache jobs

The same binary has an independent `cache-worker SITE` mode. A manually installed systemd unit
serves the root-only operator socket and, for an enrolled WordPress site, a separate PHP socket
bound to the site's Unix UID. A root-owned manifest identifies the target. The worker journals
the job, and the fixed Bash adapter verifies the current site owner before applying a WordPress
purge under the core lock. The worker verifies the new cache key at the site's loopback origin.
The WordPress outbox, operator worker and retained-asset route operate independently of the
panel web services. An opt-in tenant socket accepts cache availability, purge and receipt
requests for the worker's site. A protected sidecar grants each browser action independently.
Jobs bind to the site, installation, subject and grant revision. The adapter rechecks current
ownership under the core lock before each apply. [Cache enrollment](FASTCGI_CACHE_HANDOFF.md#hosting-panel-cache-controls)

A separate tenant gateway applies cache enable and disable for eligible managed
FastCGI sites. It checks provider policy, account and site bindings, vhost layout
and capacity under the core lock. It records the request before changing Nginx
or provisioning a worker. The gateway checks for a cache hit at the registered
loopback origin after releasing the apply lock. It rechecks the applied configuration
and authority before recording verification. An interrupted request can be resumed
with the same ID. [Provider policy](FASTCGI_CACHE_HANDOFF.md#provider-setup-for-self-service)

### Admin and hosting-user service actions

The admin service sends Nginx reviews and reload requests to a root gateway on
`/run/lemper-panel-services/admin.sock`. It authenticates the Unix peer before
calling the fixed Nginx adapter. Under the core operation lock, the adapter
checks the live and published local stack grant, installation, provisioning marker
and service instance. The review binds the effective configuration, affected
registered sites and grant generation. Only the review digest and the projected
status cross the socket. A reload is confirmed by a new worker generation on
the active instance. [Nginx operation and recovery](SERVICE_CONTROLS.md)

The named administrator signs in with MFA at the separate admin origin. On `GET` or `HEAD /stack`
and `/services/{component}/`, the unprivileged service resolves the operator's current local stack
grant and reads its protected companion. The root publisher inspects systemd, managed account
filenames, site records and Nginx registration under the core lock. The web service needs only the
published observations. The overview displays the UTC observation time alongside component states
and ownership gaps. A component console combines those inventory facts with live health and boot
probes and derives capability-filtered actions from the current grants. The existing
`/services/{component}/{action}` review routes remain authoritative for CSRF, fresh MFA, grant,
generation, receipt and recovery checks.
[Administrator observations](INVENTORY_V1.md#administrator-observations)

Single-site certificate renewal is the first privileged action. An administrator reviews a
certificate at the admin origin and submits a CSRF-protected form within ten minutes of MFA.
A hosting owner with an explicit grant can perform the same review on the tenant origin.
Each web service sends its signed-in subject, site ID, generation and reviewed fingerprint
over its own Unix socket. One root scheduler checks the kernel peer, derives the actor role
from the listener, and keeps that role when resuming a job. Hosting access additionally
requires a matching owner and current `site.read` snapshot. The gateway records job transitions in a
root-owned SQLite journal. Its fixed Bash adapter rechecks the site's grant and lifecycle
bindings under the CLI operation lock before invoking Certbot. A renewal worker takes
priority over status checks while it verifies the leaf on disk and at the Nginx listener.
After interruption the gateway compares those observations with the recorded baseline.
[Authorization, audit and recovery](TLS_RENEWAL.md)

Hosting-account management uses a second socket-activated gateway at
`/run/lemper-panel-accounts/admin.sock`. The admin service supplies the signed-in actor.
The adapter verifies the installation, local manager list, live Unix identity and published
operator binding under the shared lock. It records each request and stage in a root-owned
ledger outside the web service's write access. Linux account creation, quota assignment,
site verification, inventory publication and tenant access have separate recovery steps.
An interrupted invitation handoff uses CLI recovery. [Account management](HOSTING_ACCOUNTS.md)

Future tenant service actions require a separate gateway socket restricted to the tenant
service and an explicit delegated grant per operation. Each adapter will recheck ownership,
grant and generation, and record a verified outcome for the requesting actor. Tenant file
writes use the existing per-UID worker.
[Lifecycle and locking](../MODULE_DECOMPOSITION.md#component-contract)

The DNS status gateway serves the tenant over `/run/lemper-panel-dns/tenant.sock`.
It reads the core enrollment and committed or pending revision under the operation
lock. For external DNS, it releases the lock, checks the approved nameserver IPs
as an unprivileged user, then rechecks authority before returning the result.
The web process retains its private network namespace. [DNS enrollment and checks](DNS_ACCESS.md)

The tenant submits record changes through a separate socket at
`/run/lemper-panel-dns-edit/tenant.sock`. Preview and apply each verify the live
`zone.edit` grant, the zone incarnation and the committed base revision. The adapter
merges the change into a private copy of the complete zone, advances the SOA serial
and validates the result with BIND and Knot. Confirmation binds the reviewed
candidate digest to the session. Under the core operation lock, the adapter rebuilds
that candidate, records the attempt and calls the existing Knot publication routine.
Secondary checks use the configured remote addresses. The provider manages Knot setup,
transfer keys, zone enrollment and recovery. [Core DNS workflow](../DNS.md)

The read-only site dashboard obtains database and backup status through the existing
tenant inventory publication. For an authorized database field, the publisher resolves
the marked site assignment and checks for conflicting claims. For an authorized backup
field, it compares the private verification receipt with the current installation,
site, account, grant generation and root directory identity. It publishes only the two
timestamps for a matching receipt. The web process reads the dashboard alongside the
same tenant's current grant snapshot. Restic and its repository credentials stay on
the operator's CLI path. [Site status enrollment](PACKAGING.md#show-database-and-backup-status-for-a-site)

A separate tenant route, `/backup/restore`, submits a restore request through
`/run/lemper-panel-apps/tenant.sock`. The request needs `site.read` and
`site.backup.read` plus `site.backup.restore`. The root adapter loads only the
current enrollment and published inventory, rechecks the exact site binding and
generation, and requires the selected snapshot to belong to the current verified
receipt history. It reads that snapshot's manifest, refuses the copy if the
site's regular files and inodes cannot fit the account's live hard quota, then
restores only that site root under
`/var/lib/lemper-panel-restores/<installation>/<request-id>/tree<site-root>`.
The staged copy is root-owned and mode `0700`; every archived node is compared
with the restored tree, and a private receipt binds the result to the request ID.
A failed or interrupted attempt stays pending for the same request. The route
never promotes staged files over live content; site promotion is the separate
operator review described below.

The operator review is implemented as `lemperctl panel promote-site SITE
REQUEST_ID [--confirm]`. It resolves the applied restore receipt and the current
operator-owned claim without trusting tenant input, rechecks the selected snapshot
against the verified receipt history, and verifies the staged tree against the
snapshot manifest and recorded counts. Staged, live and parent directories must
share a filesystem. Confirmation swaps them with atomic renames under the shared
operation lock and retains the old live tree at
`<site-root>.lemper-rollback-<request-id>`. A root-private promotion receipt binds
the request, binding, snapshot, paths, inode identities, counts and state, so an
interrupted swap is replayable under the same request ID and an applied replay
does not need the staging tree. The tenant route never calls this path.

A separate tenant route, `/database/export`, submits a database export through
the same tenant socket. The request needs `site.read` and `site.database.export`
on the same site. The root adapter rechecks the current enrollment, published
inventory, site binding, generation, active panel-managed claim and live
MariaDB schema. It then runs a consistent single-transaction dump of that exact
schema, gzip-compresses it and publishes the archive atomically under
`/var/lib/lemper-panel-exports/<installation>/<request-id>/database.sql.gz`.
Directories are root-owned at mode `0700`; the archive is mode `0600`. A private
receipt binds the request ID to the relative staging path, digest and size.
An interrupted attempt stays pending for the same request ID, and an applied
receipt is replayed only while the staged file still matches its recorded
digest and size. The tenant origin receives no absolute host path, archive
content or download link, and the export changes no schema, login, grant,
backup or site ownership record. Protected handoff and promotion remain
operator review; download and isolated restore are described below.

A separate tenant route, `/database/export/download`, retrieves one applied
export. The form needs `site.read` and `site.database.download` and carries only
the site, generation, request ID and database; it never accepts a filename or
path. The root gateway rechecks the current site binding and generation,
requires an applied private receipt, opens the fixed staging path without
following symlinks and verifies root ownership, `0600` mode, size and SHA-256
digest. It streams the archive as an `application/gzip` attachment with
`no-store` and `nosniff`. Download consumes no capacity and changes no data; it
remains available after the managed schema is deleted while the site grant
stays current. Promotion over the live schema remains a separate reviewed root
action outside these tenant grants.

A further tenant route, `/database/restore`, rebuilds one applied export
through the same socket. The request needs `site.read` and
`site.database.restore` and carries only the site, generation, restore request
ID, source export request ID and database. The adapter rechecks the current
binding and generation, requires an applied export receipt and re-verifies the
archive's root ownership, `0600` mode, size and SHA-256 digest. It recreates
`lemper_restore_<request-id>`, a new panel-managed schema with no login or site
binding, rewrites the dump's `CREATE DATABASE` and `USE` statements, imports
with local infile disabled and records the table count in a private replay
receipt. The source schema may already be deleted. The copy consumes one
database slot, changes no source schema or live data and remains retryable
under the same request ID after a failed import. Promotion over live data
remains operator review.

## Release, upgrade and recovery

Build tagged `panel-vX.Y.Z` releases for Linux amd64 and arm64. Publish the binaries with a signed
checksum manifest. Pin the trusted signing key, tested panel release and supported
inventory/operation contract versions in the LEMPer component. Verify architecture, signature,
digest and compatibility before activation. The current core release builder ties its own tag to the
CLI version and archives committed source. Panel binary artifacts belong in their own release
workflow. [Core release builder](../../scripts/build_release.sh) ·
[Core release workflow](../../.github/workflows/release.yml)

The installer stages a signed candidate, retains the previous managed files during activation,
and rolls back a failed configuration or health check. Before updating, the operator can
checkpoint both SQLite account stores. Recovery runs database operations as the respective
service UIDs and fences both roles until the pair is consistent. Restoring the checkpoint
invalidates sessions and pending invitations. The binary digest, installation, role identities
and credential history must match. [Panel checkpoint and recovery](MIGRATION.md#checkpoint-and-recover-an-update)

The legacy cutover journal records reviewed identity-to-root mappings and owner acknowledgments.
Retirement installs a persistent deny rule on the administration listener after checking the live
cohort ledger. Tenant files stay in place. Disabling the
component removes its listener and stops its workers. Removal acts only on panel-owned resources and
preserves account data. Exercise these paths through the [roadmap acceptance gates](ROADMAP.md).

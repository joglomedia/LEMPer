# LEMPer hosting panel architecture

**Status — proposed design for a single host.** Build the panel as a Go module in the LEMPer
monorepo. Serve HTML through Nginx and run the web service and file workers under systemd. Bash
retains ownership of installation, account provisioning and stack operations. See the
[product requirements](PRD.md), [delivery roadmap](ROADMAP.md) and [priority tasks](TASKS.md).
The opt-in package implements the two web origins, worker socket activation and role-specific
account stores. The operator provisions access locally. The web services check the current
published subject inventory when authenticating a request. The tenant service renders sites,
quota and file listings in Go. A socket-activated worker opens each file under its hosting UID.
The admin service renders published stack health and ownership for an explicitly granted operator.
[Pilot installation](PACKAGING.md) · [Account access and recovery](ACCOUNT_ACCESS.md)

## Repository and technology decisions

LEMPer already defines the relationship between a site, its webroot and its runtime. Those records
will evolve as the panel gains resource grants. A monorepo lets an ownership change, its web
consumer and an end-to-end test land in one review. Give the panel its own binary releases so an
operator can apply a compatible panel fix independently. Revisit a separate repository if another
stack adopts the contract or a separate team assumes release ownership.
[Site records](../../lib/runtime/site/state.sh) ·
[LEMPer component boundaries](../MODULE_DECOMPOSITION.md)

| Proposed location | Responsibility |
|---|---|
| `panel/` | Go module, `net/http` handlers, `html/template` views, embedded assets, file worker and Go tests. One binary can run in different modes under distinct service identities. |
| `docs/panel/` | Product, architecture and delivery decisions. Add versioned contract examples here when the first producer and consumer exist. |
| `lib/services/panel/`, registry, `etc/` | Bash lifecycle driver, allowed entry points, Nginx and systemd templates. Use the existing install/update/remove conventions, dry-run behavior and provisioning markers. |
| `tests/unit/` and `tests/uat/` | Bash integration and disposable Linux acceptance tests through installed entry points. |

Go keeps the panel available during changes to tenant PHP runtimes and supports directory-relative
file operations. The project takes on maintenance of a Go module and two Linux binary builds. SQLite
on local disk is sufficient for panel identities, revocable sessions, UI preferences and job display
on one host. Keep its transactions short and observe contention during the pilot. Resource ownership
and privileged job decisions come from LEMPer. [Go directory handles](https://go.dev/blog/osroot) ·
[SQLite concurrency](https://sqlite.org/wal.html)

### Browser assets and Bun

Use semantic HTML, standard forms and a small local stylesheet. Add a pinned, locally served HTMX
distribution where partial page updates improve navigation or job status. Keep uploads and downloads
on ordinary HTTP endpoints. Render the same page or fragment from one Go template and restore
keyboard focus after swaps. [HTMX documentation](https://htmx.org/docs/) ·
[Panel visual requirements](PRD.md#visual-and-interaction-requirements)

**Bun is the only JavaScript toolchain for the panel.** When dependency installation, asset bundling
or JavaScript tests are needed, pin Bun in development and CI, commit `bun.lock` alongside the panel
package manifest, use `bun install --frozen-lockfile` and run scripts with Bun. Verify the build
with Node.js, npm and npx absent. Go can embed a browser-ready vendored asset directly. Each binary
ships its CSS, JavaScript and copies of the canonical brand assets built from this checkout. The
panel can run on hosts without the optional Bun component.
[Existing LEMPer Bun support](../FEATURES.md#optional-services)

## Request and ownership boundaries

The Bash producer and Go consumer implement the first read-only contract. Its fixtures describe
both panel roles, resource grants, revocation and legacy root reconciliation.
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
    admin -.->|Planned operator socket| gateway[Local operation gateway]
    web -->|Delegated actions socket| gateway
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

For writes, stream with limits on request size, time and simultaneous uploads. Configure Nginx
request buffering for the upload route so request bodies stream to the worker. Stage new content and
trash in private, tenant-owned storage on the target filesystem outside the public webroot. Account
for both bytes and inodes. Serialize competing panel writes to a target, detect a changed editor
baseline and replace a completed file atomically. Preserve intended file permissions and clean up
partial transfers. Treat changes by PHP, SSH and FTP as concurrent external edits when defining save
semantics. [Quota behavior](../HOSTING.md)

### Admin and hosting-user service actions

The named administrator signs in with MFA at the separate admin origin. On `GET` or `HEAD /stack`
the unprivileged service resolves the operator's current local stack grant and reads its protected
companion. The root publisher inspects systemd, managed account filenames, site records and Nginx
registration under the core lock. The web service needs only the published observations. It displays the UTC observation time
alongside the component states and ownership gaps.
[Administrator observations](INVENTORY_V1.md#administrator-observations)

The first planned privileged action is single-site certificate renewal, followed by account
provisioning, plan assignment and selected service controls. Require MFA and recent
authentication for privileged admin changes.

Use a local gateway with separate operator and tenant sockets and check the connecting service
identity. Bind the actor to the authenticated session on the server. The tenant socket accepts
only delegated operations. For each job, resolve the opaque target ID, check its current owner,
operation grant and generation, then pass validated values to a fixed installed Bash adapter using
a controlled environment. Have the adapter recheck authority under the core lock before mutation.
Record a job ID and deduplicate retries. On
interruption, inspect core state before retrying. Use bounded execution, verify the result and
keep the authoritative audit outside either web service's write access. Return only job status
authorized for that actor. Private keys, mailbox passwords and raw command output stay out of
job records. Tenant file writes continue through the per-UID worker.
[Lifecycle and locking](../MODULE_DECOMPOSITION.md#component-contract)

The DNS core publishes a complete unsigned zone while a tenant edits individual record sets.
Add a privileged record-set reader and editor bound to an
operator-verified enrollment. It reads the committed revision, merges the permitted edit into a
complete candidate and uses the existing validate, plan and apply operations with the reviewed
base digest. Keep the candidate in private adapter storage. The browser supplies record values
and the reviewed revision. The adapter owns paths, SOA serial advancement and configured check
targets. An external-provider zone only offers planning and checks. Knot setup, transfer keys,
zone enrollment and recovery belong to the provider. [Core DNS workflow](../DNS.md)

## Release, upgrade and recovery

Build tagged `panel-vX.Y.Z` releases for Linux amd64 and arm64. Publish the binaries with a signed
checksum manifest. Pin the trusted signing key, tested panel release and supported
inventory/operation contract versions in the LEMPer component. Verify architecture, signature,
digest and compatibility before activation. The current core release builder ties its own tag to the
CLI version and archives committed source. Panel binary artifacts belong in their own release
workflow. [Core release builder](../../scripts/build_release.sh) ·
[Core release workflow](../../.github/workflows/release.yml)

On upgrade, back up SQLite consistently, install the new binary alongside the previous version, run
schema and contract checks and switch only after a successful health check. If a schema migration
prevents downgrading, restore the matching pre-upgrade panel database and invalidate restored
sessions and invitations before reopening access. Tenant files stay in place. Disabling the
component removes its listener and stops its workers. Removal acts only on panel-owned resources and
preserves account data. Exercise these paths through the [roadmap acceptance gates](ROADMAP.md).

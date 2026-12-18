# Panel inventory contract v1

Bash projects each subject's inventory from two private inputs. The installed
publisher verifies named accounts, marked sites, managed Laravel mounts and the local stack assignment before writing
role-scoped snapshots. The CLI and web services check a subject's current snapshot before
issuing or accepting panel credentials. Both dashboards and the file worker consume companion
documents from the same publication. [Account access and recovery](ACCOUNT_ACCESS.md)
[Bash producer](../../lib/services/panel/inventory.sh) · [Publisher](../../lib/services/panel/publication.sh) · [Go consumer](../../panel/internal/inventory/inventory.go) · [Shared fixtures](../../panel/internal/inventory/testdata/expected.json)

## Where authority comes from

An operator enrolls a named person as a hosting user or provider operator. Give each enrollment
and resource an opaque, persistent ID. Never recycle it. Keep the IDs separate from Unix logins,
UIDs, domains, paths and mailbox addresses, all of which can be reused. The named operator in the
fixture has a non-root Unix identity and an explicit stack-health grant. The role alone grants
nothing. Multiple sites may intentionally belong to one hosting UID. Distinct hosting subjects
sharing a UID require reconciliation before enrollment.

The private **enrollments** input records the approved login, UID and role and the owner, kind,
locator, allowed actions and generation of each resource. File resources also pin the approved
canonical directory. The independent **observations** input describes what the collector could
verify at the time of publication. Its subject and resource IDs must come from current lifecycle
bindings. Copying IDs from the enrollment file into observations would defeat reuse detection.

| Resource | Evidence required for a live collector |
|---|---|
| Account and quota | Reconcile the enrolled subject with the managed account incarnation and current Unix login/UID. Report quota availability only after checking the active assignment, UID, filesystem identity and live quota report. A missing or pending quota produces “unavailable”. [Quota implementation](../../lib/services/hosting/plans.sh) |
| Local stack | Require a verified operator identity, an independent binding for `kind=stack` and `key=localhost`, and an explicit `health.read` grant. The protected installation receipt establishes the local installation. |
| Site | Verify the marked site record, domain, configured document root, canonical directory and owner. A legacy vhost first needs reviewed adoption. Two sites for the same UID still require separate grants. [Site records](../../lib/runtime/site/state.sh) |
| App or custom directory | Read the app's own domain/mount, owner and approved root. Independently attest a custom root outside site directories. Withhold file actions on a root that equals or contains another recorded root. At worker startup also validate actual mounts, links and filesystem confinement. [App records](../../lib/runtime/site/apps.sh) |
| Mailbox and aliases | Bind the current mailbox incarnation to a hosting subject explicitly. Read mailbox addresses and alias-to-target pairs from one committed mail generation. Virtual mailboxes share the service UID. Only aliases currently targeting the granted mailbox appear, including cross-domain aliases. [Mail maps](../../lib/services/mail/store.sh) |
| Zone | Match the grant's incarnation and hosting identity to the operator's verified DNS access enrollment. For external DNS, use the enrolled check targets. For local Knot, also require the same active core zone incarnation and owner. [DNS enrollment](DNS_ACCESS.md) |

Existing Unix records cannot distinguish deleting and recreating an account with **both** the same
login and UID. The operator responsible for lifecycle attestations retires the binding on deletion
and issues a fresh subject ID on reenrollment. The same rule applies to a mailbox or site recreated
under its old name. When continuity is unknown, remove the binding pending review. Read private
records on the trusted side. Keep password maps, private profiles, DNS keys and directory paths out
of the published inventory.

## Publish on an installed host

The root-only entry point accepts no input paths or profile overrides. Prepare these JSON documents
in the root-controlled `/etc/lemper/panel` directory, using root-owned, single-link mode `0600` files.
Write new documents by atomic rename. Serialize edits and review of lifecycle state with LEMPer
operations and run the publisher after any change to enrollments, bindings, identities or sites.

| File | Contents |
|---|---|
| `/etc/lemper/panel/enrollments.json` | The v1 enrollments contract used by the offline projector. |
| `/etc/lemper/panel/current-bindings.json` | One object with `version: 1`, an `identities` array of `{subject, login, uid}` and a `resources` array of `{id, kind, key, owner}` with a canonical `root` for sites and apps. `subject`, `id` and `owner` refer to independently maintained lifecycle IDs. A site key is its recorded domain. An app key combines that domain and the registered mount, such as `example.com/shop`. |

A read-only custom storage binding uses `kind: "directory"`, a display name as its key,
the canonical root and decimal strings `dev` and `ino` from the operator's filesystem
attestation. File access requires a matching, disjoint read-only export under the hosting
UID. [Custom storage enrollment](MIGRATION.md#review-the-installed-accounts)

The operator maintains the bindings independently from enrollment and retires them before deleting,
recreating or reassigning resources. A site attestation still needs the explicit enrollment and
current evidence. Copying enrollments into `current-bindings.json` produces no independent evidence
of continuity. A missing document or an empty binding set yields no published snapshots.

```bash
sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
```

Under `/run/lemper/operation.lock`, the publisher first verifies the protected panel installation
receipt at `/etc/lemper/installed/panel` against the installed panel binary, units and Nginx
configuration. Removal clears that receipt, so retained enrollments and bindings cannot restore
snapshots. The publisher then checks both directions of the Linux login/UID mapping. For a site it
reads the root-owned `lemper-site-v1` record under
`/etc/lemper/sites`, checks that the owner matches that login, checks the current registered root
under `/etc/nginx/sites-available`, and matches the resolved directory and its numeric owner to the
attestation. A root-owned vhost selector can point directly to the same site's protected
`.ssl-conf` or `.nonssl-conf` file in that directory. A disabled but still registered site can
appear. Unregistered sites, legacy sites
without reviewed ownership metadata, unsafe roots and mismatched bindings are skipped. These checks
authorize enrolled site metadata. File actions additionally require a matching per-login export
and a complete check for overlapping site and application roots, including unenrolled records.
Conflicting or unverifiable roots withhold file actions. The runtime is displayed only when the
registered vhost agrees with the marked PHP runtime and pool owner. The publisher reports account
usage and hard limits only for a verified active quota assignment whose filesystem, UID and live
limits still agree. Otherwise the UI shows “Unavailable”. Operator quota is `inapplicable`.
The installed collector also publishes independently bound Laravel mounts and the local stack
overview. For managed mail it intersects enabled accounts with the root-owned
`mailbox-ids` table and the `incarnation` recorded in each mailbox binding. The
tenant mailbox view rereads alias targets from the selected core generation.
[Mailbox enrollment and revocation](MAILBOXES.md)

DNS access enrollment binds a verified zone to a named hosting subject and Unix
identity. The publisher intersects its root-owned descriptor with the pinned
`zone.read` grant. The DNS gateway rechecks that evidence on each request.
For Knot, it also checks the current core owner, active enrollment and core
incarnation. [DNS enrollment and verification](DNS_ACCESS.md)

Publication supports read-only custom directory grants whose independent binding pins the
device and inode and whose export passes the worker's scope checks. The root-only
`current/apps/<subject>.json` companion carries the approved app policy. The app gateway checks
it against the published grant, current private inputs and live host state on each request.
[App enrollment and runtime policy](WEB_APPS.md)

An enrolled site may carry `site.app.deploy` together with `site.read`. The application
gateway checks the live site and private binding when previewing or applying a deployment.
The file worker receives only file-related permissions and its existing site-read metadata.
[Deploy SnappyMail](WEB_APPS.md#deploy-snappymail)

An invocation revokes the previous tree before rechecking live state. Under the core lock it builds
the entire replacement privately and renames it into `/run/lemper-panel-inventory/current` in one
step. A failed refresh or a busy core lock leaves the previous tree unavailable. Removed subjects
and old role paths disappear with the previous tree. This directory is under `/run` so a reboot
requires fresh publication. The web service opens the current pathname for each authenticated
request. A change takes effect at the next check.

The output paths are `current/tenant/<subject>.json` for hosting subjects and
`current/admin/<subject>.json` for operators. Files are root-owned mode `0640` under root-owned role
directories traversable by `lemper-panel-tenant` or `lemper-panel-admin`, respectively. The role
groups are created by panel installation and must resolve to distinct GIDs. Each group can read
snapshots for its own origin. Each web service binds the session to a subject and checks that
subject against its own origin's inventory role. The operator invokes the publisher explicitly
after changes. It reads core state, writes its runtime snapshot store and uses the shared lock.

The tenant's `<subject>.dashboard.json` companion holds its subject, worker login and UID,
per-site ID, generation, runtime, and nullable account quota. The web service joins it to
explicit grants in the primary snapshot. The worker reads `current/workers/<uid>.json`,
root-owned mode `0640` with the hosting account's private primary GID. Shared groups retain
dashboard metadata and receive no worker manifest or file actions. That manifest binds the subject,
UID, site ID, generation and actions to decimal device/inode strings. Neither companion includes
the original filesystem paths. Both use companion version 1. Revoke and republish before
moving a root, modifying a mount or changing ownership.

### Writable site grants

A hosting site can request `files.write` alongside `site.read`, `files.list` and
`files.download`. All four actions, the independent site binding, the verified read export
and the verified write workspace are required. The publisher matches the public root by
device and inode, checks both sibling directories and mount topology against managed roots,
and validates any assigned hosting quota on that device. A missing write bind leaves a
separately verified read export usable.

For example, an enrollment resource can contain the following record. Its `root` is always
the registered public directory. Use the current generation for that site.

```json
{"id":"site-main","kind":"site","key":"customer.example","root":"/var/www/customer-site/public","owner":"customer-01","generation":4,"actions":["site.read","files.list","files.download","files.write"]}
```

For a writable site only, the worker's site entry gains `"workspace":{"ino":"1234","private_ino":"1236"}`
(example inode numbers). Its existing `dev` and `ino` still identify the public root. The
worker verifies all three identities on the same device and checks the current manifest again
before committing. Changing generation also retires access to that generation's trash.
[Provision and revoke write access](PACKAGING.md#give-a-customer-writable-file-access)

### TLS renewal grants

The optional top-level `tls_renewals` list binds an actor to a site ID and generation.
Publication writes root-only targets to `current/tls/tenant.<subject>.json` for a hosting
owner and `current/tls/<subject>.json` for an operator. Each row identifies the site,
domain, generation, owner, login, UID and root. Hosting grants require the same subject
in the current site ownership binding and a published `site.read` action. The gateway
rechecks the enrollment, bindings, host, and hosting snapshot on use.
[Configure TLS renewal](TLS_RENEWAL.md#grant-access)

### Administrator observations

For a granted operator, `current/admin/<subject>.dashboard.json` contains companion version 1,
the subject, the local stack ID, the grant generation, `observed_at` in UTC, and evidence lists.
The service reads it with the role directory and file protections described above, validates its
fields and joins it to this publication's explicit local `health.read` grant. The service
limits each input document to 2 MiB. An oversized or incomplete companion makes the overview
unavailable. If the publisher replaces the primary snapshot during the read, the service
discards the result.

| List | Published evidence |
|---|---|
| `catalog` | Every canonical Stack component ID, its installation evidence, LEMPer marker evidence, and references into `components`. Older publications can omit this list. |
| `components` | Unit or component name and observed state. A loaded inactive unit is `stopped`. Systemd can also report `active` or `failed`. A missing unit is `absent`. An inconclusive probe is `unknown`. A detected component without a service can be `installed`. |
| `accounts` | Managed logins from the names of core account records. The publisher checks their file metadata and live Unix identities. It never needs the passwords in those files. |
| `sites` | Domains from site records, Nginx registration or lifecycle claims, plus an ownership state and the verified Unix owner when available. |
| `security` | Optional firewall and listener evidence, published only with a separate `security.read` grant. It records the detected backend, LEMPer policy state, pending rollback state and deadline, listener inventory state, and at most 128 non-loopback TCP/UDP listeners. |

The optional `security` object is absent unless the same local stack grant includes both
`health.read` and `security.read`. Firewall state is evidence from `/etc/lemper/firewall` and
the live managed table; the panel does not edit unrelated tables. `listener_state` is `complete`
or `unavailable`, and an unavailable probe publishes no listener rows. Listener addresses and
ports describe observed sockets, not service health or provider-firewall reachability.
The separate `firewall.review` action permits a read-only SSH management-path review for the
same localhost stack. It requires `health.read`, `security.read` and `firewall.review`; the
review accepts at most 20 proposed TCP ports and reports current sshd ports, observed
non-loopback listeners, warnings, validation state, generation and a revision bound to the
publication. It does not edit nftables, UFW, systemd or configuration. The browser view keeps
apply hidden; confirmation and rollback remain host CLI operations.
The same action also permits a typed policy preview of up to 32 TCP/UDP rules with one port
and 1–8 IPv4/IPv6 CIDR sources each; the consumer normalizes each source to its canonical
network. It reports the candidate `table inet lemper`
ruleset, IPv4/IPv6 reachability, affected listeners and services, current sshd coverage and
warnings when the proposed policy drops a management port. A candidate rejected by `nft -c`
is refused; unavailable probes make the evidence incomplete. No firewall or unrelated table
is modified.

A separate `firewall.apply` action permits the local root-owned services gateway to apply one
exact reviewed typed policy. The request must match the published grant generation and the
review's `candidate_revision`, and the host rechecks current sshd coverage and `nft -c` before
changing only `table inet lemper`. Apply arms the two-minute rollback timer before mutation and
records a pending receipt. Confirmation remains a fresh host operation. The browser-facing
panel apply route stays disabled until the disposable-host recovery matrix passes.

The **Stack overview** is an inventory and health view. Installation and ownership come
from the published inventory; live health and boot state are probed separately by the
unprivileged web service and shown with their own check time. The overview always
includes Nginx, MariaDB, PHP-FPM discovery, Knot, Postfix and Dovecot. The catalog uses
the core registry to include optional components as well. Its installation state is
`installed`, `absent` or `unknown`. Ownership records `managed` when a LEMPer marker is
observed and `unmarked` otherwise. For PHP, a managed component means a marker was
observed for at least one instance. Each component row links to its console at
`/services/{component}/`; the console derives state-filtered actions from these
observations and the current grants. Each action independently verifies its own target.
The component observations include configured Memcached instances, the unit for
a single PostgreSQL `main` cluster, the installed OpenDKIM and submission author
filter units, and the two panel sockets.
A host with no local DNS or mail still gets explicit `absent` rows for those units.

`GET /api/v1/stack` returns only the authorized component rows, their observations,
inventory and live-check timestamps, status and **Manage** links. It does not include
accounts, sites, raw grants, operator identity or security observations. The HTML
overview also includes the accounts and sites sections; the refresh API does not.

A verified enrollment agrees with current identity and ownership evidence. **No panel enrollment**
means the core resource is observable without a current panel grant. **Unverified** flags
missing or conflicting evidence for review. The publisher withholds the owner of an unverified
site. These rows let an administrator find gaps without granting tenants access to those sites.
The timestamp describes the last publication. Unit state in the published companion describes
systemd's view at publication time; the overview and component console query live health and boot
state separately. DNS resolution, mail delivery and application readiness require their own probes.
[Operator setup](PACKAGING.md#give-an-administrator-read-only-stack-access)

## Wire format and decisions

Each JSON document contains `version` (integer 1), `subject`, `role` (`hosting` or `operator`),
`quota` (`available`, `unavailable` or operator-only `inapplicable`) and `grants`. A grant carries
`id`, `kind`, display `name`, a positive 32-bit `generation` and an explicit, nonempty `actions`
array. Only mailbox grants include `aliases`, which can be empty. IDs start with a lowercase
ASCII letter and contain up to 64 lowercase letters, digits, underscores or hyphens. Display names
are labels. The consumer resolves by ID.

| Kind | v1 actions |
|---|---|
| stack (operator only) | `health.read`, `security.read`, `firewall.review`, `firewall.apply`, `service.nginx.reload`, `service.dns.start`, `service.dns.stop`, `service.dns.restart`, `service.dns.reload`, `service.dns.enable`, `service.dns.disable`, `service.redis.start`, `service.redis.restart`, `service.valkey.start`, `service.valkey.restart`, `service.memcached-memcache.start`, `service.memcached-memcache.restart`, `service.memcached-www-data.start`, `service.memcached-www-data.restart`, `service.mariadb.start`, `service.mariadb.restart`, `service.postgres.start`, `service.postgres.restart`, `service.mongodb.start`, `service.mongodb.restart`, `service.pureftpd.start`, `service.pureftpd.restart`, `service.vsftpd.start`, `service.vsftpd.restart`, `service.postfix.start`, `service.postfix.restart`, `service.dovecot.start`, `service.dovecot.restart`, `service.opendkim.start`, `service.opendkim.restart`, `service.lemper-mail-author.start`, `service.lemper-mail-author.restart`, `service.fail2ban.start`, `service.fail2ban.reload`, `service.fail2ban.install`, `service.fail2ban.update`, `service.crowdsec.install`, `service.crowdsec.update`, `service.crowdsec.remove`, `service.crowdsec.start`, `service.crowdsec.restart`, `service.crowdsec.reload`, `service.crowdsec.enable`, `service.crowdsec.disable`, `service.monit.start`, `service.monit.restart`, `service.monit.install`, `service.monit.update`, `service.redis.stop`, `service.valkey.stop`, `service.mariadb.stop`, `service.mongodb.stop`, `service.memcached-memcache.stop`, `service.memcached-www-data.stop`, `service.pureftpd.stop`, `service.vsftpd.stop`, `service.postfix.stop`, `service.dovecot.stop`, `service.opendkim.stop`, `service.lemper-mail-author.stop`, `service.crowdsec.stop`, `service.monit.stop`, `service.fail2ban.stop`, and `service.php82.*` through `service.php85.*` with an explicit `start`, `stop`, `restart`, `enable` or `disable` suffix. Service and security actions require `health.read` and a localhost stack. `firewall.review` also requires `security.read`; `firewall.apply` additionally requires `firewall.review`, and service actions require a supported locally managed instance where applicable. |
| site | `site.read`, `site.database.read`, `site.database.create`, `site.database.rotate`, `site.database.delete`, `site.database.login.delete`, `site.database.export`, `site.database.download`, `site.database.restore`, `site.backup.read`, `site.backup.restore`, `files.list`, `files.download`, `files.write` |
| app | `app.read`, `app.runtime.switch`, `files.list`, `files.download` |
| directory | `files.list`, `files.download` |
| mailbox | `mailbox.read`, `mailbox.password.rotate` (requires read and a bound 32-hex-digit incarnation) |
| zone | `zone.read` requires a bound 32-hex-digit incarnation for installed access. `zone.edit` additionally requires `zone.read`, an active local Knot enrollment and matching published and current edit grants. |

A request succeeds only when its authenticated subject, origin role, resource ID, requested action
and expected generation match the current snapshot. Parentage, equal UIDs and matching domain names
convey no additional access. An empty action set in enrollments revokes the grant and removes it
from the wire document. Increment the generation for changes to ownership, actions or protected
bindings. Preserve the counter across revocation and regrant. Allocate a new ID before exhaustion.

Database and backup status each require `site.read` and their own site action.
The tenant dashboard companion can include a `database` name and a `backup`
object with `backed_up_at` and `verified_at` in Unix seconds. An authorized field
with unavailable evidence is null. The publisher omits each field for sites
without its grant. [Grant status access](PACKAGING.md#show-database-and-backup-status-for-a-site)

The backup object can also include `restorable: true` and a `recovery_points`
array when the private receipt records verified Restic snapshots. Each recovery
point contains `snapshot`, `backed_up_at` and `verified_at`; the list is bounded
to eight unique snapshots, newest first, and its first entry matches the
site-level times. Version 3 receipts carry the list, version 2 receipts expose
their single snapshot as one recovery point, and version 1 receipts remain
timestamp-only and are never offered for restore.
`site.backup.restore` requires `site.read` and `site.backup.read` on the same
site. The tenant application gateway rechecks the current subject snapshot,
site binding, generation, action and selected snapshot before copying that site
root into root-protected staging. It checks the account's live hard quota before
extraction, verifies the staged tree against the snapshot manifest, and records a
private replay receipt. A restore never changes live files and is not an
implicit promotion.

`site.database.create` also requires `site.read`. It admits database catalog and
creation requests through the tenant application gateway, not a direct MariaDB
connection. The gateway rechecks the current subject snapshot, site binding,
generation and action before each request. Creation remains subject to the
account's plan capacity. The tenant catalog contains only granted sites and the
account's recorded database or login claims; it never contains passwords. A
private root receipt holds the one-time password for an idempotent retry.
`site.database.rotate` also requires `site.read` and an active account-owned
login claim. It replaces that login's password without changing capacity,
grants or database names. Catalog and usage responses expose neither the old
nor the new password.
`site.database.delete` also requires `site.read`. It deletes one active schema
only when a panel-managed claim names the same account, UID and schema. The
catalog marks only those claims as managed. A schema also referenced by a
registered site `DATABASE` record is refused. Deletion does not remove logins,
grants, backups or site ownership metadata; stale schema grants continue to
block reuse of the name. A private receipt makes an interrupted drop retryable.
[Tenant database creation](PACKAGING.md#create-a-database-within-a-site-grant)
[Tenant database deletion](PACKAGING.md#delete-a-panel-managed-database)
`site.database.login.delete` also requires `site.read`. It removes one active
panel-managed login only when none of its schema, table, column or routine
grants targets a live schema and it holds no global privilege beyond `USAGE`.
A site-bound legacy login is refused. The live catalog and active claim are
rechecked before `DROP USER`, and a private receipt makes an interrupted drop
retryable.
[Tenant database login deletion](PACKAGING.md#delete-a-panel-managed-database-login)
`site.database.export` also requires `site.read`. It stages one active
panel-managed schema as a gzip SQL archive under root-private
`/var/lib/lemper-panel-exports/<installation>/<request-id>/`. The adapter
rechecks the current site binding, account claim and live schema before the
single-transaction dump, publishes atomically with mode `0600` under `0700`
directories and returns only the relative path, SHA-256 digest and byte count.
It consumes no plan capacity and changes no schema, login, grant, backup or
site ownership record. A private receipt makes an interrupted export retryable;
an applied receipt is replayed only while the staged file still matches its
recorded digest and size. Download and isolated restore have their own grants
below; promotion requires a separate reviewed operator action.
[Tenant database export](PACKAGING.md#export-a-panel-managed-database)
`site.database.download` also requires `site.read`. It streams one applied
export receipt after rechecking the current site binding and generation and
verifying the archive's root ownership, `0600` mode, size and SHA-256 digest.
The request carries no path. Download consumes no capacity, changes no schema,
login, grant, backup or site ownership record and remains available after the
managed schema is deleted while the site grant stays current. A pending
receipt, changed generation, missing archive or digest mismatch is denied.
[Tenant database download](PACKAGING.md#download-a-staged-database-export)
`site.database.restore` also requires `site.read`. It rebuilds one applied
export into `lemper_restore_<request-id>`, a new panel-managed schema with no
login or site binding. The adapter rechecks the current site binding and
generation, requires an applied receipt and re-verifies the archive's root
ownership, `0600` mode, size and SHA-256 digest. It rewrites the dump's
`CREATE DATABASE` and `USE` statements, imports with local infile disabled and
records a private replay receipt with the table count. The source schema may
already be deleted. The copy consumes one database slot, changes no source
schema or live data and can be removed with `site.database.delete`. A failed
import remains retryable under the same request ID.
[Tenant database restore](PACKAGING.md#restore-a-database-export-to-an-isolated-schema)

On reassignment, revoke first, retire outstanding work, verify the new owner and root, then publish
a fresh grant. Consumers must verify the current snapshot on every request and before committing
queued work. A missing snapshot, unverified subject or unsupported format must deny access.

## Legacy file-manager reconciliation

Work from a protected backup of the installed file-manager configuration. Extract only the login
and directory mappings as inert data. Resolve each against the installation's configured storage
root. An operator independently confirms the login-to-subject association and canonical directory
ownership, including for custom storage. Keep unresolved entries in the review list. Never execute
legacy PHP or import password hashes to obtain a mapping. [Legacy installer](../../lib/services/tools/install.sh)

The Bash review function returns a match only for an exact, unambiguous root already granted for
file listing to the verified subject. A match is evidence for a migration review. It creates no
grant or invitation. The example covers a site root, a custom directory with a space in its path,
another tenant's app, an orphan login and shared storage. Use fresh invitations when migrating.
[Sample directory map](../../panel/internal/inventory/testdata/legacy.json) · [Expected review report](../../panel/internal/inventory/testdata/legacy-expected.json)

On installed hosts, `lemperctl panel migration review` builds that projection from the
protected legacy configuration, then checks the current tenant and worker publications.
The operator records each owner's confirmation against the current account revision
and grant. [Cohort migration and cutover](MIGRATION.md)

## Exercise the contract

From the repository root with Bash 5+, jq and Bats, use the public fixtures below. For Go, CI
uses the exact version declared in the [panel module](../../panel/go.mod). Use that version to
reproduce CI locally.

```bash
source lib/services/panel/inventory.sh
fixtures=panel/internal/inventory/testdata
lemper_panel_inventory "$fixtures/enrollments.json" "$fixtures/observed.json" person-03
lemper_panel_review_legacy "$fixtures/enrollments.json" "$fixtures/observed.json" "$fixtures/legacy.json"
bats tests/unit/panel_inventory.bats
# Run the publisher fixtures as root in disposable Linux.
bats tests/unit/panel_publication.bats
(cd panel && go test -race ./...)
```

The expected documents are maintained independently of the producer. One Go integration test also
renders fresh Bash output, changes an enrollment, and checks that the old download is denied
while the current metadata grant remains usable.

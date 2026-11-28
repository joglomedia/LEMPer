# Panel inventory contract v1

**Implemented for offline projection and installed site metadata publication.** Bash projects one
subject's read-only inventory from two private inputs. The installed publisher rechecks named
accounts and marked sites before writing role-scoped snapshots. The CLI and web services check a
subject's current snapshot before issuing or accepting panel credentials. Resource dashboards
and file serving are planned. [Account access and recovery](ACCOUNT_ACCESS.md)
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
| Site | Verify the marked site record, domain, configured document root, canonical directory and owner. A legacy vhost first needs reviewed adoption. Two sites for the same UID still require separate grants. [Site records](../../lib/runtime/site/state.sh) |
| App or custom directory | Read the app's own domain/mount, owner and approved root. Independently attest a custom root outside site directories. Withhold file actions on a root that equals or contains another recorded root. At worker startup also validate actual mounts, links and filesystem confinement. [App records](../../lib/runtime/site/apps.sh) |
| Mailbox and aliases | Bind the current mailbox incarnation to a hosting subject explicitly. Read mailbox addresses and alias-to-target pairs from one committed mail generation. Virtual mailboxes share the service UID. Only aliases currently targeting the granted mailbox appear, including cross-domain aliases. [Mail maps](../../lib/services/mail/store.sh) |
| Zone | Require a verified domain-control enrollment and match the current Knot zone owner to the hosting subject. Omit retired, external and unenrolled zones from local zone grants. Owning a site or mailbox at that domain is insufficient. [DNS enrollment](../DNS.md#enroll-and-publish-a-customer-zone) |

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
| `/etc/lemper/panel/current-bindings.json` | One object with `version: 1`, an `identities` array of `{subject, login, uid}` and a `resources` array of `{id, kind, key, owner}` with a canonical `root` for sites. `subject`, `id` and `owner` refer to independently maintained lifecycle IDs. `key` is the exact recorded domain for a site. The binding source attests the current account incarnation and site incarnation with its owner and root. |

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
authorize `site.read` metadata only. The installed collector omits all file actions pending a
complete inventory of marked site and app roots, including unenrolled roots, and worker confinement
checks. Stack health, app, directory, mailbox and zone grants are omitted. Hosting quota is always
`unavailable` and operator quota is `inapplicable`.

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

## Wire format and decisions

Each JSON document contains `version` (integer 1), `subject`, `role` (`hosting` or `operator`),
`quota` (`available`, `unavailable` or operator-only `inapplicable`) and `grants`. A grant carries
`id`, `kind`, display `name`, a positive 32-bit `generation` and an explicit, nonempty `actions`
array. Only mailbox grants include `aliases`, which can be empty. IDs start with a lowercase
ASCII letter and contain up to 64 lowercase letters, digits, underscores or hyphens. Display names
are labels. The consumer resolves by ID.

| Kind | v1 actions |
|---|---|
| stack (operator only) | `health.read` |
| site | `site.read`, `files.list`, `files.download` |
| app | `app.read`, `files.list`, `files.download` |
| directory | `files.list`, `files.download` |
| mailbox | `mailbox.read` |
| zone | `zone.read` |

A request succeeds only when its authenticated subject, origin role, resource ID, requested action
and expected generation match the current snapshot. Parentage, equal UIDs and matching domain names
convey no additional access. An empty action set in enrollments revokes the grant and removes it
from the wire document. Increment the generation for changes to ownership, actions or protected
bindings. Preserve the counter across revocation and regrant. Allocate a new ID before exhaustion.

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

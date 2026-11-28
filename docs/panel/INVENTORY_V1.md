# Panel inventory contract v1

**Implemented for offline projection and authorization.** Bash projects one subject's read-only
inventory from two private inputs. Go parses the result and resolves a specific action against it.
The examples are synthetic. The installed stack does not yet collect these inputs, publish
snapshots, create sessions or serve files. Those are integration points for the pilot.
[Bash producer](../../lib/services/panel/inventory.sh) · [Go consumer](../../panel/internal/inventory/inventory.go) · [Shared fixtures](../../panel/internal/inventory/testdata/expected.json)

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

Existing Unix records alone cannot distinguish deleting and recreating an account with **both**
the same login and UID. The live publisher must invalidate its binding on deletion and issue a
fresh subject ID on reenrollment. The same rule applies to a mailbox or site recreated under its
old name. If lifecycle continuity cannot be established, withhold the observation pending review.
Read private records only on the trusted side. Never copy password maps, private profiles, DNS
keys or directory paths into a web-readable inventory.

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
a fresh grant. Recheck on every request and before committing queued work. The publisher must take
one consistent observation under the core lock and replace snapshots atomically. A failed refresh,
unverified subject or unsupported format must invalidate access, including access through cached
snapshots. These publication and worker checks belong in tasks 02–04.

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
(cd panel && go test -race ./...)
```

The expected documents are maintained independently of the producer. One Go integration test also
renders fresh Bash output, changes an enrollment, and checks that the old download is denied
while the current metadata grant remains usable.

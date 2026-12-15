# Database management and diagnostics

Use `lemperctl db` for MySQL/MariaDB operations. `lemper-cli` remains an alias.
The following behavior is implemented in the v4 working tree.

## Provision managed databases

Use the provider CLI to create local MariaDB resources bound to a Linux hosting
account. Supply an explicit lowercase schema name and use a protected password
file for the login. Omit `--dbuser` when creating a schema without an initial
grant. The optional grant requires an existing, confirmed login for the same
hosting account and applies to the exact schema.

```bash
sudo lemperctl db account create --hosting-user=customer --dbuser=customer_app \
  --dbpass-file=/root/customer-app.pass
sudo lemperctl db create --hosting-user=customer --dbname=customer_app --dbuser=customer_app
sudo lemperctl hosting db-usage customer
```

WordPress and Laravel-family site installers reserve both resources before
creating either one when the runtime account has a hosting plan. The provider
panel can configure the limits and review assignments. Tenant database views
show assigned site metadata. Provider-level SQL, unmanaged CLI operations,
and remote servers are outside the plan's ownership and accounting.

After an interrupted managed creation, check both names and any grants in
MariaDB before confirming the records. The CLI can retry a reserved name
when the object is still absent. If a partially created object is present,
the provider must reconcile it before retrying. Dropping a confirmed object
frees its slot. Use `hosting release-db` and review any remaining grants
before reusing that managed name.
[Plan limits and reservation commands](HOSTING.md#limit-managed-databases-and-database-users)

### Let a hosting user create a database in the panel

Add `site.database.create` to an enrolled site's existing `actions`, keep
`site.read`, advance its generation and publish the inventory. The grant is
limited to the site and account in that enrollment. A hosting user
then opens **Databases**, chooses a granted site, and enters a lowercase schema
name plus a login name. The form never accepts a password.

The panel generates a 32-character alphanumeric password on the host, reserves
one schema slot and one database-user slot through the same plan-capacity path
as the CLI, and creates the pair with the installed MariaDB root credential.
The password is returned once in the creation result. It is not part of the
inventory snapshot, catalog listing or browser storage. Store it in the
application configuration immediately; a catalog refresh does not show it
again. The created names are owned by the hosting account but are not written
into the site's `DATABASE` ownership record. Configure and verify the
application binding separately.

A root-private replay receipt under
`/var/lib/lemper-panel-apps/database/INSTALLATION/REQUEST_ID.json` records the
request, generated password and pending or applied state. Retrying the same
request ID returns the recorded password without reserving another slot. The
panel creates a pending receipt after the capacity check but before any SQL
mutation. If either requested SQL object already exists, or an interrupted
attempt left a partial object, creation fails closed with a conflict. Give the
request ID shown in the browser to the operator, inspect the live objects and
reservations with `lemperctl hosting db-usage USER`, then confirm or release
each record as described above. This creation slice does not delete databases
or run arbitrary SQL. Credential rotation is the separate action below.
[Site grant and browser workflow](panel/PACKAGING.md#create-a-database-within-a-site-grant)

### Rotate a panel-managed database login

Add `site.database.rotate` to an enrolled site's existing `actions`, keep
`site.read`, advance its generation and publish the inventory. The account must
already own an active database-login claim. A hosting user opens **Databases**,
chooses a granted site and selects that login.

The panel generates a new 32-character alphanumeric password on the host and
records a root-private pending receipt before issuing `ALTER USER`. It verifies
the new credential through the local MariaDB socket, then returns the password
once. The previous password stops working when the alteration succeeds. A
shared login changes access for every database that uses it, so update each
application immediately.

If the probe, response or receipt update fails after the alteration, retry the
same request ID. The pending receipt reapplies the same password and confirms
it without generating another credential. A successful replay returns the
recorded password until a different request ID rotates the login again. The
catalog continues to show only login names and claim states. Rotation does not
change database names, grants, reservations or plan capacity, and it cannot
address `root`, `lemper` or a login the account does not actively own.

### Delete a panel-managed database

Add `site.database.delete` to an enrolled site's existing `actions`, keep
`site.read`, advance its generation and publish the inventory. The account must
already own an active database claim created through the panel or the managed
provisioning CLI. A hosting user opens **Databases**, chooses a granted site,
selects a database marked **panel-managed** and confirms the permanent removal.

The panel records a root-private pending receipt before `DROP DATABASE`, then
rechecks the site binding, active claim and live MariaDB catalog. It drops only
the exact schema and releases the claim only after the catalog confirms the
schema is gone. Retrying the same request ID resumes an interrupted drop; an
applied receipt returns the same result.

Deletion refuses a schema that a registered site still records as its
`DATABASE`, or that has no matching active panel-managed claim. It does not
delete the database login, revoke grants, remove backups or edit site ownership
metadata. MariaDB may retain schema grants after the drop, so the creation path
continues to reject reuse of that name until an operator reviews the grants.
This action never runs arbitrary SQL and cannot address another account's
objects. [Grant and browser workflow](panel/PACKAGING.md#delete-a-panel-managed-database)

### Delete a panel-managed database login

Add `site.database.login.delete` alongside `site.read` on the enrolled site,
advance its generation and publish the inventory. The account must own an
active panel-managed login claim. A hosting user opens **Databases**, chooses a
granted site, selects a login marked **panel-managed** and confirms the
permanent removal.

The panel records a root-private pending receipt, rechecks the current site
binding and active claim, and asks MariaDB for every schema-level, table-level,
column-level or routine-level grant held by that login. Deletion is refused
unless none of those grants targets a schema that still exists. Global
privileges beyond `USAGE` are also refused. This keeps the action to cleanup of
an unused managed login instead of silently breaking a site's database access.

Only then does the panel run `DROP USER 'login'@'localhost'`, confirm the login
is absent from the live catalog and release the claim. An interrupted drop can
be retried with the same request ID. Grants that remain for already-dropped
schemas are removed with the account. Databases, backups and site ownership
metadata are unchanged, and the action cannot address `root`, `lemper` or a
login the account does not actively own.
[Grant and browser workflow](panel/PACKAGING.md#delete-a-panel-managed-database-login)

### Export a panel-managed database

Add `site.database.export` alongside `site.read` on the enrolled site, advance
its generation and publish the inventory. The account must own an active
panel-managed database claim. A hosting user opens **Databases**, chooses a
granted site and selects a database marked **panel-managed**.

The panel records a root-private pending receipt, rechecks the current site
binding, active claim and live MariaDB schema, then streams
`mariadb-dump --single-transaction --databases` through the local root socket.
The gzip archive is published atomically under
`/var/lib/lemper-panel-exports/INSTALLATION/REQUEST_ID/database.sql.gz`, with
root-owned directories at mode `0700` and the archive at mode `0600`. The
response returns the relative staging path, SHA-256 digest and byte count. It
does not expose an absolute host path, archive contents or a browser download
link.

Export consumes no plan capacity and changes no schema, login, grant, backup or
site ownership record. Because the dump uses a consistent single transaction,
live writes continue while the archive is produced. A failed or interrupted
attempt stays pending; retry the same request ID. An applied receipt replays
only while the staged file still matches its recorded digest and size; a
tampered or missing staging tree is discarded and exported again. A changed
claim, site binding or live schema fails closed. Protected handoff remains a
separate reviewed operator action; download and isolated restore have their own
grants below. Promoting an applied archive over the live schema is a separate
root action described in
[database promotion](DATA_BACKUP.md#promote-a-managed-database-archive-over-live-data);
site-file promotion stays independent in
[site backup recovery](DATA_BACKUP.md#promote-a-verified-site-restore-over-live-files).
[Grant and browser workflow](panel/PACKAGING.md#export-a-panel-managed-database)

**Databases** lists the newest bounded set of applied exports whose private
archive still matches its receipt and whose site grant remains current. Each
recovery point carries its own site, database, request ID, digest and size and
marks download and isolated restore independently. A tampered or missing
archive, changed generation or revoked grant removes it from the list, and the
catalog exposes no host path or archive content. The same view reports the live
size of each database when the local MariaDB catalog responds; a stopped or
unavailable service leaves the size unknown without hiding the resource list.

Add `site.database.download` alongside `site.read` when the same hosting user
may retrieve an archive that an earlier export staged. The form is bound to
the export request ID, site, generation and database; it accepts no filename
or path. The root gateway rechecks the current site binding and generation,
requires an applied receipt and re-verifies the staged file's ownership, mode,
size and SHA-256 digest before streaming it as a gzip attachment. The browser
receives no absolute host path, and the transfer changes no schema, login,
grant, backup or plan capacity.

Download reads the recorded archive rather than the live schema, so it remains
available after the managed database is deleted while the site binding and
download grant stay current. A pending receipt, revoked grant, changed
generation, missing archive or digest mismatch fails closed. Retry the same
request ID after an interrupted transfer.
[Download and browser workflow](panel/PACKAGING.md#download-a-staged-database-export)

Add `site.database.restore` alongside `site.read` when the same hosting user may
rebuild an applied archive into an isolated schema. The form is bound to the
export request ID, site, generation and database; it accepts no filename or
path. The root gateway rechecks the current site binding and generation,
requires an applied export receipt and re-verifies the archive's root ownership,
mode, size and SHA-256 digest. It recreates `lemper_restore_REQUEST_ID` as a
panel-managed schema with no login or site binding, rewrites the dump's
`CREATE DATABASE` and `USE` statements to that target and counts the imported
tables. The source schema may already be deleted.

Restore consumes one database-plan slot and changes no source schema or live
data. A failed import remains retryable under the same request ID and leaves the
isolated target pending; a genuine claim or target conflict fails closed.
Remove the isolated schema later with the existing `site.database.delete`
grant.
[Restore and browser workflow](panel/PACKAGING.md#restore-a-database-export-to-an-isolated-schema)

### Promote a staged database archive over a live schema

Root reviews the applied export and current claim, then promotes it separately:

```bash
sudo lemperctl panel promote-database site-bakery EXPORT_REQUEST_ID
sudo lemperctl panel promote-database site-bakery EXPORT_REQUEST_ID --confirm
```

The first command only previews the site, database, archive and rollback path.
Confirmation requires the current site generation and an active managed
database claim. It re-verifies the archive's root ownership, `0600` mode, size
and SHA-256 digest, then dumps the live schema to
`/var/lib/lemper-panel-promotions/database/<installation>/<request-id>/previous/database.sql.gz`
before replacing it. The replacement drops and recreates the live schema and
imports the reviewed archive with local infile disabled. The command records
the imported table count in a root-private receipt under
`/var/lib/lemper-panel-promotions/database/<installation>/promote-<request-id>.json`.

The cutover is blocking: applications using the schema may see errors while it
runs. A failed import restores the previous dump and leaves the receipt pending
for the same request ID. An applied replay checks the live table count against
the receipt and does not require a second promotion. The action does not change
the database login, database-level grants, site binding or plan capacity, but
review table-level grants and any routines or events that the export did not
capture before confirming.

## SQL backups and restoration

Owned sites also support domain shortcuts:

```bash
sudo lemperctl db backup example.com
sudo lemperctl db restore example.com /var/backups/lemper/ARCHIVE.sql.gz
sudo lemperctl db backup-schedule example.com --dbschedule='0 2 * * *'
```

The domain must have a LEMPer ownership record with a database. Missing or
conflicting legacy mappings fail; reconcile ownership or use the explicit DB
flags below. The shortcut never guesses a name or reads an application's `.env`.

Operators can grant a hosting customer read access to their site's assigned
database name in the panel. Where the ownership records conflict, the dashboard
shows **Unavailable**. [Panel database status](panel/PACKAGING.md#show-database-and-backup-status-for-a-site)

```bash
sudo lemperctl db backup --dbname=appdb
sudo lemperctl db backup --dbname=appdb --dbfile=/var/backups/lemper/sql
sudo lemperctl db export --dbname=appdb --dbfile=/var/backups/lemper/appdb.sql
sudo lemperctl db restore --dbname=appdb --dbfile=/var/backups/lemper/sql/ARCHIVE.sql.gz
sudo lemperctl db import --dbname=appdb --dbfile=/var/backups/lemper/appdb.sql
```

`backup` creates a timestamped gzip SQL dump, with a unique suffix to avoid
same-second collisions. `export` writes plain SQL. Dumps use a transaction
snapshot for transactional tables, publish atomically with mode `0600`, and
report failure without publishing an incomplete file. Nontransactional tables
need a separate consistency strategy if applications continue writing to them.
The backup directory and its existing ancestors must be owned by root and
must not be writable by other accounts. Root-owned sticky `/tmp` and `/var/tmp`
are allowed as ancestors of protected fixture directories. Symlink directories
and output targets are rejected. Do not use a website user's writable directory
as a root backup destination.

`restore` and `import` require an existing database and a readable regular file.
They check compressed input before running SQL, disable local-file loading and
interactive client commands, and propagate decompression/client failures.
Restoration can overwrite database data; use a verified backup and the intended
target. Inspect unfamiliar SQL files before restoring them.

Database identifiers, prefixes and collations use ASCII letters/underscores
followed by letters/digits/underscores, with at most 64 characters. Account names
allow letters/digits/underscores followed by letters/digits/underscores/dots/
hyphens, up to 32 characters. Ports must be between 1 and 65535. Arbitrary
`--extra-args` variable assignment is rejected; the legacy account fields
`dbuser2`, `dbhost2`, `dbpass2`, and `dbrootpass` remain accepted.

Default `localhost:3306` connections retain Unix-socket authentication.
Use `--dbhost=127.0.0.1` for TCP or specify a remote host/custom port.

## Passwords and scheduling

Use a root-owned password file with mode `0600`, or `LEMPER_DB_PASSWORD` in a
protected process environment. `--dbpass` is retained for compatibility but
appears in the caller's process arguments. Do not place secrets in shell history.

```bash
sudo lemperctl db account create --dbuser=appuser --dbpass-file=/root/app-db.pass
sudo lemperctl db account passwd --dbuser=appuser --dbpass-file=/root/new-db.pass
sudo lemperctl db backup-schedule --dbname=appdb --dbschedule='0 2 * * *'
sudo lemperctl db backup-schedule --dbname=appdb --dbuser=appuser \
  --dbpass-file=/root/app-db.pass --dbfile=/var/backups/lemper/sql \
  --dbschedule='*/15 2-4 * * 1,5'
```

Passwords must be single-line values. Password changes accept the new value through the same protected file interface;
quotes and backslashes remain literal password data. Scheduled backups accept
five numeric cron fields with wildcards, lists, ranges and positive steps.
Names, shell fragments and `%` separators are rejected. Scheduled output paths
must be absolute and contain only letters/digits/underscores/dots/slashes/hyphens.

A repeat schedule replaces only the entry for that exact database and preserves
other jobs. Generated commands use `lemperctl`, retain host/port/output settings,
and store explicit credentials under `/etc/lemper/backup-credentials/` with
mode `0600`. Root backups without an explicit password use the configured root
credential or local socket authentication. Changing a schedule does not prune
old unmanaged dumps. Use `db prune` or opt into managed SQL retention as below.

`--dry-run` validates inputs without creating backup directories, replacing
exports, restoring SQL, or writing credentials/crontabs. Configuration backups
from `lemperctl backup` are a separate feature and exclude database data.

## Site diagnostics

```bash
sudo lemperctl site show example.com --app
sudo lemperctl site show example.com --json
```

Text metadata and JSON redact database/admin passwords and include only known
public metadata fields. `--json` implies `--all` and returns one JSON object;
`-j` remains equivalent. Malformed metadata fails without printing secret-bearing
parse errors. Root access is still required. For deliberate credential recovery,
read the root-only `/etc/lemper/vhost.d/DOMAIN.conf` file in a private terminal;
diagnostic commands do not disclose those values.

## APT repository migration

PHP/Sury, the PHP and optional OpenSwoole PPAs, and MariaDB use repository-specific
`Signed-By` keyrings. PPA fingerprints require exactly the expected primary key; the MariaDB keyring retains
upstream checksum verification. The installer does not execute a downloaded
MariaDB setup helper. The retained bundled helper also emits scoped source lines.
Existing PHP/MariaDB repository selections are preserved and scoped in place.

Changed `.list`/`.sources` files retain a `.lemper-before-key-scope` backup.
Mixed-repository deb822 `URIs` stanzas must be split before assigning a key.
Dedicated legacy key files are retired only when all fingerprints belong to the
scoped keyring and no active source still references the filename. Shared and
unrelated keyrings are preserved for explicit review. Migration errors stop
installation; failed key downloads do not replace an existing key.

## SQL retention

```bash
sudo lemperctl db backup --dbname=appdb --keep=7
sudo lemperctl db prune --dbname=appdb --dbfile=/var/backups/lemper --keep=7
```

`SQL_BACKUP_KEEP=0` defaults to no automatic rotation. Set a positive count in
configuration or pass `--keep` when backing up to prune after a successful dump.
New gzip dumps receive a root-only SHA256 sidecar. Pruning checks ownership,
filename shape, checksum and gzip validity, then keeps the newest successful
archives for that exact database. Same-second dumps use file timestamps to break
ties. Other databases, plain SQL exports, symlinks, corrupt dumps and unmanaged
legacy archives are preserved. Use `--dry-run` to review deletion selections.

## MariaDB backup-account provisioning

The MariaDB installer reconciles a dedicated local backup account on initial
installation and when the server is already present. `MARIABACKUP_USER` and
`MARIABACKUP_PASS` are the canonical settings. Legacy
`MARIABACKUP_USERNAME`/`MARIABACKUP_PASSWORD` are accepted, then cleared when the
canonical settings are saved. The template user `lemperdb` yields to a supplied
legacy name; conflicting explicit names/passwords are rejected. `root` cannot
be used as the backup account.

A new account gets a generated password when none is supplied. An existing
account requires working supplied credentials or credentials recovered from its
legacy backup configuration; provisioning verifies authentication and preserves
its password. It repairs a missing drop-in and grants the backup permissions.
Configured credentials, including quotes and backslashes, remain literal data.
Passwords must be single-line values without control characters. Dotenv loading
and schema validation remove one matching outer quote pair and preserve inner
quotes. The shared writer adds an outer wrapper when required to preserve actual
quote characters through repeated profile updates/merges.

The installer writes `/etc/mysql/mariadb.conf.d/50-mariabackup.cnf` and the
updated LEMPer profile atomically with mode `0600`, preserving profile encryption
and unrelated settings. Previous files have protected `.pre-backup.*`,
`.pre-root.*` or `.pre-inline.*` recovery copies. Known legacy inline credentials
are moved into `.lemper-inline-mariabackup.cnf` with mode `0600`; `my.cnf` includes
that file at the original position so intervening tuning keeps its precedence.
The include and canonical drop-in are synchronized. Other groups and distribution
symlinks are preserved. Inline migration precedes database authentication, and
trusted legacy drop-ins are made private even when later authentication fails.
Custom inline backup tuning needs explicit reconciliation rather than silent removal.

Legacy option recovery uses a Python 3 guard and MariaDB's native option parser.
The installer supplies Python 3 when needed. Untrusted includes and encoded
control characters are rejected before recovery can truncate or reinterpret them.

Root credentials are saved privately before bootstrap SQL changes. RNG and
profile-write failures stop installation. Backup credentials are saved before
account/grant mutations so a failed operation can
be retried without losing a newly generated password. No existing account is
reset or dropped. Failures return a nonzero status; dry-run creates no files,
queries, accounts or grants. Native MariaDB backup/prepare is validated separately
from the managed logical SQL backup/restore commands above.

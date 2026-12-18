# Encrypted application and mail backups

Restic is the optional data-backup backend. It is separate from SQL dumps and
`lemperctl backup`, which archives configuration. New installs default to
`INSTALL_RESTIC=false`; minimal profiles skip it.

## Install and configure

Set `RESTIC_REPOSITORY` and `RESTIC_PASSWORD_FILE` in the installed profile
before installation if you need custom locations. Defaults are an encrypted
repository at `/var/backups/lemper/data` and a root-only password file at
`/etc/lemper/restic.pass`.

```bash
sudo lemperctl stack install restic --yes
sudo lemperctl data init
sudo lemperctl data backup /srv/sites /var/vmail
sudo lemperctl data snapshots
sudo lemperctl data check
```

Installation generates a password file only when missing and opens an existing
repository before attempting initialization. Existing repositories that cannot
be opened are reported as failures. Keep a protected offline copy of the password:
repository data cannot be recovered without it. Never include that password in
process arguments, logs, shell history, or the repository being protected.

Local repository directories and existing ancestors must be root-owned and not
writable by other accounts. Select an existing canonical absolute application
or mail directory without symlink components. Its parent and ancestors must be
root-controlled so another account cannot replace the selected source. The
source directory itself can belong to the application or mail user. For example,
use `/srv/sites` if it is your managed site directory. A default hosting account's
`webapps` directory under its writable home cannot be selected as a root backup
source. Select an explicitly scoped tree under protected parents, or back up
the entire account home if all of its files are in scope. Pseudo-filesystems and
sources containing their own repository are rejected. Restic does not follow
file symlinks when backing up.

Remote Restic S3, B2, Azure, GCS, HTTPS REST and SFTP repositories are accepted as
configuration data. Credentials belong in protected environment/provider files;
embedded URL passwords are rejected. SFTP accepts a safe user/host and absolute
path, with SSH keys/known-host verification configured separately. Remote backend
credentials, permissions and restore access must be tested for that destination.
Local encrypted repositories were used in this implementation's UAT.

## Verify site files for the hosting panel

On a server with the hosting panel, an operator can back up one or more
enrolled site roots together and verify the resulting site-files backup.
Pass the panel's site IDs. Each site needs an independently verified owner,
an eligible backup source and the `site.backup.read` and `site.read` grants.
One command accepts up to 64 distinct sites with nonoverlapping webroots.

```bash
sudo lemperctl data backup-sites site-bakery site-florist
sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
```

The command confirms that the new snapshot contains every requested directory,
then reads back its archived data. On success it writes a private verification
receipt for each site under `/var/lib/lemper-panel-site-backups/`. The receipt
keeps the newest eight verified snapshots for that site, newest first and
without duplicate IDs, so a customer can choose an earlier recovery point.
Allow time and repository bandwidth to read the selected sites in full. Use
`--dry-run` to check the site selection before starting.

The operator can include sites belonging to different customers in one snapshot.
Each dashboard receives only that site's timestamps. Ordinary backups, including
the existing daily schedule, do not refresh those timestamps.
[Panel setup and interpretation](panel/PACKAGING.md#show-database-and-backup-status-for-a-site)

## Restore a verified site to panel staging

A hosting user with `site.read`, `site.backup.read` and `site.backup.restore` on
the same site can choose one verified recovery point and copy it into isolated
staging from the panel. Version 3 receipts record a bounded list of exact Restic
snapshot IDs; version 2 receipts remain readable as a single recovery point.
Version 1 receipts remain timestamp-only and are not offered for restore until
the operator repeats `lemperctl data backup-sites` for the site. A receipt whose
binding no longer matches the current site, owner or installation is ignored.

The root panel adapter rechecks the current enrollment, published inventory,
site binding, generation and the selected snapshot in the current verified
receipt. It reads that snapshot's manifest and refuses the copy if the archived
regular files and inodes cannot fit the account's live hard quota. It then
restores only that site root under
`/var/lib/lemper-panel-restores/<installation>/<request-id>/tree<site-root>` and
compares every archived directory, regular file and symlink with the staged tree.
Staging is root-owned with mode `0700`. The tenant web process never reads the
repository or the resulting tree directly.

Restore does not change live files and does not promote the copy. An operator
reviews the staging tree, ownership and application behavior before running the
separate promotion described below. A private receipt under
`/var/lib/lemper-panel-apps/backup/<installation>/restore-<request-id>.json`
records pending or applied state, so retry the same request ID after a lost
response rather than starting another restore. A changed site binding, missing
snapshot or quota refusal fails closed and leaves live content untouched.

## Promote a verified site restore over live files

Root runs the promotion separately from the tenant staging request:

```bash
sudo lemperctl panel promote-site site-bakery REQUEST_ID
sudo lemperctl panel promote-site site-bakery REQUEST_ID --confirm
```

The first command previews the reviewed site, recovery point, staged tree, live
tree and retained previous tree without changing state. `--confirm` requires an
applied site restore receipt and the current operator-owned site claim. It
rechecks the selected snapshot against the current verified receipt history,
verifies the staged tree against the snapshot manifest and the receipt's file
and byte counts, and requires the live root, staged tree and parent directory to
share a filesystem. The swap uses atomic renames under the shared operation
lock and retains the old live tree at
`<site-root>.lemper-rollback-<request-id>`.

A root-private receipt under
`/var/lib/lemper-panel-promotions/<installation>/promote-<request-id>.json`
records pending or applied state. Retry the same request ID after an interrupted
swap; an applied replay returns the recorded result without requiring the
staging tree. Promotion has no tenant browser route. It changes only site files;
database archive promotion over a live schema is a separate root action
described below.

## Export a managed database to panel staging

A hosting user with `site.read` and `site.database.export` on the same site can
stage one active panel-managed MariaDB schema from the panel. The root adapter
rechecks the current enrollment, published inventory, site binding, generation
and live schema, then runs a consistent single-transaction dump and gzip under
`/var/lib/lemper-panel-exports/<installation>/<request-id>/database.sql.gz`.
Directories are root-owned at mode `0700` and the archive at mode `0600`.

The response returns only the relative staging path, SHA-256 digest and byte
count. The tenant web process never receives the archive or an absolute host
path. Export consumes no plan capacity and does not create a Restic recovery
point, change a schema, login, grant or site ownership record, or promote
anything over live data. A private receipt under
`/var/lib/lemper-panel-apps/database/<installation>/export-<request-id>.json`
makes an interrupted attempt retryable; an applied receipt is replayed only
after the staged file again matches its recorded digest and size. Download and
isolated restore have separate reviewed grants; database archive promotion
is a separate root action described below.

A separate `site.database.download` grant lets the same hosting user retrieve
an applied archive. The web process submits the site, generation, request ID
and database, never a filename or path. The root gateway rechecks the current
binding, opens the fixed staging path without following symlinks, verifies the
root owner, `0600` mode, size and SHA-256, and streams `application/gzip` with
`no-store` and `nosniff`. A pending receipt, changed generation, missing file or
digest mismatch is denied. The archive remains downloadable after the managed
schema is deleted while the site grant stays current.

A separate `site.database.restore` grant rebuilds one applied export into
`lemper_restore_<request-id>`, a new panel-managed schema with no login or site
binding. The adapter rechecks the current site binding and generation, requires
an applied receipt and re-verifies the staged archive's root ownership, mode,
size and SHA-256 digest before recreating the target. It rewrites the dump's
`CREATE DATABASE` and `USE` statements to the isolated target, imports with
local infile disabled and records a private replay receipt with the table count.
The source schema may already be deleted. The copy consumes one database-plan
slot, changes no source schema or live data and can be removed with the existing
`site.database.delete` grant. A failed import stays retryable under the same
request ID; promoting an applied archive over the live schema is the separate
root action described below.

## Promote a managed database archive over live data

Root reviews an applied database export and promotes it over the live schema:

```bash
sudo lemperctl panel promote-database site-bakery EXPORT_REQUEST_ID
sudo lemperctl panel promote-database site-bakery EXPORT_REQUEST_ID --confirm
```

The preview changes nothing. Confirmation rechecks the current site generation
and active managed database claim, verifies the archive's digest and size, and
dumps the current live schema to a root-private rollback archive under
`/var/lib/lemper-panel-promotions/database/<installation>/<request-id>/previous/database.sql.gz`.
It then drops and recreates the live schema and imports the reviewed archive.
The cutover is blocking, so applications may see errors while it runs. A private
receipt under
`/var/lib/lemper-panel-promotions/database/<installation>/promote-<request-id>.json`
records the previous and imported table counts and pending or applied state.
An import failure restores the previous dump; retry the same request ID to
promote again. An applied replay checks the live table count and does not
require a second replace.

Promotion does not change the database login, database-level grants, site
binding or plan capacity. The archive contains what the export captured; review
table-level grants and routines or events outside that archive before
confirming.

## Scheduling and retention

```bash
sudo lemperctl data schedule /srv/sites /var/vmail
sudo systemctl status lemper-data-backup.timer
sudo systemctl start lemper-data-backup.service
sudo lemperctl data prune --keep=7
```

The daily systemd timer adds a randomized delay and catches up after downtime.
Its root-only path list lives under `/etc/lemper/data-backup/`. Scheduled paths
must contain only letters/digits/underscores/dots/slashes/hyphens. The runner reads
the installed profile, rechecks source paths, performs the backup, then retains `DATA_BACKUP_KEEP`
successful snapshots per host/path/tag group. Failed backups skip pruning.

Only snapshots tagged `lemper-data` participate in LEMPer retention; unrelated
snapshots are preserved. Restic provides repository locking and authenticated
snapshot storage. Shared LEMPer operation locking serializes scheduled backup,
retention, restore and other managed mutations. Repeated schedules retain a
previous path-list copy and refuse replacing unmarked existing systemd units.

## Restore and removal

The operator restore below selects whole paths from a repository snapshot. Panel
tenants use the site-scoped staging flow above; they cannot call this CLI path.
Only the root operator can promote a reviewed site restore with
`lemperctl panel promote-site`.

```bash
sudo lemperctl data restore latest --target /var/backups/lemper/data-restore
sudo lemperctl data restore SNAPSHOT_ID --target /var/backups/lemper/data-restore
sudo lemperctl stack remove restic --yes
```

Restores require an empty protected staging directory; the driver creates it
with mode `0700`. Verify recovered files, ownership and application behavior
before deliberately replacing live content. Restoration does not overwrite a
populated destination. SQL consistency requires separate database backups;
transactional database files are not safely backed up by merely selecting a
running server's data directory. Maildir/application consistency also depends on
concurrent writers; coordinate maintenance where necessary.

Removal stops the owned timer and removes owned packages, preserving repository,
credentials and scheduling configuration. `--force` permits explicit removal of
an unowned package. `--dry-run` validates selections without changing repositories,
files, timers or restored data.

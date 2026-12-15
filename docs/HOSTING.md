# Hosting plans and filesystem quotas

`lemperctl hosting` implements disk and inode quotas for LEMPer-managed Linux
hosting accounts, addressing [issue #39](https://github.com/joglomedia/LEMPer/issues/39).
Plans are administrator-owned data. They assign limits to the account UID on one
quota-ready ext4 filesystem, normally `/home`. Linux enforces the hard limits on
all files owned by that UID on the filesystem, including writes from PHP-FPM,
SSH, and FTP. Inode limits also prevent exhaustion by many small files.

## Prepare the filesystem

Install the distribution's quota tools:

```bash
sudo lemperctl stack install quota
sudo lemperctl hosting check
```

`INSTALL_QUOTA=false` is the default; setting it to true in an installation
profile installs tools only. `HOSTING_QUOTA_MOUNT="/home"` selects the exact,
canonical mount point. A subdirectory of a mount is not a quota target.
An administrator must enable ext4 user quotas and verify persistence after reboot
using the distribution/provider's filesystem maintenance procedure. Back up the
filesystem and plan downtime where required before changing its features or
mount configuration. LEMPer does not edit fstab, remount `/`, run quotacheck, turn
quotas on/off globally, or install a replacement kernel.

The capability check requires an ext4 mount with a UUID, installed quota tools,
and active user quotas. Overlay filesystems, unsupported backends, and providers
without kernel quota support fail explicitly. OpenVZ support depends on the
provider; installing quota utilities alone cannot provide missing kernel support.
The root filesystem can be selected explicitly if it is already quota-ready;
a dedicated `/home` volume is preferable for predictable tenant accounting.

## Create a plan and provision an account

```bash
sudo lemperctl hosting plan put starter \
  --disk-soft=1G --disk-hard=2G --files-soft=50000 --files-hard=60000
sudo lemperctl hosting plan list
sudo lemperctl account alice --plan=starter
sudo lemperctl hosting status
```

Sizes use binary KiB: bare numbers and `K` mean KiB, `M` means MiB, `G` means
GiB, and `T` means TiB. Both hard limits must be positive; a soft limit can be zero
to disable the soft threshold. Soft limits use the existing filesystem grace
policy; hard limits apply immediately. Grace deadlines can change when limits
change; the original numeric limits are the rollback contract.

Account provisioning checks the plan and filesystem before creating the account.
The new account stays password-locked until quota assignment succeeds. Failed
provisioning retains the account, its protected credentials and diagnostic state;
it does not delete data as rollback. Review `hosting status`, recover any pending
transaction, then assign a valid plan before explicitly enabling login.
Existing accounts require a LEMPer provisioning record, a non-system UID, and a
home on the selected filesystem. Ordinary `account` without `--plan` retains its
existing behavior and does not enforce hosting limits.

## Limit managed sites

Set `--max-sites=3` on `lemperctl hosting plan put` or use **Managed site limit**
in **Hosting plans**. Zero means unlimited, and existing plans start unlimited.
An assigned plan is immutable. Set a new limit on a replacement plan and review
the reassignment against current use.

CLI site creation and adoption and administrator panel onboarding share the
limit for each assigned Linux account. Use lowercase hostnames of up to 250
characters. An owned Nginx registration counts while live, paused or disabled.
Unregistering the vhost releases a completed registration's slot. Bring legacy
sites into the managed count with `lemperctl site adopt`. App mounts, aliases
and independently configured virtual hosts use their own management paths.

Check use and outstanding hostnames with `sudo lemperctl hosting site-usage USER`.
An interrupted creation holds its slot. If a compatible vhost exists, reconcile
its ownership with `lemperctl site adopt` or unregister it. After verifying that
the hostname has no Nginx registration, release the reservation with
`sudo lemperctl hosting release-site USER DOMAIN --yes`. A failed reservation
counts toward both new provisioning and a plan downgrade.

## Limit managed apps

Set `--max-apps=5` on `lemperctl hosting plan put` or use **Managed app limit**
in **Hosting plans**. Zero means unlimited, including on older plans. Set the
new limit on a replacement plan when the current plan is assigned.

A root installation through `site create --install-skeleton`, a managed Laravel
mount through `site app add`, and a published SnappyMail deployment through the
panel each use one slot. The parent site's owner is charged for its mounts,
including mounts whose PHP pool runs under a different account. Adoption checks
how many existing managed apps the site brings to the account. A plain site
registration, a staged release, and files a customer uploads directly use no
managed app slots.

Use `sudo lemperctl hosting app-usage USER` to see registered apps and outstanding
reservations. Paused sites retain their app registrations. Unregistering the site
or removing its mount releases the corresponding completed slot. A plan downgrade
checks both registered apps and outstanding reservations.

Retry an interrupted CLI operation with the same account, hostname and mount.
For a root app that already has a vhost and installation metadata, use
`lemperctl site adopt` to reconcile its ownership. To abandon a failed CLI operation,
first verify that the corresponding vhost or mount fragment and registration
are gone. Then release its reservation, using `/` for a root app.

```bash
sudo lemperctl hosting release-app USER example.com / --yes
sudo lemperctl hosting release-app USER example.com /shop --yes
```

For an interrupted panel deployment, recover it with its original request ID.
[Panel deployment recovery](panel/WEB_APPS.md#recover-a-deployment-request)

## Limit managed databases and database users

Use `--max-databases` and `--max-db-users` when creating a plan, or set the two
limits in **Hosting plans**. Zero means unlimited. Older plan records give both
resources unlimited capacity. The assignment review shows existing use and
reservations for each cap, and checks capacity again before changing the plan.

The count includes managed schemas and local MariaDB logins created with
`lemperctl db ... --hosting-user=USER`, app databases and logins provisioned by
LEMPer for accounts on a plan, pairs that a hosting user creates from a
`site.database.create` grant in the panel, and older site bindings that match the local
MariaDB catalog. A site's retained database keeps its ownership when the
vhost is unregistered. A database can share a login with another database
owned by the same hosting account. Each schema and each local login count once.
Panel creation reserves both slots before SQL mutation and records a private
replay receipt, so a retried browser request does not consume a second pair.
The separate `site.database.rotate` action can replace the password of an
active account-owned login. Rotation consumes no capacity but affects every
database that shares the login.
The `site.database.delete` action removes one active panel-managed schema after
rechecking its claim and the live catalog. It frees the database slot but leaves
the login, its grants, backups and site ownership metadata in place. A schema
still recorded by a registered site is refused.
The separate `site.database.login.delete` action removes one active
panel-managed login only after proving that none of its privileges targets a
live schema. Global privileges, a site-bound legacy login and a still-granted
database all block deletion.
The separate `site.database.export` action stages one active panel-managed
schema as a compressed SQL archive under root-private storage. Export uses a
consistent single transaction, consumes no plan capacity and changes no
schema, login, grant, backup or site ownership record. The tenant receives a
relative path, digest and size, not a browser download or absolute host path.
The separate `site.database.download` action streams an applied export archive
after rechecking the current site binding and generation and verifying its
digest and size. It accepts no path, consumes no capacity and still works after
the managed schema is deleted while the grant remains current.
The separate `site.database.restore` action rebuilds an applied export into
`lemper_restore_<request-id>`, a new panel-managed schema with no login or site
binding. It rechecks the current site binding and generation, requires an
applied receipt and re-verifies the archive's owner, mode, size and digest. The
copy consumes one database slot, changes no source schema or live data and can
be removed with `site.database.delete`. A failed import remains retryable under
the same request ID. Promoting an applied archive over the live schema is a
separate reviewed root action; see
[database promotion](DATA_BACKUP.md#promote-a-managed-database-archive-over-live-data).
[Tenant database creation](DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel)
[Tenant database deletion](DATABASE.md#delete-a-panel-managed-database)
[Tenant database login deletion](DATABASE.md#delete-a-panel-managed-database-login)
[Tenant database export](DATABASE.md#export-a-panel-managed-database)
[Tenant database download](DATABASE.md#export-a-panel-managed-database)
[Tenant database restore](DATABASE.md#export-a-panel-managed-database)

Use `sudo lemperctl hosting db-usage USER` to view the counts and pending names.
The provider can confirm an interrupted operation after verifying the live
object, ownership, and any required grants. If the object is absent, release
the record. Both actions require the hosting account, resource kind and exact
name.

```bash
sudo lemperctl hosting confirm-db USER database customer_app --yes
sudo lemperctl hosting release-db USER login customer_app_user --yes
```

[Managed database commands and recovery](DATABASE.md#provision-managed-databases)

## Limit managed mailboxes and aliases

Use `--max-mailboxes` and `--max-aliases` on `lemperctl hosting plan put`, or set
the two counts in **Hosting plans**. Zero leaves either count unlimited. Older
plans use unlimited counts until accounts move to a plan with limits.

Bind a mailbox when creating it with `mail account add --hosting-user=USER` or
record the verified owner of an existing mailbox with `mail account assign`.
All aliases that deliver to that mailbox count toward its owner's plan, including
addresses on another hosted domain. Disabling mailbox login retains the mailbox
and its aliases in the count. Retargeting an alias moves the slot to the new
mailbox's owner after checking capacity.

Use `sudo lemperctl hosting mail-usage USER` to see both counts. Mailbox ownership
and routing publish in one mail generation. A failed publication keeps the
previous configuration and its counts. [Mailbox ownership commands](MAIL.md#assign-mailboxes-to-hosting-accounts)

## Upgrade, downgrade and teardown

```bash
sudo lemperctl hosting plan put larger \
  --disk-soft=4G --disk-hard=5G --files-soft=100000 --files-hard=120000
sudo lemperctl hosting assign alice --plan=larger
sudo lemperctl hosting plan retire starter --yes
sudo lemperctl hosting detach alice --yes --dry-run
sudo lemperctl hosting detach alice --yes
sudo lemperctl hosting plan delete starter --yes
```

The limits of an assigned plan are immutable. Create a new plan and explicitly reassign each
account. Retire a plan to prevent fresh assignments and hide it from `hosting plan list`
while preserving the limits of accounts that still use it. Repeating an active plan
assignment is idempotent. Downgrades below current disk or inode usage, or below
the combined registered and reserved site, app, database, or login count, are rejected.
Reassignment retains the limits captured before
LEMPer first managed that account's quotas. Detach restores those limits, removes
only the assignment record, and keeps the account, files and services. If the
account previously had no limits, detach restores unlimited usage.

Mutations use the shared operation lock. State records under
`/etc/lemper/hosting/` have mode 0600 in mode-0700 directories and are never sourced.
Each assignment records UID, filesystem UUID, original/current limits and a pending
transaction phase before applying quotas. Failed application attempts rollback;
interrupted or failed rollback remains visible and blocks normal reassignment.

```bash
sudo lemperctl hosting recover alice --yes
```

Recovery deliberately restores the original baseline and detaches the plan;
reassign afterward if the account should remain limited. UID reuse, filesystem
identity changes and external quota edits require manual reconciliation rather
than silently overwriting another administrator's changes. Quota tools and the
full LEMPer installation cannot be removed while assignment records remain.
Do not manually delete an account or wipe quota metadata before detaching it.

## Scope

Hosting packages currently limit disk, inodes, managed sites, apps, databases,
database users, mailboxes, and aliases. CPU, RAM, bandwidth, database storage,
and mailbox storage limits are outside their scope.
Shared service-owned data
(e.g. MariaDB files and virtual mailboxes) does not belong to the hosting UID.
PHP temporary/session storage on another filesystem is outside this quota.
Use a capacity policy for those resources; quotas on `/home` alone cannot protect
the rest of the server from every form of disk exhaustion. Group/project quotas,
XFS/Btrfs backends and broader resource plans remain separate enhancements.

Real UAT uses disposable loop-backed ext4 filesystems, not the container's overlay
root. See [DEVELOPER.md](../DEVELOPER.md) for the Podman procedure.

# Provider administration roadmap

**Proposed scope.** The provider should be able to take a customer from plan selection
through provisioning, suspension, reinstatement and offboarding, and operate the host
that serves those accounts. Prioritize single-host administration on the existing
MFA-protected admin origin. The pilot already provides account and site onboarding,
plan assignment, panel access revocation, stack health and reviewed Nginx reload.
[Current account controls](HOSTING_ACCOUNTS.md) · [Current service controls](SERVICE_CONTROLS.md)

The first milestone provides a searchable account directory, contact editing for active
managed accounts, disk and inode plan management, and reviewed plan assignment.
[Edit account contacts](HOSTING_ACCOUNTS.md#edit-account-contact-details) · [Manage hosting plans](HOSTING_ACCOUNTS.md#manage-hosting-plans)

## Hosting accounts

| Action | Administrator workflow |
|---|---|
| Create | Select a plan and review capacity. Provision a locked, non-sudo hosting identity, apply its quota, optionally create an eligible site, and issue a private invitation when ready. Show the stage and resume an interrupted request. |
| Edit | Update contact and display details, manage invitation or recovery, and assign a plan. Keep the account ID and Unix UID stable. Treat login renames, ownership transfers and domain changes as separate workflows with dependency checks. |
| Suspend | Preview which managed access and hosted services will be affected. Revoke panel sessions and block queued writes, then suspend the selected public sites and managed interactive access. Preserve files and backups, leave authoritative DNS published, and keep inbound mail delivery by default. Control mailbox authentication separately. |
| Unsuspend | Recheck identity, ownership, plan and current service state. Restore the settings applied by the suspension while preserving independent changes such as a mailbox an operator disabled earlier. Issue fresh access if needed and verify affected sites or services before marking the account active. |
| Terminate | Preview all bound resources and dependencies. Disable access and service registrations, preserve an inventory and recovery record, and move the account to retained-data status. Show the retention deadline and what can be recovered. Run permanent cleanup as a separate reviewed operation after the retention window. |

Use stable account and resource IDs throughout. Early suspension must survive a partially
completed request. Managed access adapters should consult the committed account state before
starting new work and again before publishing queued mutations. A receipt lists whichever
channels have been suspended, restored or still require intervention. An independently managed
SSH, FTP, site, database or mail channel appears in the impact review as operator-managed.
Termination checks shared dependencies and filesystem quota assignments before releasing a
UID. Confirm the applicable backup or export before destroying owned data. Preserve minimal
audit records and prevent an old receipt from applying to a recreated account.
[Current quota teardown](../HOSTING.md#upgrade-downgrade-and-teardown) · [Site ownership and removal](../CLI.md#site-ownership-and-removal)

## Hosting plans and limits

Add **Plans** to the admin origin. Create and validate a draft, publish its revision, and
assign a published revision to a new or existing account. Editing a live plan creates a new
revision. Existing accounts move after an explicit reassignment with a preview of the
limits, current usage and affected features. Retire a plan to stop new assignments. Allow
deletion once it has no active references, with revision history retained for audit.
The first slice can support the current immutable quota plans through a draft-and-replace
workflow. Add versioned resource entitlements as their core enforcement lands.
[Current plan commands and enforcement](../HOSTING.md)

| Plan rule | Enforcement or prerequisite |
|---|---|
| Disk space and inode count | Use the existing hard and soft UID quotas on the verified ext4 filesystem. Show the mount, live usage and whether limits are enforceable. |
| Managed sites | CLI site creation and adoption and panel onboarding enforce the plan limit under the shared operation lock. Live, paused, disabled and reserved sites count. [Site limits](../HOSTING.md#limit-managed-sites) |
| Deployed apps | CLI root installs, Laravel mounts and panel SnappyMail publication share a separate app limit. Mounts count for the parent site's owner. Staging is free and interrupted publication reserves a slot. [App limits](../HOSTING.md#limit-managed-apps) |
| Databases and database users | Provider plans cap managed local MariaDB databases and login principals independently. CLI, site provisioning and the tenant panel verify the local catalog and retain interrupted reservations. A tenant creates one schema and login under a site grant with a one-time generated password, rotates an active account-owned login with a separate grant, deletes one active panel-managed schema with its own grant, removes an unused panel-managed login with another grant, exports one active managed schema to root-private staging with a further grant, downloads an applied archive with a separate grant, and restores an applied export into a new isolated panel-managed schema with another grant. Schema deletion releases the database slot but leaves the login and stale grants for separate cleanup; login deletion refuses any privilege on a live schema. Export uses a consistent single transaction and exposes no absolute host path. Download accepts no path, rechecks the site binding and streams only an archive whose receipt and digest still match. Isolated restore consumes one database slot, recreates only its own target and leaves the source schema and live data unchanged. Per-database byte reporting is shown from the live local catalog when available. A separate reviewed root action promotes one applied archive over the live schema, retaining a previous dump; it changes no login, database-level grant, site binding or plan capacity. [Database limits](../HOSTING.md#limit-managed-databases-and-database-users) · [Tenant creation](../DATABASE.md#let-a-hosting-user-create-a-database-in-the-panel) · [Rotation](../DATABASE.md#rotate-a-panel-managed-database-login) · [Schema deletion](../DATABASE.md#delete-a-panel-managed-database) · [Login deletion](../DATABASE.md#delete-a-panel-managed-database-login) · [Export, download and restore](../DATABASE.md#export-a-panel-managed-database) |
| Mailboxes, aliases and mailbox storage | Provider plans cap owned mailboxes and their assigned aliases independently. Core routing changes and ownership share one mail generation. Add mailbox and account storage limits with a verified mail quota mechanism and observable delivery behavior. [Mail count limits](../HOSTING.md#limit-managed-mailboxes-and-aliases) |
| Features and optional limits | Offer switches for supported capabilities such as managed DNS, dedicated cache and catalog apps. Add cache-zone counts, managed DNS zone counts and backup retention where their adapters can enforce them. |

Reviewed site-file promotion over live files is implemented as a separate root
action after a verified restore. Reviewed database archive promotion over the
live schema is also implemented as a separate root action; it is blocking,
retains a previous dump and remains outside the tenant grants.

Expose current use, reserved capacity and each rule's enforcement status. Reject an
assignment that would put an account below current usage or strand an active entitlement
unless a reviewed transition can preserve those resources. Reserve slots and create
resources under one shared authority or lock. Browser and supported CLI creation should
consult the same enforcement path, including retries and parallel requests. Surface
adopted and unmanaged resources as reconciliation work where ownership is unclear.
Host capacity limits apply independently of the customer's plan. Shared database and
virtual mailbox data require service-specific measurement. [Quota scope](../HOSTING.md#scope)

## Services and stack updates

Give **Services** separate fields for installed version and source, management ownership,
boot activation, running state, health and observed time. Render each supported action
from the core's component and instance contract. An externally managed instance can
appear for diagnosis while LEMPer-managed operations require provisioning evidence.
[Core registry](../../lib/core/registry.sh) · [Component contract](../MODULE_DECOMPOSITION.md#component-contract)

| Action | Proposed behavior |
|---|---|
| Start and stop | Operate one reviewed service instance or an explicit ordered service group. Preview dependent sites, users and listeners, and verify the resulting runtime state. |
| Enable and disable | Change boot activation on units that support it. Show boot and runtime state separately. A requested start or stop can be reviewed in the same operation with both effects shown. Add an explicit driver capability for these actions. |
| Restart and reload | Show whether the component supports a native reload or requires a restart. Run the relevant native validation first and report both systemd state and the service-specific health check afterward. |
| Install and update | Show component, version, verified source, affected resources, prerequisite changes and maintenance impact. Reuse the fixed core drivers with protected configuration and a per-component health and recovery contract. |
| Remove or uninstall | Review references, which units and packages will be removed, and what data and configuration will be retained. Block removal while dependencies or ownership are ambiguous. Destructive cleanup has its own action. |

Stack overview now lists every component registered in LEMPer Stack. It shows
observed installations, ownership markers, and granted panel controls. The panel
supports reviewed Nginx reload and PHP-FPM 8.2–8.5 start, restart and boot
activation, with branch-specific site references and offline recovery. Boot
deactivation is blocked while an enabled registered site uses that branch. Knot
DNS supports reviewed start, restart, reload and boot activation. Stop and
boot deactivation require an empty published zone set. Redis and Valkey
support reviewed start and restart for managed standalone packages. Memcached
supports the same actions for its two managed Unix-socket instances. MariaDB
supports reviewed start and restart for the standalone package unit, with a
local socket readiness check and offline recovery. PostgreSQL supports
the same actions for explicitly registered local clusters. PostgreSQL stop
and boot deactivation require a complete, empty workload record and current
systemd and client checks. MongoDB
supports both actions for a managed standalone instance with completed
administrator enrollment. Pure-FTPd and vsftpd support reviewed start and
restart for managed standalone packages with explicit FTPS.
The mailer supports reviewed start and restart of the managed Dovecot service
and primary Postfix instance, with local TLS health checks. The same actions
are available for OpenDKIM and the dedicated submission author filter, with
local Milter negotiation checks. Fail2ban supports reviewed start and native
reload for its managed package unit, with local socket and jail checks.
CrowdSec and Monit support reviewed start and restart with authenticated
checks against the local API and the LEMPer monitoring endpoint.
CrowdSec also supports reviewed single-package APT installation, update and removal.
ModSecurity supports reviewed detection-only and enforcement modes for the
packaged connector and the LEMPer policy loaded by managed Nginx.
Its reviewed installation job adds the packaged connector and CRS to managed
distribution Nginx and validates a detection-only starter policy.
Its reviewed update job preserves the active policy files and confirms a
graceful reload for rules updates or a new Nginx master for binary updates.
The separate OWASP CRS action updates the packaged rules within the installed
major version and confirms a graceful reload.
Its connector removal job checks active and saved Nginx configuration and
APT dependencies, retains the policy and audit data, and confirms a graceful
Nginx reload.
Per-site enrollment and unenrollment use dedicated grants, require one enabled
registered virtual host, validate the full Nginx candidate, retain a vhost
snapshot, and confirm a graceful reload. Unsupported vhost shapes remain a
read-only review instead of guessing how to enroll a shared server block.
Restic, quota tools and distro-packaged ImageMagick provide reviewed package
install, update and removal. Fail2ban and Monit provide reviewed package install
and update; their reviews require the managed binaries and configuration, and
the jobs restart protection or monitoring after the reviewed APT change.
ImageMagick reviews show the package versions and dependency changes and show
whether PHP Imagick is detected.
Bun supports the same lifecycle through verified official release archives and
keeps the previous executable after an update.
Their host-local systemd jobs can finish after the panel disconnects. The
operator can reopen the receipt from the browser or inspect it on the host.
Quota package jobs require an unused quota setup. Hosts with assignments,
configured filesystem quotas or RPC quota service use the maintenance workflow.
[Current coverage](SERVICE_CONTROLS.md#component-lifecycle-coverage)

Close the remaining lifecycle gaps in this order:

1. Extend host-local package jobs to additional components one driver at a
   time. Reuse the registered lifecycle entry points and document each
   component's platform, dependencies, retained data and recovery.
2. Add controls for the remaining components without a dedicated long-running
   service. Use each component's install, update, configuration and removal
   contracts, and add site-bound controls where the operation changes one
   registered virtual host.

Review any operation that could interrupt the panel or
remote administration, and require an independent host recovery path for changes that
can bring down the management endpoint. [CLI service lifecycle](../CLI.md#service-lifecycle)

Add a separate **Updates** view for LEMPer core releases, signed panel bundles and
managed component versions. Show the current and proposed versions, platform
compatibility, package source, dependencies and operations that may cause downtime.
Keep the version check separate from applying changes. The existing
`lemperctl update check` reports PHP patch status, so the consolidated view needs a new
inventory contract.
Stage verification and preflight, protect configuration and panel checkpoints, and monitor
health between component updates. Run an update affecting the web service from a
host-local job that can finish while the browser or panel reconnects. Show config
rollback, package downgrade, database restore and site-file promotion as distinct
recovery options. A site-file promotion retains the previous live tree at
`<site-root>.lemper-rollback-<request-id>` for the operator to review or restore.
Reserve OS upgrades and unsupported service major-version migrations for their
operator runbooks. [Current update and recovery workflows](../MAINTENANCE.md#update-an-existing-server)

## Security and firewall

The read-only **Security** view is implemented for an operator whose localhost stack
grant includes both `health.read` and `security.read`. It reports the detected firewall
backend and LEMPer policy state, any pending rollback deadline, observed non-loopback
TCP and UDP listeners, and nftables, Fail2ban, CrowdSec and ModSecurity component
evidence from the last inventory publication. It does not expose apply, confirmation
or rollback controls. Available patch information remains part of the proposed
consolidated updates workflow.

A review-only SSH management-path preview is implemented when the same localhost
stack grant also includes `firewall.review`. The operator submits 1–20 proposed TCP
ports and receives the current sshd ports, observed non-loopback listeners, warnings,
validation state, generation and a revision bound to the publication. Unavailable
probes and stale generations are surfaced instead of producing actionable evidence.
The review never edits nftables, UFW, systemd or configuration. The browser view keeps
apply hidden; confirmation and rollback remain on the host recovery path.

Scoped typed policy review is implemented for the same `firewall.review` grant. The
operator submits up to 32 TCP/UDP rules with one port and 1–8 IPv4/IPv6 CIDR sources
each. The preview reports the candidate `table inet lemper` ruleset, IPv4 and IPv6
reachability, affected non-loopback services, current sshd coverage, and warnings when
the proposed policy drops a configured management port. Established and related
connections, loopback and ICMP remain visible in the candidate; nft rejects a malformed
ruleset. It is read-only and never edits nftables, UFW, systemd, provider or unrelated
tables. Display UFW status and keep backend migration on its existing CLI workflow.

Host-side reviewed apply is implemented behind a separate `firewall.apply` grant. The
local root-owned services gateway accepts the current grant generation, candidate revision,
request ID and exact typed rules; it rechecks sshd coverage and `nft -c`, arms rollback
before changing only `table inet lemper`, and records an explicit pending receipt. An
idempotent replay returns the recorded state. The browser-facing apply route remains absent.

The next slice enables browser apply only after proving the pending state, out-of-band
confirmation and timer recovery with the panel stopped. Constrain writes to LEMPer's own
table, preserve provider and third-party tables, and require a fresh SSH session or provider
console before confirmation. Keep UFW migration and emergency rollback on the host recovery
path until the disposable-host matrix passes.
[Native firewall and backend migration](../FIREWALL.md)

Reuse the native timed rollback path. The host-side reviewed apply already records an
explicit pending mode, arms rollback before changing rules and binds the request to its
candidate revision. Browser exposure still requires verification from a fresh SSH
connection or the provider console before confirmation. Show the countdown and last
observed state in the panel. Test the timer with the panel stopped and safe recovery when
a new SSH connection fails. Keep arbitrary ruleset editing, protection removal and
emergency rollback available through the authorized host recovery path.
[SSH verification and rollback](../FIREWALL.md#ssh-recovery-and-confirmation)

## Operator experience and implementation order

Use a customer detail view for usage, plan, managed resources and recent jobs. Put
impact review, confirmation and the job receipt in one flow. Add an **Operations**
view with filters for customer, component, actor and status. Let the operator
resume an interrupted step from its receipt and copy the applicable CLI recovery
command. Show observed health and a user-actionable reason when an operation is
unavailable. Reuse the current Go-rendered admin layout and brand assets, with Bun
for any JavaScript tooling. [Panel architecture](ARCHITECTURE.md)

Keep policy and lifecycle operations in shared LEMPer drivers. Use versioned requests,
per-action capability grants and recent MFA for sensitive writes. Separate hosting
administration, stack maintenance and firewall authority so support staff can read
diagnostics with a narrower grant. Record actor, target, reviewed revision, steps
and postconditions in durable host-local receipts outside the web service's write
access. Reauthorize at execution, reject stale reviews, and reconcile host state
before retries. Scope this contract to the existing single host and reuse the
current account ledger and service adapters where they fit.
[Current account ledger and retries](HOSTING_ACCOUNTS.md#resume-provisioning-or-change-a-plan)

| Order | Implement | Release gate |
|---|---|---|
| 1 | Admin **Plans**, existing disk/inode plan creation, revision or replacement, retirement, deletion checks and reviewed account assignment. Add account search and contact edits. | Two accounts on a quota-ready host can use different plans. Over-usage downgrade, referenced deletion and an outdated assignment review are refused. The existing CLI lands on the same state. |
| 2 | Account suspension and reinstatement with the shared managed-site pause/resume operation. Add data-retaining termination after confirming resource bindings and recovery. | A second account remains available. Existing sessions and queued writes for the suspended account lose authority. Interruption can resume without reopening access early. Mail delivery and held data follow the preview. |
| 3 | Add enforced site/app, database-user/database and mailbox/alias entitlements alongside the corresponding provisioning operations. | Concurrent CLI and browser requests at the last slot create only one resource. An orphan or failed reservation can be reconciled and the authoritative count is visible. |
| 4 | Add service capability views and supported runtime controls, then component install, update and uninstall one driver at a time. | An unmanaged component or one with unresolved dependencies cannot be removed. Each supported action verifies health and offers host recovery. |
| 5 | Add stack release and component update reviews, maintenance receipts and recovery. | Test successful update, failed health check, interrupted execution and recovery with the panel offline on the supported disposable host matrix. |
| 6 | Add firewall status, typed policy reviews and host-side reviewed apply. Enable browser apply after proving out-of-band confirmation and automatic recovery. | A bad rule rolls back by timer with the panel stopped. IPv4, IPv6, a fresh SSH session and unrelated firewall tables remain covered by the acceptance fixture. |

The administrator panel supports reviewed suspension, reinstatement, retained-data
termination and recovery for managed hosting accounts. Recovery restores registrations
to a suspended account. Provider plans enforce separate limits for managed sites,
apps, databases, database users, mailboxes, and aliases. Component lifecycle parity
continues in [Services and stack updates](#services-and-stack-updates).
[Account suspension](HOSTING_ACCOUNTS.md#suspend-or-reinstate-a-hosting-account) · [Retention and recovery](HOSTING_ACCOUNTS.md#terminate-with-data-retention-or-recover-an-account)

Cache-worker packaging can proceed
independently and remains a provider rollout gate. Continue the separate
customer roadmap for application deployment and databases, mail, DNS and certificates as
their limits and ownership adapters become available. [Capability delivery order](CAPABILITY_ROADMAP.md#delivery-order)

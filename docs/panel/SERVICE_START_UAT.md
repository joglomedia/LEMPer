# Stack overview service start check, 2026-12-16

Tested the working tree based on `a76ecb9` on `lemper-panel-live-uat`,
Ubuntu 24.04.5 arm64. The existing panel binary was used with the updated
Bash adapter and service helper. No binary or package was built.

| Unit | Ubuntu archive | Version | Before | After | Native check |
|---|---|---|---|---|---|
| knot | noble/universe | 3.3.4-1.1build2 | inactive | running, PID 23384 | knotc status returned Running |
| fail2ban | noble-updates/universe | 1.0.2-3ubuntu0.1 | inactive | running, PID 25648 | fail2ban-client ping returned pong |

Both units were enabled. No previous start receipt was found for either.
The administrator service socket returned valid reviews and confirmed both
starts at generation 18. The operator dashboard showed Knot active and
Fail2ban stopped after the first start, then both active after the second.
No manual publication was needed. All 17 active or stopped dashboard entries
agreed with systemd on recheck. Both PIDs remained unchanged.

This check covered the gateway and published dashboard data. It did not
exercise browser confirmation or establish why the earlier attempts left
both units inactive.

## Periodic reconciliation and package refresh

On the same Ubuntu arm64 fixture and working tree, the panel lifecycle
verified and reused the cached signed v0.16.0 arm64 binary. Its digest matched
the installed binary. Installation and repeat installation left
`lemper-panel-reconcile.timer` enabled and active. The first scheduled run
finished at 07:24:19 UTC. The dashboard inode changed from 1049 to 1216
while the operator primary stayed at 1033. Nginx retained PID 263, and
both units above retained their running PIDs.

Ubuntu fixtures simulated an external service change, lock contention,
changed grants and a failed refresh after a successful Restic transaction.
The rejected review did not publish. No live package transaction, intentional
service crash, panel removal or browser acceptance run was performed.

## Live service display

Built the working tree based on `a76ecb9` with Go 1.27.4 for Linux amd64
and arm64. The Ubuntu arm64 fixture accepted the UAT-signed v0.16.0 build.
The administrator socket served the same JavaScript as the checkout.
An unprivileged batch query with private networking and Unix sockets only
returned 21 unit records including the Postfix primary. Knot, Fail2ban and
Nginx remained active.

Headless Chrome ran the deployed script against simulated responses. A
stopped row became active on the first poll and stopped on the second.
Handler tests kept the inventory fixed while changing the live probe.
These checks did not exercise an authenticated browser mutation on UAT.

## Service islands engineering checks, 2026-12-17

Tested the working tree based on `610716f`. These were isolated checks.
The shared UAT host and installed panel were unchanged.

- The Go 1.27.4 container on Debian 13 arm64 passed `go test ./...` and
  `go vet ./...`. Built static Linux arm64 and amd64 binaries. Only arm64
  exercised the Linux tests. Gateway tests used a synthetic adapter to
  check progress filtering and final receipt delivery.
- Ubuntu 24.04.5 arm64 with Bash 5.2 and Bats 1.14.0 passed 11 selected
  service and package tests using fixtures. No service or package was
  changed on a hosting server.
- Bun 1.4.2 passed the three API client tests. The official Linux arm64
  Bun image reproduced the macOS assets from the frozen lockfile.
- Headless Chrome at a 390-pixel viewport used the generated islands with
  simulated endpoints. A stopped unit became active with the search filter
  intact. One install POST followed the exact receipt through two status
  reads to completion.

Authenticated browser acceptance through Nginx and systemd remains open.
On a disposable host, compare a confirmed start and stop with systemd,
check delivery of intermediate events before the response ends, and reload
a running package receipt. Verify that reloading sends no second submission.

## Podman redeployment, 2026-12-17

Deployed the working tree based on `610716f` to `lemper-panel-live-uat`,
Ubuntu 24.04.5 arm64. The repository release builder used Go 1.27.4 and
the existing UAT signing key for Linux amd64 and arm64. The host verified
the signature and both checksums. Only arm64 ran on this host. The installed
v0.16.0 binary had SHA-256
`9f6df71e7778e782bc6658c1522576ca8ff5d23522ba0187ba9cae97378b578a`.
The new CLI snapshot was `local-yMncfSqm`. The previous snapshot was
`local-AO4FENcx`, with the prior bundle and receipt retained under
`/var/cache/lemper/panel-backup.NvCvuhH6`.

Both HTTPS login pages returned 200 with the UAT CA. The admin and tenant
health checks passed. All ten browser assets and twelve changed Bash files
matched the checkout. Both web services and the service gateway ran the
installed binary. Anonymous requests to the stack page and API redirected
to login. The tenant origin returned 404 for the admin runtime.

The existing Nginx 1.30.8 binary was outside dpkg ownership. Its master
retained PID 263 through reload. Knot and Fail2ban kept PIDs 23384 and
25648 and passed their native status checks. Stack reconciliation succeeded.
No authenticated browser action or package transaction was exercised during
this deployment.

## Podman redeployment and CrowdSec review, 2026-12-18

Deployed commit `65e290b` to `lemper-panel-live-uat` on Ubuntu 24.04.5 arm64.
The existing UAT home image was remounted after container startup. Systemd
returned to running. The release builder used Go 1.27.4 for Linux amd64 and
arm64. Only arm64 ran. The host verified the v0.16.0 bundle against its
existing public key and checked both digests. The admin, tenant and service
gateway processes matched the arm64 binary with SHA-256
`8b1986e0e9b575e2b1539415ee95b41531129907195e2c0ad577c59c5914adad`.

The new CLI snapshot is `local-jIbliD1N`. The previous snapshot is
`local-yMncfSqm`. The previous bundle and installation ID are under
`/var/tmp/lemper-uat-refresh.KcLtvscy/previous`. The account checkpoint is
`uat-65e290b16d2b-052849`. The installation ID and account totals remained
unchanged (one admin and four tenants).

Both HTTPS login and health endpoints returned 200 with the UAT CA. All ten
island assets matched the release. Anonymous admin requests for the stack,
stack API and CrowdSec console redirected to sign-in. The tenant origin
returned 404 for those paths and the admin runtime. Nginx 1.30.8 is outside
dpkg ownership. Its master retained PID 289. Knot (272) and Fail2ban (218)
retained their PIDs and passed native checks. Stack reconciliation succeeded.

The gateway denied the CrowdSec install review before the grant change (403).
The UAT operator retains install, update and remove alongside start and restart
at generation 19. After a transient busy response, the install review returned
valid with a revision for Ubuntu arm64 `crowdsec` version
`1.4.6-6ubuntu0.24.04.2` from noble-updates / noble-security universe.
Update and removal returned absent with no revision. No package change was
submitted. CrowdSec remains absent and no pending jobs were found.

In a separate disposable Ubuntu 24.04 arm64 container, Chromium exercised
the same signed binary with an isolated MFA account and a copy of the UAT
stack grant and catalog. The fixture used distribution Nginx and a
certificate-verified HTTPS relay to the published loopback port. The stock
web unit could not set up its mount namespace in this container, so the
fixture used a dedicated unprivileged Unix socket via systemd-socket-activate.
All 24 rows had one Manage link each. The CrowdSec filter survived a polling
refresh. Manage opened the CrowdSec console with Install as its sole action.
Navigation to that console also worked with JavaScript disabled. This was
separate from the shared host's gateway checks and did not use its admin login.

## Manage/detail verification

Use this checklist for full acceptance on a disposable Debian or Ubuntu
fixture. Review and navigation checks alone do not establish package recovery.

- An absent CrowdSec component offers Install only with its install grant.
  Check blocked dependency changes, stale reviews, receipt replay, process identity
  before and after update, authenticated API readiness and host recovery.
  Reject removal while active or enabled. Verify retained state after removal.
- Installed components hide **Install** and show only applicable lifecycle,
  update or removal actions.
- Action visibility follows live health, boot state, installation/ownership and
  the operator's grants; missing grants and unavailable probes show explicit
  notices instead of active controls.
- `/services/nginx/` opens the Nginx component console while `/services/nginx`
  remains the reload review; `/services/php/` opens the PHP console while
  `/services/php-fpm` remains the PHP 8.3 start review.
- `/stack/` remains `404`, and a console with JavaScript disabled still renders
  its inventory, state, notices and authorized review links.
- Console responses keep the strict same-origin CSP with no inline script or
  style exception.
- Inventory-only components, unmanaged installations and components with no
  registered panel operations show clear notices and no misleading action.

## CrowdSec recovery and package progress, 2026-12-18

Shared Podman UAT ran Ubuntu 24.04.5 arm64. The operator's install request
`1d4beb20076522e66d9497ddc66bcd5fff88b17b1d99501ffb88fb44533b0b38`
started at 06:11:47 UTC. The worker reached its systemd limit at 06:23:47.
The browser counted 10,323 seconds until it observed the interruption.
The Ubuntu postinst password pipeline stalled with SIGPIPE ignored. The
same pipeline completed with IgnoreSIGPIPE=no.

The staged archive matched APT metadata for Ubuntu noble-updates and
noble-security universe, crowdsec 1.4.6-6ubuntu0.24.04.2 arm64. The
package was previously absent and now half-configured with no daemon.
After a private backup, host recovery moved the empty local credential
placeholder aside, completed dpkg configuration and restricted credentials.
Package files, native configuration and authenticated loopback API checks
passed before restoring the ownership markers and acknowledging the request.
The receipt remains interrupted with no pending fence. PID 370573 stayed
active and enabled through both panel refreshes.

A separate Ubuntu 24.04.5 arm64 fixture exercised the patched systemd
launcher and package driver with the same APT version. Installation went
from absent to active (PID 1281), with private credentials and marker.
Reload and disable/enable kept that process. After stopping and disabling
the disposable engine, enabling kept it stopped and Start authenticated
successfully with PID 3159. The fixture lacked GeoLite databases and
several log sources. These checks do not establish detection coverage.

The final signed build used Git tree
`10dd939894dc729a0df479c44837f0c1e26e7b68` based on `65e290b`.
Both amd64 and arm64 artifacts verified. Only arm64 ran. Checkpoint
`uat-10dd939894dc-094306` retained the installation and account counts.
Generation 20 retained install, update, remove, start and restart and added
reload, enable and disable. Gateway reviews on the first refresh returned
valid revisions for reload, restart and disable. Update reported current,
remove in-use and install installed. Final inventory showed managed ownership.
Both HTTPS health endpoints returned 200. The admin console redirected to
sign-in and the tenant console returned 404. No authenticated browser
submission was made during this recovery.

## Reviewed Stop, 2026-12-18

The signed deployment used Git tree
`dfb3e02eb11fea9eb1a0cf09650c31e710005a6c`. Both amd64 and arm64 builds
verified. Runtime checks used Ubuntu 24.04.5 arm64. The shared host retained
the installation and account totals at checkpoint `uat-dfb3e02eb11f-095500`.
Generation 21 added separate Stop grants to the UAT operator for the newly
supported instances, retaining CrowdSec Install, Update and Remove.

In a separate Ubuntu Podman container, the package driver installed Ubuntu
noble-updates / noble-security universe CrowdSec 1.4.6-6ubuntu0.24.04.2.
The runtime adapter used a fixture authority and a real systemd unit.
Review and Stop took PID 1276 to inactive with PID 0 and boot enabled.
Start restored active health with PID 4466. Both replays returned their
recorded results. The disposable container was removed.

Shared gateway Stop reviews returned valid revisions for CrowdSec, Monit,
Pure-FTPd, Postfix and Fail2ban. Dovecot was blocked while Postfix was active.
PHP 8.5 reported four dependent sites. MariaDB and the www-data Memcached
instance had extra systemd drop-ins and did not pass package ownership proof.
Those four reviews had no revision. The CrowdSec PID stayed 370573. HTTPS
health returned 200 on both origins. The Stop route redirected unauthenticated
admin requests to sign-in and returned 404 on the tenant origin. These checks
did not submit a shared-host stop or exercise an authenticated browser.

## Compact console actions, 2026-12-18

Git tree `58638a3e29b9b4ac5ffd8efc82aa5300f45ee0d7` passed the Linux
server tests. Chrome rendered a Go test fixture at 1184, 1024, 390 and
320 CSS pixels. Reload, Restart and Stop occupied one row at every width.
Buttons measured 32 pixels on desktop and 44 pixels with touch emulation.

The signed amd64 and arm64 builds verified. Shared Podman UAT ran Ubuntu
24.04.5 arm64, checkpoint `uat-58638a3e29b9-100658`. Both origins returned
healthy responses. Admin CSS matched the tested file byte for byte. The
CrowdSec console redirected to sign-in. CrowdSec remained inactive with
startup enabled. No package changes or authenticated browser actions ran
on the shared host during this layout check.

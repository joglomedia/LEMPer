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

## Manage/detail verification

These checks have **not yet run**. Run them on a disposable Debian or Ubuntu
fixture with the generated assets and a disposable browser session:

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

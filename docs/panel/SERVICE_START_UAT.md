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

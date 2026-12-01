# Per-site FastCGI cache and WordPress invalidation

**Design proposal, 30 November 2026.** The core CLI provisions dedicated FastCGI and reverse-proxy cache zones. The root-only operator worker can queue invalidation and verify the served cache. The WordPress adapter and its tenant worker remain planned. [Operator setup](panel/FASTCGI_CACHE_HANDOFF.md#operator-cache-worker)

The hosting-panel implementation handoff contains the delivery sequence, job contract, acceptance matrix and pilot rollback procedure. [Counterpart roadmap](panel/FASTCGI_CACHE_HANDOFF.md)

## Core provisioning and invalidation

The source review found that vhost cache hooks selected shared zones and that a
local source IP could not identify a legacy purge caller's site. The shared
proxy policy also reused a FastCGI bypass variable and treated a request header
as authorization to refresh a public cache entry. The dedicated vhost renders
its own zone and uses operator-only invalidation. The proxy policy has its own
request guard and separates cache keys by origin.

For low-frequency operator changes, the CLI switches a site's lookup generation
in a single file and reloads Nginx. The URL and site-wide generations survive
restart. Requests already in flight complete against their previous keys and
cannot refill the new ones. This approach works without the optional purge
module and preserves the shared zones during migration. Durable WordPress jobs
still need a backend suitable for frequent edits and automatic warming.
[Operator commands and limits](FEATURES.md#dedicated-fastcgi-and-reverse-proxy-caches)

## Decision

Give each cache-enabled site a stable cache ID, its own Nginx shared-memory zone and its own disk directory. Keep Autoptimize and Nginx Helper on their upstream release channels. Ship a small LEMPer-managed must-use (MU) plugin for WordPress and a site-scoped invalidation worker. This lets LEMPer support its package and source builds with one WordPress integration. CLI operations and future panel actions should use the same worker.

### What the existing components do

| Component inspected | Behavior relevant to this design |
|---|---|
| [Cache path template](../etc/nginx/includes/fastcgi_cache_path.conf), [PHP cache include](../etc/nginx/includes/fastcgi_cache.conf), [purge location](../etc/nginx/includes/rules_fastcgi_cache.conf) | All three refer to `LEMPERCACHE`. Enabling the two includes for another vhost still points at the shared zone. |
| [Nginx feature lifecycle](../lib/services/nginx/features.sh), [site provisioning](../lib/services/site/provision.sh), [WordPress provisioning](../lib/services/site/skeletons.sh) | The site feature toggles shared includes. The WordPress and multisite installers already install Autoptimize and Nginx Helper. |
| Nginx Helper 2.4.1 on ProduksiBatik | Reads `RT_WP_NGINX_HELPER_CACHE_PATH`, or applies `rt_wp_nginx_helper_cache_path` to its default at plugin initialization. In `get_request` mode it issues an HTTP GET for an individual URL and attempts a recursive filesystem deletion for a full purge. It fires `rt_nginx_helper_after_fastcgi_purge_all` even when the directory is absent. The admin and WP-CLI full-purge handlers can call the purger method directly. |
| Autoptimize 3.1.17 on ProduksiBatik | A propagated asset clear schedules `autoptimize_action_cachepurged` at shutdown. Its `flushPageCache()` selects a page-cache integration and, on the current site, calls `rt_nginx_helper_purge_all`. Earlier integrations can take precedence on other installations. A clear with propagation disabled does not emit this event. |
| Native full-zone HTTP purge | Nginx Helper's `get_request_torden` uses `PURGE /purgeall`. The current production location matches `/purge_all` and names the shared zone. The repository's standard include declares a per-URL endpoint. Module support for full purge varies by build. |

## Implementation contract

1. **Provision site isolation.** Render per-site `fastcgi_cache_path` declarations in HTTP context. Render the matching zone in the PHP location and its purge handler from the same site record. Keep cache directories as distinct siblings, outside every other site's cache tree. Give aliases of one site the same zone, handle their separate host keys, and allocate RAM and disk from the host budget. Retain the legacy zone for vhosts awaiting migration. Validate the entire configuration before reload and roll back a failed render.
2. **Bind authority to the site.** Provision a protected socket or spool per site. Bind the consumer to a site recorded by LEMPer. Accept an operation and, for URL purges, a local canonical path. Resolve cache roots, zones and hostnames from trusted site state. WordPress needs permission to submit for its own site. The worker can run unprivileged with write access confined to that site's cache and job state. Restrict the underlying native purge route to the worker, including the legacy loopback routes. Localhost alone cannot distinguish neighboring PHP processes. If websites share a Unix UID, establish separate service identities for a per-website trust boundary, or explicitly treat the hosting account as the trust boundary.
3. **Keep WordPress integration small.** Keep Nginx Helper's existing rules for post changes, archives and related URLs. Route its individual purge requests through the site-bound transport using its URL filter and a narrowly scoped WordPress HTTP integration. For a full purge, use `rt_nginx_helper_after_fastcgi_purge_all` as an event to submit a job. Under this managed mode, point `RT_WP_NGINX_HELPER_CACHE_PATH` to an empty, stack-owned, read-only compatibility directory visible to the site's PHP pool. This makes the upstream filesystem pass harmless and gives the worker exclusive authority over real cache files. Listen to `autoptimize_action_cachepurged` directly for installations where another plugin handles Autoptimize's first-choice dispatch. Coalesce overlapping events into one effective operation. Record success from the worker. The upstream hook and admin notice only establish that the action ran.
4. **Invalidate and verify.** Preserve the canonical cache key used by the installed vhost for an individual URL. Its tracking-only variants share that key. On the production host the key includes the literal `GET`. The current repository template uses a different format. For full-site invalidation, a host worker can clear cache files in the site's fixed directory without requiring the optional Torden syntax. Preserve the directory, reject symlinks and paths outside the provisioned tree, and surface enumeration, permission or deletion failures. A native per-zone backend is another option on builds which pass the same behavioral tests.
5. **Handle overlapping changes and failures.** Persist jobs before acknowledging them, serialize by site and retain events arriving during an active purge for the next pass. Retry failures and report pending, failed and verified states. A post edit normally invalidates the article and dependent listings. A site-wide asset clear warrants a site-wide job. After a successful purge, warm anonymous canonical URLs with bounded concurrency, then verify a changed HTML or asset version and the status of referenced CSS/JS. A warm GET on its own can reuse old HTML.
6. **Account for already-delivered HTML.** A cache file walk is not atomic with an in-flight FastCGI fill. An Autoptimize hook raised after asset deletion also cannot protect HTML already sent to a browser. For releases that change bundle URLs, retain the previous hashed assets at their original URLs for the HTML cache lifetime, including any stale-serving or CDN window. Test concurrent old fills and the retained asset URLs. Gate release completion on the new HTML generation. Handle late old fills with a drain and another invalidation before marking the release verified.

## Go hosting panel integration

Build a cache worker mode in the existing `lemper-panel` Go binary. Run one site-bound instance through its own systemd service and Unix socket. The [panel process model](panel/ARCHITECTURE.md), [socket activation](../panel/internal/activation), and [peer UID listener](../panel/internal/gateway/unix.go) provide existing patterns. The current file worker runs under the tenant UID and the accounts gateway runs as root. Keep their existing grants. Give the cache instance an identity and writable mount that allow invalidation in its provisioned Nginx cache tree, plus private job state.

The MU plugin submits either a canonical page path or a whole-site purge with a request ID. The receiving socket and operator-managed site record determine the target. For a panel button, check the user's current site grant before submission and verify it again when executing queued work after a site transfer. PHP and the panel have different peer identities and should use separate authorized entry points. Both can use the same job contract and execution logic. If a PHP UID serves several mutually untrusted sites, isolate the PHP identities before granting per-site purge.

Use the [TLS job journal](../panel/internal/tlsgateway/journal.go) as a reference for durable request IDs and restart recovery. Keep cache jobs in their own SQLite state. Acknowledge acceptance after commit, report completion after verification, and schedule pending or interrupted work on restart even when no new WordPress event arrives. Give the MU plugin a bounded retry with the same request ID if the socket is temporarily unavailable. Publish cache units and the binary under a cache component lifecycle that can operate on a host with the panel UI disabled or uninstalled. CLI provisioning remains responsible for zone creation and Nginx reloads.

Before rollout, repeat the two-site test through the real Go worker and MU plugin. Stop the panel web service during a purge, restart the worker immediately after acceptance, and reassign a site with a pending job. Verify that the accepted job recovers, a revoked grant cannot affect the new owner, and the control site stays warm. These are acceptance criteria for the proposed Go implementation.

## Two-site experiment

The fixture used Nginx 1.22.1, Debian's `libnginx-mod-http-cache-purge` 1:2.3-4, PHP CGI, two distinct zones and directories, and two pages per site. The origin version was changed behind both warm caches. Each assertion checked the response body and the `X-Cache` header.

| Operation | Site A | Site B |
|---|---|---|
| Purge A's article using the per-URL HTTP module | Article MISS with new body, homepage HIT with original body | Both pages HIT with original bodies |
| Clear only A's cache files as the cache worker user | Both pages MISS with new bodies, then HIT | Both pages HIT with original bodies |
| Fire the Autoptimize event under the site PHP identity, submit A's job, then process it | One Autoptimize event, one upstream Helper action and one after-purge event. Both pages MISS with origin version 3, then HIT | Both pages HIT with original bodies |
| Try the Torden-style directive on this Debian package | `nginx -t` rejected `purge_all` with `expected "from" keyword` | Tested in the disposable configuration only |

The hook test used the site's WordPress hook dispatcher and the installed plugin class files. Registrations were wired in the fixture and the job was consumed manually. The PHP producer could not write either cache root. The experiment did not exercise the WordPress admin UI, a live Autoptimize asset clear, concurrent cache fills, or a deployed queue service.

## Pilot and rollback

Until a site has a dedicated zone and verified full-purge transport, use the working per-URL purge followed by a fresh anonymous GET for changed pages. Batch any high-priority pages affected by a theme release. The batch covers only the URLs listed.

1. Exercise the real WordPress dashboard, WP-CLI and an Autoptimize asset clear on a staging pair. Check versioned CSS/JS, denied cross-site submissions, repeated and concurrent jobs, and recovery after a worker restart. Retain the [existing tracking and bypass tests](../tests/uat/nginx_fastcgi_tracking.sh) for logged-in sessions, functional query strings and marketing parameters. Cover single-site WordPress first. Define purge scope separately for multisite networks and mapped domains.
2. Pilot one site. Back up its managed configuration and record its current cache key, bypass rules and active PHP pool identity. Provision the new zone, warm priority URLs, and verify a full purge with two sentinel pages and an unaffected control site. Measure origin TTFB, cache HIT rate and asset errors separately from Lighthouse.
3. Migrate other vhosts individually. For rollback, restore the previous routing and WordPress integration together. Explicitly refresh legacy entries for the returning site before serving them again. Retire the shared zone only after the last vhost has migrated.

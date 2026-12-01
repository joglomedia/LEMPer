# Implementation handoff — per-site FastCGI cache for LEMPer

**Owner:** LEMPer hosting-panel counterpart. **First release target:** a managed, single-site WordPress installation on a shared LEMPer host. The core CLI provisions isolated FastCGI and proxy zones. The worker journals operator jobs and accepts WordPress jobs over a separate socket for enrolled PHP accounts. The MU plugin bridges upstream purge events and optionally retains retired assets. Automated package lifecycle, panel actions and live migration remain open. [Core CLI commands](../FEATURES.md#dedicated-fastcgi-and-reverse-proxy-caches) · [WordPress setup](#wordpress-mu-plugin)

## Assignment

Deliver one workflow from WordPress, the operator CLI and the hosting panel. An edit invalidates the affected URLs. Clearing Autoptimize assets invalidates the site's HTML. A neighboring site keeps its warm entries. The WordPress path must continue to work when the panel UI is stopped, updated or removed. Keep Autoptimize and Nginx Helper on their upstream release channels.

Start from the current branch and read the applicable [agent instructions](../../AGENTS.md). At handoff, hosting account management was committed in `e304335` on `feat/hosting-panel`, with application gateway work already in progress. Recheck HEAD and the working tree. Coordinate shared Go dispatch, gateway, packaging and panel task-list changes with their current owner. Use a separate worktree if useful. Keep the existing Task 09 owners and numbering intact. [Panel priorities](TASKS.md) · [Panel architecture](ARCHITECTURE.md)

**First deliverable:** a two-site fixture and a versioned manifest/API example that Bash, Go and PHP agree on. Land the vertical slice from a real WordPress purge to verified HTML on two disposable sites before adding the panel button. At each milestone report the diff, exact checks, pass/fail evidence and any remaining dependency. Production rollout is a separately scheduled operator step.

## Source map

| Change | Start here |
|---|---|
| Site enrollment, cache rendering and lifecycle | [Site provisioning](../../lib/services/site/provision.sh), [Nginx feature toggle](../../lib/services/nginx/features.sh), [cache sizing](../../lib/services/nginx/configure.sh), [module lifecycle](../MODULE_DECOMPOSITION.md) |
| Cache lookup and purge key | [HTTP maps and key](../../etc/nginx/fastcgi_cache), [zone declaration](../../etc/nginx/includes/fastcgi_cache_path.conf), [PHP location](../../etc/nginx/includes/fastcgi_cache.conf), [purge route](../../etc/nginx/includes/rules_fastcgi_cache.conf) |
| WordPress provisioning | [WordPress and multisite skeletons](../../lib/services/site/skeletons.sh). Add the MU plugin as a versioned, LEMPer-owned artifact. Detect and preserve user-managed files on reinstall or removal. |
| Go entry point, job state and authority | [Mode dispatcher](../../panel/cmd/lemper-panel/main.go), [socket activation](../../panel/internal/activation/listener.go), [peer identity](../../panel/internal/gateway/unix.go), [TLS job journal](../../panel/internal/tlsgateway/journal.go), [site grants](INVENTORY_V1.md) |
| Signed artifact, systemd and integration tests | [Release builder](../../scripts/build_panel_release.sh), [packaging](PACKAGING.md), [installed package test](../../tests/uat/panel_package.sh), [existing FastCGI tests](../../tests/uat/nginx_fastcgi_tracking.sh) |

## Contract to freeze in the first change

**Site binding.** CLI provisioning writes a root-owned manifest with a stable site ID, ownership generation, permitted submitting UID, canonical host and aliases, zone name, disk root, verified purge-key format and allowed warm targets. Keep the job journal outside the cache tree. Revalidate ownership and generation before mutation and when serving job status. Site transfers must revoke the former binding and drain or invalidate outstanding work before the new binding goes live. Multiple PHP pools running under one Unix UID have one trust boundary. Sites that need independent tenant authority need distinct identities.

**Submission.** Proposed v1 contract over a site-bound Unix socket. The plugin sends a local canonical path only for a page operation. The receiver derives the site, zone and origin from its trusted binding. Example request to `POST /v1/jobs`:

```json
{"request_id":"a26915e6-a179-4d23-8654-2f74ab5b4bc2","operation":"purge_url","path":"/batik-simbut-banten/"}
```

Use `{"request_id":"3d76d02b-4c41-4cf3-8599-39d58b5ce7c7","operation":"purge_site"}` for a full purge. Return HTTP 202 and a job ID only after durable acceptance. An identical retry under the same binding returns the existing job. Reusing an ID with different content returns a conflict. Provide authorized `GET /v1/jobs/{job_id}` with queued, running, verified, failed or revoked state and a diagnostic reason. Reject absolute URLs, control characters, ambiguous paths and caller-supplied cache roots or hosts. Preserve the escaped path semantics used by Nginx, including UTF-8 permalinks. Cap queue depth, payload size and verification concurrency per site and across the host.

**Execution.** Serialize destructive work per site. A pending full purge may absorb earlier URL jobs and should link their outcomes. A new change arriving during execution must survive as a later pass. Recover accepted jobs after a crash or reboot even if WordPress receives no further traffic. Retry transient failures with backoff. Recheck the site grant on every retry. Track cache removal and the subsequent warm/verification step separately so a failed warm can be retried without repeatedly evicting good HTML.

## Delivery roadmap

| Phase | Depends on | Implementation and evidence required to close |
|---|---|---|
| **1. Contract and fixture** | Existing site inventory | Create two sites A/B with distinct UIDs, Nginx zones, cache directories and distinguishable origin body versions. Capture two warm paths per site. Record the live and template cache-key formats as separate fixtures, and agree on socket, manifest and job schemas. Show both sites HIT before changing either origin. |
| **2. Per-vhost Nginx and CLI** | 1 | Generate an HTTP-level cache path/zone and matching PHP and purge configuration from one site record. Distribute host RAM/disk budgets across enabled sites. Support aliases, add/enable/disable, repeat-run, dry-run, upgrade and remove. Keep the shared zone for unmigrated sites. Stage and validate the complete Nginx configuration, restore on reload failure. Demonstrate a targeted purge in A and two untouched HITs in B. |
| **3. Go worker and host lifecycle** | 1 and 2 | Add `cache-worker` mode to the existing Go binary. Implement per-site job storage, URL and site operations, restart recovery and verification. Provision dedicated systemd service/socket bindings and a signed binary usable on a host with no panel web service. Give the worker access to the site's actual Nginx-created cache subdirectories and its private state. Prove filesystem permissions and systemd restrictions after a cold fill. Expose submit/status via `lemperctl` using the same job logic. |
| **4. WordPress and asset lifecycle** | 3 | Install the MU plugin only for enrolled sites. Bridge the upstream hooks, retry interrupted submissions with the same ID, and show queued/failed/verified states truthfully. Test an edit, the real Autoptimize dashboard clear, Nginx Helper's dashboard action and WP-CLI. Serve old hashed assets during the HTML overlap window. Publish evidence from the actual plugin/runtime versions. This closes the first usable release. |
| **5. Hosting panel controls** | 3 and existing site grants | Add purge URL, purge site and job status on an owned site's page. Reuse the current session, CSRF, authorization and site-generation checks. The panel and PHP use entry points authorized for their respective identities. Exercise cross-tenant denial, stale grants, repeated clicks and an unavailable worker. A panel UI outage must leave phase 4 usable. |
| **6. Packaging, staging and pilot** | 2–5 | Test install, update, rollback, stop/start and removal with cache-only, panel-only and combined installations. Run the acceptance matrix below on disposable hosts, then stage two real WordPress sites. Deliver a single-vhost pilot runbook with rollback and attach actual evidence before reporting rollout readiness. |

### Decisions for the implementer

- **Nginx.** Give each cache-enabled logical site its own zone and directory. Aliases may share the zone and still have different host keys. Source both read and purge keys from the same rendering contract. The inspected production key includes a literal `GET`, while the current repository key omits it. Preserve tracking-only query normalization, GET/HEAD behavior and private-session bypasses. Inventory optional HTML caches that may answer before FastCGI, including the WordPress Super Cache profile.
- **Worker permissions and transport.** Keep browser handlers, account gateways and tenant file workers at their current privilege levels. Isolate the cache service to the provisioned root and job state. A writable systemd mount still requires valid Unix permissions on Nginx-created hash directories. A private socket with peer checks provides caller identity. Restrict native purge access as well, so another local PHP process cannot directly select a different vhost's purge target. The current activation helper accepts exactly one listener. Give separate callers a gateway or service entry point with the correct grant, or deliberately extend activation with compatibility tests. Preserve the existing one-listener services.
- **Purge backend.** Use the native per-key module against the exact normalized key where supported. For a site-wide purge, support walking only its verified directory, retaining the root, preventing symlink/mount escapes and surfacing partial failures. Debian 12's tested module rejected the Torden `purge_all` directive. Feature-detect other builds through behavior. Advertise only supported operations and keep existing working cache configurations operable when the optional module is absent.
- **WordPress hook ownership.** Under managed `get_request` mode, preserve Nginx Helper's dependency calculation for posts, old permalinks and archive pages. Intercept only its own per-URL HTTP calls. Use `rt_nginx_helper_after_fastcgi_purge_all` for its manual/CLI full-purge paths. Configure its filesystem pass to an empty, stack-owned read-only directory visible inside the PHP pool. Handle `autoptimize_action_cachepurged` directly as well and coalesce a propagated clear reaching both hooks. A shutdown hook firing establishes submission only. Preserve Autoptimize's behavior for clears with propagation deliberately disabled. Persist an unacknowledged event for bounded retry even after that PHP request exits.
- **Asset and fill races.** For changes that retire hashed files, retain old URLs *before* Autoptimize deletes them. Validate the retention mechanism on the actual plugin, for the effective HTML TTL plus stale-serving/CDN windows. Check both a browser holding yesterday's HTML and a new anonymous navigation. During an overlapping origin fill, a directory walk can finish before old HTML is written back. Reconcile the in-flight generation or drain and repeat invalidation before declaring verification. Use a fixed-vhost loopback origin, the registered hostname/SNI and bounded anonymous GETs. Verify freshness against a known release marker or origin observation. An unchanged page may legitimately have the same HTML after a redundant purge.
- **Packaging.** Core Bash owns provisioning, permissions and Nginx reload. Use the shared Go build and release signing. Track which installed components require the binary and manage worker units independently from the panel UI. Exercise recovery at boot with no incoming socket request. Keep previous asset copies, job state and rollback metadata outside paths cleared by a purge. Scope the initial pilot to single-site WordPress. Document multisite scope and mapped domains before enrolling a network.

## Acceptance matrix

Use a new body marker for each fixture origin while the previous generation is still cached. Record response body/version, HTTP status and `X-FastCGI-Cache` for each URL. Record the job ID, transitions and ownership generation. In production, use an unaffected registered control URL with the operator. The disposable A/B fixture is the place to exercise failures and cross-site denials.

| Test | Required observation |
|---|---|
| Purge A's article | A article yields current body, then HIT. A home and both B pages retain their original warm bodies. An allowed tracking-only variant shares the article result. |
| Full purge from WordPress | Actual Autoptimize clear creates one effective full purge. Two A pages serve the current generation and warm to HIT. Both B pages stay HIT with their original bodies. New and retained referenced assets return HTTP 200 with the correct MIME. Verify dashboard and WP-CLI paths too. |
| HTTP and authorization | Logged-in/cart/admin/functional-query traffic keeps its expected bypass. An ungranted peer, forged site field, other tenant's job ID and old owner after transfer cannot submit, read or complete a job for the other site. |
| Overlap, retries and failure | Inject a duplicate request, a new edit during purge, an old in-flight fill, socket outage, partial cache deletion and a failed warm. Observe deduplication, later-pass execution, bounded retry and a visible failure if verification cannot complete. |
| Process and packaging | Stop the panel UI before a WordPress submit. Kill the cache worker immediately after acceptance and again after invalidation. Reboot with queued work and no new traffic. Verify recovery, independently working WordPress, and correct component ownership on uninstall/rollback. |
| Migration | Exercise legacy plus dedicated zones at once, alias host keys, PHP pool restrictions, package/source module differences, failed `nginx -t` and failed reload. A dry-run writes nothing. An interrupted migration or rollback preserves site B and the last known working A configuration. |

Follow the repository's Linux CI. The existing commands below are starting points. Add tests through the new installed entry points to cover the matrix. Run the Nginx and package UAT only in the designated disposable Debian/Ubuntu environments with their documented prerequisites.

```sh
(cd panel && go test -mod=readonly -race ./... && go vet ./...)
bats tests/unit/nginx_vhost_templates.bats tests/unit/panel_lifecycle.bats
bash tests/uat/nginx_fastcgi_tracking.sh
git diff --check
```

Lint changed PHP with `php -l`. Run Bash syntax checks and ShellCheck on affected scripts. Exercise the signed installed package on Debian 12 and Ubuntu 24.04 and record actual build, module, PHP, WordPress and plugin versions. Label each platform as built or runtime-tested. [CI commands](../../.github/workflows/main.yml) · [Package fixture builder](../../tests/uat/panel_package_build.sh) · [Disposable package runner](../../tests/uat/panel_package_container.sh)

## Operator cache worker

This pilot uses the existing v1 job envelope on a root-only Unix socket. It uses
the dedicated cache's lookup generation and the shared core operation lock.
The worker changes only the enrolled vhost, then compares an anonymous
cache-bypass response to a subsequent cached HIT at the fixed loopback origin.
Jobs persist before the worker acknowledges them. An interrupted mutation
reuses its recorded generation. A superseding vhost change fences an older
request. A retry after invalidation resumes verification on the existing key.

1. Enable the dedicated cache and confirm the site listens on loopback. Set a
   canonical probe scheme and port that Nginx serves locally. HTTPS requires a
   certificate trusted for the site's hostname. Choose one to four anonymous
   warm paths. The probe requires HTTP 200, stable content no larger than 2 MiB,
   and Nginx's `X-FastCGI-Cache` or `X-Cache-Status` response header. For a
   reverse-proxy location, publish the latter from
   `$upstream_cache_status` alongside its established response headers.
   [Cache enrollment](../FEATURES.md#dedicated-fastcgi-and-reverse-proxy-caches)
2. Install a verified Linux build that includes `cache-worker` at
   `/usr/local/lib/lemper-cache/lemper-panel`, owned by root and mode `0755`.
   Install the cache service and socket templates from the same core release
   in `/etc/systemd/system/`. The worker uses the matching
   `/opt/lemper/current/scripts/cache_job.sh` adapter. Its binary path, units
   and state are independent of the panel UI.
   [Binary signature and digest verification](PACKAGING.md)
3. Create `/etc/lemper/cache-operator` and
   `/var/lib/lemper/cache-operator/shop` as root, mode `0700`.
   Save the following as `/etc/lemper/cache-operator/shop.json`, mode `0600`.
   Use one binding per registered vhost. The site ID selects the unit and
   journal. Neither the job request nor the warm path selects a host or port.

   ```json
   {"version":1,"site_id":"shop","generation":1,"domain":"shop.example.com","backend":"fastcgi","scheme":"https","port":443,"warm_paths":["/","/article/"]}
   ```

4. Reload systemd and enable the service as well as its socket so queued work
   resumes at boot even before any client connects.

   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now lemper-cache-operator@shop.socket lemper-cache-operator@shop.service
   sudo lemperctl site cache job submit shop purge_url a26915e6-a179-4d23-8654-2f74ab5b4bc2 /article/
   sudo lemperctl site cache job status shop JOB_ID_FROM_SUBMIT
   ```

   Use `purge_site` without a path for the whole site. Retry an interrupted
   submission with the original request ID to recover its existing receipt.
   Each site can hold 16 unfinished jobs and 4,096 total receipts. A failed
   warm can retry up to four attempts, and a later job waits for the earlier
   job to finish. A `verified` whole-site job proves freshness at the configured
   warm paths. WordPress uses the separate enrollment below.

When changing authority, stop the service and socket, hold the core operation
lock while replacing the binding, advance its generation, then start both units.
Jobs from the preceding binding cannot run or be queried through the new binding.
To archive a full journal, stop both units, advance the binding and move the old
state directory to root-only archive storage before recreating its private
directory. Keep the existing journal for an ordinary restart or binary update.
The disposable fixture covers the independent units, queue restart, invalidation
checkpoint, binding replacement and real FastCGI and proxy freshness. It passed
with a fixture-signed arm64 binary on Debian 12 (Nginx 1.22.1, PHP-FPM 8.2.36)
and Ubuntu 24.04 (Nginx 1.24.0, PHP-FPM 8.3.6). The builder also produced and
checked the amd64 artifact. Both installed CI variants run the operator fixture.
[Installed fixture](../../tests/uat/nginx_cache_operator.sh)

## WordPress MU plugin

The integration uses the upstream Nginx Helper calculations, a WordPress
database outbox and the existing disk-backed worker. The outbox retries a
lost response with the original request ID. The worker owns freshness
verification. PHP submits a local path or a site purge through its own
socket, and the operator endpoint and receipts remain root-only. This
keeps the plugin independent of the panel, and the initial rollout can use
the proven Nginx lookup-generation backend without granting PHP write
access to the cache.

1. Enroll a single-site WordPress installation in a dedicated FastCGI zone
   and configure the [operator worker](#operator-cache-worker). Record the
   site's Unix owner with core LEMPer. Assign a distinct Linux UID to every
   website that needs an independent trust boundary. With the service and
   socket stopped, add a `wordpress` object to the protected binding and
   advance its generation under the core operation lock:

   ```json
   "wordpress": {"login":"shop", "uid":12001, "gid":12001}
   ```

   Restart the operator units. The service creates
   `/run/lemper-cache-wordpress/shop/jobs.sock` for this group and checks
   the connecting UID. Admission, status and execution verify the current
   core ownership record. WordPress jobs have four active queue slots per
   site, a separate limit of 4,096 receipts and a host-wide three-second
   interval between reload attempts.
2. Create a root-owned empty directory, mode `0555`, at
   `/var/lib/lemper-cache-wordpress/shop/nginx-helper-empty`. Make that directory
   and the WordPress socket visible to this account's PHP-FPM pool. Append
   `/var/lib/lemper-cache-wordpress/shop` and `/run/lemper-cache-wordpress/shop`
   to this pool's existing `open_basedir` when that restriction is set. PHP needs
   its cURL extension and Unix-socket support. Enable FastCGI purging in Nginx
   Helper. Keep any competing full-page cache disabled during enrollment.
3. Copy [the MU plugin](../../share/wordpress/mu-plugins/lemper-cache.php) and
   [its asset module](../../share/wordpress/mu-plugins/lemper-cache/assets.php)
   into `wp-content/mu-plugins/`, keeping the `lemper-cache/assets.php` relative
   path. Copy files as the site's owner. Compare any existing files with their
   known previous release before replacing them. Set
   `define('LEMPER_CACHE_SITE_ID', 'shop');` in `wp-config.php`. Remove any
   old `RT_WP_NGINX_HELPER_CACHE_PATH` override. Run WordPress cron at least
   once a minute. **Tools → LEMPer Cache** and `wp lemper-cache status` show
   the latest state. `wp lemper-cache retry` runs the same outbox drain as cron.
4. For retired assets, use Autoptimize's static CSS/JS mode and the default
   `wp-content/cache/autoptimize/` directory. Install and include
   [the retained-asset Nginx rules](../../etc/nginx/includes/wordpress_retained_assets.conf)
   in the site's server block with the site's existing PHP-FPM socket in
   the named fallback. Validate and reload Nginx. Then define the integer
   `LEMPER_CACHE_ASSET_SECONDS` in `wp-config.php`. Choose 60 to 604,800
   seconds covering HTML TTL plus any CDN and stale-response overlap.
   Autoptimize retires the directory atomically and old hashed CSS and JS
   remain available at the same public URL. The plugin pauses asset clearing
   when 16 retired directories remain after collection. Custom cache paths
   and multisite need separate enrollment designs.

Helper per-URL calls queue escaped permalinks. A full purge supersedes other
events from that request. More than four unique URLs in one request become
one site purge. Autoptimize's propagated clear and the ensuing Helper hook
coalesce. Its non-propagated clear still retains assets when enabled and
leaves HTML invalidation alone. For provider-wide enrollment, keep the
bridge and durable job API and move invalidation into the running cache
backend. Use capability-tested native key purges for URL jobs and a
per-site generation switch for full purges. This avoids a host-wide worker
reload for each edit and keeps in-flight responses on the retired key.

For rollback, stop the site's service and socket, remove the site's optional
`wordpress` binding under the operation lock and advance the generation.
Remove `LEMPER_CACHE_SITE_ID` and clear the `lemper_cache_drain` cron event.
Keep `LEMPER_CACHE_ASSET_SECONDS`, the plugin files and the retained-asset
fallback until previous HTML expires.
Archive the WordPress outbox and worker journal if needed for recovery.

The disposable WordPress fixture passed on Debian 12 arm64 (Nginx 1.22.1,
PHP-FPM 8.2.36) and Ubuntu 24.04 arm64 (Nginx 1.24.0, PHP-FPM 8.3.6).
Both used WordPress 7.1.5, Nginx Helper 2.4.1, Autoptimize 3.1.17 and
WP-CLI 2.12.0. With the panel absent, a WordPress edit survived a socket
outage. Authenticated dashboard requests and WP-CLI reached verified
receipts. A single Autoptimize job refreshed two WordPress pages, kept the
old stylesheet URL working and left both neighboring pages at HIT. An
actionless clear preserved the HTML generation. Changing the core owner
denied the former account on submission and status. [Disposable fixture](../../tests/uat/wordpress_cache_bridge.bash)

## Production pilot, rollback and operator handover

1. **Inventory.** Use ProduksiBatik as the pilot candidate. Record exact vhost, cache key/zone, aliases, FPM identity and open_basedir, OPcache policy, installed plugin modes, TTLs, alternate HTML caches and six existing warm URLs. Back up the active vhost/includes, managed WordPress settings, MU-plugin state and unit/manifest versions. Take a baseline of anonymous TTFB, HIT/MISS/BYPASS and first-party asset errors. Keep credentials and raw visitor identifiers out of evidence.
2. **Cut over one site.** Install the worker and check its socket, permissions and job journal before enabling the bridge. Stage the asset retention path first. Coordinate the site-specific Nginx switch with activation of the bridge, reload after validating the full config, refresh PHP OPcache as required, and warm the priority URLs. Exercise one URL purge and one site purge scoped to the new zone. Verify HTML, CSS/JS, aliases and control-site HITs. Separate warmer/test requests from user traffic when comparing cache hit rate and TTFB.
3. **Roll back on failed isolation, stale HTML/assets, persistent queue failure or cold-cache pressure the origin cannot sustain.** Stop new submissions for A, quiesce in-flight jobs and retire its current binding generation. Restore the previous vhost and WordPress integration as a pair. Before returning traffic to the legacy route, use bypass or a fresh site-specific key namespace until that site's legacy pages are fresh or expired. Keep previous assets reachable. Validate Nginx, reload, warm and verify A and B. Preserve the journal for diagnosis. Never flush the shared zone to roll back one site.
4. **Close out.** Supply the operator with enable/disable, per-URL/site purge, status, recovery, asset retention and rollback commands as actually implemented. Attach the two-site observations, job/retry counts, oldest pending age, purge/warm durations, asset errors and HIT/MISS/BYPASS samples. Report shipped, staged and live status separately. Decide on the next vhost from that evidence. Field LCP can be reviewed after the CrUX window turns over.

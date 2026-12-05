# FastCGI cache contract v1

Phase 1 defines a site binding and the HTTP messages for a durable cache job. The executable fixture runs two Nginx vhosts and two PHP-FPM pools. Its manifest and socket paths below describe that fixture. The installed worker reuses the job envelope with the operator manifest under `/etc/lemper/cache-operator`, a separate PHP socket for enrolled WordPress sites, and a narrower path alphabet of letters, digits, `._~/-` and valid percent escapes. Browser purge actions remain open. [Installed operator and WordPress contracts](FASTCGI_CACHE_HANDOFF.md#operator-cache-worker) · [Isolation proposal](../FASTCGI_CACHE_ISOLATION_PROPOSAL.md)

## Site binding

The provisioner owns `/etc/lemper/cache/sites/<site_id>.json` as root. `site_id` is the persistent inventory site resource ID. `generation` is its positive ownership generation. `submit_uid` is the independently verified PHP pool UID. On transfer, retire the old binding and drain or revoke its jobs before enabling the new generation. Pools sharing a UID share submission authority. [Inventory identity and generation](INVENTORY_V1.md) · [Site A manifest](../../tests/uat/fastcgi_cache_v1/site-a.json) · [Site B manifest](../../tests/uat/fastcgi_cache_v1/site-b.json)

| Manifest field | v1 meaning |
|---|---|
| `version` | Integer `1`. Reject unsupported versions. |
| `canonical_host`, `aliases`, `scheme` | Registered hostnames and HTTP or HTTPS scheme. Resolve verification requests to the site's fixed loopback listener using the registered host and, for HTTPS, SNI. Aliases share the zone and have separate host keys. |
| `zone`, `cache_root`, `key_format` | Dedicated Nginx zone, absolute sibling cache directory and verified key layout. The format is an enum with the two values below. |
| `warm_paths` | Allowed anonymous verification paths for a full purge on the canonical host. A URL job invalidates the submitted path for the registered host keys and verifies that exact path on the canonical origin. |
| `socket`, `journal` | Site-bound Unix stream socket and private SQLite job database outside every cache tree. Protect the manifest, parent directories and journal from tenant writes. |

The handoff records a literal `GET` in the inspected live key. Site A models that observation using the scheme/method/host order also present in the repository before `6f8461d`. Site B inherits the current template's `$scheme$host$cache_uri`. The test uses synthetic hosts and HTTP, reads both stored `KEY:` lines, and checks their MD5 filenames in their respective roots. Enrollment on another host requires checking its actual rendered key. [Prior observation](FASTCGI_CACHE_HANDOFF.md#decisions-for-the-implementer) · [Current template](../../etc/nginx/fastcgi_cache) · [Separate key vectors](../../tests/uat/fastcgi_cache_v1/keys.json)

| Format | Stored key for the fixture article |
|---|---|
| `scheme-get-host-path` | `httpGETa.cache.test/caf%C3%A9/` |
| `scheme-host-path` | `httpb.cache.test/caf%C3%A9/` |

## Submit and poll

Use HTTP/1.1 over the site's private Unix socket with JSON bodies. For example, site A uses `/run/lemper/cache/site-a.sock`. Protect the socket parent from tenant replacement and grant the bound pool connect access. On every POST and GET, check Linux `SO_PEERCRED` against the socket's current binding. The receiver derives the site, generation, hosts, zone, paths and journal from that binding. On status reads, match the job's recorded site, UID and generation to the current binding before returning any fields. [Wire examples and expected responses](../../tests/uat/fastcgi_cache_v1/api.json) · [Go contract](../../panel/internal/cachecontract/v1.go)

```http
POST /v1/jobs HTTP/1.1
Host: localhost
Content-Type: application/json
Content-Length: 98

{"request_id":"a26915e6-a179-4d23-8654-2f74ab5b4bc2","operation":"purge_url","path":"/caf%C3%A9/"}
```

* `purge_url` requires exactly `request_id`, `operation` and `path`. `purge_site` takes only the first two. IDs use lowercase hex UUID spelling. Limit the JSON body to 4,096 bytes. Reject duplicate, unknown or wrongly typed fields.
* The path starts with one slash, uses ASCII URI path characters and valid percent escapes, and is at most 2,048 bytes. Decode a copy to check UTF-8, control characters and dot segments. Reject authorities, empty interior segments, queries, fragments, backslashes and escaped separators (`%2F`, `%5C`, `%3F`, `%23`, `%25`, case-insensitively). Keep the original escaped spelling for equality, cache lookup and verification. [Valid and invalid requests](../../tests/uat/fastcgi_cache_v1/requests.json)
* Commit the binding, request ID, operation, original path, job ID and queued state atomically before returning **202** with `{"job_id":"641eaef8-1759-496c-a437-3cc910e656d4"}`. The deduplication key is `(site_id, generation, submit_uid, request_id)`. An identical retry returns the same acknowledgement, including after a lost response. A different operation or path under that ID returns **409**. JSON member order is immaterial.
* Poll `GET /v1/jobs/641eaef8-1759-496c-a437-3cc910e656d4` on the same socket. **200** carries `job_id`, `request_id`, `site_id`, `generation`, `state` and `reason`. States are `queued`, `running`, `verified`, `failed` and `revoked`. Reason is null for the first three and a diagnostic code for the last two. Verification requires a freshness check. A worker must recover durable jobs at startup, recheck the binding before mutation and checkpoint removal separately from warming.
* Error bodies contain only an `error` code. **400** rejects an invalid submission, **403** a disallowed peer, and **404** conceals unknown or foreign jobs from a current peer. **429** signals a full queue and **503** a temporarily unavailable worker or journal. Retry a transient failure with the original ID. Apply per-site and host limits to queue depth and verification concurrency.

## Reproduce on disposable Linux

Run from the checkout root. The image build installs the Debian fixture dependencies. Each run creates a fresh Podman container with default container privileges, loopback networking and a read-only checkout. Container root creates the two synthetic users. Removing the container discards the users, pools and cache files.

```bash
podman build --build-arg GO_VERSION="$(awk '$1 == "go" {print $2}' panel/go.mod)" \
    -t localhost/lemper-fastcgi-contract:v1 -f tests/uat/fastcgi_cache_v1/Containerfile tests/uat/fastcgi_cache_v1
podman run --rm --network none -v "$PWD:/source:ro" localhost/lemper-fastcgi-contract:v1
```

On 30 November 2026 the fixture passed on Debian 12.15 arm64 with Nginx 1.22.1, PHP-FPM/CLI 8.2.36, Bash 5.2.15, jq 1.6 and Go 1.27.4. Bash/jq read two bindings and rejected four invalid variants. PHP produced two POST bodies, jq compared them to the examples, and Go decoded the PHP output. PHP and Go also checked 30 request vectors and 14 HTTP examples. The runner checked Bash syntax, ShellCheck, Bashate, PHP lint, Go race tests and vet, and Nginx and PHP-FPM configuration. [Runner](../../tests/uat/fastcgi_cache_v1/run.sh) · [PHP caller](../../tests/uat/fastcgi_cache_v1/contract.php) · [Recorded run](evidence/fastcgi-cache-v1-debian12.txt)

| HTTP 200 on both `/` and `/caf%C3%A9/` | Site A, UID 12001 | Site B, UID 12002 |
|---|---|---|
| Cold then warm, before either origin changed | MISS then HIT, `site-a-v1` | MISS then HIT, `site-b-v1` |
| Direct origin check after both changed | BYPASS, `site-a-v2` | BYPASS, `site-b-v2` |
| Ordinary GET immediately afterwards | HIT, `site-a-v1` | HIT, `site-b-v1` |

Each root contained two cache files. Both PHP identities lacked write access to both roots. These four warm entries provide the starting state for phase 2's targeted purge.

Additional Debian 12 regression checks used a clean export of `4064912` to isolate concurrent branch work. With the cache package and fixtures overlaid, `go test -mod=readonly -race ./...` and `go vet -mod=readonly ./...` passed from `panel/`. An initial panel-only export omitted the Bash inventory projector and failed its integration test. The complete export supplied that dependency. On the base commit, `bats tests/unit/nginx_vhost_templates.bats tests/unit/panel_lifecycle.bats` passed all eight tests and `bash tests/uat/nginx_fastcgi_tracking.sh` passed. The full Bats suite and installed-package matrix were outside this run.

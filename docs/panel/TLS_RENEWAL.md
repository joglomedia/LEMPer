# Renew a managed site's TLS certificate

Panel 0.9.0 lets a hosting user request renewal of an existing Certbot certificate for a
site they own. A named administrator can independently receive a renewal grant on the
administrator HTTPS origin. Each grant identifies one site generation. [Panel installation](PACKAGING.md)

## Prepare the site

Choose an enabled LEMPer site whose Nginx TLS server block uses its exact registered
hostname and document root. The pilot supports a dedicated, single-DNS-name certificate,
the standard `/etc/letsencrypt/live/HOST/` links into one numbered archive revision and
a production Let's Encrypt webroot renewal configuration. The gateway connects to
`127.0.0.1:443` with the site's SNI and checks the leaf against the installed lineage and
system CA store. The adapter rejects shared certificates, wildcard names, a target vhost
marked `default_server`, and configurations whose certificate bindings it cannot establish.

The HTTP-01 webroot for this operation is `/var/lib/letsencrypt`. Its challenge directory
and ancestors, and the Certbot log directory at `/var/log/letsencrypt`, must exist and be
root-controlled. Configure the HTTP listener for this hostname to serve challenge files
before redirecting other requests to HTTPS. This example goes inside its port 80 server block.

```nginx
location ^~ /.well-known/acme-challenge/ {
    alias /var/lib/letsencrypt/.well-known/acme-challenge/;
}
location / {
    return 301 https://customer.example$request_uri;
}
```

Create the challenge directory on the hosting server, validate the vhost with `nginx -t`,
and reload it. If the existing lineage uses the customer's document root, use the installed
Certbot version's supported webroot reconfiguration procedure and verify its HTTP-01 path
before enrollment. The renewal configuration must map this single hostname to the protected
webroot. The gateway accepts the standard certificate/key paths and a bounded set of
webroot options. If `/etc/letsencrypt/cli.ini` exists, the pilot accepts comments and the
distribution's `max-log-backups` and `preconfigured-renewal` settings. The service ignores
per-user Certbot settings. Hosts relying on other global options, custom hooks or other
authenticators can continue to renew through their existing certificate tooling.

## Grant access

In `/etc/lemper/panel/enrollments.json`, add a top-level `tls_renewals` array to the
existing document alongside `subjects` and `resources`. For example, the following entries
authorize the hosting owner `customer-01` and administrator `operator-01` independently.
Include only the accounts that should renew this site.

```json
{
  "tls_renewals": [
    {"actor":"customer-01","site":"site-main","generation":4},
    {"actor":"operator-01","site":"site-main","generation":4}
  ]
}
```

For hosting access the actor must own the site and have a current, published `site.read`
grant for the same generation. Each enrolled subject, login, UID, site and root needs a
matching independent binding. Apply the change using the protected inventory
update procedure and run `sudo /opt/lemper/current/scripts/panel_publish_inventory.sh`.
To withdraw renewal authority, remove the entry and republish. The adapter rechecks the grant
before executing queued work. Disabling the web account separately ends its sessions and
invitations. Advance the site's generation across reassignment or regrant, then update any
grants that should survive. A generation change
also retires generation-scoped file trash. [Inventory and lifecycle bindings](INVENTORY_V1.md)

## Review and submit

Sign in to your hosting or administrator origin and open **Manage TLS certificates**.
Select the site and check its covered hostname, SHA-256 fingerprint and UTC expiry.
Hosting requests use a session-bound form. Administrators must submit within ten minutes
of MFA sign-in. The job page displays its ID and a refresh link. Resubmitting the same
form returns the existing job while the same account, role and grant remain current.

| Result | What the operator can verify |
|---|---|
| Queued or running | The request is recorded. Refresh its status. A concurrent LEMPer CLI operation can hold the shared lock. |
| Renewed | The gateway observed a different leaf with a later expiry, verified on disk and at the local Nginx endpoint. |
| Not due | Certbot succeeded and the current, sufficiently long-lived leaf is still served. |
| Failed | Review the audit reason and any competing CLI operation. Review the current target again before submitting another request. |
| Needs review | The gateway could not establish the outcome. Check the audit and the actual lineage and served leaf before authorizing another attempt. |

## Audit and recover

The root-owned SQLite journal is `/var/lib/lemper-panel-jobs/jobs.db`. Both web services
lack write access. The journal records hosting users as `tenant:<subject>` and retains the
existing administrator subject IDs. Both origins share one queue and the same per-site
conflict checks. On a hosting server with SQLite installed, run this query to read the event history.

```bash
sudo sqlite3 -readonly /var/lib/lemper-panel-jobs/jobs.db \
  'SELECT e.recorded_at, j.id, j.actor, j.site, j.generation, j.domain, e.state, e.reason
   FROM job_events AS e JOIN jobs AS j ON j.id = e.job_id ORDER BY e.sequence;'
```

After an interruption, the gateway inspects the current certificate before acting on a
job recorded as running. If the disk and local listener agree on a replacement with a later
expiry, it records the verified renewal. An unchanged or inconsistent leaf leaves the job in
**Needs review**. Check the Certbot log and Nginx configuration. Compare the on-disk leaf
with the certificate served for the site's SNI, substituting the actual enrolled hostname.

```bash
site_host=customer.example
sudo openssl x509 -in "/etc/letsencrypt/live/$site_host/cert.pem" -noout -sha256 -fingerprint -dates
openssl s_client -connect 127.0.0.1:443 -servername "$site_host" -verify_hostname "$site_host" \
  -verify_return_error -CAfile /etc/ssl/certs/ca-certificates.crt </dev/null |
  openssl x509 -noout -sha256 -fingerprint -dates
```

If disk and listener disagree, reconcile them using the host's normal certificate tooling.
Refresh the original job to recognize a verified replacement while its grant is still current.
If both match the original leaf and expiry, confirm the previous operation has stopped and
review why it was interrupted. To authorize a new attempt, advance the same site's generation
**and** its matching `tls_renewals` grant, then publish. Open a fresh review and submit it.
The journal closes the earlier job as `failed` with reason `superseded_by_reviewed_generation`
and records the newly authorized job separately. Replaying the original form cannot run it again.

Use a consistent SQLite backup to preserve the journal across host recovery. Package removal
retains the journal on the host. [Architecture](ARCHITECTURE.md)

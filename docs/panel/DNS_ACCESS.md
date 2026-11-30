# Manage a customer's DNS zones in the hosting panel

The tenant's **DNS zones** page shows domains for which the operator has verified
control and granted `zone.read`. An external zone shows suggested apex records
and an authoritative check. A local Knot zone shows its enrollment, last
committed revision and any pending revision. Customers manage external records
with their provider. For a local Knot zone, the operator can grant access to
edit record sets after publishing the first complete zone through the CLI.

## Verify and enroll the domain

1. Verify control through the provider's domain-verification process. For
   example, give the customer a fresh, unpredictable TXT challenge and confirm
   it on the domain's current authoritative servers. Record the evidence with
   the customer's hosting assignment. The CLI flag `--verified` records the
   operator's attestation. A successful check of the suggested A and MX
   records is a separate operation.
2. Identify the enrolled hosting subject, its current Linux login
   (hosting UID 1000 or higher, excluding `nobody` and UID 65534)
   and the opaque resource ID to use in the panel. This example uses
   `customer-01`, `bakery` and `zone-bakery`. The examples use documentation
   addresses. Substitute the actual apex address and authoritative server IPs.
3. For external DNS, enroll the approved apex address, one or two numeric
   authoritative server addresses and, optionally, the mail exchange.

   ```bash
   sudo lemperctl dns access enroll bakery.example bakery \
     --subject=customer-01 --resource=zone-bakery --provider=external --verified \
     --ipv4=192.0.2.10 --server=198.51.100.11 --server=203.0.113.12 \
     --mail-host=mail.bakery.example
   ```

   For local Knot, enroll the zone with the DNS core first. On a previous core
   installation, repeating enrollment for the same active owner supplies the
   zone's incarnation. Then enroll the panel access.

   ```bash
   sudo lemperctl dns zone enroll bakery.example bakery
   sudo lemperctl dns access enroll bakery.example bakery \
     --subject=customer-01 --resource=zone-bakery --provider=knot --verified
   ```

4. Copy the 32-hex-digit `incarnation` printed by `access enroll` into a zone
   resource in `/etc/lemper/panel/enrollments.json`. Replace the example value
   below. The independently maintained identity in `current-bindings.json`
   must still match the hosting subject, login and UID.

   ```json
   {"id":"zone-bakery","kind":"zone","key":"bakery.example","owner":"customer-01","generation":1,"incarnation":"0123456789abcdef0123456789abcdef","actions":["zone.read"]}
   ```

5. Publish the inventory with `sudo /opt/lemper/current/scripts/panel_publish_inventory.sh`.
   Have the customer sign in to the tenant origin and open **DNS zones**.
   [Inventory publication](INVENTORY_V1.md#publish-on-an-installed-host)

## Interpret the results

For external zones, the panel host needs the distribution's `dnsutils` package
(included by the core dependency installer) and outbound access to the enrolled servers on UDP and TCP
port 53. **Check authoritative DNS** verifies authoritative answers on each
configured server, agreement on the apex SOA serial, the suggested apex A
address and the optional priority-10 MX. An unreachable server or a mismatch
can give **Not verified**. Registrar delegation, DNSSEC and other record types
require separate checks. [Core DNS checks](../DNS.md#keep-an-existing-provider)

For Knot, **Not published** means the enrollment has no committed revision.
A pending digest identifies a candidate whose publication has yet to finish.
Inspect the core status with `sudo lemperctl dns zone status bakery.example`
and follow the core recovery procedure. [Knot publication and recovery](../DNS.md#enroll-and-publish-a-customer-zone)

## Grant record-set editing for local Knot

Start with a verified Knot enrollment and a committed, unsigned zone that the
primary is serving. Preserve the zone's ID, owner and incarnation. In the
root-owned panel enrollment, advance the grant generation and grant both
`zone.read` and `zone.edit`. When replacing grants on an installed host,
take an exclusive flock on `/run/lemper/operation.lock`, then an exclusive
flock on the `/run/lemper-panel-inventory` directory itself. Read the current
enrollment, apply the change and replace it by atomic rename with ownership
`root:root` and mode `0600`. Release both locks before running the inventory
publisher, which takes its own locks. Use the same order when revoking a grant.

```json
{"id":"zone-bakery","kind":"zone","key":"bakery.example","owner":"customer-01","generation":2,"incarnation":"0123456789abcdef0123456789abcdef","actions":["zone.read","zone.edit"]}
```

To keep a name under operator control, add its relative owner to the zone's
root-owned `/etc/knot/lemper/zones/bakery.example/panel-reserved` file, one name
per line. For example, a line containing `billing` reserves both
`billing.bakery.example` and names below it. Use a mode-`0600` file, replace it
atomically under the core operation lock and keep it with the zone's backups.
The editor also protects delegation and nameserver records, DNS authority and
the ACME, DKIM and DMARC namespaces.

On the tenant's DNS page, open the records for the zone. Use `@` for its apex
or a relative owner such as `www`. Each edit replaces one complete record set
at that owner and type. For example, to add an address to an existing A set,
include both the existing address and the new one. Enter one value per line,
use fully qualified targets for CNAME and MX, and supply the MX priority before
its target. Review the old and new values, TTL and proposed SOA serial before
confirming. To delete a set, preview an empty value list with TTL zero.

The editor accepts canonical zones of up to 256 KiB and 1,024 records. It
shows the complete existing set and accepts up to 16 values in a replacement.
TTL is measured in seconds, from 0 through 2,147,483,647. Each editable TXT
value is one printable ASCII string of up to 255 bytes. Use the operator CLI
for multi-string or binary TXT records, larger zones and wildcard delegations.
The reservation file supports up to 128 names and 16 KiB.

If another operator or tenant publishes a revision first, reopen the records
and review the edit against that revision. A verified primary has served the
new revision. Secondaries show **Verified** when every configured peer returns
the expected authoritative SOA serial over both UDP and TCP. A stale answer
or a timeout shows **Unconfirmed**. A pending primary publication needs operator review
through `lemperctl dns zone status DOMAIN`. The operator can resume the pending
revision or roll back to the previous contents with a newer serial.
[Operator recovery](../DNS.md#recovery-retirement-and-scope)

Operators can match an attempted publication to its outcome by the subject,
zone, generation, base and candidate digests in
`/var/lib/lemper-panel-dns-edit/audit.jsonl`. The gateway retains the previous
log as `audit.previous.jsonl`. Each root-only file is bounded to 1 MiB.
An attempt without a recorded outcome calls for checking the core zone status
and the served SOA serial before retrying. Record values stay out of the audit log.

## Withdraw or change access

Run `sudo lemperctl dns access revoke bakery.example` to withdraw the binding.
The panel checks it again on subsequent reads and before returning an
authoritative result. Remove the old panel grant and republish the inventory.
Revoking panel access preserves the provider's records and the core zone.

For a transfer, provider change or change of check targets, revoke the previous
binding, verify the assignment, enroll the new settings and publish the new
incarnation with an advanced grant generation. Retiring and re-enrolling a Knot
zone also requires revoking the old access descriptor, enrolling access again
and publishing the new pin.

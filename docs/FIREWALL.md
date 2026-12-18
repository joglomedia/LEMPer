# Native nftables firewall

`FW_CONFIGURATOR=nftables` selects the native backend in server-security setup.
UFW remains the default. The native component also has install/remove/update and
service control through `lemperctl stack ... nftables`.

```bash
sudo lemperctl stack install nftables --yes
sudo lemperctl firewall status
sudo lemperctl firewall check
sudo lemperctl firewall apply --dry-run
```

The driver owns only `table inet lemper`. An atomic transaction replaces that
table without `flush ruleset`, preserving unrelated firewall/NAT tables. It refuses
an existing unmarked table or configuration. The input chain denies unsolicited
traffic, accepts loopback and established/related connections, preserves IPv4/IPv6
ICMP, and opens configured SSH plus existing web/admin ports. Mail, remote MySQL,
FTP passive ranges and HTTP/3 UDP follow their existing configuration flags.
Outbound and forwarding policies owned by other software are retained.

Rules persist at `/etc/lemper/firewall/current.nft`; `lemper-nftables.service`
loads them at boot and validates through the native nft CLI. Other security layers
can still reject traffic allowed by this table. Changing a firewall does not
change authentication or service listener configuration.

## SSH recovery and confirmation

```bash
sudo lemperctl firewall apply
# From a working new SSH connection, before the two-minute deadline:
sudo lemperctl firewall confirm
# Or restore the previous policy:
sudo lemperctl firewall rollback
```

A change made in an SSH session retains the active SSH port and any transition
ports supplied by server setup. The driver arms a transient two-minute systemd
rollback timer before changing rules. Its root-owned recovery runner does not
load private configuration or require a bootstrapped CLI; a dedicated firewall
mutex lets recovery proceed while unrelated backup operations hold the shared lock. Confirm from a verified new login; leaving
it unconfirmed restores the previous scoped table, persistence configuration and
UFW state. Local-console changes confirm automatically. The shared operation lock
prevents a second pending change from replacing the recovery snapshot.

The pending record at `/etc/lemper/firewall/pending.meta` records the source,
revision, request ID, subject, grant generation and two-minute deadline. A
root-private receipt under `/etc/lemper/firewall/receipts/<request-id>` records
`pending`, `confirmed` or `rolled_back`, so a repeated request can be recognized
without replacing a different pending change. Confirm and rollback update the
receipt and clear the pending record.

An operator whose localhost stack grant includes `security.read` can inspect the
last published firewall backend, LEMPer policy state, pending rollback deadline
and observed non-loopback listeners at the panel's **Security** view. A separate
`firewall.review` action permits a read-only SSH management-path review: the
operator submits 1–20 proposed TCP ports and receives current sshd ports, observed
non-loopback listeners, warnings, validation state and a revision bound to the
current publication. The review does not edit nftables, UFW, systemd or
configuration. The browser view keeps apply hidden. Confirmation and rollback
remain available through the host CLI recovery paths above, including when the
panel is unavailable.

The same `firewall.review` action permits a review-only typed policy preview. The
operator enters up to 32 TCP or UDP rules, each with one port and 1–8 IPv4/IPv6 CIDR
sources. The preview reports the candidate `table inet lemper` ruleset, IPv4 and IPv6
reachability, affected non-loopback listeners and services, current sshd coverage and
warnings when the proposed management path drops a configured SSH port. It preserves
loopback, established/related connections and ICMP in the candidate, refuses a ruleset
that nft rejects, and never edits nftables, UFW, systemd, provider or unrelated tables.
Unavailable probes mark the evidence incomplete. The browser UI keeps apply hidden.

A separate `firewall.apply` grant permits the local root-owned services gateway to
apply one exact reviewed typed policy. The request carries the subject, current grant
generation, caller request ID, candidate revision and canonical rules. The host
rechecks the current `firewall.apply` authority and generation, binds the candidate
revision to the installation, subject, authority and canonical ruleset, verifies that
current sshd ports remain covered, and runs `nft -c` before writing. A reviewed apply
always arms the two-minute rollback timer before changing only `table inet lemper`,
records a pending receipt, and returns `pending`; an idempotent replay of the same
request can return `confirmed`. Confirmation still requires a fresh SSH session or
provider console. Browser apply remains disabled until the disposable-host acceptance
matrix covers timer recovery with the panel stopped, IPv4 and IPv6 reachability, a
failed new SSH connection and preservation of unrelated tables.

## UFW migration

```bash
sudo lemperctl firewall apply --migrate-from-ufw
sudo lemperctl firewall confirm
```

An active UFW configuration requires explicit migration. Native rules are staged
and validated first, then installed before UFW is disabled. Rollback restores
UFW's previous enabled state. Existing CSF/APF installations require an explicit
separate migration; the driver preserves them and refuses automatic replacement.
Do not run parallel firewall administrators against a live SSH transition.

```bash
sudo lemperctl firewall remove --yes
```

Removal deletes only the managed table and disables its unit, retaining configuration
for review. It may leave incoming traffic governed only by other firewall layers;
use an intentional replacement policy. Container UAT verified allowed/blocked
IPv4 and IPv6 connections, actual SSH key authentication, recovery callbacks,
UFW migration/rollback and retention of an unrelated table. Production networking,
provider firewalls and other distro/architecture combinations need their own tests.

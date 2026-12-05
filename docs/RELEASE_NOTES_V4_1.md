# LEMPer 4.1.0

The first release candidate is `v4.1.0-rc.1`. Use the versioned bootstrap
download for prerelease testing. It installs into `/opt/lemper/4.1.0-rc.1`.
[Installation guide](https://github.com/joglomedia/LEMPer/blob/release/v4.1.0/docs/INSTALLATION.md)

Hosting providers can now run an authoritative DNS primary with Knot. External DNS is the
default. Sites, mailboxes and certificates continue to work with their existing DNS providers.

## Hosting customer zones

- Use `lemperctl dns plan` to preview records and `lemperctl dns check` to query each
  authoritative server over UDP and TCP. Both commands also work with external providers.
- To host DNS, configure the primary role, listener and transfer peers in the protected profile,
  then run `sudo lemperctl stack install dns`. A hidden primary can publish to multiple
  secondaries with a separate TSIG key for each peer.
- Enroll each customer's zone explicitly. Publication verifies the served records, rejects
  stale edits and keeps a revision for recovery. Configuration backups include zone data
  and transfer keys.

The primary binds one IPv4 address and hosts unsigned zones, including A and AAAA records.
Keep domains with an active parent DS record on their signed authority. Follow the operator
guide to verify both secondaries before changing registrar delegation.
[DNS setup, verification and recovery](https://github.com/joglomedia/LEMPer/blob/release/v4.1.0/docs/DNS.md)

## Optional hosting panel

Panel 0.16.0 provides separate administrator and tenant HTTPS origins. Named
operators use MFA and can manage hosting plans, inspect stack health and run
approved TLS or Nginx operations. Hosting users can browse and edit files in
approved workspaces, switch an enrolled Laravel app's runtime, see granted
mailboxes and aliases, and review or publish permitted Knot DNS record sets.
Providers can stage SnappyMail for an eligible customer site.

The panel uses a signed bundle and explicit resource grants. It is disabled by
default and skipped by the minimal installer. This candidate includes the panel
source and installer. For pilot deployments, build the Panel 0.16.0 bundle
from this tag, sign it with your operator key and provision its trusted
public key before installation.
[Panel installation and prerequisites](https://github.com/joglomedia/LEMPer/blob/release/v4.1.0/docs/panel/PACKAGING.md)

## Nginx cache policy and site isolation

The unified vhost templates preserve per-domain application includes. FastCGI
cache handling keeps tracking-only URL variants on the same key while bypassing
private sessions and functional queries. The static asset policy preserves the
site's security headers.

Operators can enroll dedicated FastCGI and reverse-proxy zones and run durable
purge jobs. An opt-in single-site WordPress MU plugin bridges Nginx Helper and
Autoptimize and can keep retired stylesheets and scripts available while cached
HTML expires. Cache worker enrollment is manual. Browser purge controls and
provider-wide migration remain open.
[Cache enrollment and rollback](https://github.com/joglomedia/LEMPer/blob/release/v4.1.0/docs/panel/FASTCGI_CACHE_HANDOFF.md)

## Upgrading from 4.0.0

Back up the protected LEMPer configuration and service data before upgrading. An existing
profile can omit the new DNS settings. Installing the CLI alone preserves existing authority.

This release also includes the security fixes developed after 4.0.0. On existing hosts, review
administrator access, mailbox sender aliases, database grants, cache clients and backup
permissions before reconciling those services. The remediation guide identifies changes that
require credential rotation or operator action.
[Existing-installation migration guidance](https://github.com/joglomedia/LEMPer/blob/release/v4.1.0/docs/SECURITY_AUDIT_REMEDIATION.md)

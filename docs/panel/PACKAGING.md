# Install the optional hosting panel

The 0.4.0 pilot provides an administrator dashboard for stack health and hosting ownership.
The tenant dashboard provides site selection, runtime, account quota, directory listings
and downloads. Nginx serves the tenant and administrator HTTPS origins
through separate non-root Go services. The operator provisions panel access through the installed CLI.
[Account access and recovery](ACCOUNT_ACCESS.md) · [Panel backlog](TASKS.md)

## Prepare a signed bundle

The release consists of two static Linux binaries (`amd64` and `arm64`), `SHA256SUMS` and its
detached signature `SHA256SUMS.sig`. To build your own pilot bundle, run the following on a
trusted Linux build machine with the Go version in `panel/go.mod`, OpenSSL and an RSA signing
key. Use an empty or new output directory. Keep the private key on the build machine.

```bash
bash scripts/build_panel_release.sh /tmp/panel-release /secure/panel-signing.pem
openssl pkey -in /secure/panel-signing.pem -pubout -out /tmp/panel-release.pub
```

For project releases, the `panel-vX.Y.Z` tag workflow checks the tag against `panel/VERSION`,
runs the Go tests and signs both builds with the repository's `PANEL_RELEASE_SIGNING_KEY`.
Distribute the trusted public key or its verified fingerprint independently of the download.
The current core adapter accepts panel version 0.4.0 and inventory contract v1.
[Release workflow](../../.github/workflows/panel-release.yml) · [Compiler version](../../panel/go.mod)

## Install on a hosting server

1. Start with an installed LEMPer CLI, running Nginx and systemd. Configure two distinct DNS names
   that resolve to the server. Provide a valid certificate and matching private key for each under
   `/etc/letsencrypt/live/HOST/{fullchain.pem,privkey.pem}`. The installer supports the usual Certbot
   links into `archive/HOST/`. The server needs no Go or JavaScript build tools.
2. Provision the trusted public key and bundle as root. In this example, `/trusted` contains the
   independently verified public key and `/incoming` contains the four release files.

   ```bash
   sudo install -o root -g root -m 0644 /trusted/panel-release.pub /etc/lemper/panel-release.pub
   sudo install -d -o root -g root -m 0755 /var/cache/lemper/panel-release
   sudo install -o root -g root -m 0644 /incoming/{SHA256SUMS,SHA256SUMS.sig} \
       /incoming/lemper-panel-v0.4.0-linux-{amd64,arm64} /var/cache/lemper/panel-release/
   ```

3. Set the two origins in the protected LEMPer profile. Use the existing profile update procedure
   if it is encrypted. Set `INSTALL_PANEL=true` to include the component in full-stack installs.
   An explicit component install also works with the default `false`. Minimal installs skip it.

   ```ini
   PANEL_TENANT_HOST="hosting.example.com"
   PANEL_ADMIN_HOST="admin.example.com"
   ```

4. Install and check both endpoints. The expected bodies are `tenant ready` and `admin ready`.

   ```bash
   sudo lemperctl stack install panel
   sudo lemperctl stack status panel
   curl --fail https://hosting.example.com/healthz
   curl --fail https://admin.example.com/healthz
   ```

The installer checks the signature, host architecture, binary digest and embedded version before
activation. It validates the candidate Nginx configuration and probes the service sockets. Repeat
installation reconciles the managed files. A receipt under `/etc/lemper/installed/` identifies
the installed package. If a managed file has been edited outside LEMPer, reconcile it against
the receipt before repeating installation or removal.

## Give an administrator read-only stack access

1. Enroll the named operator and independently verify their non-root Unix identity. Assign the
   local stack by adding the following resource to `/etc/lemper/panel/enrollments.json`. Replace
   `operator-01` with the enrolled subject. Inventory v1 supports one owner for the local stack.

   ```json
   {"id":"stack-host","kind":"stack","key":"localhost","owner":"operator-01","generation":1,"actions":["health.read"]}
   ```

2. Record the independently confirmed assignment in the `resources` array of
   `/etc/lemper/panel/current-bindings.json`. Its `identities` array must also identify this
   operator's current login and UID. Keep both files private to root.
   [Binding file requirements](INVENTORY_V1.md#publish-on-an-installed-host)

   ```json
   {"id":"stack-host","kind":"stack","key":"localhost","owner":"operator-01"}
   ```

3. Run `sudo /opt/lemper/current/scripts/panel_publish_inventory.sh`. Bootstrap or sign in as
   the named administrator at the admin HTTPS origin, then choose **Open stack overview**.
   The page shows the UTC observation time. Run the publisher again after service or ownership
   changes to refresh it. A service restart alone does not refresh the page.
   [Bootstrap and MFA sign-in](ACCOUNT_ACCESS.md)

4. To withdraw dashboard access, empty this resource's `actions`, increment its generation
   and republish. The next request in the existing admin session returns HTTP 403. To transfer
   the assignment, revoke first, verify the successor, update both records and republish.
   If the operator still has a grant but the companion is missing or invalid, the page returns
   HTTP 503. Check the trusted account and site directories, correct the input and republish.

## Give a customer read-only file access

1. Enroll the hosting subject and site with the matching independent lifecycle binding. Give the
   site the `site.read`, `files.list` and `files.download` actions. The resource's opaque ID names
   the export. On the customer dashboard, the runtime is the registered PHP runtime and quota
   reflects the last verified publication. [Inventory and lifecycle bindings](INVENTORY_V1.md)
2. Expose the enrolled webroot under `/srv/lemper-panel-files/LOGIN/SITE-ID` with a read-only
   bind. The worker's manifest requires a primary group used only by this hosting account.
   In this example `customer` owns the existing `/var/www/customer-site`
   directory, its ancestors are root-controlled, and `site-main` is the enrolled site ID. Start
   with a new, empty mountpoint. The operator owns the export parent and its ancestors. Keep the
   top-level export directory root-only so local accounts cannot use the bind to bypass the
   source's directory permissions. Systemd exposes the per-login subdirectory to the worker.
   For a source beneath a
   tenant-writable parent, first provision a stable, operator-controlled path to that root.

   ```bash
   sudo install -d -o root -g root -m 0700 /srv/lemper-panel-files
   sudo install -d -o root -g root -m 0711 /srv/lemper-panel-files/customer
   sudo mkdir -m 0755 /srv/lemper-panel-files/customer/site-main
   sudo mount --bind /var/www/customer-site /srv/lemper-panel-files/customer/site-main
   sudo mount -o remount,bind,ro /srv/lemper-panel-files/customer/site-main
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   sudo systemctl enable --now lemper-panel-worker@customer.socket
   ```

3. For an already running worker, restart `lemper-panel-worker@customer.service` after changing
   its exports. Sign in at the tenant origin and choose **Open hosting dashboard**, the site,
   **Browse files**, then **Download**. The worker checks Linux mount IDs with `statx` and serves regular files
   and directories owned by the hosting UID. Listings return up to 200 entries and indicate a
   partial result when a limit is reached. The package has no JavaScript runtime dependency.

Provision persistent mounts with the host's mount manager if needed. After reboot, restore the
mounts and republish. For reassignment, revoke the file grant and publish it before changing
ownership or mounts. Stop the former worker, retire its old export, verify the new owner,
update the independent binding and enrollment generation, then publish and activate the new
owner's worker. The former user's next download is denied. A download already in progress
can continue using its open descriptor until the worker stops.

## Remove the panel

Run `sudo lemperctl stack remove panel --yes` to disable the origins, stop web and worker
instances and remove the managed binary, units and Nginx routes. The TLS material, trust pin,
local bundle and non-login web service identities are retained for reuse. Hosting sites and
tenant files keep their existing lifecycle. The operator unmounts and retires any manually
provisioned exports. [Inventory publication](INVENTORY_V1.md)

## Verify the installed package

On a Linux build host with the pinned Go compiler, Git, OpenSSL and a working Podman systemd
environment, run these commands from the checkout. The builder creates a disposable signing key
and puts the public bundle outside the repository. Each test installs the core archive through
the bootstrap and operates the panel with the installed `lemperctl`.

```bash
artifacts=$(mktemp -d)
bash tests/uat/panel_package_build.sh "$artifacts" --working-tree
bash tests/uat/panel_package_container.sh debian:12 "$artifacts"
bash tests/uat/panel_package_container.sh ubuntu:24.04 "$artifacts"
```

The builder verifies both Linux binaries. Each container runs the binary native to its host and
checks the two HTTPS origins, worker identity, rejection of tampered artifacts, repeated install
and removal while a separate hosted site continues serving. The account checks exercise
invitations, administrator MFA, password changes, recovery and disable through the installed
CLI and HTTPS forms. The file checks exercise two real hosting UIDs, read-only exports, nested
applications, and revocation during a signed-in session. The administrator checks exercise
a stopped service, absent DNS and mail, enrollment gaps, role isolation and stack-grant
revocation. CI uses the committed core archive.
[Acceptance checks](../../tests/uat/panel_package.sh) · [CI matrix](../../.github/workflows/main.yml)

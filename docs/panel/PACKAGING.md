# Install the optional hosting panel

The 0.2.0 pilot provides separate tenant and administrator sign-in pages, local brand assets and
a readiness endpoint. Nginx terminates HTTPS and passes requests to separate non-root Go services
over Unix sockets. The operator provisions panel access through the installed CLI.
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
The current core adapter accepts panel version 0.2.0 and inventory contract v1.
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
       /incoming/lemper-panel-v0.2.0-linux-{amd64,arm64} /var/cache/lemper/panel-release/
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

## Workers and removal

Installation enables the two web sockets. Worker templates are available for separately
provisioned hosting users. To exercise activation with an existing non-root pilot account
called `paneluat`, use the following commands. The worker exposes only its readiness endpoint.

```bash
sudo systemctl enable --now lemper-panel-worker@paneluat.socket
sudo curl --fail --unix-socket /run/lemper-panel-workers/paneluat.sock http://localhost/healthz
```

Run `sudo lemperctl stack remove panel --yes` to disable the origins, stop web and worker
instances and remove the managed binary, units and Nginx routes. The TLS material, trust pin,
local bundle and non-login web service identities are retained for reuse. Hosting sites and
tenant files keep their existing lifecycle. [Inventory publication](INVENTORY_V1.md)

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
CLI and HTTPS forms. CI uses the committed core archive.
[Acceptance checks](../../tests/uat/panel_package.sh) · [CI matrix](../../.github/workflows/main.yml)

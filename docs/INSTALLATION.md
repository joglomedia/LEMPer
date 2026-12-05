# Installing LEMPer v4

LEMPer configures system packages, accounts and services directly. Use a fresh
Debian or Ubuntu server for full installation. To upgrade an existing server,
follow [maintenance and updates](MAINTENANCE.md).

## Requirements

- Debian 11 (Bullseye) or 12 (Bookworm), or Ubuntu 22.04 (Jammy), 24.04 (Noble)
  or 26.04 (Resolute), on amd64 or arm64. Linux Mint 21–22 retains its Ubuntu-base
  support.
- Root/sudo access, Bash 5+, curl, tar, SHA256 tools and working APT access.
- An SSH public key and the server's hostname, IP address and administrator email.

On ARM64, select `NGINX_INSTALLER="source"` while MyGuard has no compatible
Nginx binary. Resolute uses native MariaDB 11.8 and Dovecot 2.4; see
[Ubuntu 26.04](UBUNTU_26_04.md) for package choices and validation limits.

Native builds use `/var/cache/lemper-build`. If you set `BUILD_DIR`, choose
a fresh absolute path below a trusted parent. An existing workspace must be
owned by the installer and have mode `0700`. The installer remaps the
historical `/tmp/lemper` and `/tmp/lemper_build` defaults to the private
cache. Forced cleanup removes only workspaces that LEMPer created and marked.

## Install from a release

The following commands download the latest installer and target **v4.0.0**.
The earlier v3.6.0 release does not contain these bootstrap assets. Full
installation targets a fresh server; existing installations need a backed-up
migration plan.

For CLI-only installation:

```bash
curl -fsSL https://github.com/joglomedia/LEMPer/releases/latest/download/get-lemper -o get-lemper && sudo bash get-lemper --version 4.0.0
```

The bootstrap verifies the versioned archive's SHA256, installs `lemperctl` and
its compatibility alias `lemper-cli`, and preserves existing configuration and
services. The release also supplies `get-lemper.sha256` for the bootstrap itself.
CLI-only installation does not install the stack.
When you supply a local archive with `--archive`, pass its trusted checksum
with `--sha256`. The bootstrap verifies and extracts a private copy.

For a full installation, first prepare a private profile:

```bash
curl -fsSL https://raw.githubusercontent.com/joglomedia/LEMPer/v4.0.0/.env.dist -o lemper.env
chmod 0600 lemper.env
${EDITOR:-vi} lemper.env
```

Set `SERVER_HOSTNAME`, `SERVER_IP`, `LEMPER_ADMIN_EMAIL` and `RSA_PUB_KEY`.
Choose PHP versions and optional services using the published
[configuration template](../.env.dist). Never commit a profile containing secrets.

Unattended installation defaults to key-only SSH. Generate an ed25519 key on your
local computer and put its public key in `RSA_PUB_KEY`; missing or invalid keys
are rejected before host changes. Explicit `SSH_PASSWORDLESS=false` supports
a staged migration. Previous SSH firewall ports remain allowed until you verify
a new login and deliberately retire them. See [firewall recovery](FIREWALL.md).

Install the minimal profile:

```bash
curl -fsSL https://github.com/joglomedia/LEMPer/releases/latest/download/get-lemper -o get-lemper && sudo bash get-lemper --version 4.0.0 --install --config ./lemper.env --minimal --yes
```

Add `--dry-run` to validate and inspect the plan before installation.
`--yes` skips confirmation; it does not bypass validation.

`--minimal` installs Nginx, PHP, MariaDB, Certbot, Fail2ban and CLI tools. It
disables optional databases/caches, FTP, mail, Bun, ImageMagick, CrowdSec,
ModSecurity, authoritative DNS and web panels where those components are available.
Optional Nginx source modules are disabled and the
distribution PCRE library is used. SSH/firewall policy still follows the profile.
Omit `--minimal` to install the services selected in that file.

## Install from a checkout

Install the v4.0.0 tagged checkout:

```bash
git clone https://github.com/joglomedia/LEMPer.git
cd LEMPer
git checkout v4.0.0
cp .env.dist .env
chmod 0600 .env
${EDITOR:-vi} .env
sudo bash install.sh --config .env --minimal --yes
```

For branch-level UAT, use the reviewed checkout that contains the features you
intend to test. The `feat/hosting-panel` checkout includes the optional Knot
and hosting panel components and the independent cache worker. For the panel,
stage a matching signed bundle and both HTTPS certificates before installation.
Omit `--minimal` to include opted-in components in the full-stack recipe.
[Branch status](ROADMAP_AUDIT.md#work-delivered-in-the-hosting-panel-branch) ·
[Panel setup](panel/PACKAGING.md) · [Disposable installation tests](../DEVELOPER.md)

After CLI installation, the same lifecycle is available through:

```bash
sudo lemperctl stack install --all --config ./lemper.env --minimal --yes
sudo lemperctl stack install php --php-version 8.5
sudo lemperctl stack status nginx
```

`install.sh`, `remove.sh`, `update.sh` and `lemper.sh` are compatibility entry
points. Legacy `lemper.sh install --with-...` flags remain supported; profiles
are the preferred v4 interface.

## Release selection and configuration

GitHub's `/releases/latest/download/get-lemper` URL follows the release marked
Latest. It selects the installer download; `--version VERSION` still selects the
LEMPer version to install and requires an explicit version. For a pinned installer,
use `/releases/download/vVERSION/get-lemper` instead.

`get-lemper --version VERSION` installs code under `/opt/lemper/VERSION` and
activates it through `/opt/lemper/current`. Configuration remains under
`/etc/lemper`. Selecting an older code release does not restore packages,
databases or service configuration.

Use [CLI management](CLI.md) for site/service commands,
[application deployment](APPLICATIONS.md) for skeleton prerequisites, and
[maintenance](MAINTENANCE.md) for backups, upgrades and removal. Release artifact
building and publication are covered in [release preparation](RELEASE_V4.md).

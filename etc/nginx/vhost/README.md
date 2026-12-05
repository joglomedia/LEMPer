# Nginx site and app templates

`site.stub` defines the server shared by all managed site types. It owns the
listeners, TLS edit anchors, logs, document root, compression and the per-site
mount include. A comment above the generated server block records the site type.
`lemperctl site update` edits the deployed configuration in place.

| Source | Purpose |
| --- | --- |
| `apps/<type>.stub` | An application's server-context routing rules. Plain Nginx rules can be included directly. Rules that contain tokens are rendered for the site's PHP socket. |
| `handlers/php.stub` | Shared restrictions, static files, optional FastCGI cache, PHP handler and local FPM status for conventional PHP sites. |
| `handlers/release.stub` | Restricted setup and public entry points for complete Mautic and Roundcube packages. |
| `mounts/laravel.stub` | Locations published by `lemperctl site app add` and `site app update` under the parent site's mount directory. |

Use `@UPPER_CASE@` for template inputs and normal Nginx syntax for variables
such as `$uri` and `$document_root`. The renderer substitutes tokens once and
reports unknown ones. Routes control their own location order. Keep private
routes ahead of broad file patterns and preserve each app's PHP entry points.
A new CLI site type also needs an entry in the application capability registry
and a document-root/handler choice in `lib/services/nginx/vhost.sh`.

The CLI ships the server, handler and mount templates with each release. To
customize an app profile, edit `/etc/nginx/vhost/apps/<type>.stub`. For a
profile included directly by Nginx, validate with `nginx -t` and reload to
apply the change to sites that include it. For a profile rendered inline,
changes to the stub apply when creating a site. The installer's next run
preserves existing files under `/etc/nginx/vhost`.

Existing sites can still include `/etc/nginx/vhost/site_<type>.conf`. These
paths forward to the packaged app rules. The CodeIgniter and Symfony legacy
files retain their historical routing. New sites using the shared PHP handler
prefer an operator-customized legacy include when one is installed. A
tooling-only update can render shipped rules inline when the installed Nginx
tree lacks the new stubs. Site inspection and listing recognize both formats.

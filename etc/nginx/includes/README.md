Nginx configuration includes
----------------------

Most files are included from a `server {}` or `location {}` block.
`static_cache_map.conf` and `fastcgi_cache_path.conf` belong in the `http {}`
block. The installer sizes the FastCGI cache path for the selected resource profile.

| Group | Files | Included by |
|---|---|---|
| PHP | `php_handler.conf`, `php_handlers.conf` | Default and generated vhosts |
| Monitoring | `monitoring.conf` | Default vhosts (loopback only) |
| Security | `rules_security.conf`, `rules_restriction.conf`, `rules_staticfiles.conf`, `security_headers.conf` | Every vhost |
| Compression | `compression_gzip.conf`, `compression_brotli.conf` | One per vhost |
| TLS | `ssl.conf`, `http3.conf` (generated when `NGINX_HTTP3=true`) | HTTPS vhosts |
| Static cache | `static_cache_map.conf`, `cache_static.conf` | Both main profiles and their static file locations |
| Upstream cache | `fastcgi_cache.conf`, `rules_fastcgi_cache.conf`, `proxy_cache.conf` | Opt-in per vhost |
| WAF | `modsec.conf` (generated), `naxsi.rules`, `naxsi_core.rules` | Opt-in per vhost |
| Errors / CGI | `error_pages.conf`, `fcgiwrap.conf` | Opt-in per vhost |

Include order matters. Security and restriction rules must come before the
broader static-file regex locations, otherwise a regex location can shadow a
`deny` rule. The shipped vhosts follow:

```nginx
include /etc/nginx/includes/compression_gzip.conf;
include /etc/nginx/includes/rules_security.conf;
include /etc/nginx/includes/rules_restriction.conf;
include /etc/nginx/includes/rules_staticfiles.conf;
include /etc/nginx/vhost/site_<framework>.conf;

set $php_version "8.5";
include /etc/nginx/includes/php_handlers.conf;
```

`php_handlers.conf` defines `.php` plus the versioned `.php85`–`.php82`
handlers. Include it again inside a prefix location (such as the
basic-auth protected `/lcp` area) to inherit that location's access rules.

As LEMPer stack requirements, please DO NOT remove any files contained here.

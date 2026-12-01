<?php

declare(strict_types=1);

namespace LEMPer\Cache;

function retainFor(): int
{
    $seconds = defined('LEMPER_CACHE_ASSET_SECONDS') ? LEMPER_CACHE_ASSET_SECONDS : 0;
    return is_int($seconds) && $seconds >= 60 && $seconds <= 604800 ? $seconds : 0;
}

function assetDir(): ?string
{
    $parent = WP_CONTENT_DIR . '/cache';
    return realpath($parent) === $parent && is_dir($parent) && is_readable($parent) ? $parent : null;
}

function configureAssets(): void
{
    if (retainFor() === 0) {
        return;
    }
    // The upstream advanced clear atomically retires a whole cache directory.
    // Its periodic cache checker has no retention period, so our collector owns
    // that cleanup. The other cache checker actions can continue to run.
    add_filter('autoptimize_filter_cache_clear_advanced', static function (): bool {
        return !doing_action('ao_cachechecker') && assetDir() !== null &&
            defined('AUTOPTIMIZE_CACHE_NOGZIP') && AUTOPTIMIZE_CACHE_NOGZIP &&
            defined('AUTOPTIMIZE_CACHE_CHILD_DIR') && AUTOPTIMIZE_CACHE_CHILD_DIR === '/cache/autoptimize/' &&
            defined('AUTOPTIMIZE_CACHEFILE_PREFIX') && AUTOPTIMIZE_CACHEFILE_PREFIX === 'autoptimize_';
    }, PHP_INT_MAX);
    add_filter('autoptimize_filter_cache_clearall_disabled', static function (bool $disabled): bool {
        if ($disabled) {
            return true;
        }
        collectAssets();
        $dirs = archives();
        if ($dirs === null || count($dirs) >= 16 || !\autoptimizeCache::advanced_cache_clear_enabled()) {
            summary('asset_retention_unavailable');
            return true;
        }
        return false;
    }, PHP_INT_MAX);
    add_action(HOOK, __NAMESPACE__ . '\\collectAssets');
}

/**
 * Names come from Autoptimize 3.x get_unique_name(), which uses uniqid()
 * with a hexadecimal epoch prefix. The same directory may have old mtimes
 * on its contents even though their public URLs were in use until rotation.
 */
function archives(): ?array
{
    $parent = assetDir();
    if ($parent === null) {
        return null;
    }
    $dirs = [];
    try {
        $entries = new \FilesystemIterator($parent, \FilesystemIterator::SKIP_DOTS);
    } catch (\UnexpectedValueException) {
        return null;
    }
    foreach ($entries as $entry) {
        if (preg_match('/\Aautoptimize-artifact-([0-9a-f]{8})[0-9a-f]{5}[0-9]\.[0-9]{8}\z/', $entry->getFilename(), $m) &&
            !$entry->isLink() && $entry->isDir()) {
            $dirs[$entry->getPathname()] = (int) hexdec($m[1]);
            if (count($dirs) > 16) {
                break;
            }
        }
    }
    arsort($dirs);
    return $dirs;
}

function collectAssets(): void
{
    $expires = time() - retainFor();
    $budget = 256;
    foreach (archives() ?? [] as $dir => $retired) {
        if ($retired < $expires && realpath($dir) === $dir) {
            removeExpired($dir, $budget);
        }
        if ($budget === 0) {
            break;
        }
    }
}

function removeExpired(string $dir, int &$budget): void
{
    if ($budget === 0 || realpath($dir) !== $dir) {
        return;
    }
    --$budget;
    try {
        foreach (new \FilesystemIterator($dir, \FilesystemIterator::SKIP_DOTS) as $entry) {
            if ($budget === 0) {
                return;
            }
            if (!$entry->isLink() && $entry->isDir()) {
                removeExpired($entry->getPathname(), $budget);
            } else {
                --$budget;
                @unlink($entry->getPathname());
            }
        }
        @rmdir($dir);
    } catch (\UnexpectedValueException) {
        // A concurrent collector or the site owner may already have removed it.
    }
}

function retainedAsset(string $uri): ?array
{
    $path = explode('?', $uri, 2)[0];
    if (!preg_match('#\A/wp-content/cache/autoptimize/(css|js)/(autoptimize_(?:(?:single|snippet)_)?[a-f0-9]{32}(?:\.min)?\.(?:css|js))\z#', $path, $m) ||
        !str_ends_with($m[2], '.' . $m[1])) {
        return null;
    }
    $expires = time() - retainFor();
    foreach (archives() ?? [] as $dir => $retired) {
        if ($retired < $expires) {
            break;
        }
        $file = $dir . '/' . $m[1] . '/' . $m[2];
        if (realpath($file) === $file && is_file($file) && is_readable($file)) {
            return [$file, $m[1] === 'css' ? 'text/css' : 'application/javascript'];
        }
    }
    return null;
}

function serveAsset(): void
{
    // This is a fixed FastCGI parameter in the Nginx named location.
    if (($_SERVER['LEMPER_AO_RETAIN'] ?? '') !== '1') {
        return;
    }
    $method = $_SERVER['REQUEST_METHOD'] ?? '';
    $asset = retainFor() > 0 && in_array($method, ['GET', 'HEAD'], true) ? retainedAsset($_SERVER['REQUEST_URI'] ?? '') : null;
    if ($asset === null) {
        status_header(404);
        nocache_headers();
        exit;
    }
    [$file, $type] = $asset;
    status_header(200);
    header('Content-Type: ' . $type);
    header('X-Content-Type-Options: nosniff');
    header('Cache-Control: public, max-age=3600');
    if ($method === 'GET') {
        readfile($file);
    }
    exit;
}

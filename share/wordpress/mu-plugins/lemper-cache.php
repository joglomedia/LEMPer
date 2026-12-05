<?php
/**
 * Plugin Name: LEMPer Cache
 * Description: Queues site-scoped cache invalidation through the LEMPer worker.
 * Version: 1.0.0
 * Requires PHP: 8.2
 * License: GPL-3.0-or-later
 */

declare(strict_types=1);

namespace LEMPer\Cache;

if (!defined('ABSPATH') || is_multisite()) {
    return;
}

const HOOK = 'lemper_cache_drain';
const OUTBOX = 'lemper_cache_event_';
const SUMMARY = 'lemper_cache_last_result';
const BRIDGE = 'https://lemper-cache.invalid/nginx-helper';

require_once __DIR__ . '/lemper-cache/assets.php';
// Keep the fallback available through the asset overlap window after unenrollment.
if (($_SERVER['LEMPER_AO_RETAIN'] ?? '') === '1') {
    add_action('init', __NAMESPACE__ . '\\serveAsset', -100);
    return;
}
if (!defined('LEMPER_CACHE_SITE_ID') || !is_string(LEMPER_CACHE_SITE_ID) ||
    !preg_match('/\A[a-z][a-z0-9_-]{0,47}\z/', LEMPER_CACHE_SITE_ID)) {
    return;
}

function siteId(): string
{
    return LEMPER_CACHE_SITE_ID;
}

function configure(): void
{
    $empty = '/var/lib/lemper-cache-wordpress/' . siteId() . '/nginx-helper-empty';
    if (defined('RT_WP_NGINX_HELPER_CACHE_PATH') && RT_WP_NGINX_HELPER_CACHE_PATH !== $empty) {
        add_action('admin_notices', static function (): void {
            if (current_user_can('manage_options')) {
                echo '<div class="notice notice-error"><p>LEMPer Cache requires the managed empty Nginx Helper directory.</p></div>';
            }
        });
        return;
    }
    if (!defined('RT_WP_NGINX_HELPER_CACHE_PATH')) {
        define('RT_WP_NGINX_HELPER_CACHE_PATH', $empty);
    }
    add_filter('option_rt_wp_nginx_helper_options', static function (mixed $options): mixed {
        if (is_array($options) && ($options['cache_method'] ?? 'enable_fastcgi') === 'enable_fastcgi') {
            $options['purge_method'] = 'get_request';
        }
        return $options;
    });
    add_filter('rt_nginx_helper_fastcgi_purge_url_base', static fn (): string => BRIDGE, PHP_INT_MAX);
    add_filter('pre_http_request', __NAMESPACE__ . '\\intercept', 1, 3);
    add_action('rt_nginx_helper_after_fastcgi_purge_all', __NAMESPACE__ . '\\wholeSite');
    add_action('autoptimize_action_cachepurged', __NAMESPACE__ . '\\wholeSite');
    // Autoptimize publishes the propagated event at shutdown priority 11.
    add_action('shutdown', __NAMESPACE__ . '\\persist', PHP_INT_MAX);
    add_action(HOOK, __NAMESPACE__ . '\\drain', 10, 0);
    add_filter('cron_schedules', static function (array $schedules): array {
        $schedules['lemper_cache_minute'] = ['interval' => 60, 'display' => 'Every minute (LEMPer Cache)'];
        return $schedules;
    });
    add_action('init', static function (): void {
        if (!wp_installing() && !wp_next_scheduled(HOOK)) {
            wp_schedule_event(time() + 30, 'lemper_cache_minute', HOOK);
        }
    });
    add_action('admin_menu', static function (): void {
        add_management_page('LEMPer Cache', 'LEMPer Cache', 'manage_options', 'lemper-cache', __NAMESPACE__ . '\\statusPage');
    });
    if (defined('WP_CLI') && WP_CLI) {
        \WP_CLI::add_command('lemper-cache retry', static function (): void {
            drain();
            \WP_CLI::log(wp_json_encode(get_option(SUMMARY, [])));
        });
        \WP_CLI::add_command('lemper-cache status', static function (): void {
            \WP_CLI::log(wp_json_encode(get_option(SUMMARY, [])));
        });
    }
    configureAssets();
}

function localPath(string $path): bool
{
    if (strlen($path) > 2048 || !preg_match('#\A/(?:[A-Za-z0-9._~/-]|%[0-9a-fA-F]{2})*\z#', $path) ||
        str_contains($path, '//') || preg_match('/%(?:2f|5c|3f|23|25)/i', $path)) {
        return false;
    }
    $decoded = rawurldecode($path);
    return preg_match('//u', $decoded) === 1 && !preg_match('/\p{Cc}/u', $decoded) &&
        !preg_match('~(?:^|/)\.{1,2}(?:/|$)~', $decoded);
}

function intercept(mixed $pre, array $args, string $url): mixed
{
    if ($url !== BRIDGE && !str_starts_with($url, BRIDGE . '/') && !str_starts_with($url, BRIDGE . '?')) {
        return $pre;
    }
    $relative = substr($url, strlen(BRIDGE));
    $path = explode('?', $relative, 2)[0] ?: '/';
    if (($args['method'] ?? 'GET') !== 'GET' || !localPath($path)) {
        return new \WP_Error('lemper_cache_path', 'LEMPer Cache cannot queue this permalink.');
    }
    $batch =& batch();
    if (!$batch['site']) {
        $batch['paths'][$path] = true;
        if (count($batch['paths']) > 4) {
            wholeSite();
        }
    }
    // Upstream treats 200 as already purged. This response records an event only.
    return ['headers' => [], 'body' => '', 'response' => ['code' => 202, 'message' => 'Queued locally'],
        'cookies' => [], 'filename' => null];
}

function &batch(): array
{
    static $batch = ['site' => false, 'paths' => []];
    return $batch;
}

function wholeSite(): void
{
    $batch =& batch();
    $batch = ['site' => true, 'paths' => []];
}

function persist(): void
{
    $batch =& batch();
    $targets = $batch['site'] ? [null] : array_keys($batch['paths']);
    if ($targets === []) {
        return;
    }
    $batch = ['site' => false, 'paths' => []];
    foreach ($targets as $path) {
        $id = wp_generate_uuid4();
        $request = ['request_id' => $id, 'operation' => $path === null ? 'purge_site' : 'purge_url'];
        if ($path !== null) {
            $request['path'] = $path;
        }
        $event = ['request' => $request, 'attempts' => 0, 'next' => 0];
        if (!add_option(OUTBOX . $id, $event, '', false)) {
            summary('failed', $event, 'outbox_write_failed');
            continue;
        }
        summary('queued', $event);
    }
    drain(1);
}

function request(string $route, ?array $payload = null): array
{
    $socket = '/run/lemper-cache-wordpress/' . siteId() . '/jobs.sock';
    if (!function_exists('curl_init') || !defined('CURLOPT_UNIX_SOCKET_PATH')) {
        return [0, null];
    }
    clearstatcache(true, $socket);
    $info = @lstat($socket);
    if ($info === false || $info['uid'] !== 0 || ($info['mode'] & 0177777) !== 0140660) {
        return [0, null];
    }
    $output = '';
    $c = curl_init('http://localhost' . $route);
    if ($c === false) {
        return [0, null];
    }
    $opts = [
        CURLOPT_UNIX_SOCKET_PATH => $socket, CURLOPT_PROXY => '',
        CURLOPT_HTTP_VERSION => CURL_HTTP_VERSION_1_1, CURLOPT_FOLLOWLOCATION => false,
        CURLOPT_CONNECTTIMEOUT_MS => 200, CURLOPT_TIMEOUT_MS => 800,
        CURLOPT_WRITEFUNCTION => static function ($handle, string $chunk) use (&$output): int {
            if (strlen($output) + strlen($chunk) > 4096) {
                return 0;
            }
            $output .= $chunk;
            return strlen($chunk);
        },
    ];
    if ($payload !== null) {
        $opts[CURLOPT_POST] = true;
        $opts[CURLOPT_POSTFIELDS] = wp_json_encode($payload);
        $opts[CURLOPT_HTTPHEADER] = ['Content-Type: application/json', 'Expect:'];
    }
    if (!curl_setopt_array($c, $opts) || curl_exec($c) === false) {
        return [0, null];
    }
    return [(int) curl_getinfo($c, CURLINFO_RESPONSE_CODE), json_decode($output, true, 8)];
}

function summary(string $state, array $event = [], string $reason = ''): void
{
    $status = ['state' => $state, 'time' => time()];
    if (isset($event['request']['request_id'])) {
        $status['request_id'] = $event['request']['request_id'];
    }
    if (isset($event['job'])) {
        $status['job_id'] = $event['job'];
    }
    if ($reason !== '') {
        $status['reason'] = $reason;
    }
    update_option(SUMMARY, $status, false);
}

function jobId(mixed $id): bool
{
    return is_string($id) && preg_match('/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/', $id) === 1;
}

function drain(int $budget = 4): void
{
    global $wpdb;
    $lock = 'lemper_cache_' . substr(hash('sha256', DB_NAME . '|' . $wpdb->options), 0, 40);
    if ((string) $wpdb->get_var($wpdb->prepare('SELECT GET_LOCK(%s, 0)', $lock)) !== '1') {
        return;
    }
    try {
        $names = $wpdb->get_col($wpdb->prepare(
            "SELECT option_name FROM {$wpdb->options} WHERE option_name LIKE %s ORDER BY option_id LIMIT 64",
            $wpdb->esc_like(OUTBOX) . '%'
        ));
        foreach ($names as $name) {
            $event = get_option($name);
            if (!is_array($event) || ($event['next'] ?? PHP_INT_MAX) > time()) {
                continue;
            }
            if ($budget-- === 0) {
                break;
            }
            processEvent($name, $event);
        }
    } finally {
        $wpdb->get_var($wpdb->prepare('SELECT RELEASE_LOCK(%s)', $lock));
    }
}

function processEvent(string $name, array $event): void
{
    $id = $event['job'] ?? null;
    if (jobId($id)) {
        [$status, $reply] = request('/v1/jobs/' . $id);
        if ($status === 200 && is_array($reply) && ($reply['job_id'] ?? null) === $id &&
            ($reply['site_id'] ?? null) === siteId() && ($reply['request_id'] ?? null) === $event['request']['request_id']) {
            $state = $reply['state'] ?? '';
            if (in_array($state, ['verified', 'failed', 'revoked'], true)) {
                delete_option($name);
                summary($state, $event, is_string($reply['reason'] ?? null) ? $reply['reason'] : '');
                return;
            }
            if ($state === 'queued' || $state === 'running') {
                $event['next'] = time() + 30;
                update_option($name, $event, false);
                summary($state, $event);
                return;
            }
        }
    } else {
        [$status, $reply] = request('/v1/jobs', $event['request']);
        if ($status === 202 && is_array($reply) && jobId($reply['job_id'] ?? null)) {
            $event['job'] = $reply['job_id'];
            $event['attempts'] = 0;
            $event['next'] = time() + 30;
            update_option($name, $event, false);
            summary('queued', $event);
            return;
        }
    }
    if (in_array($status, [400, 403, 404, 409], true) || ++$event['attempts'] >= 8) {
        delete_option($name);
        summary($status === 403 || $status === 404 ? 'revoked' : 'failed', $event,
            $status === 0 ? 'worker_unavailable' : 'http_' . $status);
        return;
    }
    $event['next'] = time() + min(900, 15 * (2 ** $event['attempts']));
    update_option($name, $event, false);
    summary('retrying', $event);
}

function statusPage(): void
{
    if (!current_user_can('manage_options')) {
        return;
    }
    $status = get_option(SUMMARY, ['state' => 'No events recorded']);
    printf('<div class="wrap"><h1>LEMPer Cache</h1><p>Latest cache job: %s</p>', esc_html((string) $status['state']));
    foreach (['request_id' => 'Request ID', 'job_id' => 'Job ID', 'reason' => 'Reason'] as $key => $label) {
        if (isset($status[$key])) {
            printf('<p>%s: <code>%s</code></p>', esc_html($label), esc_html((string) $status[$key]));
        }
    }
    echo '</div>';
}

configure();

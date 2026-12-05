<?php
// Fixture PHP caller. Its inputs are local paths. JSON on stdout is the POST body list.
declare(strict_types=1);

function fixture(string $name): array
{
    return json_decode(file_get_contents(__DIR__ . "/$name.json"), true, 32, JSON_THROW_ON_ERROR);
}

function check(bool $ok, string $message): void
{
    if (!$ok) {
        throw new RuntimeException($message);
    }
}

function localPath(mixed $path): bool
{
    if (!is_string($path) || strlen($path) > 2048 ||
        !preg_match("#\\A/(?:[A-Za-z0-9._~!$&'()*+,;=:@/-]|%[A-Fa-f0-9]{2})*\\z#", $path) ||
        str_contains($path, '//') || preg_match('/%(?:2f|5c|3f|23|25)/i', $path)) {
        return false;
    }
    // Decode a copy for validation only. Keep the caller's original hex spelling.
    $decoded = rawurldecode($path);
    return preg_match('//u', $decoded) === 1 && !preg_match('/\p{Cc}/u', $decoded) &&
        !preg_match('~(?:^|/)\.{1,2}(?:/|$)~', $decoded);
}

function submission(array $body): bool
{
    $id = $body['request_id'] ?? null;
    if (!is_string($id) || !preg_match('/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/', $id)) {
        return false;
    }
    $keys = array_keys($body);
    sort($keys);
    return match ($body['operation'] ?? null) {
        'purge_url' => $keys === ['operation', 'path', 'request_id'] && localPath($body['path']),
        'purge_site' => $keys === ['operation', 'request_id'],
        default => false,
    };
}

$posted = [];
$accepted = [];
foreach (fixture('api') as $row) {
    $reply = $row['response'];
    $name = $row['name'];
    if ($name === 'accept-url' || $name === 'accept-site') {
        $body = ['request_id' => $row['body']['request_id']];
        if ($name === 'accept-url') {
            // The application's permalink arrives already escaped.
            $body += ['operation' => 'purge_url', 'path' => '/caf%C3%A9/'];
        } else {
            $body += ['operation' => 'purge_site'];
        }
        check(submission($body) && submission($row['body']) && $body == $row['body'], $name);
        $posted[] = $body;
    }
    if ($row['status'] === 202) {
        check(array_keys($reply) === ['job_id'] && submission($row['body']), $name);
        $id = $row['body']['request_id'];
        check(($accepted[$id] ?? $reply['job_id']) === $reply['job_id'], 'retry changed job ID');
        $accepted[$id] = $reply['job_id'];
    } elseif ($row['status'] === 200) {
        check($row['target'] === '/v1/jobs/' . $accepted[$reply['request_id']] &&
            $accepted[$reply['request_id']] === $reply['job_id'] &&
            $reply['site_id'] === 'site-a' && $reply['generation'] === 7, $name);
        $reasons = ['queued' => null, 'running' => null, 'verified' => null,
                    'failed' => 'warm_failed', 'revoked' => 'grant_revoked'];
        check(array_key_exists($reply['state'], $reasons) && $reply['reason'] === $reasons[$reply['state']], $name);
    } else {
        $errors = [400 => 'invalid_request', 403 => 'forbidden', 404 => 'job_not_found',
                   409 => 'request_conflict', 429 => 'queue_full', 503 => 'unavailable'];
        check($reply === ['error' => $errors[$row['status']]], $name);
    }
}
foreach (fixture('requests') as $row) {
    check(submission($row['body']) === $row['valid'], $row['name']);
}
echo json_encode($posted, JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES), "\n";

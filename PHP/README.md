# PHP adapter

The reference implementation of the JsonAdapter backend contract
([../docs/backend-contract.md](../docs/backend-contract.md)) in plain PHP:
8.2 or newer, PDO with prepared statements, no framework, and no Composer
runtime dependency. The API is also described as an OpenAPI 3.1 document
([../docs/openapi.yaml](../docs/openapi.yaml)) that every adapter must conform
to; `tests/OpenApiConformanceTest.php` validates this adapter's real responses
against it.

## Files

| Path | What it is |
| --- | --- |
| `json_adapter.php` | query endpoint (GET/POST/PUT/DELETE) |
| `upload.php` | upload endpoint (multipart POST) |
| `config.example.php` | documented configuration; copy to `config.php` |
| `src/http.php` | request parsing, JSON responses, logging, auth hook |
| `src/database.php` | allowlist, filters, paging, PDO execution |
| `src/upload_handler.php` | upload policy |
| `tests/` | PHPUnit suite |

## Setup

1. Deploy this folder (or copy its files) to the directory the built
   JsonAdapter script is served from — the client calls
   `<script dir>/json_adapter.php` and `<script dir>/upload.php`.
2. Copy `config.example.php` to `config.php` and fill in the DSN and the
   query allowlist. `config.php` is git-ignored; never commit credentials.
3. Point `auth.hook` at your session and same-origin/token check. While it
   is `null`, the adapter refuses every write (`setDBFunc`) and every
   upload; reads still run, unauthenticated — configure the hook if a query
   must not be exposed to anonymous users.
4. Make sure PHP can write to the configured upload directories, and that
   they live outside the web root (or have script execution disabled).
5. php.ini expectations: the `pdo_*` extension for your database plus
   `pdo_sqlite` for the tests, `fileinfo` enabled, and
   `upload_max_filesize`/`post_max_size` at or above the largest `max_size`
   you configure.

## Config

`config.example.php` documents every key with comments. The short version:

- `hosts.<name>` — DSN, credentials and the query allowlist. Each query has
  `sql` (with `?` placeholders), optional `write: true` for `setDBFunc`
  queries, optional `custom: true` to opt into `getDBCust`, and `filters`
  listing the columns dynamic conditions may use.
- A query that accepts dynamic conditions contains the `{filters}` marker
  exactly once, directly after `WHERE`; the adapter replaces it with the
  validated conditions, or with `1 = 1` when there are none. Filters sent to
  a query without the marker are refused.
- `paging` — `default_size` and `max_size` for reads. The client sends the
  whole paging request inside `ja_paging`: `true` means page 1 at
  `default_size`, or `{ page: 2, size: 20 }` requests them explicitly (the
  GET query string serializes it as `ja_paging[page]=2&ja_paging[size]=20`).
  Both values are capped.
- `uploads.folders` — the client folder name mapped to a server directory
  and an optional public URL.
- `uploads.types` — allowed extensions, MIME types, `max_size` and image
  dimension limits, keyed by the client `type` hint.

## Auth hook

```php
'auth' => [
    'hook' => function (array $context): bool {
        session_start();
        if (empty($_SESSION['user'])) {
            return false;
        }
        if (!$context['is_write']) {
            return true;
        }
        // Writes must come from this site. Compare the exact origin
        // (scheme + host + port), never a prefix: a prefix check would
        // let https://your-site.example.evil.com through.
        $allowedOrigins = ['https://your-site.example'];
        $origin = $context['headers']['Origin'] ?? '';
        if ($origin === '' && isset($context['headers']['Referer'])) {
            $parts = parse_url($context['headers']['Referer']);
            $origin = isset($parts['scheme'], $parts['host'])
                ? $parts['scheme'] . '://' . $parts['host']
                  . (isset($parts['port']) ? ':' . $parts['port'] : '')
                : '';
        }
        return $origin !== '' && in_array($origin, $allowedOrigins, true);
    },
],
```

It runs for every query request and every upload, and returns `true` to
allow. On writes, enforce same-origin by comparing the exact origin — the
`Origin` header, or the scheme + host + port parsed from `Referer` — against
a configured allowlist (a prefix check such as
`str_starts_with($origin, 'https://your-site.example')` is bypassed by
`https://your-site.example.evil.com`), or require a per-session token.
`x-ja-callfrom` is client-controlled and never sufficient on its own.

## Tests

PHPUnit runs against SQLite and is a Composer dev dependency only — the
adapter itself never needs Composer:

```bash
cd PHP
composer install
vendor/bin/phpunit
```

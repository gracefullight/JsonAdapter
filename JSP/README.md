# JsonAdapter JSP adapter

Jakarta Servlet 6 (Java 21) backend adapter for [JsonAdapter](../README.md). It implements the shared [backend contract](../docs/backend-contract.md) and the [OpenAPI description](../docs/openapi.yaml).

## What it provides

- `com.jsonadapter.JsonAdapterServlet` mapped to `/json_adapter.jsp`, `/json_adapter.php`, and `/json_adapter`
- `com.jsonadapter.UploadServlet` mapped to `/upload.jsp`, `/upload.php`, and `/upload` (multipart via `@MultipartConfig`)
- Thin legacy JSP forwards: `json_adapter.jsp` and `upload.jsp`
- JDBC `PreparedStatement` execution only (no SQL string concatenation for values)
- JSON parsing/serialization with Jackson
- Config loading from a JSON file (or a simple `.properties` file) pointed to by the `jsonadapter.config` servlet context init param, system property, or `JSONADAPTER_CONFIG` environment variable

## Build

```sh
mvn -B -f JSP/pom.xml verify
```

This produces `JSP/target/jsonadapter-jsp-1.0.0-SNAPSHOT.war`.

## Deploy (Tomcat 11 / Jakarta Servlet 6)

1. Build the WAR with the command above.
2. Copy `JSP/src/main/resources/jsonadapter.example.json` to a location on the server (for example `/etc/jsonadapter/config.json`) and edit it.
3. Configure the config path for the webapp. One option is a Tomcat context descriptor:

```xml
<Context>
  <Parameter name="jsonadapter.config" value="/etc/jsonadapter/config.json" override="false" />
</Context>
```

4. Deploy the WAR to Tomcat 11 (Servlet 6.0 / Java 21 runtime).
5. Place the built JsonAdapter client script next to the adapter endpoints, or deploy the endpoints under the paths the client expects (`json_adapter.jsp` / `upload.jsp`).

The same servlet also answers `/json_adapter.php` and `/upload.php` for compatibility with existing client deployments.

## Configuration

The JSON config mirrors the PHP reference (`PHP/config.example.php`):

- `defaultHost`: host used when a request omits `ja_host`.
- `auth.hook`: fully qualified class name implementing `com.jsonadapter.JsonAdapterAuth`. When `null`, reads run without the hook but every write and every upload is refused. When set, the hook is called for reads, writes, and uploads.
- `paging.defaultSize` / `paging.maxSize`: paging bounds (page is capped at 10000).
- `filters.maxInValues`: maximum values allowed in `in`/`notin` filters.
- `hosts.<name>.dsn|user|password`: JDBC connection settings.
- `hosts.<name>.queries.<name>`: allowlisted SQL (`sql`), `write`, `custom`, and `filters` (allowed columns for dynamic filters).
- `uploads.folders` / `uploads.types` / `uploads.defaultType`: server-owned upload policy.

### Auth hook

The hook receives a context map with `method`, `isWrite`/`is_write`, `server`, and `headers`, plus the `HttpServletRequest`. Return `true` to allow the request.

For writes, enforce same-origin with an exact origin comparison (never a prefix/substring match). Take the `Origin` header, or else the scheme + host + port parsed from `Referer`, and compare it with strict equality against a configured allowlist; refuse the write when neither header is present.

```java
package com.example;

import com.jsonadapter.JsonAdapterAuth;
import jakarta.servlet.http.HttpServletRequest;
import java.net.URI;
import java.util.Map;
import java.util.Set;

public class OriginAuth implements JsonAdapterAuth {
  private static final Set<String> ALLOWED = Set.of("https://your-site.example");

  @Override
  public boolean allow(Map<String, Object> context, HttpServletRequest request) {
    Object user = request.getSession(false) == null ? null : request.getSession(false).getAttribute("user");
    if (user == null) {
      return false;
    }
    boolean isWrite = Boolean.TRUE.equals(context.get("isWrite"));
    if (!isWrite) {
      return true;
    }

    String origin = request.getHeader("Origin");
    if (origin == null || origin.isBlank()) {
      String referer = request.getHeader("Referer");
      if (referer != null && !referer.isBlank()) {
        try {
          URI uri = URI.create(referer);
          origin = uri.getScheme() + "://" + uri.getHost() + (uri.getPort() == -1 ? "" : ":" + uri.getPort());
        } catch (IllegalArgumentException e) {
          origin = "";
        }
      } else {
        origin = "";
      }
    }
    return !origin.isBlank() && ALLOWED.contains(origin);
  }
}
```

Configure it as:

```json
{
  "auth": { "hook": "com.example.OriginAuth" }
}
```

## Contract notes

- Reads (`getDBFunc`, allowed `getDBCust`) run over GET only; writes (`setDBFunc`) run over POST/PUT/DELETE only.
- `ja_paging=false` (or missing/`0`/empty) means no paging. `ja_paging=true` or `ja_paging=1` means page 1 with the default size. An object like `ja_paging[page]=2&ja_paging[size]=20` requests a specific page.
- Dynamic filters are applied only for queries that declare an allowlisted `filters` list and contain the `{filters}` marker exactly once.
- Uploads validate folder, extension, server-detected MIME (magic bytes), max size, and image dimensions. Client-supplied type/size/folder path/MIME are not trusted.
- Errors return HTTP 200 with `{ "code": 0, "message": "..." }` for handled refusals (5xx only for unhandled failures), and responses include JSON/no-store/nosniff headers.

## Tests

JUnit 5 tests use an in-memory H2 database and servlet request/response test doubles. The suite covers the PHP-parity cases (allowlist, unknown name, filter column/sign refusal, injection-shaped values, custom type off, writes refused without auth, paging rules/caps, upload refusals) and validates real responses against `docs/openapi.yaml`.

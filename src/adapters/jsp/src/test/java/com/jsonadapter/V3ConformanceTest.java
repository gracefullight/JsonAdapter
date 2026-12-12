package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Test;

import java.io.IOException;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.sql.Timestamp;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Comparator;
import java.util.Locale;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Shared protocol v3 conformance suite (conformance/ at the repository root):
 * one language-neutral fixture (conformance/fixture.json) and one JSON file
 * per case (conformance/cases/*.json), run here against the JSP adapter in
 * process, in the existing java CI job. The database is reseeded from the
 * fixture's schema before every case (and every repeat/after step), the
 * adapter config is built from the fixture, and the auth hook (fixture
 * auth.header) selects the outcome per request header. Failures report the
 * case file name. Exact comparison by default; {"$matcher":"anyOf",...} remains
 * for rolled-back insert ids (contract B.2.2), and
 * {"$matcher":"generatedFileName"} / {"$matcher":"generatedUrl"} match the
 * server-generated upload name/path (contract B.9);
 * {"$matcher":"keysetCursor",...} checks a minted keyset cursor decodes to
 * the expected values (contract B.6); {"$matcher":"problem",...}
 * is still understood but no case uses it. Upload cases run against the
 * UploadServlet with the fixture's upload policy, stored into a per-case
 * scratch directory removed afterwards.
 */
public class V3ConformanceTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final Path ROOT = findRoot();

    private static Path findRoot() {
        Path dir = Path.of("").toAbsolutePath();
        while (dir != null && !Files.isDirectory(dir.resolve("conformance/cases"))) {
            dir = dir.getParent();
        }
        if (dir == null) {
            throw new IllegalStateException("conformance/cases not found above the working directory");
        }
        return dir;
    }

    private static JsonNode fixture() throws IOException {
        return MAPPER.readTree(Files.readString(ROOT.resolve("conformance/fixture.json")));
    }

    @Test
    void conformanceCases() throws Exception {
        JsonNode fixture = fixture();
        Path casesDir = ROOT.resolve("conformance/cases");
        List<String> failures = new ArrayList<>();
        try (var stream = Files.list(casesDir)) {
            for (Path file : stream.filter(p -> p.getFileName().toString().endsWith(".json")).sorted().toList()) {
                JsonNode kase = MAPPER.readTree(Files.readString(file));
                String name = file.getFileName().toString();
                // Hold the sweep-gate lock across the reset and the whole
                // case: the gate is a production static, and another
                // gate-touching test resetting or stamping it mid-case
                // would suppress this case's sweep (see UploadSweepGateLock).
                synchronized (UploadSweepGateLock.LOCK) {
                resetSweepGate();
                reseed(fixture);
                // Uploads land in a per-case scratch directory, removed when
                // the case (and its repeat/after observations) is done.
                Path scratch = Files.createTempDirectory("ja_conf_uploads_");
                try {
                    seedCaseUploads(kase, scratch);
                    // Keyset walk (contract B.6): `steps` replay the previous
                    // response's page.next as the next step's `after`.
                    String[] cursor = {null};
                    runStep(fixture, name, kase, kase.get("request"), kase.get("expect"), failures, "request", scratch, cursor);
                    if (kase.has("repeat")) {
                        runStep(fixture, name, kase, kase.get("repeat"), kase.get("expect_repeat"), failures, "repeat", scratch, cursor);
                    }
                    if (kase.has("steps")) {
                        JsonNode steps = kase.get("steps");
                        JsonNode expectedSteps = kase.get("expect_steps");
                        for (int i = 0; i < steps.size(); i++) {
                            com.fasterxml.jackson.databind.node.ObjectNode step =
                                    (com.fasterxml.jackson.databind.node.ObjectNode) steps.get(i).deepCopy();
                            if (cursor[0] != null) {
                                if (step.has("body") && step.get("body").has("read")) {
                                    ((com.fasterxml.jackson.databind.node.ObjectNode) step.get("body").get("read"))
                                            .put("after", cursor[0]);
                                } else if (step.has("body") && step.get("body").has("reads")
                                        && step.get("body").get("reads").isArray()
                                        && step.get("body").get("reads").size() > 0) {
                                    // The keyset entry is the one declaring `after`.
                                    for (JsonNode batchEntry : step.get("body").get("reads")) {
                                        if (batchEntry.has("after")) {
                                            ((com.fasterxml.jackson.databind.node.ObjectNode) batchEntry)
                                                    .put("after", cursor[0]);
                                        }
                                    }
                                } else if (step.has("query")) {
                                    ((com.fasterxml.jackson.databind.node.ObjectNode) step.get("query"))
                                            .put("after", cursor[0]);
                                }
                            }
                            JsonNode expected = expectedSteps != null && i < expectedSteps.size()
                                    ? expectedSteps.get(i) : null;
                            runStep(fixture, name, kase, step, expected, failures, "step " + i, scratch, cursor);
                        }
                    }
                    if (kase.has("after")) {
                        runStep(fixture, name, kase, kase.get("after"), kase.get("expect_after"), failures, "after", scratch, cursor);
                    }
                } finally {
                    deleteTree(scratch);
                }
                }
            }
        }
        assertTrue(failures.isEmpty(), String.join("\n", failures));
    }

    /** Generated upload paths captured from earlier steps of the current case. */
    private final Map<String, String> generatedPaths = new LinkedHashMap<>();

    private void runStep(JsonNode fixture, String fileName, JsonNode kase, JsonNode request, JsonNode expect,
                         List<String> failures, String label, Path scratch, String[] cursor) throws Exception {
        if (request == null || expect == null) {
            return;
        }
        // The caller reseeds once per case; repeat/after steps run against
        // the state the first request left behind.
        AdapterConfig config = buildConfig(fixture, scratch);
        String authMode = authModeOf(request, fixture);
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        if (isUploadRequest(request)) {
            UploadServlet servlet = new UploadServlet();
            servlet.initForTestAuthorizer(config, authMode == null ? null : new HeaderAuth(fixture));
            FakeServletSupport.FakeRequest req = buildUploadRequest(request);
            servlet.service(req, resp);
        } else {
            JsonAdapterServlet servlet = new JsonAdapterServlet();
            servlet.initForTestAuthorizer(config, authMode == null ? null : new HeaderAuth(fixture));
            FakeServletSupport.FakeRequest req = buildRequest(request);
            servlet.service(req, resp);
        }

        assertStep(fileName, label, expect, resp, failures, cursor);
    }

    private void assertStep(String fileName, String label, JsonNode expect, FakeServletSupport.FakeResponse resp,
                            List<String> failures, String[] cursor) throws IOException {
        String prefix = fileName + " (" + label + ")";
        if (resp.getStatus() != expect.get("status").asInt()) {
            failures.add(prefix + ": status " + resp.getStatus() + ", expected " + expect.get("status").asInt() + "; body " + resp.body());
            return;
        }
        if (expect.has("headers")) {
            Iterator<Map.Entry<String, JsonNode>> fields = expect.get("headers").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> header = fields.next();
                String name = header.getKey();
                JsonNode expectedNode = header.getValue();
                String actual = headerActual(resp, name);
                if (expectedNode.isObject() && "requestId".equals(expectedNode.path("$matcher").asText())) {
                    // The generated request id (contract B.8): present and
                    // matching the documented shape, never an exact value.
                    if (actual == null || !actual.matches("^[A-Za-z0-9._-]{1,64}$")) {
                        failures.add(prefix + ": header " + name + " '" + actual + "', expected a generated request id");
                    }
                    continue;
                }
                String expected = expectedNode.asText();
                if (!expected.equals(actual)) {
                    failures.add(prefix + ": header " + name + " '" + actual + "', expected '" + expected + "'");
                }
            }
        }
        JsonNode actualBody;
        try {
            actualBody = MAPPER.readTree(resp.body());
        } catch (IOException e) {
            failures.add(prefix + ": body is not JSON: " + resp.body());
            return;
        }
        // Remember every generated upload path this case produced, by folder
        // and extension, so a later step can name it (the sweep cases prove
        // the triggering upload's own row survived its sweep).
        if (actualBody != null && actualBody.hasNonNull("path") && actualBody.hasNonNull("folder")
                && actualBody.hasNonNull("file")) {
            String folderName = actualBody.get("folder").asText();
            String storedFile = actualBody.get("file").asText();
            int dot = storedFile.lastIndexOf('.');
            if (dot > 0) {
                generatedPaths.put(folderName.toLowerCase(Locale.ROOT) + "|"
                        + storedFile.substring(dot + 1).toLowerCase(Locale.ROOT),
                        actualBody.get("path").asText());
            }
        }
        captureCursor(actualBody, cursor);
        if (!matches(substituteGenerated(expect.get("body")), actualBody)) {
            failures.add(prefix + ": body " + actualBody + ", expected " + expect.get("body"));
        }
    }

    /** Captures a minted keyset cursor (page.next) for the walk's next step. */
    private static void captureCursor(JsonNode body, String[] cursor) {
        if (body == null) {
            return;
        }
        JsonNode next = body.path("page").path("next");
        if (next.isTextual()) {
            cursor[0] = next.asText();
            return;
        }
        JsonNode results = body.get("results");
        if (results != null && results.isArray()) {
            for (JsonNode entry : results) {
                JsonNode entryNext = entry.path("body").path("page").path("next");
                if (entryNext.isTextual()) {
                    cursor[0] = entryNext.asText();
                    return;
                }
            }
        }
    }

    private String headerActual(FakeServletSupport.FakeResponse resp, String name) {
        if ("content-type".equalsIgnoreCase(name)) {
            return resp.getContentType();
        }
        if ("cache-control".equalsIgnoreCase(name)) {
            return "no-store".equals(resp.getHeader("Cache-Control")) ? "no-store" : resp.getHeader("Cache-Control");
        }
        if ("x-content-type-options".equalsIgnoreCase(name)) {
            return resp.getHeader("X-Content-Type-Options");
        }
        // The fake response stores headers case-sensitively; a real servlet
        // container (and HTTP itself) is case-insensitive, so fall back to
        // the canonical casing when the case file spells it lowercase.
        String direct = resp.getHeader(name);
        if (direct != null) {
            return direct;
        }
        for (String present : resp.getHeaderNames()) {
            if (present.equalsIgnoreCase(name)) {
                return resp.getHeader(present);
            }
        }
        return null;
    }

    private FakeServletSupport.FakeRequest buildRequest(JsonNode request) {
        String method = request.path("method").asText("GET");
        String queryString = null;
        if (request.has("query") && request.get("query").isObject()) {
            StringBuilder sb = new StringBuilder();
            Iterator<Map.Entry<String, JsonNode>> fields = request.get("query").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                String key = field.getKey();
                JsonNode value = field.getValue();
                String text;
                if ("params".equals(key) || "filter".equals(key)) {
                    text = value.toString();
                } else if (value.isBoolean()) {
                    text = value.asBoolean() ? "true" : "false";
                } else {
                    text = value.asText();
                }
                if (sb.length() > 0) sb.append('&');
                // Bracket keys (ja_param[]) go out unencoded, exactly as the
                // existing v2 tests build them: the fake request's query
                // string is parsed before URL-decoding decode-then-split
                // would see, and a real $.param client leaves [] literal too.
                String encodedKey = key.contains("[")
                        ? key
                        : URLEncoder.encode(key, StandardCharsets.UTF_8);
                sb.append(encodedKey)
                        .append('=')
                        .append(URLEncoder.encode(text, StandardCharsets.UTF_8));
            }
            queryString = sb.toString();
        }
        String body = request.has("body") ? request.get("body").toString() : null;
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body);
        req.header("X-JA-Version", request.path("headers").path("X-JA-Version").asText("3"));
        if (request.has("headers")) {
            Iterator<Map.Entry<String, JsonNode>> fields = request.get("headers").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                if (!"Content-Type".equalsIgnoreCase(field.getKey())) {
                    req.header(field.getKey(), field.getValue().asText());
                }
            }
        }
        if (request.has("headers") && request.get("headers").has("Content-Type")) {
            req.contentType(request.get("headers").get("Content-Type").asText());
        } else if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        return req;
    }

    private String authModeOf(JsonNode request, JsonNode fixture) {
        String header = fixture.path("auth").path("header").asText("X-Conformance-Auth");
        if (request.has("headers") && request.get("headers").has(header)) {
            String value = request.get("headers").get(header).asText();
            return "none".equals(value) ? null : value;
        }
        return fixture.path("auth").path("default").asText("allow");
    }

    /**
     * Seeds a case's tracking rows ({@code seed_uploads}: path, claimed, and
     * an optional created_at — an old created_at drives the sweep without a
     * production seam) and its files in the scratch folders
     * ({@code seed_files}), so claim and sweep cases start from a known
     * uploads table (contract B.9). Rows go into the shared H2 database the
     * tracking connection names.
     */
    private void seedCaseUploads(JsonNode kase, Path scratch) throws Exception {
        JsonNode rows = kase.get("seed_uploads");
        if (rows != null && rows.isArray() && !rows.isEmpty()) {
            String url = "jdbc:h2:mem:v3conformance;DB_CLOSE_DELAY=-1";
            try (Connection conn = DriverManager.getConnection(url, "sa", "");
                 java.sql.PreparedStatement stmt = conn.prepareStatement(
                         "INSERT INTO ja_uploads (path, claimed, created_at) VALUES (?, ?, ?)")) {
                for (JsonNode row : rows) {
                    stmt.setString(1, row.path("path").asText(""));
                    stmt.setInt(2, row.path("claimed").asInt(0));
                    String createdAt = row.hasNonNull("created_at")
                            ? row.get("created_at").asText()
                            : java.time.LocalDateTime.now().toString().replace('T', ' ').substring(0, 19);
                    stmt.setTimestamp(3, Timestamp.valueOf(createdAt));
                    stmt.executeUpdate();
                }
            }
        }
        JsonNode files = kase.get("seed_files");
        if (files != null && files.isArray()) {
            for (JsonNode file : files) {
                Path dir = scratch.resolve(file.path("folder").asText(""));
                Files.createDirectories(dir);
                Files.writeString(dir.resolve(file.path("name").asText("")), "seeded");
            }
        }
    }

    /** Replaces "$GENERATED_<FOLDER>_<EXTENSION>" strings with captured paths. */
    private JsonNode substituteGenerated(JsonNode node) {
        if (node == null) {
            return null;
        }
        if (node.isObject()) {
            com.fasterxml.jackson.databind.node.ObjectNode copy = MAPPER.createObjectNode();
            Iterator<Map.Entry<String, JsonNode>> fields = node.fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                copy.set(field.getKey(), substituteGenerated(field.getValue()));
            }
            return copy;
        }
        if (node.isArray()) {
            com.fasterxml.jackson.databind.node.ArrayNode copy = MAPPER.createArrayNode();
            for (JsonNode item : node) {
                copy.add(substituteGenerated(item));
            }
            return copy;
        }
        if (node.isTextual() && node.asText().contains("$GENERATED_")) {
            // The token may be embedded ("doc/$GENERATED_DOC_TXT"): replace
            // it with the captured path's file name.
            String text = node.asText();
            java.util.regex.Matcher matcher = java.util.regex.Pattern
                    .compile("\\$GENERATED_([A-Za-z0-9]+)_([A-Za-z0-9]+)")
                    .matcher(text);
            StringBuffer replaced = new StringBuffer();
            boolean changed = false;
            while (matcher.find()) {
                String captured = generatedPaths.get(matcher.group(1).toLowerCase(Locale.ROOT)
                        + "|" + matcher.group(2).toLowerCase(Locale.ROOT));
                String replacement = matcher.group(0);
                if (captured != null) {
                    int slash = captured.lastIndexOf('/');
                    replacement = slash < 0 ? captured : captured.substring(slash + 1);
                    changed = true;
                }
                matcher.appendReplacement(replaced, java.util.regex.Matcher.quoteReplacement(replacement));
            }
            matcher.appendTail(replaced);
            if (changed) {
                return MAPPER.getNodeFactory().textNode(replaced.toString());
            }
        }
        return node;
    }

    /**
     * Resets the upload sweep's once-per-interval gate (a static in
     * production) by reflection, so each case's sweep can run in this test
     * process without a production test seam (contract B.9.3). Callers hold
     * {@link UploadSweepGateLock#LOCK} across the reset and the case's
     * requests, so no other gate-touching test can reset or stamp the gate
     * mid-case if the suite ever runs in parallel.
     */
    private static void resetSweepGate() throws Exception {
        java.lang.reflect.Field field = UploadHandler.class.getDeclaredField("lastSweepMillis");
        field.setAccessible(true);
        field.setLong(null, 0L);
    }

    private void reseed(JsonNode fixture) throws Exception {
        String dialectFile = fixture.path("schema").path("dialects").path("h2").asText(
                fixture.path("schema").path("file").asText("test/conformance-schema.sql"));
        String sql = Files.readString(ROOT.resolve("conformance").resolve(dialectFile));
        StringBuilder cleaned = new StringBuilder();
        for (String line : sql.split("\n")) {
            String trimmed = line.trim();
            if (!trimmed.startsWith("--")) {
                cleaned.append(line).append("\n");
            }
        }
        String url = "jdbc:h2:mem:v3conformance;DB_CLOSE_DELAY=-1";
        try (Connection conn = DriverManager.getConnection(url, "sa", "");
             Statement st = conn.createStatement()) {
            for (String statement : cleaned.toString().split(";")) {
                String text = statement.trim();
                if (!text.isEmpty()) {
                    st.execute(text);
                }
            }
        }
    }

    private AdapterConfig buildConfig(JsonNode fixture, Path scratch) throws Exception {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = fixture.path("debug").asBoolean(false);
        cfg.defaultHost = "main";
        cfg.pagingDefaultSize = fixture.path("paging").path("default_size").asInt(2);
        cfg.pagingMaxSize = fixture.path("paging").path("max_size").asInt(3);
        cfg.filtersMaxInValues = fixture.path("filters").path("max_in_values").asInt(3);

        String url = "jdbc:h2:mem:v3conformance;DB_CLOSE_DELAY=-1";
        // The shared manifest (contract B.3.2): the fixture's queries live
        // in conformance/manifest.json; the harness points the config at it
        // and loads it through the adapter's own queryManifest support, so
        // the suite proves every adapter reads the same file the same way.
        // The fixture's `inline_queries` are the one declared-inline set
        // (case 140's duplicate probe), built below before the manifest
        // loads, exactly as a JSONC config would declare them.
        cfg.queryManifest = ROOT.resolve(fixture.path("manifest").asText("conformance/manifest.json")).toString();

        Iterator<Map.Entry<String, JsonNode>> connections = fixture.path("connections").fields();
        while (connections.hasNext()) {
            Map.Entry<String, JsonNode> connection = connections.next();
            AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
            host.dsn = url;
            host.user = "sa";
            host.password = "";
            JsonNode table = connection.getValue().path("idempotency_table");
            host.idempotencyTable = table.isNull() || !table.isTextual() ? null : table.asText();
            // v2 host queries mirror the v3 reads so the version case
            // (03-version-2) answers through the legacy path.
            AdapterConfig.QueryConfig v2User = new AdapterConfig.QueryConfig();
            v2User.sql = "SELECT id, name, age, status FROM users WHERE id = ?";
            v2User.filters.addAll(List.of("id", "name", "age", "status"));
            host.queries.put("v2GetUser", v2User);
            cfg.hosts.put(connection.getKey(), host);
        }

        // The fixture's declared-inline queries (case 140's duplicate
        // probe), attached to their connection's host before the manifest
        // loads, exactly as a JSONC config declares them.
        JsonNode inlineQueries = fixture.path("inline_queries");
        if (inlineQueries.isObject()) {
            Iterator<Map.Entry<String, JsonNode>> inline = inlineQueries.fields();
            while (inline.hasNext()) {
                Map.Entry<String, JsonNode> entry = inline.next();
                JsonNode q = entry.getValue();
                String connection = q.path("connection").asText("main");
                AdapterConfig.HostConfig host = cfg.hosts.get(connection);
                if (host == null) {
                    host = new AdapterConfig.HostConfig();
                    cfg.hosts.put(connection, host);
                }
                AdapterConfig.QueryConfig qc = new AdapterConfig.QueryConfig();
                qc.kind = q.path("kind").asText();
                qc.connection = connection;
                qc.sql = q.path("sql").asText();
                addStrings(qc.params, q.get("params"));
                addStrings(qc.arrayParams, q.get("array_params"));
                addStrings(qc.serverParams, q.get("server_params"));
                addStrings(qc.filters, q.get("filters"));
                JsonNode keyset = q.get("keyset");
                if (keyset != null) {
                    qc.hasKeyset = true;
                    if (keyset.isArray()) {
                        for (JsonNode keysetEntry : keyset) {
                            AdapterConfig.KeysetColumn column = new AdapterConfig.KeysetColumn();
                            column.column = keysetEntry.path("column").asText(null);
                            column.order = keysetEntry.path("order").asText(null);
                            qc.keyset.add(column);
                        }
                    }
                }
                qc.timeout = q.hasNonNull("timeout") ? q.get("timeout").intValue() : null;
                host.queries.put(entry.getKey(), qc);
            }
        }

        // Load the shared manifest through the adapter's own support (the
        // same merge AdapterConfig.load runs for a JSON config file).
        cfg.loadManifest(MAPPER);

        // Upload policy from the fixture: folders point at the per-case
        // scratch subdirectories (created here); the adapter refuses an
        // upload into a folder that does not exist.
        JsonNode uploads = fixture.path("uploads");
        cfg.uploadDefaultType = uploads.path("default_type").asText("document");
        JsonNode tracking = uploads.path("tracking");
        if (tracking.isObject()) {
            cfg.uploadTrackingConnection = tracking.path("connection").asText(null);
            cfg.uploadTrackingTable = tracking.path("table").asText(null);
            cfg.uploadTrackingTtlHours = tracking.hasNonNull("ttl_hours")
                    ? tracking.get("ttl_hours").asDouble() : 24;
        }
        Iterator<Map.Entry<String, JsonNode>> folders = uploads.path("folders").fields();
        while (folders.hasNext()) {
            Map.Entry<String, JsonNode> folder = folders.next();
            Path dir = scratch.resolve(folder.getKey());
            Files.createDirectories(dir);
            AdapterConfig.UploadFolder uf = new AdapterConfig.UploadFolder();
            uf.dir = dir.toString();
            uf.url = folder.getValue().path("url").asText("");
            cfg.uploadFolders.put(folder.getKey(), uf);
        }
        Iterator<Map.Entry<String, JsonNode>> types = uploads.path("types").fields();
        while (types.hasNext()) {
            Map.Entry<String, JsonNode> typeEntry = types.next();
            JsonNode t = typeEntry.getValue();
            AdapterConfig.UploadType ut = new AdapterConfig.UploadType();
            addStrings(ut.extensions, t.get("extensions"));
            addStrings(ut.mimeTypes, t.get("mime_types"));
            ut.maxSize = t.path("max_size").asLong(0);
            ut.maxWidth = t.path("max_width").asInt(0);
            ut.maxHeight = t.path("max_height").asInt(0);
            cfg.uploadTypes.put(typeEntry.getKey(), ut);
        }
        return cfg;
    }

    /**
     * An upload case is one with an "upload" block (multipart), or the
     * not-multipart upload (case 81: a POST naming the upload fields with a
     * non-multipart content type). Everything else is a query case.
     */
    private boolean isUploadRequest(JsonNode request) {
        if (request.has("upload")) {
            return true;
        }
        String method = request.path("method").asText("GET");
        String contentType = request.path("headers").path("Content-Type").asText("");
        if (!"POST".equalsIgnoreCase(method) || contentType.isBlank()
                || contentType.toLowerCase(Locale.ROOT).contains("multipart/form-data")) {
            return false;
        }
        return request.path("body").has("folder") || request.path("body").has("type");
    }

    /**
     * Builds the multipart/form-data body for an upload case and hands it to
     * the UploadServlet as one raw part each: the form fields become
     * parameters, the file part (bytes from bytes_base64 or a named fixture
     * under conformance/files) becomes the "file" part. The container would
     * normally parse this; the fake request can only carry the pieces the
     * adapter reads, so the parse happens here. A case without a file part
     * sends fields only. The not-multipart case goes through as a plain JSON
     * body with its declared content type.
     */
    private FakeServletSupport.FakeRequest buildUploadRequest(JsonNode request) throws Exception {
        String method = request.path("method").asText("POST");
        String body = request.has("body") ? request.get("body").toString() : null;
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, null, body);
        req.header("X-JA-Version", request.path("headers").path("X-JA-Version").asText("3"));
        if (request.has("headers")) {
            Iterator<Map.Entry<String, JsonNode>> fields = request.get("headers").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                if (!"Content-Type".equalsIgnoreCase(field.getKey())) {
                    req.header(field.getKey(), field.getValue().asText());
                }
            }
        }
        if (!request.has("upload")) {
            if (request.has("headers") && request.get("headers").has("Content-Type")) {
                req.contentType(request.get("headers").get("Content-Type").asText());
            } else if (body != null) {
                req.contentType("application/json; charset=UTF-8");
            }
            return req;
        }
        req.contentType("multipart/form-data; boundary=----ja-conformance");
        JsonNode upload = request.get("upload");
        if (upload.has("fields")) {
            Iterator<Map.Entry<String, JsonNode>> fields = upload.get("fields").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                req.param(field.getKey(), field.getValue().asText());
            }
        }
        if (upload.has("file")) {
            JsonNode file = upload.get("file");
            byte[] bytes = uploadFileBytes(file);
            String declared = file.path("content_type").asText("application/octet-stream");
            req.part("file", new FakeServletSupport.FakePart(
                    file.path("name").asText(""), bytes, declared));
        }
        return req;
    }

    private byte[] uploadFileBytes(JsonNode file) throws IOException {
        if (file.has("fixture")) {
            String name = Path.of(file.get("fixture").asText()).getFileName().toString();
            return Files.readAllBytes(ROOT.resolve("conformance/files").resolve(name));
        }
        return Base64.getDecoder().decode(file.path("bytes_base64").asText(""));
    }

    private static void deleteTree(Path root) throws IOException {
        if (root == null || !Files.exists(root)) {
            return;
        }
        try (var stream = Files.walk(root)) {
            for (Path p : stream.sorted(Comparator.reverseOrder()).toList()) {
                Files.deleteIfExists(p);
            }
        }
    }

    private void addStrings(List<String> target, JsonNode node) {
        if (node != null && node.isArray()) {
            for (JsonNode item : node) {
                target.add(item.asText());
            }
        }
    }

    private boolean matches(JsonNode expected, JsonNode actual) {
        if (expected == null) {
            return actual == null;
        }
        if (expected.isObject() && expected.has("$matcher")) {
            String matcher = expected.get("$matcher").asText();
            if ("anyOf".equals(matcher)) {
                for (JsonNode option : expected.get("of")) {
                    if (matches(option, actual)) return true;
                }
                return false;
            }
            if ("generatedFileName".equals(matcher)) {
                if (actual == null || !actual.isTextual()) return false;
                String name = actual.asText();
                String extension = expected.path("extension").asText("");
                // A plain generated name only: a hex stem (adapters differ
                // in its length), one dot, the validated extension — no
                // separator or dot segment survives (B.9).
                int dot = name.lastIndexOf('.');
                return dot > 0
                        && name.substring(dot + 1).equals(extension)
                        && name.substring(0, dot).matches("[0-9a-f]{8,}");
            }
            if ("generatedUploadPath".equals(matcher)) {
                if (actual == null || !actual.isTextual()) return false;
                String path = actual.asText();
                String folder = expected.path("folder").asText("");
                String extension = expected.path("extension").asText("");
                String captured = generatedPaths.get(folder.toLowerCase(Locale.ROOT)
                        + "|" + extension.toLowerCase(Locale.ROOT));
                if (captured != null) {
                    return path.equals(captured);
                }
                // Before any capture (a body that IS the upload response) the
                // shape alone proves the matcher: <folder>/<hex>.<ext>.
                String prefix = folder + "/";
                if (!path.startsWith(prefix)) return false;
                String tail = path.substring(prefix.length());
                int dot = tail.lastIndexOf('.');
                return dot > 0
                        && tail.substring(0, dot).matches("[0-9a-f]{8,}")
                        && tail.substring(dot + 1).equals(extension);
            }
            if ("falsy".equals(matcher)) {
                // claimed is an integer-like 0/1 column on every database
                // (contract B.9.1); only falsiness is checked.
                if (actual == null) return false;
                if (actual.isBoolean()) return !actual.asBoolean();
                if (actual.isNumber()) return actual.longValue() == 0;
                if (actual.isTextual()) return "0".equals(actual.asText());
                return false;
            }
            if ("truthy".equals(matcher)) {
                // claimed is an integer-like 0/1 column on every database
                // (contract B.9.1); only truthiness is checked.
                if (actual == null) return false;
                if (actual.isBoolean()) return actual.asBoolean();
                if (actual.isNumber()) return actual.longValue() == 1;
                if (actual.isTextual()) return "1".equals(actual.asText());
                return false;
            }
            if ("anyTimestamp".equals(matcher)) {
                if (actual == null) return false;
                if (actual.isTextual()) return !actual.asText().isEmpty();
                return actual.isNumber();
            }
            if ("generatedUrl".equals(matcher)) {
                if (actual == null || !actual.isTextual()) return false;
                String url = actual.asText();
                String prefix = expected.path("prefix").asText("");
                if (!url.startsWith(prefix)) return false;
                String tail = url.substring(prefix.length());
                int dot = tail.lastIndexOf('.');
                return dot > 0
                        && tail.substring(0, dot).matches("[0-9a-f]{8,}")
                        && tail.substring(dot + 1).matches("[A-Za-z0-9]+");
            }
            if ("keysetCursor".equals(matcher)) {
                // The minted cursor must decode to exactly the expected
                // values (contract B.6): base64url of {v: 1, values: [...]}.
                if (actual == null || !actual.isTextual()) {
                    return false;
                }
                String cursorText = actual.asText();
                for (int i = 0; i < cursorText.length(); i++) {
                    char ch = cursorText.charAt(i);
                    boolean valid = (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')
                            || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_';
                    if (!valid) {
                        return false;
                    }
                }
                JsonNode decoded;
                try {
                    decoded = MAPPER.readTree(Base64.getUrlDecoder().decode(cursorText));
                } catch (IllegalArgumentException | IOException e) {
                    return false;
                }
                return decoded != null && decoded.isObject() && decoded.size() == 2
                        && decoded.path("v").isIntegralNumber() && decoded.path("v").intValue() == 1
                        && matches(expected.get("values"), decoded.get("values"));
            }
            if ("problem".equals(matcher)) {
                return actual != null && actual.isObject()
                        && actual.path("type").asText("").equals("about:blank")
                        && actual.path("status").asInt() == expected.get("status").asInt()
                        && actual.path("code").asText("").equals(expected.get("code").asText())
                        && (!expected.has("title") || matches(expected.get("title"), actual.get("title")))
                        && !actual.has("detail");
            }
            return false;
        }
        if (expected.isObject()) {
            if (actual == null || !actual.isObject() || actual.size() != expected.size()) {
                return false;
            }
            Iterator<Map.Entry<String, JsonNode>> fields = expected.fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                // Row labels arrive in the database's casing (H2 uppercases
                // them; SQLite/.NET keep the SQL spelling). Keys are still
                // compared exactly apart from case, and the key *count* must
                // match, so a stray or missing field still fails.
                JsonNode actualValue = actual.get(field.getKey());
                if (actualValue == null) {
                    actualValue = actual.get(field.getKey().toUpperCase());
                }
                if (actualValue == null) {
                    actualValue = actual.get(field.getKey().toLowerCase());
                }
                if (actualValue == null || !matches(field.getValue(), actualValue)) {
                    return false;
                }
            }
            return true;
        }
        if (expected.isArray()) {
            if (actual == null || !actual.isArray() || actual.size() != expected.size()) {
                return false;
            }
            for (int i = 0; i < expected.size(); i++) {
                if (!matches(expected.get(i), actual.get(i))) return false;
            }
            return true;
        }
        if (expected.isNumber() && actual != null && actual.isNumber()) {
            return expected.doubleValue() == actual.doubleValue();
        }
        if (expected.isTextual() && actual != null && actual.isNumber()) {
            try {
                return Double.parseDouble(expected.asText()) == actual.doubleValue();
            } catch (NumberFormatException e) {
                return false;
            }
        }
        if (expected.isNumber() && actual != null && actual.isTextual()) {
            try {
                return Double.parseDouble(actual.asText()) == expected.doubleValue();
            } catch (NumberFormatException e) {
                return false;
            }
        }
        if (actual == null) {
            return false;
        }
        if (expected.isBoolean() || expected.isTextual() || expected.isNull()) {
            return expected.equals(actual);
        }
        return expected.equals(actual);
    }

    /**
     * Test-side auth hook driven by the fixture's auth header
     * (X-Conformance-Auth): allow / allow-server (supplies the fixture's
     * server values) / allow-bare (old-style boolean-equivalent, supplies
     * nothing) / deny / unauthenticated, plus the per-step deny header
     * (X-Conformance-Deny-Step) for batch cases. No production code is
     * touched; the hook is test observation only.
     */
    private static final class HeaderAuth implements JsonAdapterAuthorizer, JsonAdapterServerParams {
        private final JsonNode values;

        HeaderAuth(JsonNode fixture) {
            this.values = fixture.path("auth").path("values");
        }

        @Override
        public AuthResult authorize(Map<String, Object> context, jakarta.servlet.http.HttpServletRequest request) {
            String mode = request.getHeader("X-Conformance-Auth");
            if (mode == null || mode.isBlank()) {
                mode = "allow";
            }
            String deniedStep = request.getHeader("X-Conformance-Deny-Step");
            if (deniedStep != null && deniedStep.equals(String.valueOf(context.get("name")))) {
                return AuthResult.DENY;
            }
            JsonNode entry = values.path(mode);
            String result = entry.path("result").asText("allow");
            return switch (result) {
                case "deny" -> AuthResult.DENY;
                case "unauthenticated" -> AuthResult.UNAUTHENTICATED;
                default -> AuthResult.ALLOW;
            };
        }

        @Override
        public Map<String, Object> serverParams(Map<String, Object> context, jakarta.servlet.http.HttpServletRequest request) {
            String mode = request.getHeader("X-Conformance-Auth");
            if (mode == null || mode.isBlank()) {
                mode = "allow";
            }
            JsonNode entry = values.path(mode);
            if (!"allow".equals(entry.path("result").asText("allow"))) {
                return Map.of();
            }
            Map<String, Object> out = new LinkedHashMap<>();
            Iterator<Map.Entry<String, JsonNode>> fields = entry.path("params").fields();
            while (fields.hasNext()) {
                Map.Entry<String, JsonNode> field = fields.next();
                JsonNode value = field.getValue();
                Object plain;
                if (value.isNumber()) {
                    plain = value.longValue();
                } else if (value.isBoolean()) {
                    plain = value.asBoolean();
                } else if (value.isTextual()) {
                    plain = value.asText();
                } else {
                    plain = null;
                }
                out.put(field.getKey(), plain);
            }
            return out;
        }
    }
}

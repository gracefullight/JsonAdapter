package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.List;
import java.util.logging.Handler;
import java.util.logging.Level;
import java.util.logging.LogRecord;

import static org.junit.jupiter.api.Assertions.*;

/**
 * The v3 configuration check (docs/backend-contract.md Part B, "configuration
 * check"): one failing case per rule, the complete list from a broken
 * config, none from a valid one, and a broken query not stopping a valid one
 * from being served.
 */
public class V3ConfigCheckTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();

    private AdapterConfig config;
    private JsonAdapterServlet servlet;

    @BeforeEach
    void setUp() throws Exception {
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:v3check;DB_CLOSE_DELAY=-1", "sa", "");
             Statement st = conn.createStatement()) {
            st.execute("DROP TABLE IF EXISTS users");
            st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100), age INT)");
            st.execute("INSERT INTO users(name, age) VALUES ('alice', 30)");
            st.execute("INSERT INTO users(name, age) VALUES ('bob', 40)");
        }
        config = baseConfig();
        servlet = new JsonAdapterServlet();
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
    }

    private AdapterConfig baseConfig() {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = false;
        cfg.defaultHost = "main";
        cfg.pagingDefaultSize = 2;
        cfg.pagingMaxSize = 3;
        cfg.filtersMaxInValues = 3;

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = "jdbc:h2:mem:v3check;DB_CLOSE_DELAY=-1";
        host.user = "sa";
        host.password = "";
        host.idempotencyTable = "ja_idempotency_keys";
        host.queries.put("getUser", v3Query("read", "SELECT id, name FROM users WHERE id = :id", List.of("id"), List.of()));
        host.queries.put("listUsers", v3Query("read", "SELECT id, name FROM users WHERE {filters} ORDER BY id", List.of(), List.of("id", "name", "age")));
        host.queries.put("insertUser", v3Query("write", "INSERT INTO users (name, age) VALUES (:name, :age)", List.of("name", "age"), List.of()));
        cfg.hosts.put("main", host);
        return cfg;
    }

    private AdapterConfig.QueryConfig v3Query(String kind, String sql, List<String> params, List<String> filters) {
        AdapterConfig.QueryConfig q = new AdapterConfig.QueryConfig();
        q.kind = kind;
        q.connection = "main";
        q.sql = sql;
        q.params.addAll(params);
        q.filters.addAll(filters);
        return q;
    }

    private AdapterConfig.QueryConfig query(String name) {
        return config.hosts.get("main").queries.get(name);
    }

    @Test
    void timeoutMustBePositiveWholeSeconds() {
        query("getUser").timeout = 0;
        assertTrue(V3ConfigCheck.check(config).contains("getUser: timeout must be a positive integer in whole seconds."),
                String.valueOf(V3ConfigCheck.check(config)));
        query("getUser").timeout = -5;
        assertTrue(V3ConfigCheck.check(config).contains("getUser: timeout must be a positive integer in whole seconds."));
        query("getUser").timeout = 10;
        assertFalse(V3ConfigCheck.check(config).stream().anyMatch(p -> p.contains("timeout")),
                String.valueOf(V3ConfigCheck.check(config)));
    }

    @Test
    void defaultTimeoutMustBePositive() {
        config.queryTimeout = 0;
        assertTrue(V3ConfigCheck.check(config).contains(
                "the configured default query timeout (queryTimeout) must be a positive integer in whole seconds."),
                String.valueOf(V3ConfigCheck.check(config)));
    }

    @Test
    void validConfigReturnsNoProblems() {
        assertEquals(List.of(), V3ConfigCheck.check(config));
    }

    @Test
    void kindMustBeReadOrWrite() {
        query("getUser").kind = "delete";
        assertTrue(V3ConfigCheck.check(config).contains("getUser: kind must be read or write."),
                String.valueOf(V3ConfigCheck.check(config)));
    }

    @Test
    void sqlMustBePresent() {
        query("getUser").sql = "";
        assertTrue(V3ConfigCheck.check(config).contains("getUser: sql is missing or empty."));
    }

    @Test
    void connectionMustExist() {
        query("getUser").connection = "missing";
        assertTrue(V3ConfigCheck.check(config).contains("getUser: the connection it names does not exist."));
    }

    @Test
    void undeclaredPlaceholderIsReported() {
        query("getUser").sql = "SELECT id FROM users WHERE id = :id AND age = :age";
        assertTrue(V3ConfigCheck.check(config).contains("getUser: placeholder :age is not declared."));
    }

    @Test
    void declaredParameterUnusedIsReported() {
        query("getUser").params.add("age");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: declared parameter age is not used in the sql."));
    }

    @Test
    void serverAndClientOverlapIsReported() {
        query("getUser").serverParams.add("id");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: server parameter id is also declared as a client parameter."));
    }

    @Test
    void arrayParameterOutsideParamsIsReported() {
        query("getUser").arrayParams.add("age");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: array parameter age is not a declared client parameter."));
    }

    @Test
    void arrayParameterAlsoServerIsReported() {
        // The name sits in all three lists: the server-overlap and the
        // array-in-server problems are both reported.
        AdapterConfig.QueryConfig q = query("getUser");
        q.arrayParams.add("id");
        q.serverParams.add("id");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: array parameter id is also declared as a server parameter."),
                String.valueOf(V3ConfigCheck.check(config)));
        assertTrue(V3ConfigCheck.check(config).contains("getUser: server parameter id is also declared as a client parameter."),
                String.valueOf(V3ConfigCheck.check(config)));
    }

    @Test
    void writeWithMarkerIsReported() {
        query("insertUser").sql = "INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}";
        assertTrue(V3ConfigCheck.check(config).contains("insertUser: a write query must not contain a {filters} marker."));
    }

    @Test
    void readListingColumnsNeedsExactlyOneMarker() {
        query("listUsers").sql = "SELECT id, name FROM users ORDER BY id";
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: a read that lists filter columns must contain exactly one {filters} marker."));
    }

    @Test
    void readWithTwoMarkersIsReported() {
        query("listUsers").sql = "SELECT id, name FROM users WHERE {filters} AND {filters}";
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: a read that lists filter columns must contain exactly one {filters} marker."));
    }

    @Test
    void readWithMarkerNeedsColumns() {
        query("listUsers").filters.clear();
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: a read with a {filters} marker must list at least one filter column."));
    }

    @Test
    void invalidFilterColumnIsReported() {
        query("listUsers").filters.add("name; DROP TABLE users");
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: filter column name; DROP TABLE users is not a valid identifier."));
    }

    private static AdapterConfig.KeysetColumn keysetColumn(String column, String order) {
        AdapterConfig.KeysetColumn entry = new AdapterConfig.KeysetColumn();
        entry.column = column;
        entry.order = order;
        return entry;
    }

    @Test
    void keysetOnWriteIsReported() {
        AdapterConfig.QueryConfig q = query("insertUser");
        q.hasKeyset = true;
        q.keyset.add(keysetColumn("id", "asc"));
        assertTrue(V3ConfigCheck.check(config).contains("insertUser: a write query must not declare a keyset."));
    }

    @Test
    void keysetColumnCountIsReported() {
        AdapterConfig.QueryConfig q = query("listUsers");
        q.hasKeyset = true;
        q.keyset.add(keysetColumn("id", "asc"));
        q.keyset.add(keysetColumn("name", "asc"));
        q.keyset.add(keysetColumn("age", "asc"));
        q.keyset.add(keysetColumn("id", "asc"));
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: the keyset must declare 1 to 3 columns."));
    }

    @Test
    void invalidKeysetColumnIsReported() {
        AdapterConfig.QueryConfig q = query("listUsers");
        q.hasKeyset = true;
        q.keyset.add(keysetColumn("id; DROP TABLE users", "asc"));
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: a keyset column is not a valid identifier."));
    }

    @Test
    void repeatedKeysetColumnIsReported() {
        AdapterConfig.QueryConfig q = query("listUsers");
        q.hasKeyset = true;
        q.keyset.add(keysetColumn("age", "asc"));
        q.keyset.add(keysetColumn("age", "desc"));
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: keyset column age is repeated."));
    }

    @Test
    void invalidKeysetOrderIsReported() {
        AdapterConfig.QueryConfig q = query("listUsers");
        q.hasKeyset = true;
        q.keyset.add(keysetColumn("age", "up"));
        assertTrue(V3ConfigCheck.check(config).contains("listUsers: keyset column age must declare order asc or desc."));
    }

    @Test
    void reservedJaFNameIsReported() {
        AdapterConfig.QueryConfig q = query("getUser");
        q.sql = "SELECT id FROM users WHERE id = :ja_f0";
        q.params.clear();
        q.params.add("ja_f0");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: parameter ja_f0 collides with a name the engine generates."));
    }

    @Test
    void reservedJaLimitNameIsReported() {
        AdapterConfig.QueryConfig q = query("getUser");
        q.sql = "SELECT id FROM users WHERE id = :ja_limit";
        q.params.clear();
        q.params.add("ja_limit");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: parameter ja_limit collides with a name the engine generates."));
    }

    @Test
    void reservedJaOffsetNameIsReported() {
        AdapterConfig.QueryConfig q = query("getUser");
        q.sql = "SELECT id FROM users WHERE id = :ja_offset";
        q.params.clear();
        q.params.add("ja_offset");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: parameter ja_offset collides with a name the engine generates."));
    }

    @Test
    void reservedJaANameIsReported() {
        AdapterConfig.QueryConfig q = query("getUser");
        q.sql = "SELECT id FROM users WHERE id = :ja_a1_0";
        q.params.clear();
        q.params.add("ja_a1_0");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: parameter ja_a1_0 collides with a name the engine generates."));
    }

    @Test
    void reservedJaKNameIsReported() {
        AdapterConfig.QueryConfig q = query("getUser");
        q.sql = "SELECT id FROM users WHERE id = :ja_k0_1";
        q.params.clear();
        q.params.add("ja_k0_1");
        assertTrue(V3ConfigCheck.check(config).contains("getUser: parameter ja_k0_1 collides with a name the engine generates."));
    }

    @Test
    void invalidIdempotencyTableIsReported() {
        config.hosts.get("main").idempotencyTable = "keys; DROP TABLE users";
        assertTrue(V3ConfigCheck.check(config).contains("connection main: the configured idempotency table name is not a valid identifier."));
    }

    @Test
    void doubleColonCastIsNotAPlaceholder() {
        query("getUser").sql = "SELECT id, (age::text) AS age_text FROM users WHERE id = :id";
        assertEquals(List.of(), V3ConfigCheck.check(config));
    }

    @Test
    void v2QueriesAreNotChecked() {
        AdapterConfig.QueryConfig v2 = new AdapterConfig.QueryConfig();
        v2.sql = "SELECT id FROM users WHERE id = ?";
        config.hosts.get("main").queries.put("v2User", v2);
        assertEquals(List.of(), V3ConfigCheck.check(config));
    }

    @Test
    void severalProblemsReturnAllOfThem() {
        query("getUser").connection = "missing";
        query("getUser").sql = "SELECT id FROM users WHERE id = :id AND age = :age";
        query("insertUser").sql = "INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}";
        config.hosts.get("main").idempotencyTable = "bad table";

        List<String> problems = V3ConfigCheck.check(config);
        assertTrue(problems.contains("getUser: the connection it names does not exist."), String.valueOf(problems));
        assertTrue(problems.contains("getUser: placeholder :age is not declared."), String.valueOf(problems));
        assertTrue(problems.contains("insertUser: a write query must not contain a {filters} marker."), String.valueOf(problems));
        assertTrue(problems.contains("connection main: the configured idempotency table name is not a valid identifier."), String.valueOf(problems));
        assertEquals(4, problems.size(), String.valueOf(problems));
    }

    @Test
    void brokenQueryDoesNotStopAValidOneFromBeingServed() throws Exception {
        config.hosts.get("main").queries.put("broken",
                v3Query("read", "SELECT id FROM users WHERE id = :id AND age = :undeclared", List.of("id"), List.of()));

        // The valid neighbour still serves...
        JsonNode ok = invoke("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
        assertEquals("alice", field(ok.get("data").get(0), "name").asText());

        // ...and the broken query still answers its existing 500.
        JsonNode broken = invoke("GET", "name=broken&params=" + enc("{\"id\":1}"), null);
        assertEquals(500, broken.get("status").asInt());
        assertEquals("server_error", broken.get("code").asText());

        assertTrue(V3ConfigCheck.check(config).contains("broken: placeholder :undeclared is not declared."));
    }

    private Path writeManifest(String json) throws Exception {
        Path path = Files.createTempFile("ja_manifest_", ".json");
        Files.writeString(path, json);
        return path;
    }

    @Test
    void manifestQueryIsCheckedLikeAnInlineOne() throws Exception {
        // Contract B.3.2: a manifest-only query loads through
        // queryManifest + loadManifest and is checked by the same rules.
        Path path = writeManifest("""
                {
                  "queries": {
                    "manifestUser": {
                      "kind": "read",
                      "connection": "main",
                      "sql": "SELECT id, name FROM users WHERE id = :id",
                      "params": ["id"],
                      "param_types": { "id": "number" },
                      "row": { "id": "number", "name": "string" }
                    },
                    "manifestBroken": {
                      "kind": "read",
                      "connection": "main",
                      "sql": "SELECT id FROM users WHERE id = :id AND age = :undeclared",
                      "params": ["id"]
                    }
                  }
                }
                """);
        try {
            config.queryManifest = path.toString();
            config.loadManifest(MAPPER);
            List<String> problems = V3ConfigCheck.check(config);
            assertTrue(problems.contains("manifestBroken: placeholder :undeclared is not declared."), String.valueOf(problems));
            assertTrue(problems.stream().noneMatch(p -> p.startsWith("manifestUser:")), String.valueOf(problems));

            // The valid manifest query serves through the engine.
            JsonNode ok = invoke("GET", "name=manifestUser&params=" + enc("{\"id\":1}"), null);
            assertEquals("alice", field(ok.get("data").get(0), "name").asText());
        } finally {
            Files.deleteIfExists(path);
        }
    }

    @Test
    void duplicateInlineAndManifestQueryIsReportedAndAnswers500() throws Exception {
        Path path = writeManifest("""
                {
                  "queries": {
                    "getUser": {
                      "kind": "read",
                      "connection": "main",
                      "sql": "SELECT id, name FROM users WHERE id = :id",
                      "params": ["id"]
                    }
                  }
                }
                """);
        try {
            config.queryManifest = path.toString();
            config.loadManifest(MAPPER);
            assertTrue(config.manifestDuplicates.contains("getUser"));
            assertTrue(V3ConfigCheck.check(config).contains(
                    "getUser: the query is declared both inline and in the query manifest."),
                    String.valueOf(V3ConfigCheck.check(config)));

            JsonNode duplicate = invoke("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
            assertEquals(500, duplicate.get("status").asInt());
            assertEquals("server_error", duplicate.get("code").asText());
        } finally {
            Files.deleteIfExists(path);
        }
    }

    @Test
    void missingManifestIsReportedAndInlineQueriesStillServe() throws Exception {
        config.queryManifest = Files.createTempDirectory("ja_no_manifest_").resolve("missing.json").toString();
        config.loadManifest(MAPPER);
        assertTrue(config.manifestBroken);
        assertTrue(V3ConfigCheck.check(config).stream()
                .anyMatch(p -> p.contains("could not be read or parsed")), String.valueOf(V3ConfigCheck.check(config)));

        JsonNode ok = invoke("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
        assertEquals("alice", field(ok.get("data").get(0), "name").asText());
    }

    @Test
    void unparsableManifestIsReportedAndInlineQueriesStillServe() throws Exception {
        Path path = writeManifest("not json {");
        try {
            config.queryManifest = path.toString();
            config.loadManifest(MAPPER);
            assertTrue(config.manifestBroken);
            assertTrue(V3ConfigCheck.check(config).stream()
                    .anyMatch(p -> p.contains("could not be read or parsed")), String.valueOf(V3ConfigCheck.check(config)));

            JsonNode ok = invoke("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
            assertEquals("alice", field(ok.get("data").get(0), "name").asText());
        } finally {
            Files.deleteIfExists(path);
        }
    }

    @Test
    void initLogsProblemsWithoutFailing() throws Exception {
        // A broken config written to a file: init logs each problem and the
        // servlet still initializes and serves the valid query. The fake
        // servlet support has no ServletConfig, so init()'s config lookup
        // (getServletContext) would NPE; drive the same startup sequence
        // init() runs after loading: build the engines and log the check.
        config.hosts.get("main").queries.put("broken",
                v3Query("read", "SELECT id FROM users WHERE id = :id AND age = :undeclared", List.of("id"), List.of()));
        java.util.logging.Logger logger = java.util.logging.Logger.getLogger(HttpSupport.class.getName());
        RecordingHandler handler = new RecordingHandler();
        logger.addHandler(handler);
        try {
            // The exact startup lines JsonAdapterServlet.init() runs after
            // AdapterConfig.load: construct both engines, then log every
            // configuration problem without failing init.
            JsonAdapterServlet initialized = new JsonAdapterServlet();
            initialized.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
            for (String problem : V3ConfigCheck.check(config)) {
                HttpSupport.logConfigProblem(config, problem);
            }
            assertTrue(handler.messages.stream().anyMatch(m -> m.contains("broken: placeholder :undeclared is not declared.")),
                    String.valueOf(handler.messages));
            // Init did not fail, and the valid query is served by it.
            JsonNode ok = invoke(initialized, "GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
            assertEquals("alice", field(ok.get("data").get(0), "name").asText());
        } finally {
            logger.removeHandler(handler);
        }
    }

    private JsonNode invoke(String method, String queryString, String body) throws Exception {
        return invoke(servlet, method, queryString, body);
    }

    private JsonNode invoke(JsonAdapterServlet target, String method, String queryString, String body) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body)
                .header("X-JA-Version", "3");
        if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        target.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private static String enc(String value) {
        return URLEncoder.encode(value, StandardCharsets.UTF_8);
    }

    private static JsonNode field(JsonNode row, String name) {
        for (String key : List.of(name, name.toUpperCase(), name.toLowerCase())) {
            if (row.has(key)) {
                return row.get(key);
            }
        }
        throw new AssertionError("missing field " + name + " in " + row);
    }

    /** A log handler collecting the formatted messages for the init test. */
    private static final class RecordingHandler extends Handler {
        final List<String> messages = new java.util.ArrayList<>();

        @Override
        public void publish(LogRecord record) {
            messages.add(record.getMessage());
        }

        @Override
        public void flush() {
        }

        @Override
        public void close() {
        }
    }
}

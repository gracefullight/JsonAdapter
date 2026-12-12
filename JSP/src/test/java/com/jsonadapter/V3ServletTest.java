package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import javax.sql.DataSource;
import java.io.PrintWriter;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.logging.Logger;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Protocol v3 tests for the JSP adapter (docs/backend-contract.md Part B).
 */
public class V3ServletTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();

    private AdapterConfig config;
    private JsonAdapterServlet servlet;
    private UploadServlet uploadServlet;
    private Path uploadDir;

    @BeforeEach
    void setUp() throws Exception {
        uploadDir = Files.createTempDirectory("ja_v3_uploads_");
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1", "sa", "")) {
            try (Statement st = conn.createStatement()) {
                st.execute("DROP TABLE IF EXISTS users");
                st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100), age INT, created_at VARCHAR(20))");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('alice', 30, '2026-01-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('bob', 40, '2026-02-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('carol', 20, '2026-03-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('dave', 50, '2026-04-01')");
                // The idempotency table a site creates and names in the
                // connection config (contract B.2.4); the adapter never
                // creates it.
                st.execute("DROP TABLE IF EXISTS ja_idempotency_keys");
                st.execute("CREATE TABLE ja_idempotency_keys (idempotency_key VARCHAR(128) PRIMARY KEY, fingerprint VARCHAR(2000) NOT NULL, response_body CLOB NULL, created_at TIMESTAMP NOT NULL)");
            }
        }
        config = baseConfig();
        servlet = new JsonAdapterServlet();
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
        uploadServlet = new UploadServlet();
        uploadServlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
    }

    private AdapterConfig baseConfig() {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = false;
        cfg.defaultHost = "main";
        cfg.pagingDefaultSize = 2;
        cfg.pagingMaxSize = 3;
        cfg.filtersMaxInValues = 3;

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = "jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1";
        host.user = "sa";
        host.password = "";
        host.idempotencyTable = "ja_idempotency_keys";

        host.queries.put("getUser", v3Query("read", "SELECT id, name, age FROM users WHERE id = :id", List.of("id"), List.of()));
        AdapterConfig.QueryConfig byIds = v3Query("read", "SELECT id, name, age FROM users WHERE id IN (:ids) ORDER BY id", List.of("ids"), List.of());
        byIds.arrayParams.add("ids");
        host.queries.put("getUsersByIds", byIds);
        AdapterConfig.QueryConfig byIdsTwice = v3Query("read", "SELECT id, name, age FROM users WHERE id IN (:ids) OR id IN (:ids) ORDER BY id", List.of("ids"), List.of());
        byIdsTwice.arrayParams.add("ids");
        host.queries.put("getUsersByIdsTwice", byIdsTwice);
        AdapterConfig.QueryConfig deactivate = v3Query("write", "UPDATE users SET age = 0 WHERE id IN (:ids)", List.of("ids"), List.of());
        deactivate.arrayParams.add("ids");
        host.queries.put("deactivateUsers", deactivate);
        host.queries.put("listUsers", v3Query("read", "SELECT id, name, age FROM users WHERE {filters} ORDER BY id", List.of(), List.of("id", "name", "age", "created_at")));
        AdapterConfig.QueryConfig keyset = v3Query("read", "SELECT id, name, age, created_at FROM users WHERE {filters}", List.of(), List.of("id", "name", "age", "created_at"));
        keyset.hasKeyset = true;
        AdapterConfig.KeysetColumn ageColumn = new AdapterConfig.KeysetColumn();
        ageColumn.column = "created_at";
        ageColumn.order = "desc";
        keyset.keyset.add(ageColumn);
        AdapterConfig.KeysetColumn idColumn = new AdapterConfig.KeysetColumn();
        idColumn.column = "id";
        idColumn.order = "desc";
        keyset.keyset.add(idColumn);
        host.queries.put("listUsersKeyset", keyset);
        host.queries.put("noFilterUsers", v3Query("read", "SELECT id, name FROM users", List.of(), List.of()));
        host.queries.put("insertUser", v3Query("write", "INSERT INTO users (name, age) VALUES (:name, :age)", List.of("name", "age"), List.of()));
        host.queries.put("renameUser", v3Query("write", "UPDATE users SET name = :name WHERE id = :id", List.of("name", "id"), List.of()));
        // Batch rollback fixtures: a duplicate-PK insert fails at the database,
        // and a DELETE reports no generated key in H2 (an UPDATE would).
        host.queries.put("insertUserWithId", v3Query("write", "INSERT INTO users (id, name, age) VALUES (:id, :name, :age)", List.of("id", "name", "age"), List.of()));
        host.queries.put("deleteUser", v3Query("write", "DELETE FROM users WHERE id = :id", List.of("id"), List.of()));
        AdapterConfig.QueryConfig own = v3Query("read", "SELECT id, name, age FROM users WHERE id = :userId", List.of(), List.of());
        own.serverParams.add("userId");
        host.queries.put("getOwnUser", own);
        AdapterConfig.QueryConfig renameOwn = v3Query("write", "UPDATE users SET name = :name WHERE id = :userId", List.of("name"), List.of());
        renameOwn.serverParams.add("userId");
        host.queries.put("renameOwnUser", renameOwn);

        AdapterConfig.QueryConfig v2User = new AdapterConfig.QueryConfig();
        v2User.sql = "SELECT id, name, age FROM users WHERE id = ?";
        v2User.filters.add("id");
        host.queries.put("v2User", v2User);

        cfg.hosts.put("main", host);

        // A second host/connection onto the same in-memory database, so a
        // mixed-connection batch can be refused.
        AdapterConfig.HostConfig other = new AdapterConfig.HostConfig();
        other.dsn = "jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1";
        other.user = "sa";
        other.password = "";
        other.queries.put("insertUserOther", v3Query("write", "INSERT INTO users (name, age) VALUES (:name, :age)", List.of("name", "age"), List.of()));
        other.queries.get("insertUserOther").connection = "other";
        cfg.hosts.put("other", other);

        AdapterConfig.UploadFolder folder = new AdapterConfig.UploadFolder();
        folder.dir = uploadDir.toString();
        folder.url = "/storage/doc";
        cfg.uploadFolders.put("doc", folder);
        cfg.uploadDefaultType = "document";

        AdapterConfig.UploadType doc = new AdapterConfig.UploadType();
        doc.extensions.add("txt");
        doc.mimeTypes.add("text/plain");
        doc.maxSize = 100;
        cfg.uploadTypes.put("document", doc);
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

    private FakeServletSupport.FakeResponse invokeRaw(String method, String queryString, String body, Map<String, String> headers) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body);
        if (headers != null) {
            headers.forEach(req::header);
        }
        if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return resp;
    }

    private JsonNode invokeV3Raw(String method, String queryString, String body) throws Exception {
        return invoke(method, queryString, body);
    }

    private static String enc(String value) {
        return URLEncoder.encode(value, StandardCharsets.UTF_8);
    }

    /** H2 reports column labels uppercase; read a row field case-insensitively. */
    private static JsonNode field(JsonNode row, String name) {
        for (String key : List.of(name, name.toUpperCase(), name.toLowerCase())) {
            if (row.has(key)) {
                return row.get(key);
            }
        }
        throw new AssertionError("missing field " + name + " in " + row);
    }

    private static String paramsJson(String json) {
        return enc(json);
    }

    private void assertProblem(JsonNode body, int status, String code) {
        assertEquals("about:blank", body.get("type").asText());
        assertEquals(status, body.get("status").asInt());
        assertEquals(code, body.get("code").asText());
        assertTrue(body.has("title"));
        assertFalse(body.has("detail"), "detail must be omitted when debug is off: " + body);
    }

    // --- body reads and batch reads (contract B.2.5/B.2.6) -------------------

    @Test
    void bodyReadAnswersLikeTheGetRead() throws Exception {
        JsonNode body = invoke("POST", null, "{\"read\":{\"name\":\"getUser\",\"params\":{\"id\":2}}}");

        assertEquals(1, body.get("data").size());
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
        assertFalse(body.has("page"));
    }

    @Test
    void bodyReadWithPagingAndTotalFalse() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"read\":{\"name\":\"listUsers\",\"params\":{},\"page\":2,\"size\":2,\"total\":false}}");

        JsonNode page = body.get("page");
        assertEquals(2, page.get("page").asInt());
        assertFalse(page.get("hasMore").asBoolean());
        assertFalse(page.has("total"));
    }

    // --- keyset (cursor) paging (contract B.6) ------------------------------

    @Test
    void keysetWalkReturnsEveryRowOnceInOrder() throws Exception {
        FakeServletSupport.FakeResponse firstResp = invokeRaw("GET",
                "name=listUsersKeyset&params=%7B%7D&after=&size=2", null, Map.of("X-JA-Version", "3"));
        assertEquals(200, firstResp.getStatus(), "first keyset page");
        JsonNode first = MAPPER.readTree(firstResp.body());
        // created_at desc (the test keyset): dave (04-01), carol (03-01).
        assertEquals("dave", field(first.get("data").get(0), "name").asText());
        assertEquals("carol", field(first.get("data").get(1), "name").asText());
        JsonNode page = first.get("page");
        assertEquals(2, page.get("size").asInt());
        assertTrue(page.get("hasMore").asBoolean());
        String cursor = page.get("next").asText();
        assertFalse(cursor.isBlank());

        FakeServletSupport.FakeResponse secondResp = invokeRaw("GET",
                "name=listUsersKeyset&params=%7B%7D&after=" + cursor + "&size=2",
                null, Map.of("X-JA-Version", "3"));
        assertEquals(200, secondResp.getStatus(), "second keyset page");
        JsonNode second = MAPPER.readTree(secondResp.body());
        assertEquals("bob", field(second.get("data").get(0), "name").asText());
        assertEquals("alice", field(second.get("data").get(1), "name").asText());
        assertFalse(second.get("page").get("hasMore").asBoolean());
        assertTrue(second.get("page").get("next").isNull());
    }

    @Test
    void keysetWithPageOrTotalIsBadRequest() throws Exception {
        for (String query : List.of(
                "name=listUsersKeyset&params=%7B%7D&after=&page=1",
                "name=listUsersKeyset&params=%7B%7D&after=&total=false")) {
            FakeServletSupport.FakeResponse resp = invokeRaw("GET", query, null, Map.of("X-JA-Version", "3"));
            assertEquals(400, resp.getStatus(), query);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
    }

    @Test
    void keysetOnQueryWithoutKeysetIsBadRequest() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET",
                "name=listUsers&params=%7B%7D&after=", null, Map.of("X-JA-Version", "3"));
        assertEquals(400, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
    }

    @Test
    void malformedCursorIsBadRequest() throws Exception {
        for (String cursor : List.of(
                "not%20a%20cursor!!",
                "eyJ2IjoxLCJ2YWx1ZXMiOls0MF19",
                "eyJ2IjoxLCJ2YWx1ZXMiOls0MCx7fV19",
                "eyJ2IjoyLCJ2YWx1ZXMiOls0MCwyXX0",
                "eyJ2IjoxLCJ2YWx1ZXMiOls0MCxudWxsXX0")) {
            FakeServletSupport.FakeResponse resp = invokeRaw("GET",
                    "name=listUsersKeyset&params=%7B%7D&after=" + cursor,
                    null, Map.of("X-JA-Version", "3"));
            assertEquals(400, resp.getStatus(), cursor);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
    }

    @Test
    void bodyReadRefusesTheGetStringFormsForPaging() throws Exception {
        for (String raw : List.of(
                "{\"read\":{\"name\":\"listUsers\",\"page\":\"1\"}}",
                "{\"read\":{\"name\":\"listUsers\",\"page\":1,\"size\":\"2\"}}",
                "{\"read\":{\"name\":\"listUsers\",\"page\":1,\"total\":\"false\"}}",
                "{\"read\":{\"name\":\"listUsers\",\"page\":1.5}}")) {
            FakeServletSupport.FakeResponse resp = invokeRaw("POST", null, raw, Map.of("X-JA-Version", "3"));
            assertEquals(400, resp.getStatus(), raw);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
    }

    @Test
    void writeQueryInABodyReadIs405() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("POST", null,
                "{\"read\":{\"name\":\"renameUser\",\"params\":{\"name\":\"x\",\"id\":1}}}", Map.of("X-JA-Version", "3"));
        assertEquals(405, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 405, "wrong_method");
    }

    @Test
    void mixedBodyShapesAndUploadsBesideReadsAre400() throws Exception {
        for (String raw : List.of(
                "{\"read\":{\"name\":\"getUser\",\"params\":{\"id\":1}},\"name\":\"renameUser\"}",
                "{\"reads\":[{\"name\":\"getUser\",\"params\":{\"id\":1}}],\"uploads\":[{\"path\":\"/x.png\"}]}")) {
            FakeServletSupport.FakeResponse resp = invokeRaw("POST", null, raw, Map.of("X-JA-Version", "3"));
            assertEquals(400, resp.getStatus(), raw);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
    }

    @Test
    void batchReadRunsEntriesIndependently() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"reads\":[{\"name\":\"getUser\",\"params\":{\"id\":1}},{\"name\":\"nope\"},{\"name\":\"getUser\",\"params\":{}}]}");

        JsonNode results = body.get("results");
        assertEquals(3, results.size());
        assertEquals(200, results.get(0).get("status").asInt());
        assertEquals(404, results.get(1).get("status").asInt());
        assertEquals("unknown_query", results.get(1).get("body").get("code").asText());
        assertEquals(400, results.get(2).get("status").asInt());
    }

    @Test
    void batchReadEnvelopeBoundsAre400() throws Exception {
        for (String raw : List.of(
                "{\"reads\":[]}",
                "{\"reads\":{\"name\":\"getUser\"}}",
                "{\"reads\":[{\"name\":\"getUser\",\"params\":{\"id\":1}},\"nope\"]}")) {
            FakeServletSupport.FakeResponse resp = invokeRaw("POST", null, raw, Map.of("X-JA-Version", "3"));
            assertEquals(400, resp.getStatus(), raw);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
    }

    // --- version selection ---------------------------------------------------

    @Test
    void missingVersionHeaderUsesV3Path() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null, Map.of());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(200, resp.getStatus());
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void versionTwoSelectsTheV2Path() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET", "ja_type=getDBFunc&ja_name=v2User&ja_param[]=1", null, Map.of("X-JA-Version", "2"));
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(200, resp.getStatus());
        assertEquals("application/json; charset=utf-8", resp.getContentType());
        assertEquals(1, body.get("code").asInt());
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void unknownVersionIs400Problem() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET", "name=getUser", null, Map.of("X-JA-Version", "4"));
        assertEquals(400, resp.getStatus());
        assertEquals("application/problem+json; charset=utf-8", resp.getContentType());
        JsonNode body = MAPPER.readTree(resp.body());
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void versionThreeSelectsV3() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":2}"), null);
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
    }

    // --- reads ---------------------------------------------------------------

    @Test
    void readReturnsDataOnly() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals(1, body.get("data").size());
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
        assertFalse(body.has("page"));
    }

    @Test
    void readWithPagingReturnsPageEnvelope() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=2&size=2", null);
        assertEquals(2, body.get("page").get("page").asInt());
        assertEquals(2, body.get("page").get("size").asInt());
        assertEquals(4, body.get("page").get("total").asInt());
        assertEquals(2, body.get("data").size());
    }

    @Test
    void readSizeIsClampedToMax() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=99", null);
        assertEquals(3, body.get("page").get("size").asInt());
        assertEquals(3, body.get("data").size());
    }

    @Test
    void readMissingSizeUsesDefault() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1", null);
        assertEquals(2, body.get("page").get("size").asInt());
    }

    @Test
    void readSizeWithoutPageIsIgnored() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&size=1", null);
        assertFalse(body.has("page"));
        assertEquals(4, body.get("data").size());
    }

    @Test
    void readPageBelowOneIs400() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=0", null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void readNonIntegerPageIs400() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=abc", null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void readNonIntegerSizeIs400() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=1.5", null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void readSizeBelowOneIs400() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=0", null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void readPageAboveTheCapIsClampedTo10000() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=10001&size=2", null);
        assertEquals(10000, body.get("page").get("page").asInt());
        assertEquals(0, body.get("data").size());
    }

    @Test
    void readTotalFalseOnAFullPageReportsHasMoreAndRunsNoCount() throws Exception {
        // Four rows at size 2: page 1 is full and a third row exists. The
        // recording DataSource proves the COUNT SQL never ran.
        RecordingDataSource pool = new RecordingDataSource();
        ConnectionSources.registerForTest("jdbc/AppPool", pool);
        try {
            AdapterConfig.HostConfig pooled = new AdapterConfig.HostConfig();
            pooled.jndiDataSource = "jdbc/AppPool";
            pooled.queries.putAll(config.hosts.get("main").queries);
            AdapterConfig pooledConfig = new AdapterConfig();
            pooledConfig.pagingDefaultSize = 2;
            pooledConfig.pagingMaxSize = 3;
            pooledConfig.hosts.put("main", pooled);
            JsonAdapterServlet pooledServlet = new JsonAdapterServlet();
            pooledServlet.initForTestAuthorizer(pooledConfig, (ctx, req) -> AuthResult.ALLOW);

            JsonNode body = invoke(pooledServlet, "GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=2&total=false", null);

            assertEquals(2, body.get("data").size());
            assertEquals(1, body.get("page").get("page").asInt());
            assertEquals(2, body.get("page").get("size").asInt());
            assertTrue(body.get("page").get("hasMore").asBoolean());
            assertFalse(body.get("page").has("total"));
            assertFalse(pool.preparedSql().stream().anyMatch(s -> s.contains("COUNT(*)")),
                    "total=false must run no COUNT: " + pool.preparedSql());
            assertEquals(0, pool.commits());
            assertEquals(0, pool.rollbacks());
        } finally {
            ConnectionSources.clearCacheForTest();
        }
    }

    @Test
    void readTotalFalseOnTheLastPageReportsNoMore() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=2&size=2&total=false", null);
        assertEquals(2, body.get("data").size());
        assertFalse(body.get("page").get("hasMore").asBoolean());
        assertFalse(body.get("page").has("total"));
    }

    @Test
    void readTotalFalseBeyondTheLastPageReportsNoMore() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=9&size=2&total=false", null);
        assertEquals(0, body.get("data").size());
        assertFalse(body.get("page").get("hasMore").asBoolean());
    }

    @Test
    void readTotalTrueAndAbsentKeepTheDefaultEnvelope() throws Exception {
        for (String suffix : new String[] {"", "&total=true"}) {
            JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=2&size=2" + suffix, null);
            assertEquals(2, body.get("page").get("page").asInt());
            assertEquals(4, body.get("page").get("total").asInt());
            assertFalse(body.get("page").has("hasMore"));
            assertEquals(2, body.get("data").size());
        }
    }

    @Test
    void readDefaultPagedRunsCountAndPageInOneTransaction() throws Exception {
        // The recording proxy logs setAutoCommit/commit/rollback and every
        // prepared statement: COUNT and page both run inside one transaction.
        RecordingDataSource pool = new RecordingDataSource();
        ConnectionSources.registerForTest("jdbc/AppPool", pool);
        try {
            AdapterConfig.HostConfig pooled = new AdapterConfig.HostConfig();
            pooled.jndiDataSource = "jdbc/AppPool";
            pooled.queries.putAll(config.hosts.get("main").queries);
            AdapterConfig pooledConfig = new AdapterConfig();
            pooledConfig.pagingDefaultSize = 2;
            pooledConfig.pagingMaxSize = 3;
            pooledConfig.hosts.put("main", pooled);
            JsonAdapterServlet pooledServlet = new JsonAdapterServlet();
            pooledServlet.initForTestAuthorizer(pooledConfig, (ctx, req) -> AuthResult.ALLOW);

            JsonNode body = invoke(pooledServlet, "GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=2", null);

            assertEquals(4, body.get("page").get("total").asInt());
            assertEquals(1, pool.commits());
            assertEquals(0, pool.rollbacks());
            List<String> prepared = pool.preparedSql();
            var countAt = prepared.stream().filter(s -> s.contains("COUNT(*)")).findFirst().orElseThrow();
            var pageAt = prepared.stream().filter(s -> s.contains("ja_page")).findFirst().orElseThrow();
            assertTrue(prepared.indexOf(countAt) < prepared.indexOf(pageAt),
                    "COUNT must run before the page query: " + prepared);
        } finally {
            ConnectionSources.clearCacheForTest();
        }
    }

    @Test
    void readBogusTotalIs400() throws Exception {
        for (String value : new String[] {"bogus", "1", "0", "yes", ""}) {
            JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&page=1&size=2&total=" + value, null);
            assertProblem(body, 400, "bad_request");
        }
    }

    @Test
    void readTotalWithoutPageIsIgnoredLikeSize() throws Exception {
        // The documented rule (B.6): without page, total is ignored exactly
        // as size is — no paging envelope, no refusal, even for bogus values.
        for (String value : new String[] {"false", "true", "bogus"}) {
            JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&total=" + value, null);
            assertFalse(body.has("page"));
            assertEquals(4, body.get("data").size());
        }
    }

    @Test
    void readMissingNameIs400() throws Exception {
        JsonNode body = invoke("GET", "params=" + paramsJson("{}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void readUnknownQueryIs404() throws Exception {
        JsonNode body = invoke("GET", "name=nope&params=" + paramsJson("{}"), null);
        assertProblem(body, 404, "unknown_query");
    }

    @Test
    void readCalledOnWriteQueryIs405() throws Exception {
        JsonNode body = invoke("GET", "name=insertUser&params=" + paramsJson("{\"name\":\"x\",\"age\":1}"), null);
        assertProblem(body, 405, "wrong_method");
    }

    @Test
    void readWithPostIs405() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null,
                "{\"name\":\"getUser\",\"params\":{\"id\":1}}").header("X-JA-Version", "3");
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        JsonNode body = MAPPER.readTree(resp.body());
        assertProblem(body, 405, "wrong_method");
    }

    // --- named parameters ----------------------------------------------------

    @Test
    void missingDeclaredParamIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void unknownParamIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1,\"x\":2}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void arrayParamValueIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":[1]}"), null);
        assertProblem(body, 400, "bad_request");
    }

    // --- array parameters (contract B.4) ------------------------------------

    @Test
    void arrayParamWithOneValueRuns() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":[2]}"), null);
        assertEquals(1, body.get("data").size());
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void arrayParamWithManyValuesRuns() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":[1,3]}"), null);
        assertEquals(2, body.get("data").size());
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
        assertEquals("carol", field(body.get("data").get(1), "name").asText());
    }

    @Test
    void arrayParamNameUsedTwiceRuns() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIdsTwice&params=" + paramsJson("{\"ids\":[1,3]}"), null);
        assertEquals(2, body.get("data").size());
    }

    @Test
    void emptyArrayParamIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":[]}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void oversizedArrayParamIs400() throws Exception {
        // filtersMaxInValues is 3 in this test config.
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":[1,2,3,4]}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void nonScalarArrayElementIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":[[1]]}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void scalarForAnArrayParamIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUsersByIds&params=" + paramsJson("{\"ids\":1}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void writeWithAnArrayParamRuns() throws Exception {
        JsonNode body = invoke("POST", null, "{\"name\":\"deactivateUsers\",\"params\":{\"ids\":[1,2]}}");
        assertEquals(2, body.get("affected").asInt());
        JsonNode after = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals(0, field(after.get("data").get(0), "age").asInt());
    }

    @Test
    void malformedParamsJsonIs400() throws Exception {
        JsonNode body = invoke("GET", "name=getUser&params=" + enc("{not json"), null);
        assertProblem(body, 400, "bad_request");
    }

    // --- filters -------------------------------------------------------------

    private JsonNode filtered(String filtersJson) throws Exception {
        return invoke("GET", "name=listUsers&params=" + paramsJson("{}") + "&filter=" + enc(filtersJson), null);
    }

    @Test
    void filterEq() throws Exception {
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"eq\",\"value\":\"bob\"}]");
        assertEquals(1, body.get("data").size());
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void filterNe() throws Exception {
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"ne\",\"value\":\"bob\"}]");
        assertEquals(3, body.get("data").size());
    }

    @Test
    void filterLtGt() throws Exception {
        assertEquals(1, filtered("[{\"column\":\"age\",\"op\":\"lt\",\"value\":30}]").get("data").size());
        assertEquals(1, filtered("[{\"column\":\"age\",\"op\":\"gt\",\"value\":40}]").get("data").size());
    }

    @Test
    void filterLteGte() throws Exception {
        assertEquals(2, filtered("[{\"column\":\"age\",\"op\":\"lte\",\"value\":30}]").get("data").size());
        assertEquals(2, filtered("[{\"column\":\"age\",\"op\":\"gte\",\"value\":40}]").get("data").size());
    }

    @Test
    void filterLike() throws Exception {
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"like\",\"value\":\"a%\"}]");
        assertEquals(1, body.get("data").size());
    }

    @Test
    void filterIn() throws Exception {
        JsonNode body = filtered("[{\"column\":\"id\",\"op\":\"in\",\"value\":[1,3]}]");
        assertEquals(2, body.get("data").size());
    }

    @Test
    void filterNotIn() throws Exception {
        JsonNode body = filtered("[{\"column\":\"id\",\"op\":\"notin\",\"value\":[1,3]}]");
        assertEquals(2, body.get("data").size());
    }

    @Test
    void filterBetween() throws Exception {
        JsonNode body = filtered("[{\"column\":\"age\",\"op\":\"between\",\"value\":[30,40]}]");
        assertEquals(2, body.get("data").size());
    }

    @Test
    void filterRefusedColumnIs400() throws Exception {
        JsonNode body = filtered("[{\"column\":\"password\",\"op\":\"eq\",\"value\":\"x\"}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterUnknownOpIs400() throws Exception {
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"drop\",\"value\":\"x\"}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterOperatorCaseIsCanonicalOnly() throws Exception {
        // The contract matches op exactly: uppercase EQ is unknown, not normalized.
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"EQ\",\"value\":\"bob\"}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterInEmptyArrayIs400() throws Exception {
        JsonNode body = filtered("[{\"column\":\"id\",\"op\":\"in\",\"value\":[]}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterBetweenNeedsTwo() throws Exception {
        JsonNode body = filtered("[{\"column\":\"age\",\"op\":\"between\",\"value\":[1]}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterScalarOpWithArrayIs400() throws Exception {
        JsonNode body = filtered("[{\"column\":\"age\",\"op\":\"eq\",\"value\":[1,2]}]");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void filterOnQueryWithoutAllowlistIs400() throws Exception {
        JsonNode body = invoke("GET", "name=noFilterUsers&params=" + paramsJson("{}") + "&filter=" + enc("[{\"column\":\"id\",\"op\":\"eq\",\"value\":1}]"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void injectionAttemptInFilterValueIsBound() throws Exception {
        JsonNode body = filtered("[{\"column\":\"name\",\"op\":\"eq\",\"value\":\"alice' OR '1'='1\"}]");
        assertEquals(0, body.get("data").size());
    }

    // --- writes --------------------------------------------------------------

    @Test
    void writeInsertReturnsAffectedAndInsertId() throws Exception {
        JsonNode body = invoke("POST", null, "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":99}}");
        assertEquals(1, body.get("affected").asInt());
        assertTrue(body.get("insertId").isNumber());
        assertFalse(body.has("data"));
    }

    @Test
    void writeUpdateReturnsAffected() throws Exception {
        JsonNode body = invoke("POST", null, "{\"name\":\"renameUser\",\"params\":{\"name\":\"bobby\",\"id\":2}}");
        assertEquals(1, body.get("affected").asInt());
        assertFalse(body.has("insertId"));
    }

    @Test
    void singleUpdateAfterInsertReportsNoInsertId() throws Exception {
        // H2 returns generated keys for UPDATEs too, but a single write
        // reports insertId only for INSERT/REPLACE (contract B.2.2), even
        // after an INSERT on the same connection.
        JsonNode insert = invoke("POST", null, "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}");
        assertTrue(insert.get("insertId").isNumber());
        JsonNode body = invoke("POST", null, "{\"name\":\"renameUser\",\"params\":{\"name\":\"robert\",\"id\":2}}");
        assertEquals(1, body.get("affected").asInt());
        assertFalse(body.has("insertId"));
    }

    @Test
    void writeCalledOnReadQueryIs405() throws Exception {
        JsonNode body = invoke("POST", null, "{\"name\":\"getUser\",\"params\":{\"id\":1}}");
        assertProblem(body, 405, "wrong_method");
    }

    @Test
    void writeNonJsonContentTypeIs415() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null,
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"x\",\"age\":1}}").header("X-JA-Version", "3");
        req.contentType("text/plain");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        JsonNode body = MAPPER.readTree(resp.body());
        assertProblem(body, 415, "unsupported_type");
        assertEquals("Unsupported type", body.get("title").asText());
    }

    @Test
    void writeUnknownQueryIs404() throws Exception {
        JsonNode body = invoke("POST", null, "{\"name\":\"nope\",\"params\":{}}");
        assertProblem(body, 404, "unknown_query");
    }

    @Test
    void writeQueryWithAFiltersMarkerIs500() throws Exception {
        AdapterConfig.QueryConfig bad = v3Query("write", "UPDATE users SET name = :name WHERE {filters}", List.of("name"), List.of());
        config.hosts.get("main").queries.put("badWrite", bad);
        JsonNode body = invoke("POST", null, "{\"name\":\"badWrite\",\"params\":{\"name\":\"x\"}}");
        assertProblem(body, 500, "server_error");
    }

    // --- batch writes (contract B.2.3) ---------------------------------------

    private int userCount() throws Exception {
        JsonNode body = invoke("GET", "name=listUsers&params=" + paramsJson("{}"), null);
        return body.get("data").size();
    }

    // --- idempotency keys (contract B.2.4) -----------------------------------

    private FakeServletSupport.FakeResponse keyedPost(String body, String key) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, body)
                .header("X-JA-Version", "3")
                .header("Idempotency-Key", key);
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return resp;
    }

    private int keyCount() throws Exception {
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1", "sa", "");
             Statement st = conn.createStatement();
             var rs = st.executeQuery("SELECT COUNT(*) FROM ja_idempotency_keys")) {
            rs.next();
            return rs.getInt(1);
        }
    }

    @Test
    void firstKeyedWriteStoresAndReturnsNormally() throws Exception {
        FakeServletSupport.FakeResponse resp = keyedPost(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", "order-1001");
        assertEquals(200, resp.getStatus());
        assertNull(resp.getHeader("Idempotency-Replayed"));
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(1, body.get("affected").asInt());
        assertTrue(body.get("insertId").isNumber());
        assertEquals(5, userCount());
        assertEquals(1, keyCount());
    }

    @Test
    void repeatWithSameKeyReplaysStoredBodyAndInsertsNoSecondRow() throws Exception {
        String payload = "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}";
        FakeServletSupport.FakeResponse first = keyedPost(payload, "order-1002");
        String firstBody = first.body();

        FakeServletSupport.FakeResponse repeat = keyedPost(payload, "order-1002");

        assertEquals(200, repeat.getStatus());
        assertEquals("true", repeat.getHeader("Idempotency-Replayed"));
        assertEquals(firstBody, repeat.body());
        assertEquals(5, userCount());
        assertEquals(1, keyCount());
    }

    @Test
    void sameKeyWithDifferentParamsIs409Mismatch() throws Exception {
        keyedPost("{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", "order-1003");

        FakeServletSupport.FakeResponse repeat = keyedPost(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"frank\",\"age\":23}}", "order-1003");
        JsonNode body = MAPPER.readTree(repeat.body());
        assertEquals(409, repeat.getStatus());
        assertProblem(body, 409, "idempotency_mismatch");
        assertFalse(body.has("affected"));
        assertEquals(5, userCount());
    }

    @Test
    void failedKeyedWriteLeavesNoKeyBehind() throws Exception {
        // Step 1 (index 1) violates the primary key at the database; the
        // keyed batch must roll back and leave no key behind.
        FakeServletSupport.FakeResponse failed = keyedPost(
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"insertUserWithId\",\"params\":{\"id\":1,\"name\":\"frank\",\"age\":23}}"
                        + "]}", "order-1004");
        assertEquals(500, failed.getStatus());
        assertEquals(0, keyCount());
        assertEquals(4, userCount());

        // The same key may be retried: the failed attempt stored nothing.
        FakeServletSupport.FakeResponse retry = keyedPost(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", "order-1004");
        assertEquals(200, retry.getStatus());
        assertEquals(1, keyCount());
        assertEquals(5, userCount());
    }

    @Test
    void headerWithoutAConfiguredTableIs400AndNothingRuns() throws Exception {
        config.hosts.get("main").idempotencyTable = null;
        FakeServletSupport.FakeResponse resp = keyedPost(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", "order-1005");
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(400, resp.getStatus());
        assertProblem(body, 400, "bad_request");
        assertEquals(4, userCount());
    }

    @Test
    void invalidTableIdentifierIs500() throws Exception {
        config.hosts.get("main").idempotencyTable = "keys; DROP TABLE users";
        FakeServletSupport.FakeResponse resp = keyedPost(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", "order-1006");
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(500, resp.getStatus());
        assertProblem(body, 500, "server_error");
        assertEquals(4, userCount());
    }

    @Test
    void batchWithAKeyReplaysTheWholeResultsArray() throws Exception {
        String payload = "{\"batch\":["
                + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                + "{\"name\":\"insertUser\",\"params\":{\"name\":\"frank\",\"age\":23}}"
                + "]}";
        FakeServletSupport.FakeResponse first = keyedPost(payload, "batch-2001");
        String firstBody = first.body();

        FakeServletSupport.FakeResponse repeat = keyedPost(payload, "batch-2001");

        assertEquals(200, repeat.getStatus());
        assertEquals("true", repeat.getHeader("Idempotency-Replayed"));
        assertEquals(firstBody, repeat.body());
        JsonNode body = MAPPER.readTree(repeat.body());
        assertEquals(2, body.get("results").size());
        assertEquals(6, userCount());
        assertEquals(1, keyCount());
    }

    @Test
    void deniedCallerGets403EvenForAStoredKey() throws Exception {
        String payload = "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}";
        assertEquals(200, keyedPost(payload, "order-1007").getStatus());

        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.DENY);
        FakeServletSupport.FakeResponse denied = keyedPost(payload, "order-1007");
        JsonNode body = MAPPER.readTree(denied.body());
        assertEquals(403, denied.getStatus());
        assertProblem(body, 403, "forbidden");
        // Restore the allow hook so the count below reads through it.
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
        assertEquals(5, userCount());
    }

    @Test
    void malformedKeyIs400() throws Exception {
        for (String bad : List.of("", "has space", "a".repeat(129))) {
            FakeServletSupport.FakeResponse resp = keyedPost(
                    "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}", bad);
            assertEquals(400, resp.getStatus(), "key: " + bad);
            assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
        }
        assertEquals(4, userCount());
    }

    @Test
    void inProgressKeyIs409() throws Exception {
        // A committed row with no body yet is a request still running
        // (contract B.2.4). Seed it with this write's fingerprint by running
        // the canonical encoding the engine stores: replay the same write
        // once to learn the fingerprint, then clear the body.
        String payload = "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}";
        assertEquals(200, keyedPost(payload, "order-1008").getStatus());
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1", "sa", "");
             Statement st = conn.createStatement()) {
            st.execute("UPDATE ja_idempotency_keys SET response_body = NULL WHERE idempotency_key = 'order-1008'");
            st.execute("DELETE FROM users WHERE name = 'eve'");
        }
        FakeServletSupport.FakeResponse resp = keyedPost(payload, "order-1008");
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(409, resp.getStatus());
        assertProblem(body, 409, "idempotency_in_progress");
        assertEquals(4, userCount());
    }

    @Test
    void serverParamsArePartOfTheFingerprint() throws Exception {
        String payload = "{\"name\":\"renameOwnUser\",\"params\":{\"name\":\"robert\"}}";
        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 2)));
        assertEquals(200, keyedPost(payload, "own-3001").getStatus());

        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 3)));
        FakeServletSupport.FakeResponse repeat = keyedPost(payload, "own-3001");
        JsonNode body = MAPPER.readTree(repeat.body());
        assertEquals(409, repeat.getStatus());
        assertProblem(body, 409, "idempotency_mismatch");
    }

    @Test
    void readIgnoresTheHeader() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(
                "GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null)
                .header("X-JA-Version", "3")
                .header("Idempotency-Key", "not a valid key");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        assertEquals(200, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
        assertEquals(0, keyCount());
    }

    @Test
    void uploadWithTheHeaderIs400() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "3")
                .header("Idempotency-Key", "order-1009");
        req.param("folder", "doc");
        req.param("type", "document");
        req.part("file", new FakeServletSupport.FakePart("notes.txt", "hello".getBytes(), "text/plain"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        uploadServlet.doPost(req, resp);
        assertEquals(400, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 400, "bad_request");
    }

    @Test
    void batchTwoStepsCommitInOneTransaction() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"frank\",\"age\":23}}"
                        + "]}");
        assertEquals(2, body.get("results").size());
        assertEquals(1, body.get("results").get(0).get("affected").asInt());
        assertTrue(body.get("results").get(0).get("insertId").isNumber());
        assertEquals(6, userCount());
    }

    @Test
    void batchRollsBackWhenAStepFails() throws Exception {
        // Step 1 (index 1) violates the primary key at the database; step 0's
        // row must be gone.
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"insertUserWithId\",\"params\":{\"id\":1,\"name\":\"frank\",\"age\":23}}"
                        + "]}");
        assertProblem(body, 500, "server_error");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchFailedExpectationRollsBackWith409() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"robert\",\"id\":2},\"expect\":{\"affected\":9}}"
                        + "]}");
        assertProblem(body, 409, "batch_failed");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
        JsonNode bob = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":2}"), null);
        assertEquals("bob", field(bob.get("data").get(0), "name").asText());
    }

    @Test
    void batchInsertIdReferenceBindsTheEarlierId() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"evie\",\"id\":{\"$insertId\":0}}}"
                        + "]}");
        assertEquals(1, body.get("results").get(1).get("affected").asInt());
        JsonNode eve = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":5}"), null);
        assertEquals("evie", field(eve.get("data").get(0), "name").asText());
    }

    @Test
    void batchUpdateAfterInsertReportsNoStaleInsertId() throws Exception {
        // H2 returns generated keys for UPDATEs too, but a batch step may
        // report an insertId only when it itself inserted (contract B.2.3).
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"robert\",\"id\":2}}"
                        + "]}");
        assertTrue(body.get("results").get(0).get("insertId").isNumber());
        assertFalse(body.get("results").get(1).has("insertId"));
    }

    @Test
    void batchReferenceToUpdateAfterInsertRollsBackWith409() throws Exception {
        // Step 1 (an UPDATE after an INSERT) inserted nothing itself, so a
        // $insertId reference to it must fail and roll the batch back rather
        // than bind step 0's id (contract B.2.3).
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"robert\",\"id\":2}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"x\",\"id\":{\"$insertId\":1}}}"
                        + "]}");
        assertProblem(body, 409, "batch_failed");
        assertEquals(2, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchMissingReferencedInsertIdRollsBackWith409() throws Exception {
        // Step 0 is a DELETE: it reports no insert id, so step 1's reference
        // cannot bind and the batch rolls back (carol is still there).
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"deleteUser\",\"params\":{\"id\":3}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"x\",\"id\":{\"$insertId\":0}}}"
                        + "]}");
        assertProblem(body, 409, "batch_failed");
        assertEquals(1, body.get("step").asInt());
        JsonNode carol = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":3}"), null);
        assertEquals("carol", field(carol.get("data").get(0), "name").asText());
    }

    @Test
    void batchForwardInsertIdReferenceIs400BeforeAnythingRuns() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"x\",\"id\":{\"$insertId\":1}}},"
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}"
                        + "]}");
        assertProblem(body, 400, "bad_request");
        assertEquals(0, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchMixedConnectionsAre400AndNothingRuns() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"insertUserOther\",\"params\":{\"name\":\"frank\",\"age\":23}}"
                        + "]}");
        assertProblem(body, 400, "bad_request");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchReadStepIs400AndNothingRuns() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"getUser\",\"params\":{\"id\":1}}"
                        + "]}");
        assertProblem(body, 400, "bad_request");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchStepDeniedByTheHookRefusesTheWholeBatch() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) ->
                "renameUser".equals(ctx.get("name")) ? AuthResult.DENY : AuthResult.ALLOW);
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"renameUser\",\"params\":{\"name\":\"robert\",\"id\":2}}"
                        + "]}");
        assertProblem(body, 403, "forbidden");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void batchOverFiftyStepsIs400() throws Exception {
        StringBuilder sb = new StringBuilder("{\"batch\":[");
        for (int i = 0; i < 51; i++) {
            if (i > 0) {
                sb.append(",");
            }
            sb.append("{\"name\":\"insertUser\",\"params\":{\"name\":\"x\",\"age\":1}}");
        }
        sb.append("]}");
        JsonNode body = invoke("POST", null, sb.toString());
        assertProblem(body, 400, "bad_request");
        assertFalse(body.has("step"));
    }

    @Test
    void batchEmptyIs400() throws Exception {
        JsonNode body = invoke("POST", null, "{\"batch\":[]}");
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void batchBodyWithNameIs400() throws Exception {
        JsonNode body = invoke("POST", null,
                "{\"name\":\"insertUser\",\"batch\":[{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}}]}");
        assertProblem(body, 400, "bad_request");
        assertEquals(4, userCount());
    }

    @Test
    void batchStepsBindServerAndArrayParameters() throws Exception {
        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 2)));
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"deactivateUsers\",\"params\":{\"ids\":[3]}},"
                        + "{\"name\":\"renameOwnUser\",\"params\":{\"name\":\"robert\"}}"
                        + "]}");
        assertEquals(1, body.get("results").get(0).get("affected").asInt());
        assertEquals(1, body.get("results").get(1).get("affected").asInt());
        JsonNode bob = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":2}"), null);
        assertEquals("robert", field(bob.get("data").get(0), "name").asText());
    }

    @Test
    void batchRefusalsCarryTheStepIndex() throws Exception {
        // A parameter refusal in step 1 names step 1; nothing ran.
        JsonNode body = invoke("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22}},"
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"frank\"}}"
                        + "]}");
        assertProblem(body, 400, "bad_request");
        assertEquals(1, body.get("step").asInt());
        assertEquals(4, userCount());
    }

    @Test
    void singleWriteWithAnInsertIdObjectIsStill400() throws Exception {
        // The $insertId object is only valid inside a batch.
        JsonNode body = invoke("POST", null,
                "{\"name\":\"renameUser\",\"params\":{\"name\":\"x\",\"id\":{\"$insertId\":0}}}");
        assertProblem(body, 400, "bad_request");
        assertFalse(body.has("step"));
    }

    // --- auth ----------------------------------------------------------------

    @Test
    void denyReturns403() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.DENY);
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertProblem(body, 403, "forbidden");
    }

    @Test
    void unauthenticatedReturns401() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.UNAUTHENTICATED);
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertProblem(body, 401, "unauthenticated");
    }

    @Test
    void hookThatThrowsReturns403() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> {
            throw new IllegalStateException("boom");
        });
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertProblem(body, 403, "forbidden");
    }

    @Test
    void booleanAuthHookStillWorksForV3() throws Exception {
        servlet.initForTest(config, (ctx, req) -> true);
        JsonNode allowed = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals("alice", field(allowed.get("data").get(0), "name").asText());

        servlet.initForTest(config, (ctx, req) -> false);
        JsonNode denied = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertProblem(denied, 403, "forbidden");
    }

    @Test
    void noHookAllowsReads() throws Exception {
        servlet.initForTest(config, null);
        JsonNode body = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals("alice", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void noHookRefusesWrites() throws Exception {
        servlet.initForTest(config, null);
        JsonNode body = invoke("POST", null, "{\"name\":\"insertUser\",\"params\":{\"name\":\"x\",\"age\":1}}");
        assertProblem(body, 403, "forbidden");
    }

    // --- server parameters (contract B.4/B.8) -------------------------------

    private static final class SupplyingAuth implements JsonAdapterAuthorizer, JsonAdapterServerParams {
        private final Map<String, Object> params;

        SupplyingAuth(Map<String, Object> params) {
            this.params = params;
        }

        @Override
        public AuthResult authorize(Map<String, Object> context, jakarta.servlet.http.HttpServletRequest request) {
            return AuthResult.ALLOW;
        }

        @Override
        public Map<String, Object> serverParams(Map<String, Object> context, jakarta.servlet.http.HttpServletRequest request) {
            return params;
        }
    }

    @Test
    void serverParameterIsBoundFromTheHookForARead() throws Exception {
        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 2)));
        JsonNode body = invoke("GET", "name=getOwnUser&params=" + paramsJson("{}"), null);
        assertEquals(1, body.get("data").size());
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
    }

    @Test
    void serverParameterIsBoundFromTheHookForAWrite() throws Exception {
        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 2)));
        JsonNode body = invoke("POST", null, "{\"name\":\"renameOwnUser\",\"params\":{\"name\":\"robert\"}}");
        assertEquals(1, body.get("affected").asInt());
        JsonNode after = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":2}"), null);
        assertEquals("robert", field(after.get("data").get(0), "name").asText());
    }

    @Test
    void clientSentServerParameterIs400() throws Exception {
        servlet.initForTestAuthorizer(config, new SupplyingAuth(Map.of("userId", 2)));
        JsonNode body = invoke("GET", "name=getOwnUser&params=" + paramsJson("{\"userId\":1}"), null);
        assertProblem(body, 400, "bad_request");
    }

    @Test
    void missingServerParameterIs403AndNeverRuns() throws Exception {
        JsonNode body = invoke("GET", "name=getOwnUser&params=" + paramsJson("{}"), null);
        assertProblem(body, 403, "forbidden");
    }

    @Test
    void oldStyleHookStillWorksAndSuppliesNothing() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
        JsonNode allowed = invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals("alice", field(allowed.get("data").get(0), "name").asText());
        JsonNode refused = invoke("GET", "name=getOwnUser&params=" + paramsJson("{}"), null);
        assertProblem(refused, 403, "forbidden");
    }

    // --- v3 uploads ----------------------------------------------------------

    private FakeServletSupport.FakeResponse upload(String folder, String filename, byte[] content, String contentType, JsonAdapterAuthorizer auth) throws Exception {
        uploadServlet.initForTestAuthorizer(config, auth);
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "3");
        if (folder != null) req.param("folder", folder);
        req.param("type", "document");
        req.part("file", new FakeServletSupport.FakePart(filename, content, contentType));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        uploadServlet.doPost(req, resp);
        return resp;
    }

    @Test
    void v3UploadReturns201AndBody() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("doc", "notes.txt", "hello".getBytes(), "text/plain", (ctx, req) -> AuthResult.ALLOW);
        assertEquals(201, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertTrue(body.get("file").asText().matches("^[0-9a-f]{32}\\.txt$"));
        assertEquals("doc", body.get("folder").asText());
        assertEquals(5, body.get("size").asInt());
        assertTrue(body.get("url").asText().startsWith("/storage/doc/"));
        assertFalse(body.has("code"));
    }

    @Test
    void v3UploadOversizeIs413() throws Exception {
        byte[] big = new byte[200];
        big[0] = 'h';
        FakeServletSupport.FakeResponse resp = upload("doc", "notes.txt", big, "text/plain", (ctx, req) -> AuthResult.ALLOW);
        assertEquals(413, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertProblem(body, 413, "too_large");
    }

    @Test
    void v3UploadBadTypeIs415() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("doc", "shell.exe", "x".getBytes(), "application/x-msdownload", (ctx, req) -> AuthResult.ALLOW);
        assertEquals(415, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertProblem(body, 415, "unsupported_type");
    }

    @Test
    void v3UploadDeniedIs403() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("doc", "notes.txt", "hello".getBytes(), "text/plain", (ctx, req) -> AuthResult.DENY);
        assertEquals(403, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 403, "forbidden");
    }

    @Test
    void v3UploadUnauthenticatedIs401() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("doc", "notes.txt", "hello".getBytes(), "text/plain", (ctx, req) -> AuthResult.UNAUTHENTICATED);
        assertEquals(401, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 401, "unauthenticated");
    }

    @Test
    void v3UploadWithoutHookIs403() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("doc", "notes.txt", "hello".getBytes(), "text/plain", null);
        assertEquals(403, resp.getStatus());
        assertProblem(MAPPER.readTree(resp.body()), 403, "forbidden");
    }

    // --- safety headers / debug -----------------------------------------------

    @Test
    void responsesCarrySafetyHeaders() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null, Map.of("X-JA-Version", "3"));
        assertEquals("nosniff", resp.getHeader("X-Content-Type-Options"));
        assertEquals("no-store", resp.getHeader("Cache-Control"));
    }

    @Test
    void errorResponsesCarrySafetyHeaders() throws Exception {
        FakeServletSupport.FakeResponse resp = invokeRaw("GET", "name=nope&params=" + paramsJson("{}"), null, Map.of("X-JA-Version", "3"));
        assertEquals("nosniff", resp.getHeader("X-Content-Type-Options"));
        assertEquals("no-store", resp.getHeader("Cache-Control"));
        assertEquals("application/problem+json; charset=utf-8", resp.getContentType());
    }

    @Test
    void debugAddsDetail() throws Exception {
        config.debug = true;
        JsonNode body = invoke("GET", "name=nope&params=" + paramsJson("{}"), null);
        assertEquals(404, body.get("status").asInt());
        assertTrue(body.has("detail"));
    }

    @Test
    void authContextCarriesV3Fields() throws Exception {
        List<Map<String, Object>> seen = new ArrayList<>();
        servlet.initForTestAuthorizer(config, (ctx, req) -> {
            seen.add(ctx);
            return AuthResult.ALLOW;
        });
        invoke("GET", "name=getUser&params=" + paramsJson("{\"id\":1}"), null);
        assertEquals("read", seen.get(0).get("operation"));
        assertEquals("getUser", seen.get(0).get("name"));
        assertEquals("GET", seen.get(0).get("method"));
        assertTrue(seen.get(0).containsKey("headers"));
    }

    @Test
    void jsonConfigWithCommentsLoadsWhateverTheExtension() throws Exception {
        Path temp = Files.createTempDirectory("ja_config_");
        Path json = temp.resolve("config.json");
        Files.writeString(json, """
                // a java-style comment
                {
                  # a yaml-style comment
                  "debug": true,
                  "auth": { "hook": null }, // trailing comment
                  "hosts": { "main": { "dsn": "jdbc:h2:mem:x", "queries": {} } },
                }
                """);
        AdapterConfig loaded = AdapterConfig.load(json.toString());
        assertTrue(loaded.debug);
        assertEquals("jdbc:h2:mem:x", loaded.hosts.get("main").dsn);

        Path props = temp.resolve("config.properties");
        Files.writeString(props, "debug=false\nhost.dsn=jdbc:h2:mem:props\n");
        AdapterConfig fromProps = AdapterConfig.load(props.toString());
        assertFalse(fromProps.debug);
        assertEquals("jdbc:h2:mem:props", fromProps.hosts.get("main").dsn);
    }

    @Test
    void exampleConfigLoadsWithV3Queries() throws Exception {
        Path example = Path.of("src", "main", "resources", "jsonadapter.example.jsonc");
        assertTrue(Files.exists(example), "example config must exist");
        AdapterConfig loaded = AdapterConfig.load(example.toString());
        AdapterConfig.QueryConfig read = loaded.hosts.get("main").queries.get("v3ListUsers");
        assertNotNull(read);
        assertTrue(read.isV3Read());
        assertEquals(List.of("id", "name", "age", "created_at"), read.filters);
        AdapterConfig.QueryConfig write = loaded.hosts.get("main").queries.get("v3InsertUser");
        assertNotNull(write);
        assertTrue(write.isV3Write());
        assertEquals(List.of("name", "age"), write.params);
    }

    @Test
    void oversizedWriteBodyIsA400ProblemNotAHeapFill() throws Exception {
        // The v3 write body is capped: a body over the limit is refused with
        // bad_request before Jackson parses anything.
        byte[] huge = new byte[(int) HttpSupport.MAX_BODY_BYTES + 1];
        java.util.Arrays.fill(huge, (byte) ' ');
        FakeServletSupport.FakeResponse resp = invokeRaw("POST", null,
                new String(huge, java.nio.charset.StandardCharsets.UTF_8), Map.of("X-JA-Version", "3"));
        assertEquals(400, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(400, body.get("status").asInt());
        assertEquals("bad_request", body.get("code").asText());
    }

    /**
     * A DataSource over the test H2 database whose connections record every
     * prepared statement's SQL and every commit/rollback, so the paging tests
     * can prove total=false prepares no COUNT and that the default COUNT +
     * page run inside one transaction. Registered as the fake pool behind a
     * jndiDataSource host (the ConnectionSources test seam).
     */
    static final class RecordingDataSource implements DataSource {
        private final List<String> prepared = new CopyOnWriteArrayList<>();
        private final AtomicInteger commits = new AtomicInteger();
        private final AtomicInteger rollbacks = new AtomicInteger();

        List<String> preparedSql() {
            return prepared;
        }

        int commits() {
            return commits.get();
        }

        int rollbacks() {
            return rollbacks.get();
        }

        @Override
        public Connection getConnection() throws SQLException {
            Connection real = DriverManager.getConnection("jdbc:h2:mem:v3test;DB_CLOSE_DELAY=-1", "sa", "");
            return (Connection) Proxy.newProxyInstance(RecordingDataSource.class.getClassLoader(),
                    new Class<?>[] { Connection.class }, (proxy, method, args) -> {
                        try {
                            if ("prepareStatement".equals(method.getName()) && args != null && args.length > 0
                                    && args[0] instanceof String sql) {
                                prepared.add(sql);
                            } else if ("commit".equals(method.getName())) {
                                commits.incrementAndGet();
                            } else if ("rollback".equals(method.getName())) {
                                rollbacks.incrementAndGet();
                            }
                            return method.invoke(real, args);
                        } catch (InvocationTargetException e) {
                            throw e.getCause();
                        }
                    });
        }

        @Override public Connection getConnection(String username, String password) throws SQLException {
            return getConnection();
        }

        @Override public PrintWriter getLogWriter() { return null; }
        @Override public void setLogWriter(PrintWriter out) { }
        @Override public void setLoginTimeout(int seconds) { }
        @Override public int getLoginTimeout() { return 0; }

        @Override public Logger getParentLogger() throws SQLFeatureNotSupportedException {
            throw new SQLFeatureNotSupportedException();
        }

        @Override public <T> T unwrap(Class<T> iface) throws SQLException {
            throw new SQLException("not a wrapper");
        }

        @Override public boolean isWrapperFor(Class<?> iface) { return false; }
    }

    // --- query time limits and request ids (contract B.3.1/B.8) ----------

    @Test
    void timeoutErrorClassification() {
        java.sql.SQLException pgsql = new java.sql.SQLException("canceling statement due to statement timeout", "57014", 0);
        assertTrue(V3Engine.isTimeoutError(pgsql));
        java.sql.SQLException mysql = new java.sql.SQLException("Query execution was interrupted", "HY000", 3024);
        assertTrue(V3Engine.isTimeoutError(mysql));
        java.sql.SQLException sqlserver = new java.sql.SQLException("Query timeout expired", "HYT00", 0);
        assertTrue(V3Engine.isTimeoutError(sqlserver));
        java.sql.SQLException hy008 = new java.sql.SQLException("connection timeout expired", "HY008", 0);
        assertTrue(V3Engine.isTimeoutError(hy008));
        // SQLTimeoutException is what setQueryTimeout raises (JDBC 4).
        assertTrue(V3Engine.isTimeoutError(new java.sql.SQLTimeoutException("query timeout expired")));
        java.sql.SQLException wrappedTimeout = new java.sql.SQLException("wrapped", "42000", 1);
        wrappedTimeout.setNextException(new java.sql.SQLTimeoutException("inner timeout"));
        assertTrue(V3Engine.isTimeoutError(wrappedTimeout));
        // SQL Server error 105 is "Unclosed quotation mark" -- a syntax
        // error, never a timeout.
        java.sql.SQLException sql105 = new java.sql.SQLException("Unclosed quotation mark after the character string ''.", "HY000", 105);
        assertFalse(V3Engine.isTimeoutError(sql105));
        java.sql.SQLException other = new java.sql.SQLException("Table not found", "42S02", 1146);
        assertFalse(V3Engine.isTimeoutError(other));
        java.sql.SQLException linked = new java.sql.SQLException("wrapped", "42000", 1);
        linked.setNextException(pgsql);
        assertTrue(V3Engine.isTimeoutError(linked));
    }

    @Test
    void requestIdIsEchoedGeneratedAndAbsentOnV2() throws Exception {
        String qs = "name=getUser&params=" + enc("{\"id\":2}");
        FakeServletSupport.FakeResponse echoed = invokeRaw("GET", qs, null,
                Map.of("X-JA-Version", "3", "X-Request-Id", "jsp-req-1"));
        assertEquals(200, echoed.getStatus());
        assertEquals("jsp-req-1", echoed.getHeader("X-Request-Id"));

        FakeServletSupport.FakeResponse generated = invokeRaw("GET", qs, null,
                Map.of("X-JA-Version", "3", "X-Request-Id", "bad id!"));
        assertEquals(200, generated.getStatus());
        String id = generated.getHeader("X-Request-Id");
        assertNotNull(id);
        assertTrue(id.matches("^[0-9a-f]{32}$"), id);

        FakeServletSupport.FakeResponse problem = invokeRaw("GET", "name=missing", null,
                Map.of("X-JA-Version", "3", "X-Request-Id", "jsp-prob-1"));
        assertEquals(404, problem.getStatus());
        assertEquals("jsp-prob-1", problem.getHeader("X-Request-Id"));

        FakeServletSupport.FakeResponse v2 = invokeRaw("GET",
                "ja_host=main&ja_type=getDBFunc&ja_name=getUser&ja_param%5B%5D=2", null,
                Map.of("X-JA-Version", "2", "X-Request-Id", "jsp-req-1"));
        assertNull(v2.getHeader("X-Request-Id"));
    }

    @Test
    void requestIdReachesTheAuthHookContext() throws Exception {
        java.util.concurrent.atomic.AtomicReference<Object> seen = new java.util.concurrent.atomic.AtomicReference<>();
        JsonAdapterServlet recording = new JsonAdapterServlet();
        recording.initForTestAuthorizer(config, (ctx, req) -> {
            seen.set(ctx.get("requestId"));
            return AuthResult.ALLOW;
        });
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("GET",
                "name=getUser&params=" + enc("{\"id\":2}"), null)
                .header("X-JA-Version", "3")
                .header("X-Request-Id", "jsp-ctx-1");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        recording.service(req, resp);
        assertEquals(200, resp.getStatus());
        assertEquals("jsp-ctx-1", seen.get());
    }

    @Test
    void configuredTimeoutStillRunsOnH2() throws Exception {
        config.hosts.get("main").queries.get("getUser").timeout = 30;
        config.queryTimeout = 30;
        JsonNode body = invoke("GET", "name=getUser&params=" + enc("{\"id\":2}"), null);
        assertEquals(1, body.get("data").size());
        assertEquals("bob", field(body.get("data").get(0), "name").asText());
    }
}

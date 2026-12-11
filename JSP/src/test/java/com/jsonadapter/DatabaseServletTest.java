package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.LinkedHashMap;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.*;

public class DatabaseServletTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();

    private AdapterConfig config;
    private JsonAdapterServlet servlet;

    @BeforeEach
    void setUp() throws Exception {
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:dbtest;DB_CLOSE_DELAY=-1", "sa", "")) {
            try (Statement st = conn.createStatement()) {
                st.execute("DROP TABLE IF EXISTS users");
                st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100), age INT, created_at VARCHAR(20))");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('alice', 30, '2026-01-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('bob', 40, '2026-02-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('carol', 20, '2026-03-01')");
                st.execute("INSERT INTO users(name, age, created_at) VALUES ('dave', 50, '2026-04-01')");
            }
        }

        config = baseConfig();
        servlet = new JsonAdapterServlet();
        servlet.initForTest(config, null);
    }

    private AdapterConfig baseConfig() {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = false;
        cfg.defaultHost = "main";
        cfg.pagingDefaultSize = 2;
        cfg.pagingMaxSize = 3;
        cfg.filtersMaxInValues = 3;

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = "jdbc:h2:mem:dbtest;DB_CLOSE_DELAY=-1";
        host.user = "sa";
        host.password = "";

        host.queries.put("getUser", query("SELECT id, name, age FROM users WHERE id = ?", false, false, "id", "name", "age"));
        host.queries.put("listUsers", query("SELECT id, name, age FROM users WHERE {filters}", false, false, "id", "name", "age", "created_at"));
        host.queries.put("insertUser", query("INSERT INTO users (name, age) VALUES (?, ?)", true, false));
        host.queries.put("updateUser", query("UPDATE users SET name = ? WHERE {filters}", true, false, "id", "name"));
        host.queries.put("deleteUser", query("DELETE FROM users WHERE {filters}", true, false, "id"));
        host.queries.put("monthlyReport", query("SELECT name, age FROM users WHERE age > ?", false, true));

        cfg.hosts.put("main", host);
        return cfg;
    }

    private AdapterConfig.QueryConfig query(String sql, boolean write, boolean custom, String... filters) {
        AdapterConfig.QueryConfig q = new AdapterConfig.QueryConfig();
        q.sql = sql;
        q.write = write;
        q.custom = custom;
        for (String f : filters) q.filters.add(f);
        return q;
    }

    private JsonNode invoke(String method, String queryString, String body) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body)
                .header("X-JA-Version", "2");
        if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private JsonNode invokeJson(String method, String bodyJson) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, null, bodyJson)
                .header("X-JA-Version", "2");
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private String field(JsonNode row, String name) {
        if (row.has(name)) return row.get(name).asText();
        if (row.has(name.toUpperCase())) return row.get(name.toUpperCase()).asText();
        if (row.has(name.toLowerCase())) return row.get(name.toLowerCase()).asText();
        throw new AssertionError("missing field " + name + " in " + row);
    }

    @Test
    void plainReadReturnsRows() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBFunc&ja_name=getUser&ja_param[]=2", null);
        assertEquals(1, body.get("code").asInt());
        assertEquals("bob", field(body.get("data").get(0), "name"));
        assertFalse(body.has("page"));
    }

    @Test
    void unknownNameIsRefused() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBFunc&ja_name=nope", null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("unknown query", body.get("message").asText());
    }

    @Test
    void unknownHostIsRefused() throws Exception {
        JsonNode body = invoke("GET", "ja_host=other&ja_type=getDBFunc&ja_name=getUser&ja_param[]=1", null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("unknown host", body.get("message").asText());
    }

    @Test
    void filterColumnNotAllowlistedIsRefused() throws Exception {
        JsonNode body = invoke("GET",
                "ja_type=getDBFunc&ja_name=listUsers&ja_filter[0][column]=password&ja_filter[0][sign]=eq&ja_filter[0][value]=x",
                null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("invalid filter", body.get("message").asText());
    }

    @Test
    void filterSignNotAllowedIsRefused() throws Exception {
        JsonNode body = invoke("GET",
                "ja_type=getDBFunc&ja_name=listUsers&ja_filter[0][column]=name&ja_filter[0][sign]=drop&ja_filter[0][value]=x",
                null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("invalid filter", body.get("message").asText());
    }

    @Test
    void injectionAttemptInFilterValueIsBound() throws Exception {
        JsonNode body = invoke("GET",
                "ja_type=getDBFunc&ja_name=listUsers&ja_filter[0][column]=name&ja_filter[0][sign]=eq&ja_filter[0][value]=alice' OR '1'='1",
                null);
        assertEquals(1, body.get("code").asInt());
        assertEquals(0, body.get("data").size());
    }

    @Test
    void customQueryTypeIsRefusedWhenNotEnabled() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBCust&ja_name=getUser&ja_param[]=1", null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("query type not allowed", body.get("message").asText());
    }

    @Test
    void enabledCustomQueryRuns() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBCust&ja_name=monthlyReport&ja_param[]=25", null);
        assertEquals(1, body.get("code").asInt());
        assertTrue(body.get("data").size() >= 1);
    }

    @Test
    void writeWithoutAuthHookIsRefused() throws Exception {
        String json = "{\"ja_type\":\"setDBFunc\",\"ja_name\":\"insertUser\",\"ja_param\":[\"eve\",99]}";
        JsonNode body = invokeJson("POST", json);
        assertEquals(0, body.get("code").asInt());
        assertEquals("unauthorized", body.get("message").asText());
    }

    @Test
    void writeWithAuthHookRuns() throws Exception {
        servlet.initForTest(config, (ctx, req) -> true);
        String json = "{\"ja_type\":\"setDBFunc\",\"ja_name\":\"insertUser\",\"ja_param\":[\"eve\",99]}";
        JsonNode body = invokeJson("POST", json);
        assertEquals(1, body.get("code").asInt());
        assertEquals(1, body.get("data").get("affected").asInt());
        assertTrue(body.get("data").has("insert_id"));
    }

    @Test
    void pagingTrueUsesDefaults() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBFunc&ja_name=listUsers&ja_paging=true", null);
        assertEquals(1, body.get("code").asInt());
        assertEquals(1, body.get("page").get("page").asInt());
        assertEquals(2, body.get("page").get("size").asInt());
        assertEquals(4, body.get("page").get("total").asInt());
        assertEquals(2, body.get("data").size());
    }

    @Test
    void pagingOneUsesDefaults() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBFunc&ja_name=listUsers&ja_paging=1", null);
        assertEquals(1, body.get("code").asInt());
        assertEquals(1, body.get("page").get("page").asInt());
        assertEquals(2, body.get("page").get("size").asInt());
    }

    @Test
    void pagingFalseMeansNoPaging() throws Exception {
        JsonNode body = invoke("GET", "ja_type=getDBFunc&ja_name=listUsers&ja_paging=false", null);
        assertEquals(1, body.get("code").asInt());
        assertFalse(body.has("page"));
        assertEquals(4, body.get("data").size());
    }

    @Test
    void pagingObjectUsesPageAndSizeAndCaps() throws Exception {
        JsonNode body = invoke("GET",
                "ja_type=getDBFunc&ja_name=listUsers&ja_paging[page]=2&ja_paging[size]=99",
                null);
        assertEquals(1, body.get("code").asInt());
        assertEquals(2, body.get("page").get("page").asInt());
        assertEquals(3, body.get("page").get("size").asInt()); // capped to maxSize
        assertEquals(4, body.get("page").get("total").asInt());
        assertEquals(1, body.get("data").size());
    }

    @Test
    void pagingPageIsCappedAt10000() throws Exception {
        JsonNode body = invoke("GET",
                "ja_type=getDBFunc&ja_name=listUsers&ja_paging[page]=999999&ja_paging[size]=2",
                null);
        assertEquals(1, body.get("code").asInt());
        assertEquals(10000, body.get("page").get("page").asInt());
        assertEquals(0, body.get("data").size());
    }

    @Test
    void getCannotRunWriteQuery() throws Exception {
        JsonNode body = invoke("GET", "ja_type=setDBFunc&ja_name=insertUser&ja_param[]=x&ja_param[]=1", null);
        assertEquals(0, body.get("code").asInt());
        assertEquals("query type not allowed", body.get("message").asText());
    }

    @Test
    void oversizedJsonBodyIsRefusedInsteadOfBeingReadFully() throws Exception {
        // A body larger than the adapter cap is refused without being read
        // into the heap (the write never reaches the database).
        byte[] huge = new byte[(int) HttpSupport.MAX_BODY_BYTES + 1];
        java.util.Arrays.fill(huge, (byte) ' ');
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, new String(huge, java.nio.charset.StandardCharsets.UTF_8))
                .header("X-JA-Version", "2");
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        assertEquals(200, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(0, body.get("code").asInt());
        assertEquals("bad request", body.get("message").asText());
    }

    @Test
    void invalidJsonBodyIsAHandledRefusalNotAServerError() throws Exception {
        // Parity with the PHP reference: a malformed write body answers the
        // handled-refusal shape, not HTTP 500 "server error".
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, "{not json")
                .header("X-JA-Version", "2");
        req.contentType("application/json; charset=UTF-8");
        servlet.service(req, resp);
        assertEquals(200, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(0, body.get("code").asInt());
        assertEquals("bad request", body.get("message").asText());
    }
}

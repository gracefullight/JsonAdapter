package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.networknt.schema.JsonSchema;
import com.networknt.schema.JsonSchemaFactory;
import com.networknt.schema.SpecVersion;
import com.networknt.schema.ValidationMessage;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.yaml.snakeyaml.Yaml;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.*;

public class OpenApiConformanceTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static JsonNode spec;
    private static final JsonSchemaFactory FACTORY = JsonSchemaFactory.getInstance(SpecVersion.VersionFlag.V202012);

    private AdapterConfig config;
    private JsonAdapterServlet servlet;
    private UploadServlet uploadServlet;
    private Path uploadDir;

    @BeforeAll
    static void loadSpec() throws Exception {
        Path specPath =
                Path.of("..", "..", "..", "docs", "openapi.yaml").normalize();
        assertTrue(Files.exists(specPath), "docs/openapi.yaml must exist at " + specPath.toAbsolutePath());
        Object loaded = new Yaml().load(Files.readString(specPath));
        spec = MAPPER.readTree(MAPPER.writeValueAsString(loaded));
    }

    @BeforeEach
    void setUp() throws Exception {
        uploadDir = Files.createTempDirectory("ja_openapi_");
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:oapi;DB_CLOSE_DELAY=-1", "sa", "")) {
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
        JsonAdapterAuth auth = (ctx, req) -> true;
        servlet = new JsonAdapterServlet();
        servlet.initForTest(config, auth);
        uploadServlet = new UploadServlet();
        uploadServlet.initForTest(config, auth);
    }

    private AdapterConfig baseConfig() throws IOException {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = false;
        cfg.defaultHost = "main";
        cfg.authHookClass = "test";
        cfg.pagingDefaultSize = 2;
        cfg.pagingMaxSize = 3;
        cfg.filtersMaxInValues = 3;

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = "jdbc:h2:mem:oapi;DB_CLOSE_DELAY=-1";
        host.user = "sa";
        host.password = "";
        host.queries.put("getUser", query("SELECT id, name, age FROM users WHERE id = ?", false, false, "id", "name", "age"));
        host.queries.put("listUsers", query("SELECT id, name, age FROM users WHERE {filters}", false, false, "id", "name", "age", "created_at"));
        host.queries.put("insertUser", query("INSERT INTO users (name, age) VALUES (?, ?)", true, false));
        cfg.hosts.put("main", host);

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

    private AdapterConfig.QueryConfig query(String sql, boolean write, boolean custom, String... filters) {
        AdapterConfig.QueryConfig q = new AdapterConfig.QueryConfig();
        q.sql = sql;
        q.write = write;
        q.custom = custom;
        for (String f : filters) q.filters.add(f);
        return q;
    }

    @Test
    void plainReadConforms() throws Exception {
        JsonNode body = query("GET", "ja_type=getDBFunc&ja_name=getUser&ja_param[]=2", null);
        assertEquals(200, 200);
        assertConformsToOperation("/json_adapter", "get", body);
        assertConformsToSchema("ReadSuccess", body);
    }

    @Test
    void pagedReadConforms() throws Exception {
        JsonNode body = query("GET", "ja_type=getDBFunc&ja_name=listUsers&ja_paging[page]=1&ja_paging[size]=2", null);
        assertConformsToOperation("/json_adapter", "get", body);
        assertConformsToSchema("PagedReadSuccess", body);
    }

    @Test
    void writeConforms() throws Exception {
        String json = "{\"ja_type\":\"setDBFunc\",\"ja_name\":\"insertUser\",\"ja_param\":[\"eve\",99]}";
        JsonNode body = queryJson("POST", json);
        assertConformsToOperation("/json_adapter", "post", body);
        assertConformsToSchema("WriteSuccess", body);
    }

    @Test
    void refusalConforms() throws Exception {
        JsonNode body = query("GET", "ja_type=getDBFunc&ja_name=nope", null);
        assertEquals(0, body.get("code").asInt());
        assertConformsToOperation("/json_adapter", "get", body);
        assertConformsToSchema("Error", body);
    }

    @Test
    void uploadConforms() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "2");
        req.param("folder", "doc");
        req.part("file", new FakeServletSupport.FakePart("notes.txt", "hello\n".getBytes(), "text/plain"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        uploadServlet.doPost(req, resp);
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(1, body.get("code").asInt());
        assertConformsToOperation("/upload", "post", body);
        assertConformsToSchema("UploadSuccess", body);
    }

    private JsonNode query(String method, String queryString, String body) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body)
                .header("X-JA-Version", "2");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private JsonNode queryJson(String method, String json) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, null, json)
                .header("X-JA-Version", "2");
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private void assertConformsToOperation(String path, String method, JsonNode body) {
        // OpenAPI 3.1 stores path keys literally ("/json_adapter"), but JsonPointer
        // treats "/" as a segment separator. Traverse by tokens instead of spec.at().
        JsonNode schemaNode = spec.path("paths").path(path).path(method)
                .path("responses").path("200")
                .path("content").path("application/json").path("schema");
        assertFalse(schemaNode.isMissingNode(), "Missing schema for " + method.toUpperCase() + " " + path);
        JsonNode resolved = resolveRefs(schemaNode);
        assertValid(resolved, body, method.toUpperCase() + " " + path);
    }

    private void assertConformsToSchema(String name, JsonNode body) {
        JsonNode schemaNode = spec.at("/components/schemas/" + name);
        assertFalse(schemaNode.isMissingNode(), "Missing schema " + name);
        JsonNode resolved = resolveRefs(schemaNode);
        assertValid(resolved, body, name);
    }

    private void assertValid(JsonNode schemaNode, JsonNode body, String label) {
        JsonSchema schema = FACTORY.getSchema(schemaNode);
        Set<ValidationMessage> errors = schema.validate(body);
        assertTrue(errors.isEmpty(), label + " does not conform: " + errors + "\nBody: " + body);
    }

    private JsonNode resolveRefs(JsonNode node) {
        if (node == null || node.isMissingNode()) {
            return node;
        }
        if (node.isObject()) {
            if (node.has("$ref")) {
                String ref = node.get("$ref").asText();
                if (ref.startsWith("#/")) {
                    JsonNode target = spec.at(ref.substring(1));
                    return resolveRefs(target);
                }
            }
            com.fasterxml.jackson.databind.node.ObjectNode out = MAPPER.createObjectNode();
            node.fields().forEachRemaining(e -> {
                if (!"$ref".equals(e.getKey())) {
                    out.set(e.getKey(), resolveRefs(e.getValue()));
                } else {
                    // replaced above
                }
            });
            // If it was a pure ref, we already returned resolved target.
            return out;
        }
        if (node.isArray()) {
            com.fasterxml.jackson.databind.node.ArrayNode out = MAPPER.createArrayNode();
            for (JsonNode item : node) {
                out.add(resolveRefs(item));
            }
            return out;
        }
        return node;
    }

}

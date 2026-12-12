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
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Validates real v3 responses (success and errors) against docs/openapi-v3.yaml,
 * mirroring OpenApiConformanceTest for v2.
 */
public class V3OpenApiConformanceTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final JsonSchemaFactory FACTORY = JsonSchemaFactory.getInstance(SpecVersion.VersionFlag.V202012);
    private static JsonNode spec;

    private AdapterConfig config;
    private JsonAdapterServlet servlet;
    private UploadServlet uploadServlet;
    private Path uploadDir;

    @BeforeAll
    static void loadSpec() throws Exception {
        Path specPath =
                Path.of("..", "..", "..", "docs", "openapi-v3.yaml").normalize();
        assertTrue(Files.exists(specPath), "docs/openapi-v3.yaml must exist at " + specPath.toAbsolutePath());
        Object loaded = new Yaml().load(Files.readString(specPath));
        spec = MAPPER.readTree(MAPPER.writeValueAsString(loaded));
    }

    @BeforeEach
    void setUp() throws Exception {
        uploadDir = Files.createTempDirectory("ja_v3_openapi_");
        try (Connection conn = DriverManager.getConnection("jdbc:h2:mem:v3oapi;DB_CLOSE_DELAY=-1", "sa", "")) {
            try (Statement st = conn.createStatement()) {
                st.execute("DROP TABLE IF EXISTS users");
                st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100), age INT)");
                st.execute("INSERT INTO users(name, age) VALUES ('alice', 30)");
                st.execute("INSERT INTO users(name, age) VALUES ('bob', 40)");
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

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = "jdbc:h2:mem:v3oapi;DB_CLOSE_DELAY=-1";
        host.user = "sa";
        host.password = "";
        host.queries.put("getUser", v3Query("read", "SELECT id, name, age FROM users WHERE id = :id", List.of("id"), List.of()));
        host.queries.put("listUsers", v3Query("read", "SELECT id, name, age FROM users WHERE {filters} ORDER BY id", List.of(), List.of("id", "name", "age")));
        host.queries.put("insertUser", v3Query("write", "INSERT INTO users (name, age) VALUES (:name, :age)", List.of("name", "age"), List.of()));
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

    private AdapterConfig.QueryConfig v3Query(String kind, String sql, List<String> params, List<String> filters) {
        AdapterConfig.QueryConfig q = new AdapterConfig.QueryConfig();
        q.kind = kind;
        q.connection = "main";
        q.sql = sql;
        q.params.addAll(params);
        q.filters.addAll(filters);
        return q;
    }

    private static String enc(String value) {
        return URLEncoder.encode(value, StandardCharsets.UTF_8);
    }

    @Test
    void readSuccessConforms() throws Exception {
        JsonNode body = query("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
        assertConformsToResponse("/json_adapter", "get", "200", body);
        assertConformsToSchema("V3ReadSuccess", body);
    }

    @Test
    void pagedReadSuccessConforms() throws Exception {
        JsonNode body = query("GET", "name=listUsers&params=" + enc("{}") + "&page=1&size=2", null);
        assertConformsToResponse("/json_adapter", "get", "200", body);
        assertConformsToSchema("V3PagedReadSuccess", body);
    }

    @Test
    void writeSuccessConforms() throws Exception {
        JsonNode body = query("POST", null, "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":99}}");
        assertConformsToResponse("/json_adapter", "post", "200", body);
        assertConformsToSchema("V3WriteSuccess", body);
    }

    @Test
    void batchSuccessConforms() throws Exception {
        JsonNode body = query("POST", null,
                "{\"batch\":["
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":99}},"
                        + "{\"name\":\"insertUser\",\"params\":{\"name\":\"frank\",\"age\":98}}"
                        + "]}");
        assertConformsToResponse("/json_adapter", "post", "200", body);
        assertConformsToSchema("V3BatchSuccess", body);
    }

    @Test
    void batchFailedProblemConforms() throws Exception {
        JsonNode body = query("POST", null,
                "{\"batch\":[{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":99},\"expect\":{\"affected\":9}}]}");
        assertEquals(409, body.get("status").asInt());
        assertEquals("batch_failed", body.get("code").asText());
        assertEquals(0, body.get("step").asInt());
        assertConformsToResponse("/json_adapter", "post", "409", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void unknownQueryProblemConforms() throws Exception {
        JsonNode body = query("GET", "name=nope&params=" + enc("{}"), null);
        assertEquals(404, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "get", "404", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void wrongMethodProblemConforms() throws Exception {
        JsonNode body = query("GET", "name=insertUser&params=" + enc("{\"name\":\"x\",\"age\":1}"), null);
        assertEquals(405, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "get", "405", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void badRequestProblemConforms() throws Exception {
        JsonNode body = query("GET", "name=listUsers&params=" + enc("{}") + "&page=abc", null);
        assertEquals(400, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "get", "400", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void forbiddenProblemConforms() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.DENY);
        JsonNode body = query("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
        assertEquals(403, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "get", "403", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void unauthenticatedProblemConforms() throws Exception {
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.UNAUTHENTICATED);
        JsonNode body = query("GET", "name=getUser&params=" + enc("{\"id\":1}"), null);
        assertEquals(401, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "get", "401", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void unsupportedTypeProblemConforms() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null,
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"x\",\"age\":1}}").header("X-JA-Version", "3");
        req.contentType("text/plain");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(415, body.get("status").asInt());
        assertConformsToResponse("/json_adapter", "post", "415", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    @Test
    void uploadSuccessConforms() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "3");
        req.param("folder", "doc");
        req.part("file", new FakeServletSupport.FakePart("notes.txt", "hello\n".getBytes(), "text/plain"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        uploadServlet.doPost(req, resp);
        assertEquals(201, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertConformsToResponse("/upload", "post", "201", body);
        assertConformsToSchema("V3UploadSuccess", body);
    }

    @Test
    void tooLargeProblemConforms() throws Exception {
        byte[] big = new byte[200];
        big[0] = 'h';
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "3");
        req.param("folder", "doc");
        req.part("file", new FakeServletSupport.FakePart("notes.txt", big, "text/plain"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        uploadServlet.doPost(req, resp);
        assertEquals(413, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertConformsToResponse("/upload", "post", "413", body);
        assertConformsToSchema("V3ProblemDetails", body);
    }

    private JsonNode query(String method, String queryString, String body) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body)
                .header("X-JA-Version", "3");
        if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private void assertConformsToResponse(String path, String method, String status, JsonNode body) {
        // OpenAPI 3.1 stores path keys literally ("/json_adapter"), so traverse by tokens.
        JsonNode responses = spec.path("paths").path(path).path(method).path("responses").path(status);
        assertFalse(responses.isMissingNode(), "Missing response " + status + " for " + method.toUpperCase() + " " + path);
        JsonNode resolvedResponse = responses.has("$ref") ? spec.at(responses.get("$ref").asText().substring(1)) : responses;
        JsonNode schemaNode = resolvedResponse.path("content").path("application/json").path("schema");
        if (schemaNode.isMissingNode()) {
            schemaNode = resolvedResponse.path("content").path("application/problem+json").path("schema");
        }
        assertFalse(schemaNode.isMissingNode(), "Missing schema for " + method.toUpperCase() + " " + path + " -> " + status);
        JsonNode resolved = resolveRefs(schemaNode);
        assertValid(resolved, body, method.toUpperCase() + " " + path + " -> " + status);
    }

    private void assertConformsToSchema(String name, JsonNode body) {
        JsonNode schemaNode = spec.path("components").path("schemas").path(name);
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
            node.fields().forEachRemaining(e -> out.set(e.getKey(), resolveRefs(e.getValue())));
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

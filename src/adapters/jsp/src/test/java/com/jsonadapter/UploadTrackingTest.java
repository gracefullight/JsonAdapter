package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.junit.jupiter.api.extension.ExtensionContext;
import org.junit.jupiter.api.extension.InvocationInterceptor;
import org.junit.jupiter.api.extension.ReflectiveInvocationContext;

import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.sql.Timestamp;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Upload tracking and claiming (contract B.9) against H2: the tracking row
 * insert, the claim inside the write transaction, the unclaimed sweep and
 * the configuration check rules. The shared cases live in
 * conformance/cases/89-97.json and run in V3ConformanceTest; these tests
 * pin the JSP-specific edges (a failed recording deletes the file wherever
 * it was dropped, the sweep's static gate, path resolution).
 */
@ExtendWith(UploadTrackingTest.SweepGateLockExtension.class)
public class UploadTrackingTest {
    /**
     * Holds {@link UploadSweepGateLock#LOCK} across each test's setup, body
     * and assertions, so the gate reset in {@code setUp} and the uploads
     * that follow stay atomic against {@code V3ConformanceTest} even if the
     * suite ever runs in parallel.
     */
    static final class SweepGateLockExtension implements InvocationInterceptor {
        @Override
        public void interceptTestTemplateMethod(Invocation<Void> invocation,
                ReflectiveInvocationContext<java.lang.reflect.Method> invocationContext,
                ExtensionContext extensionContext) throws Throwable {
            synchronized (UploadSweepGateLock.LOCK) {
                invocation.proceed();
            }
        }

        @Override
        public void interceptBeforeEachMethod(Invocation<Void> invocation,
                ReflectiveInvocationContext<java.lang.reflect.Method> invocationContext,
                ExtensionContext extensionContext) throws Throwable {
            synchronized (UploadSweepGateLock.LOCK) {
                invocation.proceed();
            }
        }

        @Override
        public void interceptAfterEachMethod(Invocation<Void> invocation,
                ReflectiveInvocationContext<java.lang.reflect.Method> invocationContext,
                ExtensionContext extensionContext) throws Throwable {
            synchronized (UploadSweepGateLock.LOCK) {
                invocation.proceed();
            }
        }
    }

    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final String DB_URL = "jdbc:h2:mem:trackingtest;DB_CLOSE_DELAY=-1";

    private AdapterConfig config;
    private Path uploadDir;

    @BeforeEach
    void setUp() throws Exception {
        // Reset the sweep gate (a production static) by reflection, so the
        // sweep tests can run in this process without a production seam.
        // SweepGateLockExtension above holds UploadSweepGateLock across the
        // whole test, so no parallel gate-touching test can reset or stamp
        // the gate between this reset and the assertions.
        java.lang.reflect.Field sweepField = UploadHandler.class.getDeclaredField("lastSweepMillis");
        sweepField.setAccessible(true);
        sweepField.setLong(null, 0L);
        uploadDir = Files.createTempDirectory("ja_track_uploads_");
        config = new AdapterConfig();
        config.debug = false;
        config.defaultHost = "main";

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.dsn = DB_URL;
        host.user = "sa";
        host.password = "";
        host.idempotencyTable = "ja_idempotency_keys";
        config.hosts.put("main", host);

        AdapterConfig.QueryConfig insertUser = new AdapterConfig.QueryConfig();
        insertUser.kind = "write";
        insertUser.connection = "main";
        insertUser.sql = "INSERT INTO users (name, age) VALUES (:name, :age)";
        insertUser.params.addAll(List.of("name", "age"));
        host.queries.put("insertUser", insertUser);

        AdapterConfig.UploadFolder folder = new AdapterConfig.UploadFolder();
        folder.dir = uploadDir.toString();
        folder.url = "/storage/doc";
        config.uploadFolders.put("doc", folder);

        AdapterConfig.UploadType doc = new AdapterConfig.UploadType();
        doc.extensions.add("txt");
        doc.mimeTypes.add("text/plain");
        doc.maxSize = 1000;
        config.uploadTypes.put("document", doc);
        config.uploadDefaultType = "document";

        config.uploadTrackingConnection = "main";
        config.uploadTrackingTable = "ja_uploads";
        config.uploadTrackingTtlHours = 24;

        try (Connection conn = DriverManager.getConnection(DB_URL, "sa", "");
             Statement st = conn.createStatement()) {
            st.execute("DROP TABLE IF EXISTS users");
            st.execute("DROP TABLE IF EXISTS ja_idempotency_keys");
            st.execute("DROP TABLE IF EXISTS ja_uploads");
            st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL, age INT)");
            st.execute("CREATE TABLE ja_idempotency_keys (idempotency_key VARCHAR(128) PRIMARY KEY, fingerprint VARCHAR(2000) NOT NULL, response_body CLOB NULL, created_at TIMESTAMP NOT NULL)");
            st.execute("CREATE TABLE ja_uploads (path VARCHAR(512) PRIMARY KEY, claimed INT NOT NULL DEFAULT 0, created_at TIMESTAMP NOT NULL)");
            st.execute("INSERT INTO users (name, age) VALUES ('alice', 30)");
        }
    }

    private void seedUploadRow(String path, boolean claimed, String createdAt) throws Exception {
        try (Connection conn = DriverManager.getConnection(DB_URL, "sa", "");
             PreparedStatement stmt = conn.prepareStatement(
                     "INSERT INTO ja_uploads (path, claimed, created_at) VALUES (?, ?, ?)")) {
            stmt.setString(1, path);
            stmt.setInt(2, claimed ? 1 : 0);
            stmt.setTimestamp(3, Timestamp.valueOf(createdAt != null ? createdAt : "2026-12-12 00:00:00"));
            stmt.executeUpdate();
        }
    }

    private int countRows(String sql) throws Exception {
        try (Connection conn = DriverManager.getConnection(DB_URL, "sa", "");
             Statement st = conn.createStatement();
             ResultSet rs = st.executeQuery(sql)) {
            rs.next();
            return rs.getInt(1);
        }
    }

    private FakeServletSupport.FakeResponse upload(String filename, byte[] content) throws Exception {
        UploadServlet servlet = new UploadServlet();
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null);
        req.header("X-JA-Version", "3");
        req.param("folder", "doc");
        req.param("type", "document");
        req.part("file", new FakeServletSupport.FakePart(filename, content, "text/plain"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return resp;
    }

    private FakeServletSupport.FakeResponse write(String body) throws Exception {
        JsonAdapterServlet servlet = new JsonAdapterServlet();
        servlet.initForTestAuthorizer(config, (ctx, req) -> AuthResult.ALLOW);
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, body);
        req.header("X-JA-Version", "3");
        req.contentType("application/json; charset=UTF-8");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return resp;
    }

    @Test
    void trackedUploadInsertsRowAndAnswersPath() throws Exception {
        FakeServletSupport.FakeResponse resp = upload("note.txt", "hello".getBytes());
        assertEquals(201, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        String name = body.get("file").asText();
        assertEquals("doc/" + name, body.get("path").asText());
        assertTrue(Files.exists(uploadDir.resolve(name)));
        assertEquals(1, countRows("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/" + name + "' AND claimed = 0"));
    }

    @Test
    void untrackedUploadHasNoPathField() throws Exception {
        config.uploadTrackingConnection = null;
        config.uploadTrackingTable = null;
        FakeServletSupport.FakeResponse resp = upload("note.txt", "hello".getBytes());
        assertEquals(201, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertFalse(body.has("path"));
    }

    @Test
    void failedRecordingDeletesTheStoredFileAndAnswers500() throws Exception {
        try (Connection conn = DriverManager.getConnection(DB_URL, "sa", "");
             Statement st = conn.createStatement()) {
            st.execute("DROP TABLE ja_uploads");
        }
        FakeServletSupport.FakeResponse resp = upload("note.txt", "hello".getBytes());
        assertEquals(500, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals("server_error", body.get("code").asText());
        try (var stream = Files.list(uploadDir)) {
            assertEquals(0, stream.count());
        }
    }

    @Test
    void writeClaimsUploadsInItsTransaction() throws Exception {
        seedUploadRow("doc/seeded.txt", false, null);
        FakeServletSupport.FakeResponse resp = write(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22},"
                        + "\"uploads\":[\"doc/seeded.txt\"]}");
        assertEquals(200, resp.getStatus());
        assertEquals(1, countRows("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/seeded.txt' AND claimed = 1"));
        assertEquals(2, countRows("SELECT COUNT(*) FROM users"));
    }

    @Test
    void unknownUploadPathRollsBackTheWrite() throws Exception {
        FakeServletSupport.FakeResponse resp = write(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22},"
                        + "\"uploads\":[\"doc/ghost.txt\"]}");
        assertEquals(409, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals("upload_unclaimed", body.get("code").asText());
        assertEquals("Upload not claimable", body.get("title").asText());
        assertEquals(1, countRows("SELECT COUNT(*) FROM users"));
    }

    @Test
    void uploadsWithoutTrackingIs400() throws Exception {
        config.uploadTrackingConnection = null;
        config.uploadTrackingTable = null;
        FakeServletSupport.FakeResponse resp = write(
                "{\"name\":\"insertUser\",\"params\":{\"name\":\"eve\",\"age\":22},"
                        + "\"uploads\":[\"doc/seeded.txt\"]}");
        assertEquals(400, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals("bad_request", body.get("code").asText());
    }

    @Test
    void sweepRemovesOldUnclaimedButNotClaimedOrFresh() throws Exception {
        seedUploadRow("doc/old-unclaimed.txt", false, "2020-01-01 00:00:00");
        seedUploadRow("doc/old-claimed.txt", true, "2020-01-01 00:00:00");
        seedUploadRow("doc/fresh.txt", false, null);
        for (String name : List.of("old-unclaimed.txt", "old-claimed.txt", "fresh.txt")) {
            Files.writeString(uploadDir.resolve(name), "x");
        }
        FakeServletSupport.FakeResponse resp = upload("trigger.txt", "hello".getBytes());
        assertEquals(201, resp.getStatus());
        assertFalse(Files.exists(uploadDir.resolve("old-unclaimed.txt")));
        assertTrue(Files.exists(uploadDir.resolve("old-claimed.txt")));
        assertTrue(Files.exists(uploadDir.resolve("fresh.txt")));
        assertEquals(0, countRows("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-unclaimed.txt'"));
        assertEquals(1, countRows("SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-claimed.txt'"));
    }

    @Test
    void sweepSkipsPathsOutsideTheUploadFolders() throws Exception {
        seedUploadRow("../outside.txt", false, "2020-01-01 00:00:00");
        seedUploadRow("doc/../escape.txt", false, "2020-01-01 00:00:00");
        FakeServletSupport.FakeResponse resp = upload("trigger.txt", "hello".getBytes());
        assertEquals(201, resp.getStatus());
        assertEquals(3, countRows("SELECT COUNT(*) FROM ja_uploads WHERE claimed = 0"));
    }

    @Test
    void configCheckReportsTrackingProblems() {
        assertTrue(V3ConfigCheck.check(config).stream()
                .noneMatch(p -> p.contains("tracking")));
        config.uploadTrackingTable = "ja uploads; DROP TABLE users";
        assertTrue(V3ConfigCheck.check(config).stream()
                .anyMatch(p -> p.contains("tracking table")));
        config.uploadTrackingTable = "ja_uploads";
        config.uploadTrackingTtlHours = 0;
        assertTrue(V3ConfigCheck.check(config).stream()
                .anyMatch(p -> p.contains("ttl_hours")));
        config.uploadTrackingTtlHours = 24;
        config.uploadTrackingConnection = "missing";
        assertTrue(V3ConfigCheck.check(config).stream()
                .anyMatch(p -> p.contains("tracking connection")));
    }
}

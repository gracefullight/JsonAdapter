package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import javax.sql.DataSource;
import java.io.PrintWriter;
import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.sql.Statement;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.logging.Logger;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * jndiDataSource hosts take connections from the (fake) container pool: the
 * request runs against H2 through the fake DataSource, and every borrowed
 * connection is returned (closed) exactly once. dsn hosts keep the old
 * DriverManager path.
 */
public class JndiDataSourceTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final String URL = "jdbc:h2:mem:jnditest;DB_CLOSE_DELAY=-1";

    private FakeDataSource pool;
    private JsonAdapterServlet servlet;

    @BeforeEach
    void setUp() throws Exception {
        try (Connection conn = DriverManager.getConnection(URL, "sa", "")) {
            try (Statement st = conn.createStatement()) {
                st.execute("DROP TABLE IF EXISTS users");
                st.execute("CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100), age INT)");
                st.execute("INSERT INTO users(name, age) VALUES ('alice', 30)");
                st.execute("INSERT INTO users(name, age) VALUES ('bob', 40)");
            }
        }
        pool = new FakeDataSource(URL, "sa", "");
        ConnectionSources.registerForTest("jdbc/AppPool", pool);
        servlet = new JsonAdapterServlet();
        servlet.initForTestAuthorizer(baseConfig(), (ctx, req) -> AuthResult.ALLOW);
    }

    @AfterEach
    void tearDown() {
        ConnectionSources.clearCacheForTest();
    }

    private AdapterConfig baseConfig() {
        AdapterConfig cfg = new AdapterConfig();
        cfg.debug = false;
        cfg.defaultHost = "main";
        cfg.pagingDefaultSize = 2;
        cfg.pagingMaxSize = 10;

        AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
        host.jndiDataSource = "jdbc/AppPool";
        host.queries.put("getUser", query("SELECT id, name, age FROM users WHERE id = ?", false));
        host.queries.put("insertUser", query("INSERT INTO users (name, age) VALUES (?, ?)", true));
        AdapterConfig.QueryConfig v3Read = new AdapterConfig.QueryConfig();
        v3Read.kind = "read";
        v3Read.connection = "main";
        v3Read.sql = "SELECT id, name, age FROM users WHERE id = :id";
        v3Read.params.add("id");
        host.queries.put("v3GetUser", v3Read);
        AdapterConfig.QueryConfig v3Write = new AdapterConfig.QueryConfig();
        v3Write.kind = "write";
        v3Write.connection = "main";
        v3Write.sql = "INSERT INTO users (name, age) VALUES (:name, :age)";
        v3Write.params.add("name");
        v3Write.params.add("age");
        host.queries.put("v3InsertUser", v3Write);

        cfg.hosts.put("main", host);
        return cfg;
    }

    private AdapterConfig.QueryConfig query(String sql, boolean write) {
        AdapterConfig.QueryConfig q = new AdapterConfig.QueryConfig();
        q.sql = sql;
        q.write = write;
        return q;
    }

    private FakeServletSupport.FakeResponse invoke(String method, String queryString, String body,
                                                     String version) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest(method, queryString, body);
        req.header("X-JA-Version", version);
        if (body != null) {
            req.contentType("application/json; charset=UTF-8");
        }
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.service(req, resp);
        return resp;
    }

    @Test
    void v2ReadBorrowsAndReturnsPooledConnection() throws Exception {
        FakeServletSupport.FakeResponse resp = invoke("GET",
                "ja_type=getDBFunc&ja_name=getUser&ja_param[]=1", null, "2");
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(1, body.get("code").asInt());
        assertEquals(1, pool.borrowed());
        assertEquals(1, pool.returned());
    }

    @Test
    void v2WriteBorrowsAndReturnsPooledConnection() throws Exception {
        FakeServletSupport.FakeResponse resp = invoke("POST", null,
                "{\"ja_type\":\"setDBFunc\",\"ja_name\":\"insertUser\",\"ja_param\":[\"eve\",99]}", "2");
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(1, body.get("code").asInt());
        assertEquals(1, body.get("data").get("affected").asInt());
        assertEquals(1, pool.borrowed());
        assertEquals(1, pool.returned());
    }

    @Test
    void v3ReadAndWriteBorrowAndReturnPooledConnections() throws Exception {
        FakeServletSupport.FakeResponse read = invoke("GET",
                "name=v3GetUser&params=%7B%22id%22%3A2%7D", null, "3");
        JsonNode readBody = MAPPER.readTree(read.body());
        assertEquals("bob", readBody.get("data").get(0).path("NAME").asText(
                readBody.get("data").get(0).path("name").asText()));

        FakeServletSupport.FakeResponse write = invoke("POST", null,
                "{\"name\":\"v3InsertUser\",\"params\":{\"name\":\"eve\",\"age\":99}}", "3");
        JsonNode writeBody = MAPPER.readTree(write.body());
        assertEquals(1, writeBody.get("affected").asInt());
        assertTrue(writeBody.has("insertId"));

        assertEquals(2, pool.borrowed());
        assertEquals(2, pool.returned());
    }

    @Test
    void failingDataSourceSurfacesAsServerError() {
        ConnectionSources.registerForTest("jdbc/AppPool", new FakeDataSource(URL, "sa", "") {
            @Override
            public Connection getConnection() throws SQLException {
                throw new SQLException("pool exhausted");
            }
        });
        try {
            AdapterConfig.HostConfig host = new AdapterConfig.HostConfig();
            host.jndiDataSource = "jdbc/AppPool";
            ConnectionSources.open(host);
            throw new AssertionError("expected SQLException");
        } catch (SQLException e) {
            assertEquals("pool exhausted", e.getMessage());
        } catch (Exception e) {
            throw new AssertionError(e);
        }
    }

    /** Hands out real H2 connections and counts borrows/returns. */
    static class FakeDataSource implements DataSource {
        private final String url;
        private final String user;
        private final String password;
        private final AtomicInteger borrowed = new AtomicInteger();
        private final AtomicInteger returned = new AtomicInteger();

        FakeDataSource(String url, String user, String password) {
            this.url = url;
            this.user = user;
            this.password = password;
        }

        int borrowed() {
            return borrowed.get();
        }

        int returned() {
            return returned.get();
        }

        @Override
        public Connection getConnection() throws SQLException {
            borrowed.incrementAndGet();
            Connection real = DriverManager.getConnection(url, user, password);
            return (Connection) Proxy.newProxyInstance(FakeDataSource.class.getClassLoader(),
                    new Class<?>[]{Connection.class}, (proxy, method, args) -> {
                        if ("close".equals(method.getName())) {
                            returned.incrementAndGet();
                            real.close();
                            return null;
                        }
                        if ("isClosed".equals(method.getName())) {
                            return real.isClosed();
                        }
                        try {
                            return method.invoke(real, args);
                        } catch (java.lang.reflect.InvocationTargetException e) {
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
}

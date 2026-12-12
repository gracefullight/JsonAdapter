package com.jsonadapter;

import javax.naming.InitialContext;
import javax.naming.NamingException;
import javax.sql.DataSource;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Opens JDBC connections for host configurations.
 *
 * <p>When a host sets {@code jndiDataSource}, the connection comes from the
 * container-managed pool bound under that JNDI name. A name without a
 * {@code java:} prefix is resolved under the standard {@code java:comp/env/}
 * prefix. Each name is looked up once and cached, so requests do not pay a
 * JNDI lookup per call; the caller returns the connection with
 * {@code close()}, which puts it back in the pool. Hosts without it keep the
 * existing per-request {@link DriverManager} behaviour from
 * {@code dsn}/{@code user}/{@code password} unchanged.
 */
final class ConnectionSources {

    private static final Map<String, DataSource> POOLS = new ConcurrentHashMap<>();

    private ConnectionSources() {
    }

    /** Test seam: registers (or, with {@code null}, removes) a fake pool under a configured name. */
    static void registerForTest(String name, DataSource dataSource) {
        if (dataSource == null) {
            POOLS.remove(name);
        } else {
            POOLS.put(name, dataSource);
        }
    }

    static void clearCacheForTest() {
        POOLS.clear();
    }

    static Connection open(AdapterConfig.HostConfig host) throws SQLException {
        if (host.jndiDataSource != null && !host.jndiDataSource.isBlank()) {
            return poolFor(host.jndiDataSource.trim()).getConnection();
        }
        if (host.dsn == null || host.dsn.isBlank()) {
            throw new JaException("server error", "host dsn is missing", 500);
        }
        try {
            if (host.user == null) {
                return DriverManager.getConnection(host.dsn);
            }
            return DriverManager.getConnection(host.dsn, host.user, host.password);
        } catch (SQLException e) {
            throw new JaException("server error",
                    "database connection failed: " + e.getMessage(), 500);
        }
    }

    private static DataSource poolFor(String name) {
        DataSource cached = POOLS.get(name);
        if (cached != null) {
            return cached;
        }
        String lookupName = name.startsWith("java:") ? name : "java:comp/env/" + name;
        try {
            Object resource = new InitialContext().lookup(lookupName);
            if (!(resource instanceof DataSource dataSource)) {
                throw new JaException("server error",
                        "JNDI name " + name + " is not a DataSource", 500);
            }
            DataSource raced = POOLS.putIfAbsent(name, dataSource);
            return raced != null ? raced : dataSource;
        } catch (NamingException e) {
            throw new JaException("server error",
                    "database pool lookup failed for " + name + ": " + e.getMessage(), 500);
        }
    }
}

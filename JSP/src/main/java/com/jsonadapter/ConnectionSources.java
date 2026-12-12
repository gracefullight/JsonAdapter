package com.jsonadapter;

import javax.naming.InitialContext;
import javax.naming.NamingException;
import javax.sql.DataSource;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;

/**
 * Opens JDBC connections for host configurations.
 *
 * <p>When a host sets {@code jndiDataSource}, the connection comes from the
 * container-managed pool bound under that JNDI name ({@code java:/comp/env/}
 * prefix optional) and the caller returns it with {@code close()}, which
 * puts it back in the pool. Hosts without it keep the existing per-request
 * {@link DriverManager} behaviour from {@code dsn}/{@code user}/{@code password}
 * unchanged.
 */
final class ConnectionSources {

    private ConnectionSources() {
    }

    // Test seam: when set, hosts naming this DataSource take connections from
    // it instead of JNDI. Production code never sets it.
    static volatile javax.sql.DataSource testDataSource;

    static Connection open(AdapterConfig.HostConfig host) throws SQLException {
        if (host.jndiDataSource != null && !host.jndiDataSource.isBlank() && testDataSource != null) {
            return testDataSource.getConnection();
        }
        if (host.jndiDataSource != null && !host.jndiDataSource.isBlank()) {
            String name = host.jndiDataSource.trim();
            try {
                Object resource = new InitialContext().lookup(name.startsWith("java:")
                        ? name
                        : "java:/comp/env/" + name);
                if (!(resource instanceof DataSource dataSource)) {
                    throw new JaException("server error",
                            "JNDI name " + name + " is not a DataSource", 500);
                }
                return dataSource.getConnection();
            } catch (NamingException e) {
                throw new JaException("server error",
                        "database pool lookup failed for " + name + ": " + e.getMessage(), 500);
            }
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
}

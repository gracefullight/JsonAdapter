package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;

/**
 * Upload tracking shared by {@link V3Engine} (claims) and {@link UploadHandler}
 * (recording and the sweep), contract B.9: the single reading of the tracking
 * configuration, so the request paths and the configuration check cannot
 * drift.
 */
final class UploadTracking {

    private UploadTracking() {
    }

    /** True when tracking is configured (a connection and a table are named). */
    static boolean configured(AdapterConfig config) {
        return config.uploadTrackingConnection != null && !config.uploadTrackingConnection.isBlank()
                && config.uploadTrackingTable != null && !config.uploadTrackingTable.isBlank();
    }

    /**
     * The configured tracking table, validated (contract B.9.1): a name that
     * is not a plain or schema-qualified identifier is a configuration error
     * (500), like the idempotency table. Callers gate on {@link #configured}
     * first.
     */
    static String table(AdapterConfig config) {
        String table = config.uploadTrackingTable;
        if (!V3ConfigCheck.idempotencyTableValid(table)) {
            throw JaException.v3(500, "server_error", "Server error",
                    "configured uploads tracking table name is not a valid identifier");
        }
        return table;
    }

    /** The time-to-live in hours, falling back to the 24-hour default when unset or non-positive (the check reports it). */
    static double ttlHours(AdapterConfig config) {
        return config.uploadTrackingTtlHours > 0 ? config.uploadTrackingTtlHours : 24;
    }

    /**
     * The tracking table for a write on {@code connection} (contract B.9.2):
     * no tracking configured, or tracking on another connection, refuses the
     * claim with 400 bad_request before anything runs.
     */
    static String tableFor(AdapterConfig config, String connection) {
        if (!configured(config) || !config.uploadTrackingConnection.equals(connection)) {
            throw JaException.v3(400, "bad_request", "Bad request",
                    "uploads sent but upload tracking is not configured for this connection");
        }
        return table(config);
    }

    /**
     * The {@code uploads} field of a v3 write/batch body (contract B.9.2): 1
     * to 50 non-empty string paths, duplicates collapsed (claiming the same
     * path twice in one request is one claim). An explicit null is treated
     * as absent; any other shape is 400 bad_request before anything runs.
     * Returns null when the field is absent or null.
     */
    static List<String> parseClaim(JsonNode node) {
        if (node == null || node.isNull() || node.isMissingNode()) {
            return null;
        }
        if (!node.isArray() || node.isEmpty() || node.size() > 50) {
            throw JaException.v3(400, "bad_request", "Bad request", "uploads must hold 1 to 50 paths");
        }
        List<String> paths = new ArrayList<>();
        for (JsonNode item : node) {
            if (!item.isTextual() || item.asText().isEmpty()) {
                throw JaException.v3(400, "bad_request", "Bad request", "uploads entries must be non-empty strings");
            }
            String path = item.asText();
            if (!paths.contains(path)) {
                paths.add(path);
            }
        }
        return paths;
    }

    /**
     * Marks the named rows claimed inside the caller's transaction (contract
     * B.9.2). One UPDATE over the deduplicated paths must affect exactly as
     * many rows as there are paths: an unknown or already-claimed path
     * affects fewer, so the caller rolls back and answers 409
     * upload_unclaimed. A database error answers 500 server_error.
     */
    static void claimUploads(Connection conn, String table, List<String> paths) throws SQLException {
        StringBuilder sql = new StringBuilder("UPDATE " + table
                + " SET claimed = TRUE WHERE claimed = FALSE AND path IN (");
        for (int i = 0; i < paths.size(); i++) {
            if (i > 0) {
                sql.append(", ");
            }
            sql.append("?");
        }
        sql.append(")");
        int affected;
        try (PreparedStatement stmt = conn.prepareStatement(sql.toString())) {
            for (int i = 0; i < paths.size(); i++) {
                stmt.setString(i + 1, paths.get(i));
            }
            affected = stmt.executeUpdate();
        }
        if (affected != paths.size()) {
            throw JaException.v3(409, "upload_unclaimed", "Upload not claimable",
                    "an uploads path is unknown or already claimed");
        }
    }
}

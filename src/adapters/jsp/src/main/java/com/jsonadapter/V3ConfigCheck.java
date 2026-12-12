package com.jsonadapter;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The v3 configuration check (docs/backend-contract.md Part B, "configuration
 * check"): validates every v3 query definition ahead of requests and returns
 * the complete list of problems — one plain sentence per problem, prefixed
 * with the query name — instead of reporting the first failure at request
 * time. The request path is unchanged: {@link V3Engine} keeps refusing the
 * same broken query with the same 500; this routine only reports the same
 * problems earlier (logged in servlet init, never fatal).
 *
 * The helpers here are the single reading of the placeholder tokens, the
 * column identifier pattern and the idempotency table identifier pattern;
 * V3Engine calls them too, so the two cannot drift.
 *
 * JSP numbers its bindings positionally (?), so the engine-generated
 * ja_f/ja_limit/ja_offset/ja_a names never overwrite a binding here the way
 * they could in the named-binding adapters; the collision rule is still
 * reported, because the contract applies it in every adapter (and a name
 * like ja_limit is reserved for the paging bindings in the shared rules).
 */
public final class V3ConfigCheck {
    /** The filter column identifier the engine enforces (contract B.5). */
    static final Pattern COLUMN_PATTERN = Pattern.compile("^[A-Za-z_][A-Za-z0-9_.]*$");

    /** The configured idempotency table name (contract B.2.4): a plain or schema-qualified identifier. */
    static final Pattern IDENTIFIER_PATTERN = Pattern.compile("^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)*$");

    private static final Pattern PLACEHOLDER_PATTERN = Pattern.compile("(?<!:):([A-Za-z_][A-Za-z0-9_]*)");
    private static final Pattern JA_F_PATTERN = Pattern.compile("^ja_f\\d+([ab]|_\\d+)?$");
    private static final Pattern JA_A_PATTERN = Pattern.compile("^ja_a\\d+_\\d+$");
    private static final Pattern JA_K_PATTERN = Pattern.compile("^ja_k\\d+_\\d+$");

    private V3ConfigCheck() {
    }

    /** The distinct :name placeholder names of a statement, in first-use order, without the colon. A :: cast is not a placeholder. */
    static List<String> sqlPlaceholders(String sql) {
        Set<String> names = new LinkedHashSet<>();
        if (sql == null) {
            return new ArrayList<>();
        }
        Matcher matcher = PLACEHOLDER_PATTERN.matcher(sql);
        while (matcher.find()) {
            names.add(matcher.group(1));
        }
        return new ArrayList<>(names);
    }

    /** True when a configured idempotency table name is a valid identifier (contract B.2.4). */
    static boolean idempotencyTableValid(String table) {
        return table != null && IDENTIFIER_PATTERN.matcher(table).matches();
    }

    /** True when a filter column name matches the identifier pattern the engine enforces. */
    static boolean columnValid(String column) {
        return column != null && COLUMN_PATTERN.matcher(column).matches();
    }

    /** Counts the {filters} markers of a statement. */
    static int countMarkers(String sql) {
        return countOccurrences(sql == null ? "" : sql, "{filters}");
    }

    private static int countOccurrences(String haystack, String needle) {
        int count = 0;
        int idx = 0;
        while ((idx = haystack.indexOf(needle, idx)) >= 0) {
            count++;
            idx += needle.length();
        }
        return count;
    }

    /**
     * True when a declared parameter name collides with a name the engines
     * generate: the filter bindings (ja_f0, ja_f1, …, plus their
     * BETWEEN/IN splits ja_f0a/ja_f0b/ja_f0_0), the paging bindings
     * (ja_limit, ja_offset) and the array-expansion bindings (ja_a1_0, …).
     */
    static boolean paramNameReserved(String name) {
        if (name == null) {
            return false;
        }
        if ("ja_limit".equals(name) || "ja_offset".equals(name)) {
            return true;
        }
        return JA_F_PATTERN.matcher(name).matches() || JA_A_PATTERN.matcher(name).matches()
                || JA_K_PATTERN.matcher(name).matches();
    }

    /**
     * The complete list of v3 configuration problems: one plain sentence
     * each, prefixed with the query name ({@code name: sentence}); connection
     * problems name the connection instead ({@code connection name: …}); the
     * paging dialect problem carries no prefix. An empty list means the
     * configuration is valid.
     */
    public static List<String> check(AdapterConfig config) {
        List<String> problems = new ArrayList<>();
        if (config == null) {
            return problems;
        }

        // The shared query manifest (contract B.3.2): a missing or
        // unparsable manifest is reported (inline queries are still checked
        // and still serve); a name declared in both places is reported
        // once per such name. Manifest queries were merged into the hosts
        // at load time, so the per-query loop below checks them with the
        // same rules as inline ones; a duplicate keeps its inline
        // definition there (reported here, so it is not double-reported).
        if (config.manifestBroken) {
            problems.add("the configured query manifest (" + config.queryManifest + ") could not be read or parsed.");
        }
        for (String name : config.manifestDuplicates) {
            problems.add(name + ": the query is declared both inline and in the query manifest.");
        }

        // A configured idempotency table name must be a plain or
        // schema-qualified identifier (the rule idempotencyTableFor applies
        // at request time); an unset one is fine (keyed writes then refuse
        // 400).
        for (var entry : config.hosts.entrySet()) {
            String table = entry.getValue() == null ? null : entry.getValue().idempotencyTable;
            if (table != null && !table.isBlank() && !idempotencyTableValid(table)) {
                problems.add("connection " + entry.getKey()
                        + ": the configured idempotency table name is not a valid identifier.");
            }
        }

        // Upload tracking (contract B.9.1): the configured table name must
        // be a plain or schema-qualified identifier (the rule the upload
        // recorder and the claim path apply at request time), its
        // connection must exist, and ttl_hours must be positive when the
        // block is present. Unset tracking is fine.
        if (UploadTracking.configured(config)) {
            if (!idempotencyTableValid(config.uploadTrackingTable)) {
                problems.add("the configured uploads tracking table name is not a valid identifier.");
            }
            if (!config.hosts.containsKey(config.uploadTrackingConnection)) {
                problems.add("the uploads tracking connection it names does not exist.");
            }
            if (!(config.uploadTrackingTtlHours > 0)) {
                problems.add("the configured uploads tracking ttl_hours must be a positive number.");
            }
        }

        // Query time limits (contract B.3.1): the adapter-wide default and
        // every per-query timeout must be positive integers in whole
        // seconds when set (the 0 sentinel marks a present-but-invalid
        // value). Unset means no limit.
        if (config.queryTimeout != null && config.queryTimeout <= 0) {
            problems.add("the configured default query timeout (queryTimeout) must be a positive integer in whole seconds.");
        }

        // JSP pages with LIMIT/OFFSET only and has no paging dialect setting;
        // the rule is still written out for adapters that carry one (.NET
        // Paging.Dialect, Classic ASP paging.dialect) — see the other
        // adapters' checkers. Nothing to report here.

        for (AdapterConfig.HostConfig host : config.hosts.values()) {
            if (host == null) {
                continue;
            }
            for (var entry : host.queries.entrySet()) {
                String name = entry.getKey();
                AdapterConfig.QueryConfig query = entry.getValue();
                if (query == null || !query.isV3()) {
                    continue;
                }
                // A duplicate (contract B.3.2) was already reported above
                // with its inline definition kept here; checking it again
                // would double-report the same name.
                if (config.manifestDuplicates.contains(name)) {
                    continue;
                }
                checkQuery(config, name, query, problems);
            }
        }
        return problems;
    }

    private static void checkQuery(AdapterConfig config, String name,
                                   AdapterConfig.QueryConfig query, List<String> problems) {
        boolean read = query.isV3Read();
        boolean write = query.isV3Write();
        if (!read && !write) {
            problems.add(name + ": kind must be read or write.");
        }
        if (query.timeout != null && query.timeout <= 0) {
            problems.add(name + ": timeout must be a positive integer in whole seconds.");
        }
        String sql = query.sql == null ? "" : query.sql;
        boolean hasSql = !sql.isBlank();
        if (!hasSql) {
            problems.add(name + ": sql is missing or empty.");
        }
        // The connection the query names (blank means defaultHost, exactly as
        // connectionFor resolves it at request time) must exist.
        String connectionName = query.connection == null || query.connection.isBlank()
                ? config.defaultHost : query.connection;
        if (connectionName == null || connectionName.isBlank() || !config.hosts.containsKey(connectionName)) {
            problems.add(name + ": the connection it names does not exist.");
        }

        List<String> declared = query.params == null ? List.of() : query.params;
        List<String> serverDeclared = query.serverParams == null ? List.of() : query.serverParams;
        List<String> arrayDeclared = query.arrayParams == null ? List.of() : query.arrayParams;
        for (String serverName : serverDeclared) {
            if (serverName != null && declared.contains(serverName)) {
                problems.add(name + ": server parameter " + serverName
                        + " is also declared as a client parameter.");
            }
        }
        for (String arrayName : arrayDeclared) {
            if (arrayName == null) {
                continue;
            }
            if (!declared.contains(arrayName)) {
                problems.add(name + ": array parameter " + arrayName
                        + " is not a declared client parameter.");
            } else if (serverDeclared.contains(arrayName)) {
                problems.add(name + ": array parameter " + arrayName
                        + " is also declared as a server parameter.");
            }
        }
        for (String parameter : concat(declared, serverDeclared)) {
            if (parameter != null && paramNameReserved(parameter)) {
                problems.add(name + ": parameter " + parameter
                        + " collides with a name the engine generates.");
            }
        }

        List<String> filters = query.filters == null ? List.of() : query.filters;
        int markerCount = hasSql ? countMarkers(sql) : 0;
        if (write && markerCount > 0) {
            problems.add(name + ": a write query must not contain a {filters} marker.");
        }
        if (read) {
            if (!filters.isEmpty() && markerCount != 1) {
                problems.add(name + ": a read that lists filter columns must contain exactly one {filters} marker.");
            }
            if (markerCount > 0 && filters.isEmpty()) {
                problems.add(name + ": a read with a {filters} marker must list at least one filter column.");
            }
        }
        for (String column : filters) {
            if (!columnValid(column)) {
                problems.add(name + ": filter column " + column + " is not a valid identifier.");
            }
        }
        for (String problem : keysetProblems(query)) {
            problems.add(name + ": " + problem);
        }

        if (hasSql) {
            List<String> placeholders = sqlPlaceholders(sql);
            for (String placeholder : placeholders) {
                if (!declared.contains(placeholder) && !serverDeclared.contains(placeholder)) {
                    problems.add(name + ": placeholder :" + placeholder + " is not declared.");
                }
            }
            for (String parameter : concat(declared, serverDeclared)) {
                if (parameter != null && !placeholders.contains(parameter)) {
                    problems.add(name + ": declared parameter " + parameter + " is not used in the sql.");
                }
            }
        }
    }

    /**
     * The configuration problems of one query's keyset declaration (contract
     * B.3/B.6): a read-only declaration of 1 to 3 columns, each matching the
     * filter column identifier, none repeated, order asc|desc. The columns
     * must be NOT NULL and together identify a row uniquely (end with a
     * unique key) — a schema requirement documented wherever a keyset is
     * declared. V3Engine.keysetColumns applies the same rules at request
     * time, so the two cannot drift.
     */
    static List<String> keysetProblems(AdapterConfig.QueryConfig query) {
        List<String> problems = new ArrayList<>();
        if (!query.hasKeyset) {
            return problems;
        }
        if (query.isV3Write()) {
            problems.add("a write query must not declare a keyset.");
            return problems;
        }
        if (query.keyset.size() < 1 || query.keyset.size() > 3) {
            problems.add("the keyset must declare 1 to 3 columns.");
            return problems;
        }
        java.util.Set<String> seen = new java.util.HashSet<>();
        for (AdapterConfig.KeysetColumn entry : query.keyset) {
            if (!columnValid(entry.column)) {
                problems.add("a keyset column is not a valid identifier.");
                continue;
            }
            if (!seen.add(entry.column)) {
                problems.add("keyset column " + entry.column + " is repeated.");
            }
            if (!"asc".equals(entry.order) && !"desc".equals(entry.order)) {
                problems.add("keyset column " + entry.column + " must declare order asc or desc.");
            }
        }
        return problems;
    }

    private static List<String> concat(List<String> first, List<String> second) {
        List<String> all = new ArrayList<>(first);
        all.addAll(second);
        return all;
    }
}

package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;

public final class QueryEngine {
    private static final Pattern COLUMN_PATTERN = Pattern.compile("^[A-Za-z_][A-Za-z0-9_.]*$");
    private static final Set<String> ALLOWED_TYPES = Set.of("getDBFunc", "getDBCust", "setDBFunc");
    private static final Map<String, String> SIGN_OPERATORS = Map.ofEntries(
            Map.entry("eq", "="),
            Map.entry("ne", "<>"),
            Map.entry("lt", "<"),
            Map.entry("le", "<="),
            Map.entry("gt", ">"),
            Map.entry("ge", ">="),
            Map.entry("like", "LIKE"),
            Map.entry("in", "IN"),
            Map.entry("i", "IN"),
            Map.entry("notin", "NOT IN"),
            Map.entry("ni", "NOT IN"),
            Map.entry("btw", "BETWEEN"),
            Map.entry("between", "BETWEEN")
    );
    private static final int MAX_PAGE = 10000;

    private final AdapterConfig config;
    private final JsonAdapterAuth auth;

    public QueryEngine(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.auth = auth;
    }

    public Map<String, Object> handle(String method, Map<String, Object> payload, HttpServletRequest request) {
        String upperMethod = method == null ? "" : method.toUpperCase(Locale.ROOT);
        if (!Set.of("GET", "POST", "PUT", "DELETE").contains(upperMethod)) {
            throw new JaException("method not allowed", "method " + upperMethod, 405);
        }

        Object typeObj = payload.get("ja_type");
        if (!(typeObj instanceof String) || !ALLOWED_TYPES.contains(typeObj)) {
            throw new JaException("bad request", "ja_type " + String.valueOf(typeObj));
        }
        String type = (String) typeObj;
        boolean isWrite = "setDBFunc".equals(type) && !"GET".equals(upperMethod);

        if (config.authHookClass != null && !config.authHookClass.isBlank()) {
            if (auth == null) {
                throw new JaException("unauthorized", "auth hook could not be loaded");
            }
            Map<String, Object> context = new LinkedHashMap<>();
            context.put("method", upperMethod);
            context.put("isWrite", isWrite);
            context.put("is_write", isWrite);
            context.put("server", Map.of());
            context.put("headers", extractHeaders(request));
            boolean allowed;
            try {
                allowed = auth.allow(context, request);
            } catch (RuntimeException e) {
                throw new JaException("unauthorized", "auth hook threw: " + e.getMessage());
            }
            if (!allowed) {
                throw new JaException("unauthorized", "auth hook denied " + upperMethod + " " + type);
            }
        } else if (isWrite) {
            throw new JaException("unauthorized", "auth hook is not configured; writes are refused");
        }

        String hostKey = asString(payload.get("ja_host"));
        if (hostKey.isBlank()) {
            hostKey = config.defaultHost == null ? "" : config.defaultHost;
        }
        AdapterConfig.HostConfig host = config.hosts.get(hostKey);
        if (hostKey.isBlank() || host == null) {
            throw new JaException("unknown host", "ja_host " + String.valueOf(payload.get("ja_host")));
        }

        String name = asString(payload.get("ja_name"));
        if (name.isBlank()) {
            throw new JaException("unknown query", "ja_name missing");
        }
        AdapterConfig.QueryConfig queryDef = host.queries.get(name);
        if (queryDef == null || queryDef.sql == null || queryDef.sql.isBlank()) {
            throw new JaException("unknown query", "ja_name " + name + " on host " + hostKey);
        }

        checkMethodType(upperMethod, type, queryDef, name);

        String sql = rtrimSemicolon(queryDef.sql);
        List<Map<String, Object>> filters = normalizeFilters(payload.get("ja_filter"));
        int markerCount = countOccurrences(sql, "{filters}");
        if (markerCount > 1) {
            throw new JaException("server error", "query " + name + " has more than one {filters} marker", 500);
        }
        if (!filters.isEmpty() && markerCount == 0) {
            throw new JaException("invalid filter", "query " + name + " does not accept filters");
        }

        FilterBuild built = buildFilters(queryDef, filters);
        List<Object> params = normalizeParams(payload.get("ja_param"));
        List<Object> bindings = mergeBindings(queryDef.sql, params, built.values);
        String finalSql = sql.replace("{filters}", built.fragment);

        try (Connection conn = openConnection(host)) {
            if (isWrite) {
                return runWrite(conn, finalSql, bindings);
            }
            if ("GET".equals(upperMethod) && pagingRequested(payload.get("ja_paging"))) {
                return runPaged(conn, payload, finalSql, bindings);
            }
            return runRead(conn, finalSql, bindings);
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw new JaException("server error", "sql error: " + e.getMessage(), 500);
        }
    }

    private Map<String, Object> runRead(Connection conn, String sql, List<Object> bindings) throws SQLException {
        try (PreparedStatement stmt = prepare(conn, sql, bindings)) {
            bind(stmt, bindings);
            try (ResultSet rs = stmt.executeQuery()) {
                List<Map<String, Object>> rows = readRows(rs);
                Map<String, Object> out = new LinkedHashMap<>();
                out.put("code", 1);
                out.put("data", rows);
                return out;
            }
        }
    }

    private Map<String, Object> runWrite(Connection conn, String sql, List<Object> bindings) throws SQLException {
        try (PreparedStatement stmt = prepare(conn, sql, bindings, true)) {
            bind(stmt, bindings);
            int affected = stmt.executeUpdate();
            Map<String, Object> data = new LinkedHashMap<>();
            data.put("affected", affected);
            try (ResultSet keys = stmt.getGeneratedKeys()) {
                if (keys != null && keys.next()) {
                    Object id = keys.getObject(1);
                    if (id != null) {
                        String s = String.valueOf(id);
                        if (!s.isBlank() && !"0".equals(s)) {
                            data.put("insert_id", s);
                        }
                    }
                }
            } catch (SQLException ignored) {
                // driver may not support generated keys
            }
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("code", 1);
            out.put("data", data);
            return out;
        }
    }

    private Map<String, Object> runPaged(Connection conn, Map<String, Object> payload, String sql, List<Object> bindings) throws SQLException {
        int defaultSize = Math.max(1, config.pagingDefaultSize);
        int maxSize = Math.max(1, config.pagingMaxSize);
        int page = 1;
        int size = defaultSize;
        Object requested = payload.get("ja_paging");
        if (requested instanceof Map<?, ?> reqMap) {
            size = intParam(reqMap.get("size"), defaultSize);
            page = intParam(reqMap.get("page"), 1);
        }
        size = Math.max(1, Math.min(size, maxSize));
        page = Math.max(1, Math.min(page, MAX_PAGE));
        int offset = (page - 1) * size;

        String countSql = "SELECT COUNT(*) FROM (" + sql + ") AS ja_count";
        long total;
        try (PreparedStatement stmt = prepare(conn, countSql, bindings)) {
            bind(stmt, bindings);
            try (ResultSet rs = stmt.executeQuery()) {
                rs.next();
                total = rs.getLong(1);
            }
        }

        String pageSql = "SELECT * FROM (" + sql + ") AS ja_page LIMIT ? OFFSET ?";
        List<Object> pageBindings = new ArrayList<>(bindings);
        pageBindings.add(size);
        pageBindings.add(offset);
        List<Map<String, Object>> rows;
        try (PreparedStatement stmt = prepare(conn, pageSql, pageBindings)) {
            bind(stmt, pageBindings);
            try (ResultSet rs = stmt.executeQuery()) {
                rows = readRows(rs);
            }
        }

        Map<String, Object> pageInfo = new LinkedHashMap<>();
        pageInfo.put("page", page);
        pageInfo.put("size", size);
        pageInfo.put("total", total);
        pageInfo.put("total_pages", (int) Math.ceil((double) total / (double) size));

        Map<String, Object> out = new LinkedHashMap<>();
        out.put("code", 1);
        out.put("data", rows);
        out.put("page", pageInfo);
        return out;
    }

    private static List<Map<String, Object>> readRows(ResultSet rs) throws SQLException {
        List<Map<String, Object>> rows = new ArrayList<>();
        ResultSetMetaData meta = rs.getMetaData();
        int cols = meta.getColumnCount();
        while (rs.next()) {
            Map<String, Object> row = new LinkedHashMap<>();
            for (int i = 1; i <= cols; i++) {
                String label = meta.getColumnLabel(i);
                row.put(label, rs.getObject(i));
            }
            rows.add(row);
        }
        return rows;
    }

    private static void checkMethodType(String method, String type, AdapterConfig.QueryConfig queryDef, String name) {
        if ("GET".equals(method)) {
            if ("setDBFunc".equals(type) || queryDef.write) {
                throw new JaException("query type not allowed", "GET cannot run " + type + " query " + name);
            }
            if ("getDBCust".equals(type) && !queryDef.custom) {
                throw new JaException("query type not allowed", "getDBCust refused for " + name);
            }
            return;
        }
        if (!"setDBFunc".equals(type)) {
            throw new JaException("query type not allowed", method + " needs setDBFunc, got " + type);
        }
        if (!queryDef.write) {
            throw new JaException("query type not allowed", "query " + name + " is not marked as a write");
        }
    }

    private static final class FilterBuild {
        final String fragment;
        final List<Object> values;

        FilterBuild(String fragment, List<Object> values) {
            this.fragment = fragment;
            this.values = values;
        }
    }

    private FilterBuild buildFilters(AdapterConfig.QueryConfig queryDef, List<Map<String, Object>> filters) {
        List<String> parts = new ArrayList<>();
        List<Object> values = new ArrayList<>();
        List<String> allowed = queryDef.filters == null ? List.of() : queryDef.filters;

        for (Map<String, Object> filter : filters) {
            String column = asString(filter.get("column"));
            String signRaw = asString(filter.get("sign"));
            Object value = filter.containsKey("value") ? filter.get("value") : "";
            String format = asString(filter.get("format"));

            if (column.isBlank() || signRaw.isBlank()) {
                throw new JaException("invalid filter", "column or sign missing");
            }
            if (!allowed.contains(column) || !COLUMN_PATTERN.matcher(column).matches()) {
                throw new JaException("invalid filter", "column " + column + " not allowed");
            }
            String operator = SIGN_OPERATORS.get(signRaw.toLowerCase(Locale.ROOT));
            if (operator == null) {
                throw new JaException("invalid filter", "sign " + signRaw + " not allowed");
            }

            List<Object> filterValues;
            if ("BETWEEN".equals(operator)) {
                if (!(value instanceof List<?> list) || list.size() != 2) {
                    throw new JaException("invalid filter", "BETWEEN needs exactly 2 values");
                }
                filterValues = scalarList(list);
            } else if ("IN".equals(operator) || "NOT IN".equals(operator)) {
                if (!(value instanceof List<?> list) || list.isEmpty() || list.size() > Math.max(1, config.filtersMaxInValues)) {
                    throw new JaException("invalid filter", "IN list must hold 1 to " + Math.max(1, config.filtersMaxInValues) + " values");
                }
                filterValues = scalarList(list);
            } else {
                if (value instanceof List || value instanceof Map) {
                    throw new JaException("invalid filter", "value must be scalar");
                }
                filterValues = new ArrayList<>();
                filterValues.add(value);
            }

            filterValues = formatValues(filterValues, format);

            if ("BETWEEN".equals(operator)) {
                parts.add(column + " BETWEEN ? AND ?");
            } else if ("IN".equals(operator) || "NOT IN".equals(operator)) {
                parts.add(column + " " + operator + " (" + placeholders(filterValues.size()) + ")");
            } else {
                parts.add(column + " " + operator + " ?");
            }
            values.addAll(filterValues);
        }

        return new FilterBuild(parts.isEmpty() ? "1 = 1" : String.join(" AND ", parts), values);
    }

    private static List<Object> scalarList(List<?> values) {
        List<Object> out = new ArrayList<>();
        for (Object v : values) {
            if (v instanceof Map || v instanceof List) {
                throw new JaException("invalid filter", "filter values must be scalar");
            }
            out.add(v);
        }
        return out;
    }

    private static List<Object> formatValues(List<Object> values, String format) {
        if (!"DATE".equalsIgnoreCase(format)) {
            return values;
        }
        List<Object> out = new ArrayList<>();
        for (Object v : values) {
            if (v instanceof String s) {
                out.add(normalizeDate(s));
            } else {
                out.add(v);
            }
        }
        return out;
    }

    private static Object normalizeDate(String value) {
        try {
            return LocalDate.parse(value).toString();
        } catch (DateTimeParseException ignored) {
            // try offset datetime
        }
        try {
            return OffsetDateTime.parse(value).toLocalDate().toString();
        } catch (DateTimeParseException ignored) {
            return value;
        }
    }

    private static String placeholders(int count) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < count; i++) {
            if (i > 0) sb.append(", ");
            sb.append('?');
        }
        return sb.toString();
    }

    private static List<Object> normalizeParams(Object raw) {
        if (raw == null) {
            return new ArrayList<>();
        }
        if (!(raw instanceof List<?> list)) {
            throw new JaException("invalid parameter", "ja_param must be an array");
        }
        List<Object> out = new ArrayList<>();
        for (Object item : list) {
            if (item == null || item instanceof String || item instanceof Number || item instanceof Boolean) {
                out.add(item);
                continue;
            }
            if (item instanceof Map<?, ?> map) {
                for (Object v : map.values()) {
                    if (v instanceof Map || v instanceof List) {
                        throw new JaException("invalid parameter", "ja_param is nested too deep");
                    }
                    out.add(v);
                }
                continue;
            }
            if (item instanceof List) {
                throw new JaException("invalid parameter", "ja_param is nested too deep");
            }
            throw new JaException("invalid parameter", "ja_param element is not scalar or a flat object");
        }
        return out;
    }

    @SuppressWarnings("unchecked")
    private static List<Map<String, Object>> normalizeFilters(Object raw) {
        if (raw == null) {
            return new ArrayList<>();
        }
        if (!(raw instanceof List<?> list)) {
            throw new JaException("invalid filter", "ja_filter must be an array");
        }
        List<Map<String, Object>> out = new ArrayList<>();
        for (Object item : list) {
            if (!(item instanceof Map<?, ?> map)) {
                throw new JaException("invalid filter", "filter entry is not an object");
            }
            Map<String, Object> normalized = new LinkedHashMap<>();
            for (Map.Entry<?, ?> e : map.entrySet()) {
                normalized.put(String.valueOf(e.getKey()), e.getValue());
            }
            out.add(normalized);
        }
        return out;
    }

    private static List<Object> mergeBindings(String originalSql, List<Object> params, List<Object> filterValues) {
        int markerPos = originalSql.indexOf("{filters}");
        int before = countChar(originalSql, '?', markerPos < 0 ? 0 : markerPos);
        List<Object> merged = new ArrayList<>();
        for (int i = 0; i < Math.min(before, params.size()); i++) merged.add(params.get(i));
        merged.addAll(filterValues);
        for (int i = before; i < params.size(); i++) merged.add(params.get(i));
        return merged;
    }

    private static int countChar(String s, char c, int limit) {
        int count = 0;
        int max = Math.min(limit, s.length());
        for (int i = 0; i < max; i++) {
            if (s.charAt(i) == c) count++;
        }
        return count;
    }

    private static PreparedStatement prepare(Connection conn, String sql, List<Object> bindings) throws SQLException {
        return prepare(conn, sql, bindings, false);
    }

    private static PreparedStatement prepare(Connection conn, String sql, List<Object> bindings, boolean generatedKeys) throws SQLException {
        int placeholders = countOccurrences(sql, "?");
        if (placeholders != bindings.size()) {
            throw new JaException("invalid parameter", "statement needs " + placeholders + " bound values, got " + bindings.size());
        }
        if (generatedKeys) {
            return conn.prepareStatement(sql, PreparedStatement.RETURN_GENERATED_KEYS);
        }
        return conn.prepareStatement(sql);
    }

    private static void bind(PreparedStatement stmt, List<Object> bindings) throws SQLException {
        for (int i = 0; i < bindings.size(); i++) {
            stmt.setObject(i + 1, bindings.get(i));
        }
    }

    private Connection openConnection(AdapterConfig.HostConfig host) throws SQLException {
        if (host.dsn == null || host.dsn.isBlank()) {
            throw new JaException("server error", "host dsn is missing", 500);
        }
        try {
            if (host.user == null) {
                return DriverManager.getConnection(host.dsn);
            }
            return DriverManager.getConnection(host.dsn, host.user, host.password);
        } catch (SQLException e) {
            throw new JaException("server error", "database connection failed: " + e.getMessage(), 500);
        }
    }

    static boolean pagingRequested(Object value) {
        if (value instanceof Map || value instanceof List) {
            return true;
        }
        if (value instanceof Boolean b) {
            return b;
        }
        if (value == null) {
            return false;
        }
        if (value instanceof String s) {
            String normalized = s.toLowerCase(Locale.ROOT).trim();
            return "true".equals(normalized) || "1".equals(normalized);
        }
        return false;
    }

    private static int intParam(Object value, int fallback) {
        if (value instanceof Number n) {
            return n.intValue();
        }
        if (value instanceof String s && s.matches("^\\d+$")) {
            try {
                return Integer.parseInt(s);
            } catch (NumberFormatException ignored) {
                return fallback;
            }
        }
        return fallback;
    }

    private static String asString(Object value) {
        return value instanceof String s ? s : (value == null ? "" : String.valueOf(value));
    }

    private static String rtrimSemicolon(String sql) {
        String out = sql == null ? "" : sql;
        while (!out.isEmpty()) {
            char last = out.charAt(out.length() - 1);
            if (last == ';' || Character.isWhitespace(last)) {
                out = out.substring(0, out.length() - 1);
            } else {
                break;
            }
        }
        return out;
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

    private static Map<String, String> extractHeaders(HttpServletRequest request) {
        Map<String, String> headers = new LinkedHashMap<>();
        if (request == null) {
            return headers;
        }
        var names = request.getHeaderNames();
        if (names == null) {
            return headers;
        }
        while (names.hasMoreElements()) {
            String name = names.nextElement();
            headers.put(name, request.getHeader(name));
        }
        return headers;
    }
}

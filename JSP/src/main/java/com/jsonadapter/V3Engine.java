package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import jakarta.servlet.http.HttpServletRequest;

import java.io.IOException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Protocol v3 request handling (docs/backend-contract.md Part B).
 *
 * v3 is selected by X-JA-Version: 3. The query kind ({@code read} / {@code write})
 * comes from server configuration; the client only sends a query name and named
 * parameters. Errors are thrown as v3 problem-details exceptions.
 */
public final class V3Engine {
    private static final ObjectMapper MAPPER = HttpSupport.mapper();
    private static final Pattern COLUMN_PATTERN = Pattern.compile("^[A-Za-z_][A-Za-z0-9_.]*$");
    private static final Pattern INTEGER_PATTERN = Pattern.compile("^-?\\d+$");
    /** The page upper bound v2 applies (QueryEngine.MAX_PAGE); the contract keeps it for v3. */
    private static final int MAX_PAGE = 10000;

    private static final Map<String, String> FILTER_OPERATORS = Map.ofEntries(
            Map.entry("eq", "="),
            Map.entry("ne", "<>"),
            Map.entry("lt", "<"),
            Map.entry("lte", "<="),
            Map.entry("gt", ">"),
            Map.entry("gte", ">="),
            Map.entry("like", "LIKE"),
            Map.entry("in", "IN"),
            Map.entry("notin", "NOT IN"),
            Map.entry("between", "BETWEEN")
    );

    private final AdapterConfig config;
    private final JsonAdapterAuthorizer auth;

    public V3Engine(AdapterConfig config, JsonAdapterAuthorizer auth) {
        this.config = config;
        this.auth = auth;
    }

    public Map<String, Object> handle(HttpServletRequest request) {
        String method = request.getMethod() == null ? "" : request.getMethod().toUpperCase(Locale.ROOT);
        if ("GET".equals(method)) {
            return read(request);
        }
        if ("POST".equals(method)) {
            return write(request);
        }
        throw problem(405, "wrong_method", "Wrong method", "HTTP method " + method + " is not supported");
    }

    private Map<String, Object> read(HttpServletRequest request) {
        Map<String, Object> input;
        try {
            input = HttpSupport.parseQueryPayload(request);
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "could not parse the request: " + e.getMessage());
        }

        String name = textField(input.get("name"), "name");
        Map<String, Object> serverParams = authorize(request, "read", name, false);
        AdapterConfig.QueryConfig query = lookup(name);
        if (!query.isV3Read()) {
            throw problem(405, "wrong_method", "Wrong method", "query " + name + " is not a read query");
        }

        Map<String, Object> params = parseParams(input.get("params"), query.params, query.arrayParams, query.serverParams, "params", serverParams);
        FilterBuild filters = parseFilters(input.get("filter"), query);

        String pageRaw = stringField(input.get("page"), "page");
        String sizeRaw = stringField(input.get("size"), "size");
        Long page = pageRaw == null ? null : parsePositiveLong(pageRaw, "page");
        Long size = sizeRaw == null ? null : parsePositiveLong(sizeRaw, "size");
        if (page == null) {
            size = null; // size without page is ignored
        }

        SqlBinds sql = buildSql(query, name, params, filters);
        try (Connection conn = openConnection(connectionFor(query))) {
            if (page == null) {
                return readRows(conn, sql.sql, sql.bindings);
            }
            return readPaged(conn, sql.sql, sql.bindings, page, size);
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
        }
    }

    private Map<String, Object> write(HttpServletRequest request) {
        if (!isJsonContentType(request.getContentType())) {
            throw problem(415, "unsupported_type", "Unsupported type", "content type " + request.getContentType() + " is not JSON");
        }
        JsonNode body = readJsonBody(request);
        if (body == null || !body.isObject()) {
            throw problem(400, "bad_request", "Bad request", "write body must be a JSON object");
        }
        if (body.has("batch")) {
            // Batch write (contract B.2.3): dispatched before the single-write
            // shape below, which keeps its existing rules unchanged.
            if (body.has("name") || body.has("params")) {
                throw problem(400, "bad_request", "Bad request", "a batch body must not also carry name or params");
            }
            var fields = body.fieldNames();
            while (fields.hasNext()) {
                String key = fields.next();
                if (!"batch".equals(key)) {
                    throw problem(400, "bad_request", "Bad request", "unexpected body field " + key);
                }
            }
            return batch(request, body.get("batch"));
        }
        String name = textField(body.has("name") ? body.get("name") : null, "name");
        Map<String, Object> serverParams = authorize(request, "write", name, true);
        AdapterConfig.QueryConfig query = lookup(name);
        if (!query.isV3Write()) {
            throw problem(405, "wrong_method", "Wrong method", "query " + name + " is not a write query");
        }

        if (query.sql.contains("{filters}")) {
            // Writes take no client filters; the marker would reach the
            // database as literal text. Refuse it as the configuration error it is.
            throw problem(500, "server_error", "Server error", "write query " + name + " must not contain a {filters} marker");
        }

        Map<String, Object> params = parseParams(body.get("params"), query.params, query.arrayParams, query.serverParams, "params", serverParams);
        SqlBinds sql = buildSql(query, name, params, new FilterBuild("1 = 1", new ArrayList<>()));
        try (Connection conn = openConnection(connectionFor(query))) {
            return runWrite(conn, sql.sql, sql.bindings);
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
        }
    }

    // --- configuration lookup ------------------------------------------------

    private AdapterConfig.QueryConfig lookup(String name) {
        if (name == null || name.isBlank()) {
            throw problem(400, "bad_request", "Bad request", "query name is missing");
        }
        for (AdapterConfig.HostConfig host : config.hosts.values()) {
            AdapterConfig.QueryConfig query = host.queries.get(name);
            if (query != null && query.sql != null && !query.sql.isBlank()) {
                return query;
            }
        }
        throw problem(404, "unknown_query", "Unknown query", "query " + name + " is not configured");
    }

    private AdapterConfig.HostConfig connectionFor(AdapterConfig.QueryConfig query) {
        String connectionName = query.connection;
        if (connectionName == null || connectionName.isBlank()) {
            connectionName = config.defaultHost;
        }
        AdapterConfig.HostConfig host = config.hosts.get(connectionName);
        if (host == null) {
            throw problem(500, "server_error", "Server error", "connection " + connectionName + " is not configured");
        }
        return host;
    }

    // --- auth ----------------------------------------------------------------

    private Map<String, Object> authorize(HttpServletRequest request, String operation, String name, boolean write) {
        if (auth == null) {
            if (write) {
                HttpSupport.log(config, "auth hook is not configured; v3 " + operation + " is refused", "query " + name);
                throw problem(403, "forbidden", "Forbidden", "auth hook is not configured");
            }
            return Map.of();
        }
        Map<String, Object> context = new LinkedHashMap<>();
        context.put("method", request.getMethod());
        context.put("operation", operation);
        if (name != null) {
            context.put("name", name);
        }
        context.put("isWrite", write);
        context.put("is_write", write);
        context.put("server", Map.of());
        context.put("headers", headers(request));
        AuthResult result;
        try {
            result = auth.authorize(context, request);
        } catch (RuntimeException e) {
            HttpSupport.log(config, "auth hook threw for v3 " + operation, e.getMessage());
            throw problem(403, "forbidden", "Forbidden", "auth hook threw: " + e.getMessage());
        }
        if (result == AuthResult.ALLOW) {
            // A hook that also implements JsonAdapterServerParams supplies
            // server parameter values alongside the allow decision (B.8);
            // every other hook supplies nothing and keeps working unchanged.
            if (auth instanceof JsonAdapterServerParams supplier) {
                Map<String, Object> supplied;
                try {
                    supplied = supplier.serverParams(context, request);
                } catch (RuntimeException e) {
                    HttpSupport.log(config, "auth hook server params failed for v3 " + operation, e.getMessage());
                    throw problem(403, "forbidden", "Forbidden", "auth hook threw: " + e.getMessage());
                }
                return supplied == null ? Map.of() : supplied;
            }
            return Map.of();
        }
        if (result == AuthResult.UNAUTHENTICATED) {
            throw problem(401, "unauthenticated", "Unauthenticated", "auth hook reported no identity");
        }
        throw problem(403, "forbidden", "Forbidden", "auth hook refused the request");
    }

    // --- parameters ----------------------------------------------------------

    private Map<String, Object> parseParams(Object raw, List<String> declared, List<String> arrayDeclared, List<String> serverDeclared, String label, Map<String, Object> serverValues) {
        for (String serverName : serverDeclared) {
            if (declared.contains(serverName)) {
                throw problem(500, "server_error", "Server error", "server parameter " + serverName + " is also declared as a client parameter");
            }
        }
        for (String arrayName : arrayDeclared) {
            if (!declared.contains(arrayName) || serverDeclared.contains(arrayName)) {
                throw problem(500, "server_error", "Server error", "array parameter " + arrayName + " is not a declared client parameter");
            }
        }
        if (raw == null) {
            if (!declared.isEmpty()) {
                throw problem(400, "bad_request", "Bad request", "missing declared parameter: " + declared.get(0));
            }
            Map<String, Object> empty = new LinkedHashMap<>();
            for (String name : serverDeclared) {
                if (!serverValues.containsKey(name) || !isServerScalar(serverValues.get(name))) {
                    throw problem(403, "forbidden", "Forbidden", "missing server parameter: " + name);
                }
                empty.put(name, serverValues.get(name));
            }
            return empty;
        }
        JsonNode node;
        if (raw instanceof JsonNode jsonNode) {
            node = jsonNode;
        } else if (raw instanceof String text) {
            if (text.isBlank()) {
                node = MAPPER.getNodeFactory().objectNode();
            } else {
                try {
                    node = MAPPER.readTree(text);
                } catch (IOException e) {
                    throw problem(400, "bad_request", "Bad request", label + " is not valid JSON");
                }
            }
        } else if (raw instanceof Map<?, ?> map) {
            var object = MAPPER.createObjectNode();
            for (Map.Entry<?, ?> entry : map.entrySet()) {
                object.set(String.valueOf(entry.getKey()), MAPPER.valueToTree(entry.getValue()));
            }
            node = object;
        } else {
            throw problem(400, "bad_request", "Bad request", label + " must be a JSON object");
        }
        return validateParams(node, declared, arrayDeclared, serverDeclared, label, serverValues);
    }

    private Map<String, Object> validateParams(JsonNode node, List<String> declared, List<String> arrayDeclared, List<String> serverDeclared, String label, Map<String, Object> serverValues) {
        return validateParams(node, declared, arrayDeclared, serverDeclared, label, serverValues, null, -1).values;
    }

    /**
     * Batch-step parameter validation (contract B.2.3): like validateParams, but a
     * {@code { "$insertId": k }} object is the one object allowed as a value. The
     * reference is recorded (parameter name -> earlier step index) instead of a
     * bound value and substituted at execution time; a reference to a later step,
     * or one for an array parameter, is 400 before anything runs. Pass
     * {@code refs == null} (stepIndex -1) for a plain single write, where objects
     * keep refusing as before.
     */
    private BatchParams validateParams(JsonNode node, List<String> declared, List<String> arrayDeclared, List<String> serverDeclared, String label, Map<String, Object> serverValues, Map<String, Integer> refs, int stepIndex) {
        if (node == null || node.isMissingNode() || node.isNull()) {
            if (declared.isEmpty()) {
                Map<String, Object> empty = new LinkedHashMap<>();
                for (String name : serverDeclared) {
                    if (!serverValues.containsKey(name) || !isServerScalar(serverValues.get(name))) {
                        throw problem(403, "forbidden", "Forbidden", "missing server parameter: " + name);
                    }
                    empty.put(name, serverValues.get(name));
                }
                return new BatchParams(empty, new LinkedHashMap<>());
            }
            throw problem(400, "bad_request", "Bad request", "missing declared parameter: " + declared.get(0));
        }
        if (!node.isObject()) {
            throw problem(400, "bad_request", "Bad request", label + " must be a JSON object");
        }
        Map<String, Object> values = new LinkedHashMap<>();
        var fields = node.fields();
        while (fields.hasNext()) {
            Map.Entry<String, JsonNode> entry = fields.next();
            String key = entry.getKey();
            JsonNode value = entry.getValue();
            if (serverDeclared.contains(key)) {
                throw problem(400, "bad_request", "Bad request", "server-supplied parameter must not be sent: " + key);
            }
            if (!declared.contains(key)) {
                throw problem(400, "bad_request", "Bad request", "unknown parameter: " + key);
            }
            if (arrayDeclared.contains(key)) {
                // An array parameter takes a JSON array of scalars (bounded
                // by the same filters.maxInValues as in/notin filters);
                // buildSql expands it into one bound placeholder per element.
                // A $insertId reference is valid only for scalar parameters.
                if (refs != null && value.isObject()) {
                    throw problem(400, "bad_request", "Bad request", "parameter " + key + " is an array parameter and cannot carry a $insertId reference");
                }
                if (!value.isArray()) {
                    throw problem(400, "bad_request", "Bad request", "parameter " + key + " must be an array");
                }
                int max = Math.max(1, config.filtersMaxInValues);
                if (value.isEmpty() || value.size() > max) {
                    throw problem(400, "bad_request", "Bad request", "parameter " + key + " must hold 1 to " + max + " values");
                }
                List<Object> elements = new ArrayList<>();
                for (JsonNode element : value) {
                    if (!element.isValueNode()) {
                        throw problem(400, "bad_request", "Bad request", "parameter " + key + " elements must be scalar");
                    }
                    elements.add(HttpSupport.toPlainValue(element));
                }
                values.put(key, elements);
                continue;
            }
            if (refs != null && value.isObject()) {
                Integer refIndex = insertIdRefIndex(value);
                if (refIndex == null) {
                    throw problem(400, "bad_request", "Bad request", "parameter " + key + " is not a valid $insertId reference");
                }
                if (refIndex >= stepIndex) {
                    throw problem(400, "bad_request", "Bad request", "parameter " + key + " references step " + refIndex + ", which is not earlier");
                }
                refs.put(key, refIndex);
                continue;
            }
            if (!value.isValueNode()) {
                throw problem(400, "bad_request", "Bad request", "parameter " + key + " must be a scalar");
            }
            values.put(key, HttpSupport.toPlainValue(value));
        }
        for (String name : declared) {
            if (!values.containsKey(name) && (refs == null || !refs.containsKey(name))) {
                throw problem(400, "bad_request", "Bad request", "missing declared parameter: " + name);
            }
        }
        // Server parameters bind only from the hook's supplied scalars; a
        // declared name with none (or a non-scalar) never runs the query.
        for (String name : serverDeclared) {
            if (!serverValues.containsKey(name) || !isServerScalar(serverValues.get(name))) {
                throw problem(403, "forbidden", "Forbidden", "missing server parameter: " + name);
            }
            values.put(name, serverValues.get(name));
        }
        return new BatchParams(values, refs == null ? Map.of() : refs);
    }

    /** The step index of a {@code { "$insertId": k }} object, or null when it is not exactly that shape. */
    private static Integer insertIdRefIndex(JsonNode value) {
        if (value == null || !value.isObject() || value.size() != 1) {
            return null;
        }
        JsonNode ref = value.get("$insertId");
        if (ref == null || !ref.isIntegralNumber() || ref.longValue() < 0 || ref.longValue() > Integer.MAX_VALUE) {
            return null;
        }
        return ref.intValue();
    }

    private static boolean isServerScalar(Object value) {
        return value == null || value instanceof String || value instanceof Number || value instanceof Boolean;
    }

    // --- filters -------------------------------------------------------------

    private FilterBuild parseFilters(Object raw, AdapterConfig.QueryConfig query) {
        if (raw == null) {
            return new FilterBuild("1 = 1", new ArrayList<>());
        }
        if (!(raw instanceof String text)) {
            throw problem(400, "bad_request", "Bad request", "filter must be a JSON array");
        }
        JsonNode node;
        try {
            node = MAPPER.readTree(text);
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "filter is not valid JSON");
        }
        if (!node.isArray()) {
            throw problem(400, "bad_request", "Bad request", "filter must be a JSON array");
        }
        if (node.isEmpty()) {
            return new FilterBuild("1 = 1", new ArrayList<>());
        }
        if (query.filters == null || query.filters.isEmpty()) {
            throw problem(400, "bad_request", "Bad request", "query does not allow filters");
        }

        List<String> parts = new ArrayList<>();
        List<Object> values = new ArrayList<>();
        for (JsonNode item : node) {
            if (!item.isObject()) {
                throw problem(400, "bad_request", "Bad request", "filter entry must be an object");
            }
            JsonNode columnNode = item.get("column");
            JsonNode opNode = item.get("op");
            if (columnNode == null || !columnNode.isTextual() || opNode == null || !opNode.isTextual()) {
                throw problem(400, "bad_request", "Bad request", "filter needs a column and an op");
            }
            String column = columnNode.asText();
            if (!query.filters.contains(column) || !COLUMN_PATTERN.matcher(column).matches()) {
                throw problem(400, "bad_request", "Bad request", "filter column " + column + " is not allowed");
            }
            String op = opNode.asText();
            String operator = FILTER_OPERATORS.get(op);
            if (operator == null) {
                throw problem(400, "bad_request", "Bad request", "filter op " + op + " is not allowed");
            }
            if (!item.has("value")) {
                throw problem(400, "bad_request", "Bad request", "filter value is missing");
            }
            List<Object> filterValues = filterValues(item.get("value"), operator, op);

            if ("BETWEEN".equals(operator)) {
                parts.add(column + " BETWEEN ? AND ?");
            } else if ("IN".equals(operator) || "NOT IN".equals(operator)) {
                parts.add(column + " " + operator + " (" + placeholders(filterValues.size()) + ")");
            } else {
                parts.add(column + " " + operator + " ?");
            }
            values.addAll(filterValues);
        }
        return new FilterBuild(String.join(" AND ", parts), values);
    }

    private List<Object> filterValues(JsonNode value, String operator, String op) {
        List<Object> out = new ArrayList<>();
        if ("BETWEEN".equals(operator)) {
            if (!value.isArray() || value.size() != 2) {
                throw problem(400, "bad_request", "Bad request", "op " + op + " needs exactly 2 values");
            }
            out.add(scalar(value.get(0), op));
            out.add(scalar(value.get(1), op));
            return out;
        }
        if ("IN".equals(operator) || "NOT IN".equals(operator)) {
            if (!value.isArray() || value.isEmpty()) {
                throw problem(400, "bad_request", "Bad request", "op " + op + " needs a non-empty array");
            }
            int max = Math.max(1, config.filtersMaxInValues);
            if (value.size() > max) {
                throw problem(400, "bad_request", "Bad request", "op " + op + " allows at most " + max + " values");
            }
            for (JsonNode item : value) {
                out.add(scalar(item, op));
            }
            return out;
        }
        out.add(scalar(value, op));
        return out;
    }

    private Object scalar(JsonNode node, String op) {
        if (node == null || !node.isValueNode()) {
            throw problem(400, "bad_request", "Bad request", "op " + op + " needs scalar values");
        }
        return HttpSupport.toPlainValue(node);
    }

    // --- SQL -----------------------------------------------------------------

    private SqlBinds buildSql(AdapterConfig.QueryConfig query, String name, Map<String, Object> params, FilterBuild filters) {
        String sql = rtrimSemicolon(query.sql);
        int markers = countOccurrences(sql, "{filters}");
        if (markers > 1) {
            throw problem(500, "server_error", "Server error", "query " + name + " has more than one {filters} marker");
        }
        if (!filters.values.isEmpty() && markers == 0) {
            throw problem(500, "server_error", "Server error", "query " + name + " declares filters but has no {filters} marker");
        }

        StringBuilder out = new StringBuilder();
        List<Object> bindings = new ArrayList<>();
        int i = 0;
        while (i < sql.length()) {
            if (sql.startsWith("{filters}", i)) {
                out.append(filters.fragment);
                bindings.addAll(filters.values);
                i += "{filters}".length();
                continue;
            }
            char c = sql.charAt(i);
            if (c == ':' && i + 1 < sql.length() && sql.charAt(i + 1) == ':') {
                out.append("::");
                i += 2;
                continue;
            }
            if (c == ':' && i + 1 < sql.length() && isNameStart(sql.charAt(i + 1))) {
                int end = i + 2;
                while (end < sql.length() && isNamePart(sql.charAt(end))) {
                    end++;
                }
                String paramName = sql.substring(i + 1, end);
                if (!params.containsKey(paramName)) {
                    throw problem(500, "server_error", "Server error", "query " + name + " uses undeclared parameter :" + paramName);
                }
                Object bound = params.get(paramName);
                if (bound instanceof List<?> elements) {
                    // An array parameter expands into one bound placeholder
                    // per element, at every occurrence, never concatenated.
                    out.append(placeholders(elements.size()));
                    bindings.addAll(elements);
                } else {
                    out.append('?');
                    bindings.add(bound);
                }
                i = end;
                continue;
            }
            out.append(c);
            i++;
        }
        return new SqlBinds(out.toString(), bindings);
    }

    // --- execution -----------------------------------------------------------

    private Map<String, Object> readRows(Connection conn, String sql, List<Object> bindings) throws SQLException {
        try (PreparedStatement stmt = conn.prepareStatement(sql)) {
            bind(stmt, bindings);
            try (ResultSet rs = stmt.executeQuery()) {
                Map<String, Object> out = new LinkedHashMap<>();
                out.put("data", rows(rs));
                return out;
            }
        }
    }

    private Map<String, Object> readPaged(Connection conn, String sql, List<Object> bindings, long page, Long requestedSize) throws SQLException {
        int maxSize = Math.max(1, config.pagingMaxSize);
        int defaultSize = Math.max(1, config.pagingDefaultSize);
        int size = requestedSize == null ? defaultSize : (int) Math.min(requestedSize, maxSize);
        // The contract caps page at 10000, the same bound v2 applies.
        page = Math.min(page, MAX_PAGE);
        long offset = (page - 1) * (long) size;

        long total;
        String countSql = "SELECT COUNT(*) FROM (" + sql + ") AS ja_count";
        try (PreparedStatement stmt = conn.prepareStatement(countSql)) {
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
        List<Map<String, Object>> data;
        try (PreparedStatement stmt = conn.prepareStatement(pageSql)) {
            bind(stmt, pageBindings);
            try (ResultSet rs = stmt.executeQuery()) {
                data = rows(rs);
            }
        }

        Map<String, Object> pageInfo = new LinkedHashMap<>();
        pageInfo.put("page", page);
        pageInfo.put("size", size);
        pageInfo.put("total", total);

        Map<String, Object> out = new LinkedHashMap<>();
        out.put("data", data);
        out.put("page", pageInfo);
        return out;
    }

    private Map<String, Object> runWrite(Connection conn, String sql, List<Object> bindings) throws SQLException {
        try (PreparedStatement stmt = conn.prepareStatement(sql, PreparedStatement.RETURN_GENERATED_KEYS)) {
            bind(stmt, bindings);
            int affected = stmt.executeUpdate();
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("affected", affected);
            try (ResultSet keys = stmt.getGeneratedKeys()) {
                if (keys != null && keys.next()) {
                    Object id = keys.getObject(1);
                    if (id instanceof Number number) {
                        out.put("insertId", number);
                    } else if (id != null) {
                        String text = String.valueOf(id);
                        if (!text.isBlank() && !"0".equals(text)) {
                            out.put("insertId", text);
                        }
                    }
                }
            } catch (SQLException ignored) {
                // driver may not support generated keys
            }
            return out;
        }
    }

    private static List<Map<String, Object>> rows(ResultSet rs) throws SQLException {
        List<Map<String, Object>> rows = new ArrayList<>();
        ResultSetMetaData meta = rs.getMetaData();
        int cols = meta.getColumnCount();
        while (rs.next()) {
            Map<String, Object> row = new LinkedHashMap<>();
            for (int i = 1; i <= cols; i++) {
                row.put(meta.getColumnLabel(i), rs.getObject(i));
            }
            rows.add(row);
        }
        return rows;
    }

    private static void bind(PreparedStatement stmt, List<Object> bindings) throws SQLException {
        for (int i = 0; i < bindings.size(); i++) {
            stmt.setObject(i + 1, bindings.get(i));
        }
    }

    private Connection openConnection(AdapterConfig.HostConfig host) throws SQLException {
        // ConnectionSources yields a container pool connection when the host
        // sets jndiDataSource (its JaException carries the v2-style shape);
        // translate that 500 onto the v3 problem shape, and let the caller's
        // try-with-resources close() return pooled connections to the pool.
        try {
            return ConnectionSources.open(host);
        } catch (JaException e) {
            throw problem(500, "server_error", "Server error", e.getLogDetail());
        }
    }

    // --- request parsing helpers --------------------------------------------

    private JsonNode readJsonBody(HttpServletRequest request) {
        byte[] bytes;
        try {
            bytes = HttpSupport.readBody(request, HttpSupport.MAX_BODY_BYTES);
        } catch (JaException e) {
            throw problem(400, "bad_request", "Bad request", e.getLogDetail());
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "could not read the request body");
        }
        if (bytes.length == 0) {
            throw problem(400, "bad_request", "Bad request", "request body is empty");
        }
        try {
            return MAPPER.readTree(bytes);
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "request body is not valid JSON");
        }
    }

    private static boolean isJsonContentType(String contentType) {
        if (contentType == null) {
            return false;
        }
        String base = contentType.split(";", 2)[0].trim().toLowerCase(Locale.ROOT);
        return "application/json".equals(base) || (base.startsWith("application/") && base.endsWith("+json"));
    }

    private static String textField(Object value, String label) {
        if (value == null) {
            throw problem(400, "bad_request", "Bad request", label + " is required");
        }
        if (value instanceof JsonNode node) {
            if (node.isNull() || node.isMissingNode()) {
                throw problem(400, "bad_request", "Bad request", label + " is required");
            }
            if (!node.isValueNode()) {
                throw problem(400, "bad_request", "Bad request", label + " must be a string");
            }
            return node.asText();
        }
        if (value instanceof String text) {
            return text;
        }
        if (value instanceof Number || value instanceof Boolean) {
            return String.valueOf(value);
        }
        throw problem(400, "bad_request", "Bad request", label + " must be a string");
    }

    private static String stringField(Object value, String label) {
        if (value == null) {
            return null;
        }
        if (!(value instanceof String text)) {
            throw problem(400, "bad_request", "Bad request", label + " must be a single value");
        }
        return text;
    }

    private static long parsePositiveLong(String raw, String label) {
        if (!INTEGER_PATTERN.matcher(raw.trim()).matches()) {
            throw problem(400, "bad_request", "Bad request", label + " must be an integer");
        }
        long value;
        try {
            value = Long.parseLong(raw.trim());
        } catch (NumberFormatException e) {
            throw problem(400, "bad_request", "Bad request", label + " must be an integer");
        }
        if (value < 1) {
            throw problem(400, "bad_request", "Bad request", label + " must be at least 1");
        }
        return value;
    }

    private static Map<String, String> headers(HttpServletRequest request) {
        Map<String, String> headers = new LinkedHashMap<>();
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

    /**
     * The first SQL keyword of a statement, lowercased, after leading
     * whitespace and comments ({@code --} line comments, {@code #} line
     * comments and C-style block comments). Empty when no keyword is found.
     * Used by the batch insert-id rule (contract B.2.3): only INSERT/REPLACE
     * steps may report an insert id.
     */
    private static String sqlFirstKeyword(String sql) {
        if (sql == null) {
            return "";
        }
        int length = sql.length();
        int i = 0;
        while (i < length) {
            char ch = sql.charAt(i);
            if (Character.isWhitespace(ch)) {
                i++;
                continue;
            }
            if (ch == '#') {
                i++;
                while (i < length && sql.charAt(i) != '\n') {
                    i++;
                }
                continue;
            }
            if (ch == '-' && i + 1 < length && sql.charAt(i + 1) == '-') {
                i += 2;
                while (i < length && sql.charAt(i) != '\n') {
                    i++;
                }
                continue;
            }
            if (ch == '/' && i + 1 < length && sql.charAt(i + 1) == '*') {
                int end = sql.indexOf("*/", i + 2);
                if (end < 0) {
                    return "";
                }
                i = end + 2;
                continue;
            }
            break;
        }
        int start = i;
        while (i < length && (Character.isLetter(sql.charAt(i)) || sql.charAt(i) == '_')) {
            i++;
        }
        return sql.substring(start, i).toLowerCase(Locale.ROOT);
    }

    private static String placeholders(int count) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < count; i++) {
            if (i > 0) {
                sb.append(", ");
            }
            sb.append('?');
        }
        return sb.toString();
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

    private static boolean isNameStart(char c) {
        return Character.isLetter(c) || c == '_';
    }

    private static boolean isNamePart(char c) {
        return Character.isLetterOrDigit(c) || c == '_';
    }

    static JaException problem(int status, String code, String title, String detail) {
        return JaException.v3(status, code, title, detail);
    }

    private static JaException problem(int status, String code, String title, String detail, Integer step) {
        return JaException.v3(status, code, title, detail, step);
    }

    private record SqlBinds(String sql, List<Object> bindings) {
    }

    private record FilterBuild(String fragment, List<Object> values) {
    }

    /** One step's validated parameters plus any $insertId references to substitute at execution. */
    private record BatchParams(Map<String, Object> values, Map<String, Integer> refs) {
    }

    /**
     * One prepared batch step. values is the validated name->value map (array
     * parameters hold their element lists; $insertId reference parameters are
     * absent and named in refs). At execution the SQL and positional bindings
     * are rebuilt from values with each reference substituted by the earlier
     * step's reported insert id, so placeholder order can never drift.
     */
    private record PreparedStep(AdapterConfig.QueryConfig query, String name, Map<String, Object> values,
                                Map<String, Integer> refs, Long expect) {
    }

    /**
     * Batch write (contract B.2.3): 1 to 50 write steps in one database
     * transaction, all or nothing. The auth hook runs for every step and every
     * step's parameters are validated before the transaction starts; then the
     * steps run in order on one connection. Any database error, a failed
     * expect.affected, or a missing referenced insert id rolls the whole batch
     * back; refusals carry the failing step index.
     */
    private Map<String, Object> batch(HttpServletRequest request, JsonNode batchNode) {
        if (batchNode == null || !batchNode.isArray()) {
            throw problem(400, "bad_request", "Bad request", "batch must be a JSON array");
        }
        if (batchNode.isEmpty() || batchNode.size() > 50) {
            throw problem(400, "bad_request", "Bad request", "batch must hold 1 to 50 steps");
        }

        // Phase 1 (before any statement runs): resolve and validate every
        // step, authorize it, and bind its parameters.
        List<PreparedStep> prepared = new ArrayList<>();
        AdapterConfig.HostConfig sharedHost = null;
        String sharedConnection = null;
        for (int index = 0; index < batchNode.size(); index++) {
            try {
                JsonNode step = batchNode.get(index);
                if (step == null || !step.isObject()) {
                    throw problem(400, "bad_request", "Bad request", "batch step must be a JSON object");
                }
                var stepFields = step.fieldNames();
                while (stepFields.hasNext()) {
                    String key = stepFields.next();
                    if (!"name".equals(key) && !"params".equals(key) && !"expect".equals(key)) {
                        throw problem(400, "bad_request", "Bad request", "unexpected step field " + key);
                    }
                }
                String name = textField(step.has("name") ? step.get("name") : null, "name");
                AdapterConfig.QueryConfig query = lookup(name);
                if (!query.isV3Write()) {
                    throw problem(400, "bad_request", "Bad request", "query " + name + " is not a write query");
                }
                if (query.sql != null && query.sql.contains("{filters}")) {
                    // Writes take no client filters; the marker would reach the
                    // database as literal text. Refuse it as the configuration error it is.
                    throw problem(500, "server_error", "Server error", "write query " + name + " must not contain a {filters} marker");
                }
                AdapterConfig.HostConfig host = connectionFor(query);
                String connectionName = query.connection == null || query.connection.isBlank() ? config.defaultHost : query.connection;
                if (sharedHost == null) {
                    sharedHost = host;
                    sharedConnection = connectionName;
                } else if (!sharedConnection.equals(connectionName)) {
                    throw problem(400, "bad_request", "Bad request", "all batch steps must use the same connection");
                }

                Map<String, Object> serverParams = authorize(request, "write", name, true);
                Map<String, Integer> refs = new LinkedHashMap<>();
                BatchParams params = validateStepParams(step.get("params"), query, serverParams, refs, index);
                // Validate the SQL/placeholder agreement now (before anything
                // runs) by building once over the values with reference slots
                // bound to a placeholder null; execution rebuilds with the
                // real insert ids substituted.
                Map<String, Object> buildValues = new LinkedHashMap<>(params.values);
                for (String refName : refs.keySet()) {
                    buildValues.put(refName, null);
                }
                buildStepSql(query, name, buildValues);
                Long expect = expectOf(step);

                prepared.add(new PreparedStep(query, name, params.values, refs, expect));
            } catch (JaException e) {
                throw e.getStep() != null ? e : problem(e.getStatus(), e.getProblemCode(), e.getProblemTitle(), e.getLogDetail(), index);
            }
        }

        // Phase 2: one transaction on the shared connection. Every failure
        // rolls back; the transaction never stays open.
        try (Connection conn = openConnection(sharedHost)) {
            boolean previousAutoCommit = conn.getAutoCommit();
            conn.setAutoCommit(false);
            List<Map<String, Object>> results = new ArrayList<>();
            try {
                for (int index = 0; index < prepared.size(); index++) {
                    PreparedStep step = prepared.get(index);
                    SqlBinds built = bindStepAtExecution(step, results, index);
                    Map<String, Object> result;
                    try {
                        result = runWrite(conn, built.sql, built.bindings);
                    } catch (SQLException e) {
                        throw problem(500, "server_error", "Server error", "database error at step " + index + ": " + e.getMessage(), index);
                    }
                    // Some drivers return generated keys for UPDATEs too, which
                    // inside a batch would report an id the step did not insert.
                    // A batch step reports insertId only for INSERT/REPLACE
                    // (contract B.2.3); single writes keep reporting whatever
                    // the driver returns, exactly as before.
                    String firstKeyword = sqlFirstKeyword(step.query().sql);
                    if (!"insert".equals(firstKeyword) && !"replace".equals(firstKeyword)) {
                        result.remove("insertId");
                    }
                    if (step.expect() != null) {
                        Object affected = result.get("affected");
                        long actual = affected instanceof Number number ? number.longValue() : -1;
                        if (actual != step.expect()) {
                            throw problem(409, "batch_failed", "Batch failed",
                                    "step " + index + " affected " + actual + " rows, expected " + step.expect(), index);
                        }
                    }
                    results.add(result);
                }
                conn.commit();
            } catch (JaException | SQLException e) {
                try {
                    conn.rollback();
                } catch (SQLException rollbackFailure) {
                    HttpSupport.log(config, "batch rollback failed", rollbackFailure.getMessage());
                }
                if (e instanceof JaException jae) {
                    throw jae.getStep() != null ? jae
                            : problem(jae.getStatus(), jae.getProblemCode(), jae.getProblemTitle(), jae.getLogDetail(), results.size());
                }
                throw problem(500, "server_error", "Server error", "database error: " + e.getMessage(), results.size());
            } finally {
                // Restore the borrowed connection's mode on every path, so a
                // pooled connection never inherits manual-transaction mode.
                try {
                    conn.setAutoCommit(previousAutoCommit);
                } catch (SQLException ignored) {
                    // The close() below returns pooled connections regardless.
                }
            }
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("results", results);
            return out;
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw problem(500, "server_error", "Server error", "database error: " + e.getMessage());
        }
    }

    /**
     * Validates one step's params node (contract B.2.3): the config-record checks
     * of parseParams, then the refs-aware validation. A missing params node means
     * an empty object, exactly as a single write treats an absent params field.
     */
    private BatchParams validateStepParams(JsonNode paramsNode, AdapterConfig.QueryConfig query, Map<String, Object> serverValues, Map<String, Integer> refs, int stepIndex) {
        for (String serverName : query.serverParams) {
            if (query.params.contains(serverName)) {
                throw problem(500, "server_error", "Server error", "server parameter " + serverName + " is also declared as a client parameter");
            }
        }
        for (String arrayName : query.arrayParams) {
            if (!query.params.contains(arrayName) || query.serverParams.contains(arrayName)) {
                throw problem(500, "server_error", "Server error", "array parameter " + arrayName + " is not a declared client parameter");
            }
        }
        if (paramsNode == null || paramsNode.isNull() || paramsNode.isMissingNode()) {
            return validateParams(MAPPER.createObjectNode(), query.params, query.arrayParams, query.serverParams, "params", serverValues, refs, stepIndex);
        }
        return validateParams(paramsNode, query.params, query.arrayParams, query.serverParams, "params", serverValues, refs, stepIndex);
    }

    /** Builds one step's SQL and positional bindings, like a single write's buildSql. */
    private SqlBinds buildStepSql(AdapterConfig.QueryConfig query, String name, Map<String, Object> params) {
        SqlBinds built = buildSql(query, name, params, new FilterBuild("1 = 1", new ArrayList<>()));
        return built;
    }

    /** The parsed expect.affected of a step, or null when the step declares none. */
    private static Long expectOf(JsonNode step) {
        if (!step.has("expect") || step.get("expect") == null || step.get("expect").isNull()) {
            return null;
        }
        JsonNode expect = step.get("expect");
        if (!expect.isObject() || expect.size() != 1 || !expect.has("affected")) {
            throw problem(400, "bad_request", "Bad request", "expect must be an object with affected");
        }
        JsonNode affected = expect.get("affected");
        if (!affected.isIntegralNumber() || affected.longValue() < 0) {
            throw problem(400, "bad_request", "Bad request", "expect.affected must be a non-negative integer");
        }
        return affected.longValue();
    }

    /**
     * Rebuilds one step's SQL and bindings at execution time with every
     * $insertId reference substituted by the referenced step's reported insert
     * id. Rebuilding (instead of patching positional bindings) keeps placeholder
     * order exact when array parameters expand inline. A referenced step that
     * reported no insert id rolls the batch back with 409 batch_failed.
     */
    private SqlBinds bindStepAtExecution(PreparedStep step, List<Map<String, Object>> results, int index) {
        Map<String, Object> values = new LinkedHashMap<>(step.values());
        for (Map.Entry<String, Integer> ref : step.refs().entrySet()) {
            int refIndex = ref.getValue();
            if (refIndex >= results.size() || !results.get(refIndex).containsKey("insertId")) {
                throw problem(409, "batch_failed", "Batch failed",
                        "parameter " + ref.getKey() + " references step " + refIndex + ", which reported no insert id", index);
            }
            values.put(ref.getKey(), results.get(refIndex).get("insertId"));
        }
        return buildStepSql(step.query(), step.name(), values);
    }
}

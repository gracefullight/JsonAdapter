package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import jakarta.servlet.http.HttpServletRequest;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.sql.Connection;
import java.sql.Date;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.util.ArrayList;
import java.util.Base64;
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
    // The column identifier pattern and the idempotency identifier pattern
    // live in V3ConfigCheck (the configuration check shares them, so the
    // request path and the check cannot drift).
    private static final Pattern COLUMN_PATTERN = V3ConfigCheck.COLUMN_PATTERN;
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

    /** A v3 answer: the success body, plus the replay flag (contract B.2.4) and the request id (B.8). */
    public record Result(Map<String, Object> body, boolean replayed, String requestId) {
        public Result(Map<String, Object> body, boolean replayed) {
            this(body, replayed, null);
        }
    }

    public Map<String, Object> handle(HttpServletRequest request) {
        return handleResult(request).body();
    }

    public Result handleResult(HttpServletRequest request) {
        String method = request.getMethod() == null ? "" : request.getMethod().toUpperCase(Locale.ROOT);
        // The request id (contract B.8) is resolved once, before anything
        // runs, and carried by the Result to the response writer; every log
        // line and the auth hook context of this request use the same id.
        String requestId = JaRequestId.resolveFor(request);
        if ("GET".equals(method)) {
            // Reads ignore the Idempotency-Key header entirely (contract B.2.4).
            return new Result(read(request, requestId), false, requestId);
        }
        if ("POST".equals(method)) {
            Result result = write(request, requestId);
            return result.requestId() == null ? new Result(result.body(), result.replayed(), requestId) : result;
        }
        throw problem(405, "wrong_method", "Wrong method", "HTTP method " + method + " is not supported");
    }

    private Map<String, Object> read(HttpServletRequest request, String requestId) {
        Map<String, Object> input;
        try {
            input = HttpSupport.parseQueryPayload(request);
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "could not parse the request: " + e.getMessage());
        }

        String name = textField(input.get("name"), "name");
        Map<String, Object> serverParams = authorize(request, "read", name, false, requestId);
        AdapterConfig.QueryConfig query = lookup(name);
        if (!query.isV3Read()) {
            throw problem(405, "wrong_method", "Wrong method", "query " + name + " is not a read query");
        }

        Map<String, Object> params = parseParams(input.get("params"), query.params, query.arrayParams, query.serverParams, "params", serverParams);
        FilterBuild filters = parseFilters(input.get("filter"), query);

        String pageRaw = stringField(input.get("page"), "page");
        String sizeRaw = stringField(input.get("size"), "size");
        String totalRaw = stringField(input.get("total"), "total");
        // Keyset paging is selected by the presence of `after` (contract
        // B.6): present-but-empty is the first page, a cursor the next one.
        boolean hasAfter = input.containsKey("after");
        String afterRaw = hasAfter ? stringField(input.get("after"), "after") : null;
        if (afterRaw == null) {
            afterRaw = "";
        }
        Long page = pageRaw == null ? null : parsePositiveLong(pageRaw, "page");
        Long size = sizeRaw == null ? null : parsePositiveLong(sizeRaw, "size");
        boolean wantTotal = true;
        if (page != null && totalRaw != null) {
            // total: "true" (the default) or "false", case-insensitive; any
            // other value is refused (never guessed). Without page, total is
            // ignored exactly as size is, so it is not validated there.
            String totalValue = totalRaw.trim().toLowerCase(Locale.ROOT);
            if ("true".equals(totalValue)) {
                wantTotal = true;
            } else if ("false".equals(totalValue)) {
                wantTotal = false;
            } else {
                throw problem(400, "bad_request", "Bad request", "total must be true or false");
            }
        }
        boolean hasTotal = totalRaw != null;
        if (page == null) {
            totalRaw = null; // total without page is ignored, exactly like size
            if (!hasAfter) {
                size = null; // size without page is ignored (after keeps its size)
            }
        }

        // Keyset paging never mixes with page paging or a total (contract
        // B.6), and it needs a declared keyset.
        if (hasAfter) {
            if (page != null) {
                throw problem(400, "bad_request", "Bad request", "after cannot be combined with page");
            }
            if (hasTotal) {
                throw problem(400, "bad_request", "Bad request", "after cannot be combined with total");
            }
            if (!query.hasKeyset) {
                throw problem(400, "bad_request", "Bad request", "query " + name + " does not declare a keyset");
            }
        }

        return executeRead(query, name, params, filters, page, size, wantTotal, hasAfter, afterRaw, requestId);
    }

    /** The shared tail of a GET read and a body read (contract B.2.5/B.2.6): build the SQL and run it, paged or not. */
    private Map<String, Object> executeRead(AdapterConfig.QueryConfig query, String name, Map<String, Object> params, FilterBuild filters, Long page, Long size, boolean wantTotal, boolean hasAfter, String after, String requestId) {
        SqlBinds sql = buildSql(query, name, params, filters);
        int timeout = effectiveTimeout(query);
        try (Connection conn = openConnection(connectionFor(query))) {
            if (hasAfter) {
                return readKeyset(conn, sql.sql, sql.bindings, query, name, after, size, timeout);
            }
            if (page == null) {
                return readRows(conn, sql.sql, sql.bindings, timeout);
            }
            return readPaged(conn, sql.sql, sql.bindings, page, size, wantTotal, timeout);
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw sqlProblem(e, timeout, requestId);
        }
    }

    private Result write(HttpServletRequest request, String requestId) {
        // Classify the body shape first (contract B.2.5): a `read`/`reads`
        // body is a read over POST and ignores the Idempotency-Key entirely,
        // exactly like a GET read — so it is dispatched before the key and
        // content-type gates of the write path. The body is read once here;
        // a write keeps its historical order (key, content type, body).
        byte[] rawBytes = readBodyBytes(request);
        JsonNode body = parseJsonBytes(rawBytes);
        if (body != null && body.isObject() && (body.has("read") || body.has("reads"))) {
            if (!isJsonContentType(request.getContentType())) {
                throw problem(415, "unsupported_type", "Unsupported type", "content type " + request.getContentType() + " is not JSON");
            }
            int shapes = 0;
            for (String shape : new String[] {"read", "reads", "batch", "name"}) {
                if (body.has(shape)) {
                    shapes++;
                }
            }
            if (shapes != 1) {
                throw problem(400, "bad_request", "Bad request", "a body must carry exactly one of read, reads, batch, or name");
            }
            if (body.has("uploads")) {
                throw problem(400, "bad_request", "Bad request", "uploads applies to writes only");
            }
            if (body.has("read")) {
                return new Result(bodyRead(request, body.get("read"), requestId), false, requestId);
            }
            return new Result(batchReads(request, body.get("reads"), requestId), false, requestId);
        }

        // A malformed key is refused before anything runs (contract B.2.4).
        String idempotencyKey = idempotencyKeyOf(request);
        if (!isJsonContentType(request.getContentType())) {
            throw problem(415, "unsupported_type", "Unsupported type", "content type " + request.getContentType() + " is not JSON");
        }
        if (body == null) {
            // Empty or malformed: the 400 the strict read always produced,
            // reproduced here at exactly the position it always had.
            throw problem(400, "bad_request", "Bad request",
                    rawBytes.length == 0 ? "request body is empty" : "request body is not valid JSON");
        }
        if (body == null || !body.isObject()) {
            throw problem(400, "bad_request", "Bad request", "write body must be a JSON object");
        }
        // Upload claiming (contract B.9): the shape is checked before auth,
        // like the rest of the body; anything but null/absent means the
        // caller asked to claim files. Table resolution happens once the
        // write's connection is known, below and in the batch path.
        List<String> uploadsClaim = body.has("uploads") ? UploadTracking.parseClaim(body.get("uploads")) : null;
        if (body.has("batch")) {
            // Batch write (contract B.2.3): dispatched before the single-write
            // shape below, which keeps its existing rules unchanged.
            if (body.has("name") || body.has("params")) {
                throw problem(400, "bad_request", "Bad request", "a batch body must not also carry name or params");
            }
            var fields = body.fieldNames();
            while (fields.hasNext()) {
                String key = fields.next();
                if (!"batch".equals(key) && !"uploads".equals(key)) {
                    throw problem(400, "bad_request", "Bad request", "unexpected body field " + key);
                }
            }
            return batch(request, body.get("batch"), idempotencyKey, uploadsClaim, requestId);
        }
        var singleFields = body.fieldNames();
        while (singleFields.hasNext()) {
            String key = singleFields.next();
            if (!"name".equals(key) && !"params".equals(key) && !"uploads".equals(key)) {
                throw problem(400, "bad_request", "Bad request", "unexpected body field " + key);
            }
        }
        String name = textField(body.has("name") ? body.get("name") : null, "name");
        Map<String, Object> serverParams = authorize(request, "write", name, true, requestId);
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
        AdapterConfig.HostConfig host = connectionFor(query);
        // Upload claiming (contract B.9): resolved after auth and parameter
        // validation, before anything runs — absent tracking or tracking on
        // another connection refuses the request (400 bad_request).
        String uploadsTable = null;
        if (uploadsClaim != null) {
            String connectionName = query.connection == null || query.connection.isBlank()
                    ? config.defaultHost : query.connection;
            uploadsTable = UploadTracking.tableFor(config, connectionName);
        }
        int timeout = effectiveTimeout(query);
        if (idempotencyKey == null && uploadsTable == null) {
            try (Connection conn = openConnection(host)) {
                return new Result(runWrite(conn, sql.sql, sql.bindings, timeout), false, requestId);
            } catch (JaException e) {
                throw e;
            } catch (SQLException e) {
                throw sqlProblem(e, timeout, requestId);
            }
        }
        if (idempotencyKey == null) {
            // Claiming write without a key: still transactional, so the
            // write and its claims commit or roll back together (B.9).
            try (Connection conn = openConnection(host)) {
                Result claiming = runClaimingWrite(conn, uploadsTable, uploadsClaim,
                        () -> runWrite(conn, sql.sql, sql.bindings, timeout));
                return new Result(claiming.body(), claiming.replayed(), requestId);
            } catch (JaException e) {
                throw e;
            } catch (SQLException e) {
                throw sqlProblem(e, timeout, requestId);
            }
        }
        // Keyed write (contract B.2.4): auth and validation already ran above,
        // so a replay reaches here only for an allowed caller. The key row
        // and the write commit or roll back together on this connection.
        String table = idempotencyTableFor(host);
        Map<String, Object> fingerprintStep = fingerprintStep(name, params, query, serverParams, null);
        if (uploadsClaim != null) {
            // The fingerprint covers `uploads`, so the same key with
            // different paths is a mismatch and a replay never claims twice
            // (contract B.9).
            fingerprintStep.put("uploads", new ArrayList<>(uploadsClaim));
        }
        String fingerprint = fingerprint(List.of(fingerprintStep));
        String claimTable = uploadsTable;
        List<String> claimPaths = uploadsClaim;
        try (Connection conn = openConnection(host)) {
            Result keyed = runIdempotent(conn, table, idempotencyKey, fingerprint,
                    () -> {
                        Map<String, Object> writeBody = runWrite(conn, sql.sql, sql.bindings, timeout);
                        if (claimTable != null) {
                            UploadTracking.claimUploads(conn, claimTable, claimPaths);
                        }
                        return writeBody;
                    });
            return new Result(keyed.body(), keyed.replayed(), requestId);
        } catch (JaException e) {
            throw e;
        } catch (SQLException e) {
            throw sqlProblem(e, timeout, requestId);
        }
    }

    // --- configuration lookup ------------------------------------------------

    private AdapterConfig.QueryConfig lookup(String name) {
        if (name == null || name.isBlank()) {
            throw problem(400, "bad_request", "Bad request", "query name is missing");
        }
        // A name declared both inline and in the shared manifest is a
        // configuration problem (contract B.3.2): 500, never a guess.
        if (config.manifestDuplicates.contains(name)) {
            throw problem(500, "server_error", "Server error", "query " + name + " is declared both inline and in the query manifest");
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

    private Map<String, Object> authorize(HttpServletRequest request, String operation, String name, boolean write, String requestId) {
        if (auth == null) {
            if (write) {
                HttpSupport.log(config, "auth hook is not configured; v3 " + operation + " is refused", "query " + name, requestId);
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
        context.put("requestId", requestId);
        context.put("server", Map.of());
        context.put("headers", headers(request));
        AuthResult result;
        try {
            result = auth.authorize(context, request);
        } catch (RuntimeException e) {
            HttpSupport.log(config, "auth hook threw for v3 " + operation, e.getMessage(), requestId);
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
                    HttpSupport.log(config, "auth hook server params failed for v3 " + operation, e.getMessage(), requestId);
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
        JsonNode node;
        if (raw instanceof JsonNode jsonNode) {
            // A body read (contract B.2.5): the filter already is a JSON tree.
            node = jsonNode;
        } else if (raw instanceof String text) {
            try {
                node = MAPPER.readTree(text);
            } catch (IOException e) {
                throw problem(400, "bad_request", "Bad request", "filter is not valid JSON");
            }
        } else {
            throw problem(400, "bad_request", "Bad request", "filter must be a JSON array");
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

    private Map<String, Object> readRows(Connection conn, String sql, List<Object> bindings, int timeout) throws SQLException {
        try (PreparedStatement stmt = conn.prepareStatement(sql)) {
            applyTimeout(stmt, timeout);
            bind(stmt, bindings);
            try (ResultSet rs = stmt.executeQuery()) {
                Map<String, Object> out = new LinkedHashMap<>();
                out.put("data", rows(rs));
                return out;
            }
        }
    }

    /**
     * The keyset columns a query declares, validated the way the
     * configuration check (V3ConfigCheck.keysetProblems) validates them:
     * 1 to 3 entries, identifier-pattern columns, none repeated, order
     * asc|desc. A broken declaration on a keyset read is a configuration
     * error (500) so SQL is never built from a bad column.
     */
    private static List<AdapterConfig.KeysetColumn> keysetColumns(AdapterConfig.QueryConfig query) {
        if (query.keyset.size() < 1 || query.keyset.size() > 3) {
            throw problem(500, "server_error", "Server error", "keyset must declare 1 to 3 columns");
        }
        java.util.Set<String> seen = new java.util.HashSet<>();
        for (AdapterConfig.KeysetColumn entry : query.keyset) {
            if (entry.column == null || !COLUMN_PATTERN.matcher(entry.column).matches()) {
                throw problem(500, "server_error", "Server error", "keyset column is not a valid identifier");
            }
            if (!seen.add(entry.column)) {
                throw problem(500, "server_error", "Server error", "keyset column " + entry.column + " is repeated");
            }
            if (!"asc".equals(entry.order) && !"desc".equals(entry.order)) {
                throw problem(500, "server_error", "Server error", "keyset order must be asc or desc");
            }
        }
        return query.keyset;
    }

    /**
     * Decodes and validates a received keyset cursor: base64url of the small
     * JSON object { "v": 1, "values": [...] } — the exact shape
     * {@link #mintCursor} produces. Anything else (not base64url, another
     * version or shape, the wrong number of values, a null or non-scalar
     * value) is 400 bad_request (contract B.6).
     */
    private static List<Object> cursorValues(String cursor, int arity) {
        JaException bad = problem(400, "bad_request", "Bad request", "after is not a valid cursor");
        String text = cursor.trim();
        for (int i = 0; i < text.length(); i++) {
            char ch = text.charAt(i);
            boolean valid = (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')
                    || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_';
            if (!valid) {
                throw bad;
            }
        }
        if (text.length() % 4 == 1) {
            throw bad;
        }
        byte[] bytes;
        try {
            bytes = Base64.getUrlDecoder().decode(text);
        } catch (IllegalArgumentException e) {
            throw bad;
        }
        JsonNode root;
        try {
            root = MAPPER.readTree(bytes);
        } catch (IOException e) {
            throw bad;
        }
        if (root == null || !root.isObject() || root.size() != 2) {
            throw bad;
        }
        JsonNode version = root.get("v");
        JsonNode values = root.get("values");
        if (version == null || !version.isIntegralNumber() || version.intValue() != 1
                || values == null || !values.isArray() || values.size() != arity) {
            throw bad;
        }
        List<Object> out = new ArrayList<>();
        for (JsonNode element : values) {
            if (!element.isValueNode() || element.isNull()) {
                throw bad;
            }
            out.add(HttpSupport.toPlainValue(element));
        }
        return out;
    }

    /**
     * Mints the opaque cursor of one row: base64url of
     * { "v": 1, "values": [...] } with the row's keyset values. The row MUST
     * carry every keyset column with a non-NULL scalar — anything else is a
     * configuration error (500), never a guessed page position (B.6).
     */
    private static String mintCursor(List<AdapterConfig.KeysetColumn> columns, Map<String, Object> row) {
        List<Object> values = new ArrayList<>();
        for (AdapterConfig.KeysetColumn entry : columns) {
            // Row labels arrive in the database's casing (H2 uppercases
            // them); look the configured column up case-insensitively,
            // exactly as the rest of the engine reads labels.
            Object value = row.get(entry.column);
            if (!row.containsKey(entry.column)) {
                for (Map.Entry<String, Object> field : row.entrySet()) {
                    if (field.getKey() != null && field.getKey().equalsIgnoreCase(entry.column)) {
                        value = field.getValue();
                        break;
                    }
                }
            }
            if (value == null
                    || !(value instanceof String || value instanceof Number || value instanceof Boolean)) {
                throw problem(500, "server_error", "Server error",
                        "keyset column " + entry.column + " is missing or NULL in a result row");
            }
            values.add(value);
        }
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("v", 1);
        payload.put("values", values);
        String json = HttpSupport.jsonString(payload);
        return Base64.getUrlEncoder().withoutPadding()
                .encodeToString(json.getBytes(StandardCharsets.UTF_8));
    }

    /**
     * Runs one keyset page (contract B.6): the filtered SQL wrapped exactly
     * as page paging wraps it, plus the portable row-value condition
     * (c1 &gt; ?) OR (c1 = ? AND c2 &gt; ?) (with &lt; for desc columns), the
     * keyset ORDER BY, and a size + 1 LIMIT. All cursor values are bound as
     * positional ?. No COUNT ever runs and no OFFSET grows with depth.
     */
    private Map<String, Object> readKeyset(Connection conn, String sql, List<Object> bindings,
                                           AdapterConfig.QueryConfig query, String name, String after, Long requestedSize, int timeout) throws SQLException {
        List<AdapterConfig.KeysetColumn> columns = keysetColumns(query);
        List<Object> cursorValues = after == null || after.isEmpty() ? null : cursorValues(after, columns.size());
        int maxSize = Math.max(1, config.pagingMaxSize);
        int defaultSize = Math.max(1, config.pagingDefaultSize);
        int size = requestedSize == null ? defaultSize : (int) Math.min(requestedSize, maxSize);

        String condition = "";
        List<Object> keysetBindings = new ArrayList<>();
        if (cursorValues != null) {
            List<String> terms = new ArrayList<>();
            for (int i = 0; i < columns.size(); i++) {
                List<String> equals = new ArrayList<>();
                for (int j = 0; j < i; j++) {
                    equals.add(columns.get(j).column + " = ?");
                    keysetBindings.add(cursorValues.get(j));
                }
                String comparison = "desc".equals(columns.get(i).order) ? "<" : ">";
                equals.add(columns.get(i).column + " " + comparison + " ?");
                keysetBindings.add(cursorValues.get(i));
                terms.add("(" + String.join(" AND ", equals) + ")");
            }
            condition = " WHERE " + String.join(" OR ", terms);
        }
        List<String> orderParts = new ArrayList<>();
        for (AdapterConfig.KeysetColumn entry : columns) {
            orderParts.add(entry.column + " " + entry.order.toUpperCase(Locale.ROOT));
        }
        String pageSql = "SELECT * FROM (" + sql + ") AS ja_page" + condition
                + " ORDER BY " + String.join(", ", orderParts) + " LIMIT ?";
        List<Object> pageBindings = new ArrayList<>(bindings);
        pageBindings.addAll(keysetBindings);
        pageBindings.add(size + 1);
        List<Map<String, Object>> data;
        try (PreparedStatement stmt = conn.prepareStatement(pageSql)) {
            applyTimeout(stmt, timeout);
            bind(stmt, pageBindings);
            try (ResultSet rs = stmt.executeQuery()) {
                data = rows(rs);
            }
        }
        boolean hasMore = data.size() > size;
        if (hasMore) {
            data = new ArrayList<>(data.subList(0, size));
        }
        String next = null;
        if (hasMore) {
            next = mintCursor(columns, data.get(data.size() - 1));
        }
        Map<String, Object> pageInfo = new LinkedHashMap<>();
        pageInfo.put("size", size);
        pageInfo.put("hasMore", hasMore);
        pageInfo.put("next", next);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("data", data);
        out.put("page", pageInfo);
        return out;
    }

    private Map<String, Object> readPaged(Connection conn, String sql, List<Object> bindings, long page, Long requestedSize, boolean wantTotal, int timeout) throws SQLException {
        int maxSize = Math.max(1, config.pagingMaxSize);
        int defaultSize = Math.max(1, config.pagingDefaultSize);
        int size = requestedSize == null ? defaultSize : (int) Math.min(requestedSize, maxSize);
        // The contract caps page at 10000, the same bound v2 applies.
        page = Math.min(page, MAX_PAGE);
        long offset = (page - 1) * (long) size;

        if (!wantTotal) {
            // No COUNT at all: fetch size + 1, return at most size, and let
            // the extra row's presence answer hasMore (contract B.6).
            String pageSql = "SELECT * FROM (" + sql + ") AS ja_page LIMIT ? OFFSET ?";
            List<Object> pageBindings = new ArrayList<>(bindings);
            pageBindings.add(size + 1);
            pageBindings.add(offset);
            List<Map<String, Object>> data;
            try (PreparedStatement stmt = conn.prepareStatement(pageSql)) {
                applyTimeout(stmt, timeout);
                bind(stmt, pageBindings);
                try (ResultSet rs = stmt.executeQuery()) {
                    data = rows(rs);
                }
            }
            boolean hasMore = data.size() > size;
            if (hasMore) {
                data = new ArrayList<>(data.subList(0, size));
            }
            Map<String, Object> pageInfo = new LinkedHashMap<>();
            pageInfo.put("page", page);
            pageInfo.put("size", size);
            pageInfo.put("hasMore", hasMore);
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("data", data);
            out.put("page", pageInfo);
            return out;
        }

        // With a total requested (the default), the COUNT and the page query
        // run on this one connection inside one transaction, ended on every
        // path (contract B.6), so a concurrent write between them cannot
        // make total disagree with the rows. Snapshot isolation is requested
        // only where the database gives a consistent snapshot without read
        // locks (MySQL/MariaDB, PostgreSQL, SQLite — detected from the JDBC
        // DatabaseMetaData product name, the signal this adapter already
        // has); on every other database, SQL Server included, the default
        // isolation level is kept and never raised, because REPEATABLE READ
        // there takes shared locks on everything the COUNT reads.
        boolean previousAutoCommit = conn.getAutoCommit();
        int previousIsolation = conn.getTransactionIsolation();
        int snapshotIsolation = snapshotIsolationFor(conn);
        boolean committed = false;
        try {
            conn.setAutoCommit(false);
            if (snapshotIsolation != previousIsolation) {
                conn.setTransactionIsolation(snapshotIsolation);
            }
            long total;
            String countSql = "SELECT COUNT(*) FROM (" + sql + ") AS ja_count";
            try (PreparedStatement stmt = conn.prepareStatement(countSql)) {
                applyTimeout(stmt, timeout);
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
                applyTimeout(stmt, timeout);
                bind(stmt, pageBindings);
                try (ResultSet rs = stmt.executeQuery()) {
                    data = rows(rs);
                }
            }

            conn.commit();
            committed = true;

            Map<String, Object> pageInfo = new LinkedHashMap<>();
            pageInfo.put("page", page);
            pageInfo.put("size", size);
            pageInfo.put("total", total);

            Map<String, Object> out = new LinkedHashMap<>();
            out.put("data", data);
            out.put("page", pageInfo);
            return out;
        } catch (SQLException e) {
            if (!committed) {
                try {
                    conn.rollback();
                } catch (SQLException ignored) {
                    // The original failure is the one to report.
                }
            }
            throw e;
        } finally {
            // Restore the borrowed connection's mode on every path, so a
            // pooled connection never inherits manual-transaction mode or a
            // raised isolation level.
            try {
                if (conn.getTransactionIsolation() != previousIsolation) {
                    conn.setTransactionIsolation(previousIsolation);
                }
            } catch (SQLException ignored) {
                // The close() in the caller returns pooled connections regardless.
            }
            restoreAutoCommitQuietly(conn, previousAutoCommit);
        }
    }

    /**
     * The transaction isolation a paged read asks for (contract B.6): the
     * database's REPEATABLE READ — the level at which MySQL/MariaDB (already
     * its default), PostgreSQL and SQLite give a consistent snapshot without
     * read locks — when the DatabaseMetaData product name says one of those
     * three, and the connection's current level otherwise (SQL Server and
     * every other database keep their default; never raised). An
     * unreadable product name or an unsupported level also keeps the current
     * level rather than failing the read.
     */
    private static int snapshotIsolationFor(Connection conn) throws SQLException {
        int current = conn.getTransactionIsolation();
        String product = "";
        try {
            product = conn.getMetaData().getDatabaseProductName();
        } catch (SQLException | RuntimeException ignored) {
            return current;
        }
        if (product == null) {
            return current;
        }
        String name = product.toLowerCase(Locale.ROOT);
        boolean snapshotDb = name.contains("mysql") || name.contains("maria")
                || name.contains("postgresql") || name.contains("sqlite");
        if (!snapshotDb) {
            return current;
        }
        int repeatableRead;
        try {
            repeatableRead = conn.getMetaData().supportsTransactionIsolationLevel(Connection.TRANSACTION_REPEATABLE_READ)
                    ? Connection.TRANSACTION_REPEATABLE_READ
                    : current;
        } catch (SQLException | RuntimeException ignored) {
            return current;
        }
        return repeatableRead;
    }

    private Map<String, Object> runWrite(Connection conn, String sql, List<Object> bindings, int timeout) throws SQLException {
        // Some JDBC drivers return generated keys for UPDATEs too (H2 among
        // them). A write reports insertId only for INSERT/REPLACE statements
        // (contract B.2.2/B.2.3), so generated keys are read only then.
        String firstKeyword = sqlFirstKeyword(sql);
        boolean insertStatement = "insert".equals(firstKeyword) || "replace".equals(firstKeyword);
        try (PreparedStatement stmt = conn.prepareStatement(sql,
                insertStatement ? PreparedStatement.RETURN_GENERATED_KEYS : PreparedStatement.NO_GENERATED_KEYS)) {
            applyTimeout(stmt, timeout);
            bind(stmt, bindings);
            int affected = stmt.executeUpdate();
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("affected", affected);
            if (!insertStatement) {
                return out;
            }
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
        byte[] bytes = readBodyBytes(request);
        JsonNode node = parseJsonBytes(bytes);
        if (node == null) {
            throw problem(400, "bad_request", "Bad request",
                    bytes.length == 0 ? "request body is empty" : "request body is not valid JSON");
        }
        return node;
    }

    /** The raw request body, read once (400 on an IO failure, as readJsonBody always answered). */
    private byte[] readBodyBytes(HttpServletRequest request) {
        try {
            return HttpSupport.readBody(request, HttpSupport.MAX_BODY_BYTES);
        } catch (JaException e) {
            throw problem(400, "bad_request", "Bad request", e.getLogDetail());
        } catch (IOException e) {
            throw problem(400, "bad_request", "Bad request", "could not read the request body");
        }
    }

    /** The JSON tree of a body, or null when empty/malformed (the caller decides which 400 that is). */
    private JsonNode parseJsonBytes(byte[] bytes) {
        if (bytes.length == 0) {
            return null;
        }
        try {
            return MAPPER.readTree(bytes);
        } catch (IOException e) {
            return null;
        }
    }

    /**
     * POST body read (contract B.2.5): one read object with real JSON types,
     * answered exactly like the same GET read. Authorization runs before the
     * value validation below, exactly as on the GET path (contract B.8).
     */
    private Map<String, Object> bodyRead(HttpServletRequest request, JsonNode readNode, String requestId) {
        if (readNode == null || !readNode.isObject()) {
            throw problem(400, "bad_request", "Bad request", "read must be a JSON object");
        }
        String name = textField(readNode.has("name") ? readNode.get("name") : null, "name");
        Map<String, Object> serverParams = authorize(request, "read", name, false, requestId);
        AdapterConfig.QueryConfig query = lookup(name);
        if (!query.isV3Read()) {
            throw problem(405, "wrong_method", "Wrong method", "query " + name + " is not a read query");
        }

        var fields = readNode.fieldNames();
        while (fields.hasNext()) {
            String key = fields.next();
            if (!"name".equals(key) && !"params".equals(key) && !"filter".equals(key)
                    && !"page".equals(key) && !"size".equals(key) && !"total".equals(key)
                    && !"after".equals(key)) {
                throw problem(400, "bad_request", "Bad request", "unknown read field " + key);
            }
        }
        Map<String, Object> params = parseParams(readNode.get("params"), query.params, query.arrayParams, query.serverParams, "params", serverParams);
        FilterBuild filters = parseFilters(readNode.get("filter"), query);

        // Paging keeps its real JSON types (contract B.2.5): page/size are
        // numbers and total is a boolean; the GET string forms are refused,
        // never guessed. Without page, size/total are ignored exactly as on
        // GET — including their types — because no paging is validated.
        Long page = nativeLongField(readNode.get("page"), "page");
        Long size = null;
        boolean wantTotal = true;
        if (page != null) {
            size = nativeLongField(readNode.get("size"), "size");
            JsonNode totalNode = readNode.get("total");
            if (totalNode != null && !totalNode.isNull()) {
                if (!totalNode.isBoolean()) {
                    throw problem(400, "bad_request", "Bad request", "total must be a JSON boolean");
                }
                wantTotal = totalNode.booleanValue();
            }
        } else {
            size = null; // size without page is ignored (after keeps its size below)
        }

        // Keyset paging (contract B.2.5/B.6): `after` is null (first page) or
        // a cursor string; size beside it keeps its JSON type. It never mixes
        // with page/total, and it needs a declared keyset.
        boolean hasAfter = readNode.has("after");
        String after = null;
        if (hasAfter) {
            JsonNode afterNode = readNode.get("after");
            if (afterNode == null || afterNode.isNull() || afterNode.isMissingNode()) {
                after = "";
            } else if (afterNode.isTextual()) {
                after = afterNode.asText();
            } else {
                throw problem(400, "bad_request", "Bad request", "after must be a string or null");
            }
            if (page == null) {
                size = nativeLongField(readNode.get("size"), "size");
            }
            if (page != null) {
                throw problem(400, "bad_request", "Bad request", "after cannot be combined with page");
            }
            if (readNode.has("total")) {
                throw problem(400, "bad_request", "Bad request", "after cannot be combined with total");
            }
            if (!query.hasKeyset) {
                throw problem(400, "bad_request", "Bad request", "query " + name + " does not declare a keyset");
            }
        }
        return executeRead(query, name, params, filters, page, size, wantTotal, hasAfter, after, requestId);
    }

    /** An integer JSON number (or null when absent); a string is refused — body reads never guess types. */
    private static Long nativeLongField(JsonNode node, String label) {
        if (node == null || node.isNull() || node.isMissingNode()) {
            return null;
        }
        if (!node.isIntegralNumber()) {
            throw problem(400, "bad_request", "Bad request", label + " must be an integer");
        }
        long value = node.longValue();
        if (value < 1) {
            throw problem(400, "bad_request", "Bad request", label + " must be at least 1");
        }
        return value;
    }

    /**
     * POST batch read (contract B.2.6): 1 to 20 independent entries, each
     * authorized, validated and run on its own in order — no transaction
     * across entries, and one entry failing does not stop the others. Only a
     * malformed envelope is a 400 for the whole request.
     */
    private Map<String, Object> batchReads(HttpServletRequest request, JsonNode readsNode, String requestId) {
        if (readsNode == null || !readsNode.isArray()) {
            throw problem(400, "bad_request", "Bad request", "reads must be a JSON array");
        }
        if (readsNode.isEmpty() || readsNode.size() > 20) {
            throw problem(400, "bad_request", "Bad request", "reads must hold 1 to 20 entries");
        }
        for (JsonNode entry : readsNode) {
            if (entry == null || !entry.isObject()) {
                throw problem(400, "bad_request", "Bad request", "each reads entry must be a JSON object");
            }
        }

        List<Map<String, Object>> results = new ArrayList<>();
        for (JsonNode entry : readsNode) {
            Map<String, Object> result = new LinkedHashMap<>();
            try {
                Map<String, Object> body = bodyRead(request, entry, requestId);
                result.put("status", 200);
                result.put("body", body);
            } catch (JaException e) {
                String detail = config != null && config.debug ? e.getLogDetail() : null;
                if (e.isV3()) {
                    result.put("status", e.getStatus());
                    result.put("body", HttpSupport.problemBody(e.getProblemCode(), e.getProblemTitle(), e.getStatus(), detail, e.getStep()));
                } else {
                    // A v2-shaped refusal raised mid-read hands the caller the
                    // same status/code mapping the servlet applies (B.7).
                    int status = e.getStatus();
                    String code;
                    String title;
                    switch (status) {
                        case 405 -> { code = "wrong_method"; title = "Wrong method"; }
                        case 500 -> { code = "server_error"; title = "Server error"; }
                        default -> { code = "bad_request"; title = "Bad request"; }
                    }
                    int mapped = status == 200 ? 400 : status;
                    result.put("status", mapped);
                    result.put("body", HttpSupport.problemBody(code, title, mapped, detail, null));
                }
            }
            results.add(result);
        }
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("results", results);
        return out;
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
        // The {filters} marker count is shared with the configuration check
        // (V3ConfigCheck.countMarkers), so the two cannot drift.
        return V3ConfigCheck.countMarkers(haystack);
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

    /**
     * The effective per-statement time limit in whole seconds for one query
     * (contract B.3.1): the query's own timeout when positive, else the
     * adapter-wide queryTimeout default, else 0 (no limit). An invalid
     * configured value (the 0 sentinel) is treated as unset at request
     * time; the configuration check reports it.
     */
    private int effectiveTimeout(AdapterConfig.QueryConfig query) {
        if (query != null && query.timeout != null && query.timeout > 0) {
            return query.timeout;
        }
        return config != null && config.queryTimeout != null && config.queryTimeout > 0
                ? config.queryTimeout : 0;
    }

    /** Applies the limit with Statement.setQueryTimeout (seconds); 0 leaves the driver default. */
    private static void applyTimeout(PreparedStatement stmt, int timeoutSeconds) throws SQLException {
        if (timeoutSeconds > 0) {
            stmt.setQueryTimeout(timeoutSeconds);
        }
    }

    /**
     * True when a JDBC failure reports a statement stopped by a query
     * timeout (contract B.3.1) — and only these signals, nothing more:
     * a {@link java.sql.SQLTimeoutException} anywhere in the chain (what
     * {@code setQueryTimeout} raises on JDBC 4 drivers, including
     * mssql-jdbc and MySQL Connector/J), SQLState {@code 57014}
     * (PostgreSQL query_canceled / statement_timeout), SQLState
     * {@code HYT00} or {@code HY008} (the ODBC timeout states; SQL
     * Server's "Query timeout expired" arrives as HYT00), and vendor
     * error {@code 3024} (MySQL MAX_EXECUTION_TIME). SQL Server error
     * 105 is deliberately NOT one ("Unclosed quotation mark after the
     * character string" — a syntax error). Anything else keeps the
     * generic 500.
     */
    static boolean isTimeoutError(SQLException e) {
        if (e instanceof java.sql.SQLTimeoutException) {
            return true;
        }
        for (SQLException current = e; current != null; current = current.getNextException()) {
            if (current instanceof java.sql.SQLTimeoutException) {
                return true;
            }
            String state = current.getSQLState();
            int code = current.getErrorCode();
            if ("57014".equals(state) || "HYT00".equals(state) || "HY008".equals(state) || code == 3024) {
                return true;
            }
        }
        return false;
    }

    /** The 504 timeout problem for a statement stopped by its limit, or null when it was not one. */
    private static JaException timeoutProblem(SQLException e, int timeoutSeconds, Integer step) {
        if (timeoutSeconds <= 0 || !isTimeoutError(e)) {
            return null;
        }
        String detail = "sql error: " + e.getMessage() + " (query timeout after " + timeoutSeconds + "s)";
        return step == null
                ? problem(504, "timeout", "Query timeout", detail)
                : problem(504, "timeout", "Query timeout", detail, step);
    }

    /** Maps a query SQLException onto the 504 timeout problem when the limit stopped it, else the existing 500. */
    private JaException sqlProblem(SQLException e, int timeoutSeconds, String requestId) {
        JaException timeout = timeoutProblem(e, timeoutSeconds, null);
        if (timeout != null) {
            HttpSupport.log(config, "v3 query timeout", timeout.getLogDetail(), requestId);
            return timeout;
        }
        return problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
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
                                Map<String, Integer> refs, Long expect,
                                Map<String, Object> fingerprintStep) {
    }

    /**
     * Batch write (contract B.2.3): 1 to 50 write steps in one database
     * transaction, all or nothing. The auth hook runs for every step and every
     * step's parameters are validated before the transaction starts; then the
     * steps run in order on one connection. Any database error, a failed
     * expect.affected, or a missing referenced insert id rolls the whole batch
     * back; refusals carry the failing step index.
     */
    private Result batch(HttpServletRequest request, JsonNode batchNode, String idempotencyKey, List<String> uploadsClaim, String requestId) {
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

                Map<String, Object> serverParams = authorize(request, "write", name, true, requestId);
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

                // Fingerprint input only (contract B.2.4): the client's own
                // step shape, with $insertId references and expect as sent.
                ObjectNode fingerprintNode = MAPPER.createObjectNode();
                fingerprintNode.set("name", MAPPER.valueToTree(name));
                fingerprintNode.set("params", step.get("params") == null ? MAPPER.createObjectNode() : step.get("params"));
                fingerprintNode.set("expect", step.has("expect") ? step.get("expect") : MAPPER.nullNode());
                Map<String, Object> serverValues = new LinkedHashMap<>();
                for (String serverName : query.serverParams) {
                    if (serverParams.containsKey(serverName)) {
                        serverValues.put(serverName, serverParams.get(serverName));
                    }
                }
                fingerprintNode.set("server", MAPPER.valueToTree(serverValues));
                prepared.add(new PreparedStep(query, name, params.values, refs, expect,
                        HttpSupport.toPlainMap(fingerprintNode)));
            } catch (JaException e) {
                // A step-tied refusal (validation, auth, expect, insert
                // id) carries its index; an idempotency resolution never
                // does, since it is not tied to one step.
                if (e.getStep() != null
                        || "idempotency_mismatch".equals(e.getProblemCode())
                        || "idempotency_in_progress".equals(e.getProblemCode())) {
                    throw e;
                }
                throw problem(e.getStatus(), e.getProblemCode(), e.getProblemTitle(), e.getLogDetail(), index);
            }
        }

        // Upload claiming (contract B.9): resolved for the batch's shared
        // connection before anything runs.
        String uploadsTable = null;
        if (uploadsClaim != null) {
            uploadsTable = UploadTracking.tableFor(config, sharedConnection);
        }

        // Phase 2: one transaction on the shared connection. Every failure
        // rolls back; the transaction never stays open. A keyed batch inserts
        // its key row inside this same transaction (contract B.2.4).
        String idempotencyTable = null;
        String batchFingerprint = null;
        if (idempotencyKey != null) {
            idempotencyTable = idempotencyTableFor(sharedHost);
            List<Map<String, Object>> steps = new ArrayList<>();
            for (PreparedStep step : prepared) {
                steps.add(step.fingerprintStep());
            }
            if (uploadsClaim != null) {
                Map<String, Object> uploadsStep = new LinkedHashMap<>();
                uploadsStep.put("uploads", new ArrayList<>(uploadsClaim));
                steps.add(uploadsStep);
            }
            batchFingerprint = fingerprint(steps);
        }
        try (Connection conn = openConnection(sharedHost)) {
            boolean previousAutoCommit = conn.getAutoCommit();
            conn.setAutoCommit(false);
            List<Map<String, Object>> results = new ArrayList<>();
            try {
                if (idempotencyKey != null) {
                    // First touch of the key inside the batch transaction. A
                    // duplicate rolls back and is resolved by lookup (contract
                    // B.2.4), never by driver error codes alone.
                    try {
                        insertIdempotencyKey(conn, idempotencyTable, idempotencyKey, batchFingerprint);
                    } catch (SQLException insertFailure) {
                        rollbackQuietly(conn);
                        restoreAutoCommitQuietly(conn, previousAutoCommit);
                        return resolveIdempotencyConflict(conn, idempotencyTable, idempotencyKey, batchFingerprint, insertFailure);
                    }
                }
                for (int index = 0; index < prepared.size(); index++) {
                    PreparedStep step = prepared.get(index);
                    SqlBinds built = bindStepAtExecution(step, results, index);
                    Map<String, Object> result;
                    int stepTimeout = effectiveTimeout(step.query());
                    try {
                        result = runWrite(conn, built.sql, built.bindings, stepTimeout);
                    } catch (SQLException e) {
                        JaException timeoutProblem = timeoutProblem(e, stepTimeout, index);
                        if (timeoutProblem != null) {
                            throw timeoutProblem;
                        }
                        throw problem(500, "server_error", "Server error", "database error at step " + index + ": " + e.getMessage(), index);
                    }
                    // Some drivers return generated keys for UPDATEs too, which
                    // inside a batch would report an id the step did not insert.
                    // A batch step reports insertId only for INSERT/REPLACE
                    // (contract B.2.3); runWrite applies the same rule to
                    // single writes (contract B.2.2).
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
                if (uploadsTable != null) {
                    UploadTracking.claimUploads(conn, uploadsTable, uploadsClaim);
                }
                if (idempotencyKey != null) {
                    Map<String, Object> successBody = new LinkedHashMap<>();
                    successBody.put("results", results);
                    storeIdempotencyBody(conn, idempotencyTable, idempotencyKey, successBody);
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
            return new Result(out, false, requestId);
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

    // --- idempotency keys (contract B.2.4) -----------------------------------

    // The idempotency table identifier pattern lives in V3ConfigCheck
    // (idempotencyTableValid); the check and the request path share it.

    /**
     * The Idempotency-Key header of a write request, validated. Null when the
     * header is absent; a present but malformed value is 400 bad_request.
     */
    private static String idempotencyKeyOf(HttpServletRequest request) {
        String key = request.getHeader("Idempotency-Key");
        if (key == null) {
            return null;
        }
        if (key.isEmpty() || key.length() > 128) {
            throw problem(400, "bad_request", "Bad request", "Idempotency-Key must be 1 to 128 visible ASCII characters");
        }
        for (int i = 0; i < key.length(); i++) {
            char c = key.charAt(i);
            if (c < 0x21 || c > 0x7E) {
                throw problem(400, "bad_request", "Bad request", "Idempotency-Key must be 1 to 128 visible ASCII characters");
            }
        }
        return key;
    }

    /**
     * The configured idempotency table of a connection (host): the site
     * creates it and names it as idempotency_table. No table configured means
     * a keyed request is refused (400) before the write runs; a name that is
     * not a plain or schema-qualified identifier is a configuration error
     * (500).
     */
    private static String idempotencyTableFor(AdapterConfig.HostConfig host) {
        String table = host.idempotencyTable;
        if (table == null || table.isBlank()) {
            throw problem(400, "bad_request", "Bad request",
                    "Idempotency-Key sent but no idempotency table is configured for this connection");
        }
        if (!V3ConfigCheck.idempotencyTableValid(table)) {
            throw problem(500, "server_error", "Server error", "configured idempotency table name is not a valid identifier");
        }
        return table;
    }

    /**
     * One fingerprint step: the query name, the client parameter values as
     * sent (batch $insertId references included), the expectation when the
     * step declared one, and the server values actually bound.
     */
    private static Map<String, Object> fingerprintStep(String name, Map<String, Object> params,
                                                       AdapterConfig.QueryConfig query, Map<String, Object> serverParams,
                                                       JsonNode expectNode) {
        Map<String, Object> step = new LinkedHashMap<>();
        step.put("name", name);
        step.put("params", params);
        if (expectNode != null) {
            step.put("expect", HttpSupport.toPlainValue(expectNode));
        }
        Map<String, Object> serverValues = new LinkedHashMap<>();
        for (String serverName : query.serverParams) {
            if (serverParams.containsKey(serverName)) {
                serverValues.put(serverName, serverParams.get(serverName));
            }
        }
        step.put("server", serverValues);
        return step;
    }

    /**
     * The opaque request fingerprint: a SHA-256 hash of the canonical JSON
     * of the steps in order. Adapter-defined and opaque (contract B.2.4).
     */
    private static String fingerprint(List<Map<String, Object>> steps) {
        String canonical = canonicalJson(steps);
        MessageDigest digest;
        try {
            digest = MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException e) {
            throw problem(500, "server_error", "Server error", "hash unavailable");
        }
        byte[] hash = digest.digest(canonical.getBytes(StandardCharsets.UTF_8));
        StringBuilder hex = new StringBuilder(hash.length * 2);
        for (byte b : hash) {
            hex.append(Character.forDigit((b >> 4) & 0xF, 16));
            hex.append(Character.forDigit(b & 0xF, 16));
        }
        return hex.toString();
    }

    /**
     * Canonical JSON: object keys sorted, values tagged by type so that e.g.
     * the number 1, the string "1" and true never collide.
     */
    private static String canonicalJson(Object value) {
        StringBuilder sb = new StringBuilder();
        appendCanonical(sb, value);
        return sb.toString();
    }

    @SuppressWarnings("unchecked")
    private static void appendCanonical(StringBuilder sb, Object value) {
        if (value == null) {
            sb.append("{\"t\":\"null\"}");
            return;
        }
        if (value instanceof String text) {
            sb.append("{\"t\":\"s\",\"v\":").append(HttpSupport.jsonString(text)).append('}');
            return;
        }
        if (value instanceof Boolean flag) {
            sb.append("{\"t\":\"b\",\"v\":").append(flag ? "true" : "false").append('}');
            return;
        }
        if (value instanceof Number number) {
            sb.append("{\"t\":\"n\",\"v\":").append(HttpSupport.jsonString(number.toString())).append('}');
            return;
        }
        if (value instanceof Map<?, ?> map) {
            List<String> keys = new ArrayList<>();
            for (Object key : map.keySet()) {
                keys.add(String.valueOf(key));
            }
            keys.sort(null);
            sb.append('{');
            boolean first = true;
            for (String key : keys) {
                if (!first) {
                    sb.append(',');
                }
                first = false;
                sb.append(HttpSupport.jsonString(key)).append(':');
                appendCanonical(sb, map.get(key));
            }
            sb.append('}');
            return;
        }
        if (value instanceof List<?> list) {
            sb.append('[');
            for (int i = 0; i < list.size(); i++) {
                if (i > 0) {
                    sb.append(',');
                }
                appendCanonical(sb, list.get(i));
            }
            sb.append(']');
            return;
        }
        if (value instanceof JsonNode node) {
            appendCanonical(sb, HttpSupport.toPlainValue(node));
            return;
        }
        sb.append("{\"t\":\"s\",\"v\":").append(HttpSupport.jsonString(String.valueOf(value))).append('}');
    }

    private static void insertIdempotencyKey(Connection conn, String table, String key, String fingerprint) throws SQLException {
        String sql = "INSERT INTO " + table
                + " (idempotency_key, fingerprint, response_body, created_at) VALUES (?, ?, NULL, ?)";
        try (PreparedStatement stmt = conn.prepareStatement(sql)) {
            stmt.setString(1, key);
            stmt.setString(2, fingerprint);
            stmt.setTimestamp(3, new Timestamp(System.currentTimeMillis()));
            stmt.executeUpdate();
        }
    }

    private static void storeIdempotencyBody(Connection conn, String table, String key, Map<String, Object> body) throws SQLException {
        String sql = "UPDATE " + table + " SET response_body = ? WHERE idempotency_key = ?";
        try (PreparedStatement stmt = conn.prepareStatement(sql)) {
            stmt.setString(1, HttpSupport.jsonString(body));
            stmt.setString(2, key);
            stmt.executeUpdate();
        }
    }

    /** One stored idempotency row: its fingerprint and body (null while running). */
    private record StoredRow(String fingerprint, String body) {
    }

    private static StoredRow lookupIdempotency(Connection conn, String table, String key) throws SQLException {
        String sql = "SELECT fingerprint, response_body FROM " + table + " WHERE idempotency_key = ?";
        try (PreparedStatement stmt = conn.prepareStatement(sql)) {
            stmt.setString(1, key);
            try (ResultSet rs = stmt.executeQuery()) {
                if (!rs.next()) {
                    return null;
                }
                String storedFingerprint = rs.getString(1);
                String storedBody = rs.getString(2);
                return new StoredRow(storedFingerprint == null ? "" : storedFingerprint, storedBody);
            }
        }
    }

    private static void rollbackQuietly(Connection conn) {
        try {
            conn.rollback();
        } catch (SQLException rollbackFailure) {
            HttpSupport.log(null, "idempotency rollback failed", rollbackFailure.getMessage());
        }
    }

    private static void restoreAutoCommitQuietly(Connection conn, boolean previousAutoCommit) {
        try {
            conn.setAutoCommit(previousAutoCommit);
        } catch (SQLException ignored) {
            // The close() in the caller returns pooled connections regardless.
        }
    }

    /**
     * Resolves a keyed request whose key insert failed, by looking the key up
     * (contract B.2.4): same fingerprint with a body is a replay, a different
     * fingerprint a mismatch, a body-less row a request still running. No row
     * (or an unreadable table) answers the original error. The caller has
     * already rolled its transaction back.
     */
    private static Result resolveIdempotencyConflict(Connection conn, String table, String key, String fingerprint, SQLException failure) {
        StoredRow row;
        try {
            row = lookupIdempotency(conn, table, key);
        } catch (SQLException lookupFailure) {
            row = null;
        }
        if (row != null) {
            if (!row.fingerprint().equals(fingerprint)) {
                throw problem(409, "idempotency_mismatch", "Idempotency mismatch",
                        "Idempotency-Key was already used for a different request");
            }
            if (row.body() != null && !row.body().isBlank()) {
                try {
                    JsonNode stored = MAPPER.readTree(row.body());
                    Map<String, Object> plain = HttpSupport.plainObject(stored);
                    if (plain != null) {
                        return new Result(plain, true);
                    }
                } catch (IOException ignored) {
                    // A body that does not parse cannot be replayed; fall
                    // through to the in-progress answer below.
                }
            }
            throw problem(409, "idempotency_in_progress", "Idempotency in progress",
                    "another request with this Idempotency-Key is still running");
        }
        throw problem(500, "server_error", "Server error", "database error: " + failure.getMessage());
    }

    /** One keyed write body to run inside the idempotency transaction. */
    private interface IdempotentRun {
        Map<String, Object> run() throws SQLException;
    }

    /**
     * Runs one claiming single write in a transaction (contract B.9): the
     * write and its claims commit or roll back together. Any failure rolls
     * back, restoring the borrowed connection's auto-commit on every path,
     * exactly like the keyed runner.
     */
    private static Result runClaimingWrite(Connection conn, String table, List<String> paths,
                                           IdempotentRun run) throws SQLException {
        boolean previousAutoCommit = conn.getAutoCommit();
        conn.setAutoCommit(false);
        boolean committed = false;
        try {
            Map<String, Object> body;
            try {
                body = run.run();
            } catch (SQLException e) {
                throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
            }
            UploadTracking.claimUploads(conn, table, paths);
            conn.commit();
            committed = true;
            return new Result(body, false);
        } catch (JaException e) {
            if (!committed) {
                rollbackQuietly(conn);
            }
            throw e;
        } catch (SQLException e) {
            if (!committed) {
                rollbackQuietly(conn);
            }
            throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
        } finally {
            restoreAutoCommitQuietly(conn, previousAutoCommit);
        }
    }

    /**
     * Runs one keyed single write in a transaction with its key row (contract
     * B.2.4): insert the key, run the write, store the success body, commit.
     * Any failure rolls back, so a failed request leaves no key behind. A
     * failed key insert rolls back and is resolved by lookup.
     */
    private static Result runIdempotent(Connection conn, String table, String key, String fingerprint, IdempotentRun run) throws SQLException {
        boolean previousAutoCommit = conn.getAutoCommit();
        conn.setAutoCommit(false);
        boolean committed = false;
        try {
            try {
                insertIdempotencyKey(conn, table, key, fingerprint);
            } catch (SQLException insertFailure) {
                rollbackQuietly(conn);
                restoreAutoCommitQuietly(conn, previousAutoCommit);
                return resolveIdempotencyConflict(conn, table, key, fingerprint, insertFailure);
            }
            Map<String, Object> body;
            try {
                body = run.run();
            } catch (SQLException e) {
                throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
            }
            storeIdempotencyBody(conn, table, key, body);
            conn.commit();
            committed = true;
            return new Result(body, false);
        } catch (SQLException e) {
            if (!committed) {
                rollbackQuietly(conn);
            }
            throw problem(500, "server_error", "Server error", "sql error: " + e.getMessage());
        } finally {
            restoreAutoCommitQuietly(conn, previousAutoCommit);
        }
    }
}

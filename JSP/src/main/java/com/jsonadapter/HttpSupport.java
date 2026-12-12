package com.jsonadapter;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.PrintWriter;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.logging.Level;
import java.util.logging.Logger;

public final class HttpSupport {
    private static final Logger LOG = Logger.getLogger(HttpSupport.class.getName());
    private static final ObjectMapper MAPPER = new ObjectMapper();

    /**
     * The largest JSON body the adapter parses. The PHP reference relies on
     * post_max_size (8M by default) for the same protection; without a cap a
     * request body is read into the heap before anything is validated.
     */
    public static final long MAX_BODY_BYTES = 16L * 1024 * 1024;

    private HttpSupport() {
    }

    public static ObjectMapper mapper() {
        return MAPPER;
    }

    public static void writeJson(HttpServletResponse response, int status, Map<String, Object> body) throws IOException {
        writeJson(response, status, body, null);
    }

    /**
     * Writes a v3 success response. When {@code requestId} is set it rides
     * the X-Request-Id response header (contract B.8); the v2 writer never
     * passes one, so v2 responses stay untouched.
     */
    public static void writeJson(HttpServletResponse response, int status, Map<String, Object> body, String requestId) throws IOException {
        response.setStatus(status);
        response.setContentType("application/json; charset=utf-8");
        response.setHeader("X-Content-Type-Options", "nosniff");
        response.setHeader("Cache-Control", "no-store");
        if (requestId != null && !requestId.isBlank()) {
            response.setHeader("X-Request-Id", requestId);
        }
        try (PrintWriter writer = response.getWriter()) {
            writer.write(MAPPER.writeValueAsString(body));
        }
    }

    public static void writeProblem(HttpServletResponse response, int status, String code, String title, String detail) throws IOException {
        writeProblem(response, status, code, title, detail, null);
    }

    public static void writeProblem(HttpServletResponse response, int status, String code, String title, String detail, Integer step) throws IOException {
        writeProblem(response, status, code, title, detail, step, null);
    }

    /** A v3 problem response; {@code requestId} (contract B.8) rides the X-Request-Id header when set. */
    public static void writeProblem(HttpServletResponse response, int status, String code, String title, String detail, Integer step, String requestId) throws IOException {
        response.setStatus(status);
        response.setContentType("application/problem+json; charset=utf-8");
        response.setHeader("X-Content-Type-Options", "nosniff");
        response.setHeader("Cache-Control", "no-store");
        if (requestId != null && !requestId.isBlank()) {
            response.setHeader("X-Request-Id", requestId);
        }
        Map<String, Object> body = problemBody(code, title, status, detail, step);
        try (PrintWriter writer = response.getWriter()) {
            writer.write(MAPPER.writeValueAsString(body));
        }
    }

    public static Map<String, Object> problemBody(String code, String title, int status, String detail) {
        return problemBody(code, title, status, detail, null);
    }

    public static Map<String, Object> problemBody(String code, String title, int status, String detail, Integer step) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("type", "about:blank");
        body.put("title", title);
        body.put("status", status);
        body.put("code", code);
        // Batch failures (contract B.2.3) name the failing step; other problems omit it.
        if (step != null) {
            body.put("step", step);
        }
        if (detail != null && !detail.isBlank()) {
            body.put("detail", detail);
        }
        return body;
    }

    public static Map<String, Object> errorBody(AdapterConfig config, String message, String detail) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("code", 0);
        body.put("message", message);
        if (config != null && config.debug && detail != null && !detail.isBlank()) {
            body.put("detail", detail);
        }
        return body;
    }

    public static void log(AdapterConfig config, String message, String detail) {
        log(config, message, detail, null);
    }

    /**
     * Logs with the v3 request id (contract B.8) when one is set, so a
     * failed client request matches its server log lines by the id alone.
     */
    public static void log(AdapterConfig config, String message, String detail, String requestId) {
        String prefix = requestId == null || requestId.isBlank() ? "" : "request_id=" + requestId + " ";
        if (detail == null || detail.isBlank()) {
            LOG.warning(prefix + message);
        } else {
            LOG.log(Level.WARNING, prefix + message + " :: " + detail);
        }
    }

    /**
     * Logs one v3 configuration problem (the configuration check,
     * docs/backend-contract.md Part B) at WARNING level: the problem is a
     * deployment mistake the site must see in the server log at startup,
     * alongside the other configuration diagnostics this adapter emits
     * through {@link #log}.
     */
    public static void logConfigProblem(AdapterConfig config, String problem) {
        log(config, "v3 configuration problem", problem);
    }

    /**
     * Reads the request body with a hard size cap. An oversized body raises
     * the v2 refusal shape ("bad request" at the handled-refusal status); the
     * v3 engine translates it onto the problem table.
     */
    public static byte[] readBody(HttpServletRequest request, long maxBytes) throws IOException {
        try (InputStream in = request.getInputStream()) {
            if (in == null) {
                return new byte[0];
            }
            ByteArrayOutputStream buffer = new ByteArrayOutputStream();
            byte[] chunk = new byte[8192];
            long total = 0;
            int read;
            while ((read = in.read(chunk)) != -1) {
                total += read;
                if (total > maxBytes) {
                    throw new JaException("bad request", "request body exceeds " + maxBytes + " bytes");
                }
                buffer.write(chunk, 0, read);
            }
            return buffer.toByteArray();
        }
    }

    public static Map<String, Object> parseQueryPayload(HttpServletRequest request) throws IOException {
        String method = request.getMethod().toUpperCase();
        if ("GET".equals(method)) {
            return parseQueryString(request.getQueryString());
        }
        String contentType = request.getContentType() == null ? "" : request.getContentType().toLowerCase();
        if (contentType.contains("application/json")) {
            byte[] bytes = readBody(request, MAX_BODY_BYTES);
            if (bytes.length == 0) {
                return new LinkedHashMap<>();
            }
            JsonNode node;
            try {
                node = MAPPER.readTree(bytes);
            } catch (JsonProcessingException e) {
                // The PHP reference answers the handled-refusal shape, not a
                // 500, when the write body is not valid JSON.
                throw new JaException("bad request", "request body is not a JSON object");
            }
            if (!node.isObject()) {
                throw new JaException("bad request", "JSON body must be an object");
            }
            return toPlainMap((ObjectNode) node);
        }
        // Fallback for form-encoded bodies (capped like the JSON one).
        return parseQueryString(new String(readBody(request, MAX_BODY_BYTES), StandardCharsets.UTF_8));
    }

    public static Map<String, Object> parseQueryString(String queryString) {
        Map<String, Object> root = new LinkedHashMap<>();
        if (queryString == null || queryString.isBlank()) {
            return root;
        }
        String[] pairs = queryString.split("&");
        for (String pair : pairs) {
            if (pair.isEmpty()) {
                continue;
            }
            int eq = pair.indexOf('=');
            String rawKey = eq >= 0 ? pair.substring(0, eq) : pair;
            String rawValue = eq >= 0 ? pair.substring(eq + 1) : "";
            String key = urlDecode(rawKey);
            String value = urlDecode(rawValue);
            assignQueryValue(root, key, value);
        }
        return root;
    }

    @SuppressWarnings("unchecked")
    private static void assignQueryValue(Map<String, Object> root, String key, String value) {
        // Supports shapes like ja_param[]=1, ja_param[0][key]=v, ja_paging[page]=2, ja_filter[0][column]=age
        List<String> parts = parseKeyParts(key);
        if (parts.isEmpty()) {
            return;
        }
        Object current = root;
        for (int i = 0; i < parts.size(); i++) {
            String part = parts.get(i);
            boolean last = i == parts.size() - 1;
            String next = last ? null : parts.get(i + 1);
            boolean nextIndex = next != null && isIndexToken(next);

            if (current instanceof Map) {
                Map<String, Object> map = (Map<String, Object>) current;
                if (last) {
                    if ("".equals(part)) {
                        // key[]=value => append
                        // Represent as list under special "" is not expected; treat as scalar.
                        map.put(part, value);
                    } else {
                        Object existing = map.get(part);
                        if (existing instanceof List && "".equals(next)) {
                            ((List<Object>) existing).add(value);
                        } else {
                            map.put(part, value);
                        }
                    }
                } else if ("".equals(part)) {
                    // Should not happen for top-level; ignore.
                    return;
                } else {
                    Object existing = map.get(part);
                    if (existing == null) {
                        Object created = nextIndex ? new ArrayList<Object>() : new LinkedHashMap<String, Object>();
                        // handle param[]=1 style where next is "" in list context
                        if ("".equals(next)) {
                            created = new ArrayList<Object>();
                        }
                        map.put(part, created);
                        current = created;
                    } else {
                        current = existing;
                    }
                }
            } else if (current instanceof List) {
                List<Object> list = (List<Object>) current;
                if ("".equals(part)) {
                    if (last) {
                        list.add(value);
                        return;
                    }
                    Object created = "".equals(next) || nextIndex ? new ArrayList<Object>() : new LinkedHashMap<String, Object>();
                    if ("".equals(next)) {
                        // nested [] not expected
                        created = value;
                        list.add(created);
                        return;
                    }
                    list.add(created);
                    current = created;
                } else if (isIndexToken(part)) {
                    int index = Integer.parseInt(part);
                    while (list.size() <= index) {
                        list.add(null);
                    }
                    if (last) {
                        list.set(index, value);
                        return;
                    }
                    Object existing = list.get(index);
                    if (existing == null) {
                        Object created = "".equals(next) ? new ArrayList<Object>() : (nextIndex ? new ArrayList<Object>() : new LinkedHashMap<String, Object>());
                        list.set(index, created);
                        current = created;
                    } else {
                        current = existing;
                    }
                } else {
                    // Mixed shape not expected; ignore.
                    return;
                }
            } else {
                return;
            }
        }
    }

    private static List<String> parseKeyParts(String key) {
        List<String> parts = new ArrayList<>();
        int start = 0;
        int bracket = key.indexOf('[');
        if (bracket < 0) {
            parts.add(key);
            return parts;
        }
        parts.add(key.substring(0, bracket));
        start = bracket;
        while (start < key.length()) {
            int end = key.indexOf(']', start);
            if (end < 0) {
                parts.add(key.substring(start + 1));
                break;
            }
            parts.add(key.substring(start + 1, end));
            start = end + 1;
            if (start < key.length() && key.charAt(start) != '[') {
                // malformed remainder
                parts.add(key.substring(start));
                break;
            }
        }
        return parts;
    }

    private static boolean isIndexToken(String token) {
        if (token == null || token.isEmpty()) {
            return false;
        }
        for (int i = 0; i < token.length(); i++) {
            if (!Character.isDigit(token.charAt(i))) {
                return false;
            }
        }
        return true;
    }

    private static String urlDecode(String value) {
        return URLDecoder.decode(value, StandardCharsets.UTF_8);
    }

    public static Map<String, Object> toPlainMap(ObjectNode node) {
        Map<String, Object> map = new LinkedHashMap<>();
        node.fieldNames().forEachRemaining(name -> map.put(name, toPlainValue(node.get(name))));
        return map;
    }

    public static Object toPlainValue(JsonNode node) {
        if (node == null || node.isNull()) {
            return null;
        }
        if (node.isObject()) {
            Map<String, Object> map = new LinkedHashMap<>();
            node.fieldNames().forEachRemaining(name -> map.put(name, toPlainValue(node.get(name))));
            return map;
        }
        if (node.isArray()) {
            List<Object> list = new ArrayList<>();
            for (JsonNode item : node) {
                list.add(toPlainValue(item));
            }
            return list;
        }
        if (node.isBoolean()) {
            return node.booleanValue();
        }
        if (node.isIntegralNumber()) {
            if (node.canConvertToLong()) {
                long v = node.longValue();
                if (v >= Integer.MIN_VALUE && v <= Integer.MAX_VALUE) {
                    return (int) v;
                }
                return v;
            }
            return node.numberValue();
        }
        if (node.isNumber()) {
            return node.numberValue();
        }
        return node.asText();
    }

    /**
     * Converts a JSON object node to a plain nested Map/List/scalar tree.
     * Used to decode a stored idempotency response body back into the map
     * the success writer serializes (contract B.2.4).
     */
    @SuppressWarnings("unchecked")
    public static Map<String, Object> plainObject(JsonNode node) {
        if (node == null || !node.isObject()) {
            return null;
        }
        return (Map<String, Object>) toPlainValue(node);
    }

    public static String jsonString(Object value) {
        try {
            return MAPPER.writeValueAsString(value);
        } catch (JsonProcessingException e) {
            return String.valueOf(value);
        }
    }
}

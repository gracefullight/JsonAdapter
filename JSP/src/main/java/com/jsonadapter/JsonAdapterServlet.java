package com.jsonadapter;

import jakarta.servlet.ServletException;
import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.util.Map;

@WebServlet(name = "JsonAdapterServlet", urlPatterns = {"/json_adapter.jsp", "/json_adapter.php", "/json_adapter"})
public class JsonAdapterServlet extends HttpServlet {
    static final String VERSION_HEADER = "X-JA-Version";

    private transient AdapterConfig config;
    private transient QueryEngine engine;
    private transient V3Engine v3Engine;

    @Override
    public void init() throws ServletException {
        try {
            String location = getServletContext().getInitParameter("jsonadapter.config");
            if (location == null || location.isBlank()) {
                location = System.getProperty("jsonadapter.config");
            }
            if (location == null || location.isBlank()) {
                location = System.getenv("JSONADAPTER_CONFIG");
            }
            config = AdapterConfig.load(location);
            JsonAdapterAuthorizer auth = loadAuth(config);
            engine = new QueryEngine(config, auth);
            v3Engine = new V3Engine(config, auth);
            // The v3 configuration check (docs/backend-contract.md, Part B):
            // every v3 query definition is validated at servlet init and each
            // problem is logged, so a broken config is visible before the
            // first request. Init never fails because of the check: a valid
            // query keeps serving, and a broken one still answers its
            // existing 500.
            try {
                for (String problem : V3ConfigCheck.check(config)) {
                    HttpSupport.logConfigProblem(config, problem);
                }
            } catch (RuntimeException checkFailure) {
                HttpSupport.log(config, "v3 configuration check failed", String.valueOf(checkFailure.getMessage()));
            }
        } catch (Exception e) {
            throw new ServletException("Failed to initialize JsonAdapterServlet", e);
        }
    }

    /**
     * Loads the configured auth hook. The class may implement the boolean
     * {@link JsonAdapterAuth} or the three-value {@link JsonAdapterAuthorizer};
     * when it implements both the authorizer wins. A boolean hook maps to
     * {@link AuthResult#ALLOW} for true and {@link AuthResult#DENY} for false,
     * so it never produces 401.
     */
    static JsonAdapterAuthorizer loadAuth(AdapterConfig config) throws Exception {
        if (config.authHookClass == null || config.authHookClass.isBlank()) {
            return null;
        }
        Class<?> cls = Class.forName(config.authHookClass);
        Object instance = cls.getDeclaredConstructor().newInstance();
        if (instance instanceof JsonAdapterAuthorizer authorizer) {
            return authorizer;
        }
        if (instance instanceof JsonAdapterAuth auth) {
            return asAuthorizer(auth);
        }
        throw new IllegalArgumentException("auth.hook must implement JsonAdapterAuth or JsonAdapterAuthorizer: " + config.authHookClass);
    }

    /**
     * Adapts a boolean hook to the three-value form: true is ALLOW, false is
     * DENY. A hook that also implements {@link JsonAdapterServerParams} keeps
     * supplying server parameter values alongside its allow decision; a plain
     * boolean hook supplies nothing, unchanged.
     */
    static JsonAdapterAuthorizer asAuthorizer(JsonAdapterAuth auth) {
        if (auth == null) {
            return null;
        }
        if (auth instanceof JsonAdapterServerParams supplier) {
            return new BooleanWithServerParams(auth, supplier);
        }
        return (context, request) -> auth.allow(context, request) ? AuthResult.ALLOW : AuthResult.DENY;
    }

    /** Boolean hook (plus its server-param supplier) as a three-value authorizer. */
    private static final class BooleanWithServerParams implements JsonAdapterAuthorizer, JsonAdapterServerParams {
        private final JsonAdapterAuth auth;
        private final JsonAdapterServerParams supplier;

        BooleanWithServerParams(JsonAdapterAuth auth, JsonAdapterServerParams supplier) {
            this.auth = auth;
            this.supplier = supplier;
        }

        @Override
        public AuthResult authorize(Map<String, Object> context, HttpServletRequest request) {
            return auth.allow(context, request) ? AuthResult.ALLOW : AuthResult.DENY;
        }

        @Override
        public Map<String, Object> serverParams(Map<String, Object> context, HttpServletRequest request) {
            return supplier.serverParams(context, request);
        }
    }

    /**
     * Returns true when the request selects protocol v3. A missing header means
     * v3; {@code X-JA-Version: 2} selects the legacy v2 path.
     */
    static boolean isV3(HttpServletRequest req) {
        String version = req.getHeader(VERSION_HEADER);
        return version == null || "3".equals(version);
    }

    /**
     * Returns true when the request carries an X-JA-Version value that is
     * neither {@code 3} nor {@code 2}; {@link #service} refuses it with 400.
     */
    static boolean hasUnsupportedVersion(HttpServletRequest req) {
        String version = req.getHeader(VERSION_HEADER);
        return version != null && !"3".equals(version) && !"2".equals(version);
    }

    @Override
    protected void service(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        if (hasUnsupportedVersion(req)) {
            String version = req.getHeader(VERSION_HEADER);
            String requestId = JaRequestId.resolveFor(req);
            HttpSupport.log(config, "unsupported protocol version", String.valueOf(version), requestId);
            HttpSupport.writeProblem(resp, 400, "bad_request", "Bad request",
                    debugDetail("unsupported " + VERSION_HEADER + " value: " + version), null, requestId);
            return;
        }
        if (isV3(req)) {
            serviceV3(req, resp);
            return;
        }
        try {
            Map<String, Object> payload = HttpSupport.parseQueryPayload(req);
            Map<String, Object> body = engine.handle(req.getMethod(), payload, req);
            HttpSupport.writeJson(resp, 200, body);
        } catch (JaException e) {
            HttpSupport.log(config, "query refused: " + e.getClientMessage(), e.getLogDetail());
            HttpSupport.writeJson(resp, e.getStatus(), HttpSupport.errorBody(config, e.getClientMessage(), e.getLogDetail()));
        } catch (Exception e) {
            String detail = e.getClass().getName() + ": " + e.getMessage();
            HttpSupport.log(config, "query failed", detail);
            HttpSupport.writeJson(resp, 500, HttpSupport.errorBody(config, "server error", detail));
        }
    }

    private void serviceV3(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = JaRequestId.resolveFor(req);
        try {
            V3Engine.Result result = v3Engine.handleResult(req);
            String id = result.requestId() != null ? result.requestId() : requestId;
            if (result.replayed()) {
                // Idempotency replay (contract B.2.4): the stored body is
                // answered without running the write again.
                resp.setHeader("Idempotency-Replayed", "true");
            }
            HttpSupport.writeJson(resp, 200, result.body(), id);
        } catch (JaException e) {
            writeV3Error(req, resp, e, requestId);
        } catch (Exception e) {
            String detail = e.getClass().getName() + ": " + e.getMessage();
            HttpSupport.log(config, "v3 query failed", detail, requestId);
            HttpSupport.writeProblem(resp, 500, "server_error", "Server error", debugDetail(detail), null, requestId);
        }
    }

    private void writeV3Error(HttpServletRequest req, HttpServletResponse resp, JaException e) throws IOException {
        writeV3Error(req, resp, e, JaRequestId.resolveFor(req));
    }

    private void writeV3Error(HttpServletRequest req, HttpServletResponse resp, JaException e, String requestId) throws IOException {
        HttpSupport.log(config, "v3 query refused: " + e.getClientMessage(), e.getLogDetail(), requestId);
        if (e.isV3()) {
            HttpSupport.writeProblem(resp, e.getStatus(), e.getProblemCode(), e.getProblemTitle(), debugDetail(e.getLogDetail()), e.getStep(), requestId);
            return;
        }
        // A v2-shaped refusal raised while handling a v3 request: map it onto
        // the v3 status/code table.
        int status = e.getStatus();
        String code;
        String title;
        switch (status) {
            case 405 -> {
                code = "wrong_method";
                title = "Wrong method";
            }
            case 500 -> {
                code = "server_error";
                title = "Server error";
            }
            default -> {
                code = "bad_request";
                title = "Bad request";
            }
        }
        HttpSupport.writeProblem(resp, status == 200 ? 400 : status, code, title, debugDetail(e.getLogDetail()), null, requestId);
    }

    private String debugDetail(String detail) {
        return config != null && config.debug ? detail : null;
    }

    // For tests
    void initForTest(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        JsonAdapterAuthorizer authorizer = asAuthorizer(auth);
        this.engine = new QueryEngine(config, authorizer);
        this.v3Engine = new V3Engine(config, authorizer);
    }

    // For tests
    void initForTestAuthorizer(AdapterConfig config, JsonAdapterAuthorizer authorizer) {
        this.config = config;
        this.engine = new QueryEngine(config, authorizer);
        this.v3Engine = new V3Engine(config, authorizer);
    }
}

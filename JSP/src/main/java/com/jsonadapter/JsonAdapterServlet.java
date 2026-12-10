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
            JsonAdapterAuth auth = loadAuth(config);
            engine = new QueryEngine(config, auth);
            v3Engine = new V3Engine(config, auth);
        } catch (Exception e) {
            throw new ServletException("Failed to initialize JsonAdapterServlet", e);
        }
    }

    static JsonAdapterAuth loadAuth(AdapterConfig config) throws Exception {
        if (config.authHookClass == null || config.authHookClass.isBlank()) {
            return null;
        }
        Class<?> cls = Class.forName(config.authHookClass);
        Object instance = cls.getDeclaredConstructor().newInstance();
        if (!(instance instanceof JsonAdapterAuth auth)) {
            throw new IllegalArgumentException("auth.hook must implement JsonAdapterAuth: " + config.authHookClass);
        }
        return auth;
    }

    /**
     * Returns true when the request selects protocol v3. A missing header means
     * v2; a present value other than "3" is refused by {@link #service}.
     */
    static boolean isV3(HttpServletRequest req) {
        return "3".equals(req.getHeader(VERSION_HEADER));
    }

    static boolean hasVersionHeader(HttpServletRequest req) {
        return req.getHeader(VERSION_HEADER) != null;
    }

    @Override
    protected void service(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        if (hasVersionHeader(req) && !isV3(req)) {
            String version = req.getHeader(VERSION_HEADER);
            HttpSupport.log(config, "unsupported protocol version", String.valueOf(version));
            HttpSupport.writeProblem(resp, 400, "bad_request", "Bad request",
                    debugDetail("unsupported " + VERSION_HEADER + " value: " + version));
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
        try {
            Map<String, Object> body = v3Engine.handle(req);
            HttpSupport.writeJson(resp, 200, body);
        } catch (JaException e) {
            writeV3Error(req, resp, e);
        } catch (Exception e) {
            String detail = e.getClass().getName() + ": " + e.getMessage();
            HttpSupport.log(config, "v3 query failed", detail);
            HttpSupport.writeProblem(resp, 500, "server_error", "Server error", debugDetail(detail));
        }
    }

    private void writeV3Error(HttpServletRequest req, HttpServletResponse resp, JaException e) throws IOException {
        HttpSupport.log(config, "v3 query refused: " + e.getClientMessage(), e.getLogDetail());
        if (e.isV3()) {
            HttpSupport.writeProblem(resp, e.getStatus(), e.getProblemCode(), e.getProblemTitle(), debugDetail(e.getLogDetail()));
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
        HttpSupport.writeProblem(resp, status == 200 ? 400 : status, code, title, debugDetail(e.getLogDetail()));
    }

    private String debugDetail(String detail) {
        return config != null && config.debug ? detail : null;
    }

    // For tests
    void initForTest(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.engine = new QueryEngine(config, auth);
        this.v3Engine = new V3Engine(config, auth);
    }
}

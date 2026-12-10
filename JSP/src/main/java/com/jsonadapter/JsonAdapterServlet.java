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
    private transient AdapterConfig config;
    private transient QueryEngine engine;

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

    @Override
    protected void service(HttpServletRequest req, HttpServletResponse resp) throws IOException {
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

    // For tests
    void initForTest(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.engine = new QueryEngine(config, auth);
    }
}

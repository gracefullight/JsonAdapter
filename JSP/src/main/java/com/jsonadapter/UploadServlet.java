package com.jsonadapter;

import jakarta.servlet.ServletException;
import jakarta.servlet.annotation.MultipartConfig;
import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.util.Map;

@WebServlet(name = "UploadServlet", urlPatterns = {"/upload.jsp", "/upload.php", "/upload"})
@MultipartConfig
public class UploadServlet extends HttpServlet {
    private transient AdapterConfig config;
    private transient UploadHandler handler;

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
            JsonAdapterAuth auth = JsonAdapterServlet.loadAuth(config);
            handler = new UploadHandler(config, auth);
        } catch (Exception e) {
            throw new ServletException("Failed to initialize UploadServlet", e);
        }
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        try {
            Map<String, Object> body = handler.handle(req);
            HttpSupport.writeJson(resp, 200, body);
        } catch (JaException e) {
            HttpSupport.log(config, "upload refused: " + e.getClientMessage(), e.getLogDetail());
            HttpSupport.writeJson(resp, e.getStatus(), HttpSupport.errorBody(config, e.getClientMessage(), e.getLogDetail()));
        } catch (Exception e) {
            String detail = e.getClass().getName() + ": " + e.getMessage();
            HttpSupport.log(config, "upload failed", detail);
            HttpSupport.writeJson(resp, 500, HttpSupport.errorBody(config, "server error", detail));
        }
    }

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        HttpSupport.writeJson(resp, 405, HttpSupport.errorBody(config, "method not allowed", "GET not allowed for upload"));
    }

    // For tests
    void initForTest(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.handler = new UploadHandler(config, auth);
    }
}

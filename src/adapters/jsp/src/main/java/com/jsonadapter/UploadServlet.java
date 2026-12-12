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
// The upload policy's max_size is enforced after a part is fully received, so
// the container needs its own cap: without it, an unbounded body is spooled
// before any check runs. 128M/256M leave headroom over every documented
// example policy (max 20M files) while bounding disk and memory use.
@MultipartConfig(maxFileSize = 128L * 1024 * 1024, maxRequestSize = 256L * 1024 * 1024)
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
            JsonAdapterAuthorizer auth = JsonAdapterServlet.loadAuth(config);
            handler = new UploadHandler(config, auth);
        } catch (Exception e) {
            throw new ServletException("Failed to initialize UploadServlet", e);
        }
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = null;
        if (JsonAdapterServlet.hasUnsupportedVersion(req)) {
            String version = req.getHeader(JsonAdapterServlet.VERSION_HEADER);
            requestId = JaRequestId.resolveFor(req);
            HttpSupport.log(config, "unsupported protocol version", String.valueOf(version), requestId);
            HttpSupport.writeProblem(resp, 400, "bad_request", "Bad request",
                    debugDetail("unsupported " + JsonAdapterServlet.VERSION_HEADER + " value: " + version), null, requestId);
            return;
        }
        boolean v3 = JsonAdapterServlet.isV3(req);
        if (v3) {
            requestId = JaRequestId.resolveFor(req);
        }
        // Idempotency is supported for writes and batches only (contract
        // B.2.4): a v3 upload carrying the header is refused before auth runs.
        if (v3 && req.getHeader("Idempotency-Key") != null) {
            HttpSupport.writeProblem(resp, 400, "bad_request", "Bad request",
                    debugDetail("Idempotency-Key is not supported for uploads"), null, requestId);
            return;
        }
        try {
            Map<String, Object> body = handler.handle(req, v3);
            if (v3) {
                HttpSupport.writeJson(resp, 201, body, requestId);
            } else {
                HttpSupport.writeJson(resp, 200, body);
            }
        } catch (JaException e) {
            HttpSupport.log(config, "upload refused: " + e.getClientMessage(), e.getLogDetail(), requestId);
            if (v3) {
                writeV3Error(resp, e, requestId);
            } else {
                HttpSupport.writeJson(resp, e.getStatus(), HttpSupport.errorBody(config, e.getClientMessage(), e.getLogDetail()));
            }
        } catch (Exception e) {
            String detail = e.getClass().getName() + ": " + e.getMessage();
            HttpSupport.log(config, "upload failed", detail, requestId);
            if (v3) {
                HttpSupport.writeProblem(resp, 500, "server_error", "Server error", debugDetail(detail), null, requestId);
            } else {
                HttpSupport.writeJson(resp, 500, HttpSupport.errorBody(config, "server error", detail));
            }
        }
    }

    private void writeV3Error(HttpServletResponse resp, JaException e) throws IOException {
        writeV3Error(resp, e, null);
    }

    private void writeV3Error(HttpServletResponse resp, JaException e, String requestId) throws IOException {
        if (e.isV3()) {
            HttpSupport.writeProblem(resp, e.getStatus(), e.getProblemCode(), e.getProblemTitle(), debugDetail(e.getLogDetail()), null, requestId);
            return;
        }
        int status = e.getStatus() == 200 ? 400 : e.getStatus();
        String code = status == 500 ? "server_error" : (status == 401 ? "unauthenticated" : (status == 403 ? "forbidden" : "bad_request"));
        String title = status == 500 ? "Server error" : (status == 401 ? "Unauthenticated" : (status == 403 ? "Forbidden" : "Bad request"));
        HttpSupport.writeProblem(resp, status, code, title, debugDetail(e.getLogDetail()), null, requestId);
    }

    private String debugDetail(String detail) {
        return config != null && config.debug ? detail : null;
    }

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        if (JsonAdapterServlet.hasUnsupportedVersion(req)) {
            String version = req.getHeader(JsonAdapterServlet.VERSION_HEADER);
            String requestId = JaRequestId.resolveFor(req);
            HttpSupport.log(config, "unsupported protocol version", String.valueOf(version), requestId);
            HttpSupport.writeProblem(resp, 400, "bad_request", "Bad request",
                    debugDetail("unsupported " + JsonAdapterServlet.VERSION_HEADER + " value: " + version), null, requestId);
            return;
        }
        if (JsonAdapterServlet.isV3(req)) {
            HttpSupport.writeProblem(resp, 405, "wrong_method", "Wrong method", "GET is not supported for upload", null,
                    JaRequestId.resolveFor(req));
            return;
        }
        HttpSupport.writeJson(resp, 405, HttpSupport.errorBody(config, "method not allowed", "GET not allowed for upload"));
    }

    // For tests
    void initForTest(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.handler = new UploadHandler(config, JsonAdapterServlet.asAuthorizer(auth));
    }

    // For tests
    void initForTestAuthorizer(AdapterConfig config, JsonAdapterAuthorizer authorizer) {
        this.config = config;
        this.handler = new UploadHandler(config, authorizer);
    }
}

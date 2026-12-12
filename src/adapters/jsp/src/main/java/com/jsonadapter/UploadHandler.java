package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.Part;

import javax.imageio.ImageIO;
import java.awt.image.BufferedImage;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.SecureRandom;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Timestamp;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

public final class UploadHandler {
    private static final SecureRandom RANDOM = new SecureRandom();

    private final AdapterConfig config;
    private final JsonAdapterAuthorizer auth;

    public UploadHandler(AdapterConfig config, JsonAdapterAuthorizer auth) {
        this.config = config;
        this.auth = auth;
    }

    public Map<String, Object> handle(HttpServletRequest request) {
        return handle(request, false);
    }

    /**
     * Handles an upload. When {@code v3} is true the response body is the v3
     * shape ({@code file, folder, size, url?}) and errors are RFC 9457 problem
     * details; otherwise the v2 envelope is kept.
     */
    public Map<String, Object> handle(HttpServletRequest request, boolean v3) {
        authorizeUpload(request, v3);

        Part filePart;
        try {
            filePart = request.getPart("file");
        } catch (Exception e) {
            throw v3 ? v3Error(400, "bad_request", "Bad request", "file field missing: " + e.getMessage())
                    : new JaException("upload refused", "file field missing: " + e.getMessage());
        }
        if (filePart == null || filePart.getSize() <= 0) {
            throw v3 ? v3Error(400, "bad_request", "Bad request", "file field missing")
                    : new JaException("upload refused", "file field missing");
        }

        String folderName = param(request, "folder");
        if (folderName.isBlank()) {
            throw v3 ? v3Error(400, "bad_request", "Bad request", "folder missing")
                    : new JaException("upload refused", "folder missing");
        }
        AdapterConfig.UploadFolder folder = config.uploadFolders.get(folderName);
        if (folder == null || folder.dir == null || folder.dir.isBlank()) {
            throw v3 ? v3Error(400, "bad_request", "Bad request", "folder " + folderName + " is not configured")
                    : new JaException("upload refused", "folder " + folderName + " is not configured");
        }
        Path dir = Path.of(folder.dir);
        if (!Files.isDirectory(dir)) {
            throw v3 ? v3Error(500, "server_error", "Server error", "folder directory missing on disk: " + folder.dir)
                    : new JaException("upload refused", "folder directory missing on disk: " + folder.dir);
        }

        String typeName = param(request, "type");
        if (typeName.isBlank()) {
            typeName = config.uploadDefaultType == null ? "" : config.uploadDefaultType;
        }
        AdapterConfig.UploadType type = config.uploadTypes.get(typeName);
        if (type == null) {
            throw v3 ? v3Error(415, "unsupported_type", "Unsupported type", "upload type is not configured: " + typeName)
                    : new JaException("upload refused", "upload type is not configured: " + typeName);
        }

        long size = filePart.getSize();
        if (type.maxSize > 0 && size > type.maxSize) {
            throw v3 ? v3Error(413, "too_large", "Upload too large", "file is " + size + " bytes, max " + type.maxSize)
                    : new JaException("upload refused", "file is " + size + " bytes, max " + type.maxSize);
        }

        String originalName = filePart.getSubmittedFileName() == null ? "" : filePart.getSubmittedFileName();
        String extension = extensionOf(originalName).toLowerCase(Locale.ROOT);
        if (extension.isBlank() || !containsIgnoreCase(type.extensions, extension)) {
            throw v3 ? v3Error(415, "unsupported_type", "Unsupported type", "extension " + extension + " not allowed")
                    : new JaException("upload refused", "extension " + extension + " not allowed");
        }

        Path temp = null;
        try {
            temp = Files.createTempFile("ja_upload_", ".bin");
            try (InputStream in = filePart.getInputStream()) {
                Files.copy(in, temp, StandardCopyOption.REPLACE_EXISTING);
            }

            String mime = detectMime(temp);
            if (mime == null || mime.isBlank() || !containsIgnoreCase(type.mimeTypes, mime)) {
                throw v3 ? v3Error(415, "unsupported_type", "Unsupported type", "mime type " + String.valueOf(mime) + " not allowed")
                        : new JaException("upload refused", "mime type " + String.valueOf(mime) + " not allowed");
            }

            boolean needsImageCheck = type.maxWidth > 0 || type.maxHeight > 0 || mime.toLowerCase(Locale.ROOT).startsWith("image/");
            if (needsImageCheck) {
                BufferedImage image = ImageIO.read(temp.toFile());
                if (image == null) {
                    throw v3 ? v3Error(415, "unsupported_type", "Unsupported type", "file does not decode as an image")
                            : new JaException("upload refused", "file does not decode as an image");
                }
                int width = image.getWidth();
                int height = image.getHeight();
                if ((type.maxWidth > 0 && width > type.maxWidth) || (type.maxHeight > 0 && height > type.maxHeight)) {
                    // The contract maps an over-limit image to 413 too_large, like an oversize file.
                    throw v3 ? v3Error(413, "too_large", "Upload too large", "image is " + width + "x" + height + ", max " + type.maxWidth + "x" + type.maxHeight)
                            : new JaException("upload refused", "image is " + width + "x" + height + ", max " + type.maxWidth + "x" + type.maxHeight);
                }
            }

            String storedName = randomName(extension);
            Path target = dir.resolve(storedName);
            while (Files.exists(target)) {
                storedName = randomName(extension);
                target = dir.resolve(storedName);
            }
            Files.move(temp, target, StandardCopyOption.ATOMIC_MOVE);
            temp = null;

            Map<String, Object> data = new LinkedHashMap<>();
            data.put("file", storedName);
            data.put("folder", folderName);
            data.put("size", size);
            if (folder.url != null && !folder.url.isBlank()) {
                String base = folder.url.endsWith("/") ? folder.url.substring(0, folder.url.length() - 1) : folder.url;
                data.put("url", base + "/" + storedName);
            }
            if (v3) {
                // Upload tracking (contract B.9): record the row before
                // answering, so a tracked file never exists without its row.
                // A recording failure deletes the file just stored and
                // answers 500. A sweep failure is logged and never fails the
                // upload.
                if (UploadTracking.configured(config)) {
                    String trackedPath = folderName + "/" + storedName;
                    data.put("path", trackedPath);
                    try {
                        recordUpload(trackedPath);
                    } catch (Exception e) {
                        try {
                            Files.deleteIfExists(target);
                        } catch (IOException ignored) {
                            // The 500 below is what the client sees.
                        }
                        throw v3Error(500, "server_error", "Server error", "recording the upload failed: " + e.getMessage());
                    }
                    sweepUploads();
                }
                return data;
            }

            Map<String, Object> out = new LinkedHashMap<>();
            out.put("code", 1);
            out.put("data", data);
            return out;
        } catch (JaException e) {
            throw e;
        } catch (Exception e) {
            throw v3 ? v3Error(500, "server_error", "Server error", "storing the uploaded file failed: " + e.getMessage())
                    : new JaException("server error", "storing the uploaded file failed: " + e.getMessage(), 500);
        } finally {
            if (temp != null) {
                try {
                    Files.deleteIfExists(temp);
                } catch (IOException ignored) {
                    // ignore cleanup failure
                }
            }
        }
    }

    /**
     * Inserts the tracking row (path, unclaimed, now) on the tracking
     * connection (contract B.9). The caller deletes the stored file and
     * answers 500 when this fails.
     */
    private void recordUpload(String trackedPath) throws Exception {
        String table = UploadTracking.table(config);
        AdapterConfig.HostConfig host = trackingHost();
        String sql = "INSERT INTO " + table + " (path, claimed, created_at) VALUES (?, 0, ?)";
        try (Connection conn = ConnectionSources.open(host);
             PreparedStatement stmt = conn.prepareStatement(sql)) {
            stmt.setString(1, trackedPath);
            stmt.setTimestamp(2, new Timestamp(System.currentTimeMillis()));
            stmt.executeUpdate();
        }
    }

    /** The last sweep time (contract B.9.3): a static gate, at most once per fixed 1-hour interval. */
    private static volatile long lastSweepMillis = 0L;

    /**
     * The opportunistic unclaimed-file sweep (contract B.9.3): at most once
     * per fixed 1-hour interval (a static here), delete unclaimed files
     * older than the time-to-live and their rows, at most 100 per sweep,
     * oldest first. Failures are logged and never fail the upload; one bad
     * row does not stop the sweep.
     */
    private void sweepUploads() {
        try {
            long now = System.currentTimeMillis();
            if (now - lastSweepMillis < 3600_000L) {
                return;
            }
            // Claim the slot before sweeping, so a failing sweep does not
            // retry on every upload.
            lastSweepMillis = now;
            String table = UploadTracking.table(config);
            AdapterConfig.HostConfig host = trackingHost();
            if (host == null) {
                return;
            }
            long cutoff = now - (long) (UploadTracking.ttlHours(config) * 3600_000L);
            List<String> paths = new ArrayList<>();
            try (Connection conn = ConnectionSources.open(host);
                 PreparedStatement stmt = conn.prepareStatement(
                         "SELECT path FROM " + table + " WHERE claimed = 0 AND created_at < ? ORDER BY created_at ASC")) {
                stmt.setTimestamp(1, new Timestamp(cutoff));
                // Cap the rows read here instead of a SQL LIMIT: LIMIT is a
                // syntax error on SQL Server and Oracle, where the sweep's
                // SELECT would fail every time and delete nothing.
                stmt.setMaxRows(100);
                try (ResultSet rs = stmt.executeQuery()) {
                    while (rs.next()) {
                        paths.add(rs.getString(1));
                    }
                }
            }
            for (String trackedPath : paths) {
                Path resolved = resolveUploadPath(trackedPath);
                if (resolved == null) {
                    HttpSupport.log(config, "v3 upload sweep skipped a path outside the upload folders", trackedPath);
                    continue;
                }
                try {
                    Files.deleteIfExists(resolved);
                } catch (Exception e) {
                    HttpSupport.log(config, "v3 upload sweep could not delete a file", trackedPath + ": " + e.getMessage());
                    continue;
                }
                try (Connection conn = ConnectionSources.open(host);
                     PreparedStatement stmt = conn.prepareStatement(
                             "DELETE FROM " + table + " WHERE path = ? AND claimed = 0")) {
                    stmt.setString(1, trackedPath);
                    stmt.executeUpdate();
                }
            }
        } catch (Exception e) {
            HttpSupport.log(config, "v3 upload sweep failed", e.getMessage());
        }
    }

    /** The tracking connection's host, or null when it is not configured. */
    private AdapterConfig.HostConfig trackingHost() {
        if (!UploadTracking.configured(config)) {
            return null;
        }
        AdapterConfig.HostConfig host = config.hosts.get(config.uploadTrackingConnection);
        if (host == null) {
            throw JaException.v3(500, "server_error", "Server error",
                    "uploads tracking connection is not configured");
        }
        return host;
    }

    /**
     * Resolves a tracking row's path ({@code <folder>/<file>}) to a
     * filesystem path inside the configured upload folders, or null when it
     * points elsewhere (contract B.9.3): the folder name must be configured
     * and the file name a plain name resolving directly inside that
     * folder's directory.
     */
    private Path resolveUploadPath(String trackedPath) {
        if (trackedPath == null) {
            return null;
        }
        int slash = trackedPath.indexOf('/');
        if (slash <= 0 || slash == trackedPath.length() - 1) {
            return null;
        }
        String folderName = trackedPath.substring(0, slash);
        String fileName = trackedPath.substring(slash + 1);
        if (fileName.contains("/") || fileName.contains("\\")) {
            return null;
        }
        AdapterConfig.UploadFolder folder = config.uploadFolders.get(folderName);
        if (folder == null || folder.dir == null || folder.dir.isBlank()) {
            return null;
        }
        Path root = Path.of(folder.dir).toAbsolutePath().normalize();
        Path target = root.resolve(fileName).normalize();
        if (target.getParent() == null || !target.getParent().equals(root)) {
            return null;
        }
        if (!fileName.equals(target.getFileName().toString())) {
            return null;
        }
        return target;
    }

    private void authorizeUpload(HttpServletRequest request, boolean v3) {
        if (auth == null) {
            HttpSupport.log(config, "auth hook is not configured; uploads are refused", null);
            throw v3 ? v3Error(403, "forbidden", "Forbidden", "auth hook is not configured")
                    : new JaException("unauthorized", "auth hook is not configured; uploads are refused");
        }
        Map<String, Object> context = new LinkedHashMap<>();
        context.put("method", "POST");
        context.put("operation", "upload");
        context.put("requestId", JaRequestId.resolveFor(request));
        context.put("isWrite", true);
        context.put("is_write", true);
        context.put("server", Map.of());
        context.put("headers", extractHeaders(request));
        AuthResult decision;
        try {
            decision = auth.authorize(context, request);
        } catch (RuntimeException e) {
            HttpSupport.log(config, "auth hook threw for upload", e.getMessage());
            throw v3 ? v3Error(403, "forbidden", "Forbidden", "auth hook threw: " + e.getMessage())
                    : new JaException("unauthorized", "auth hook threw: " + e.getMessage());
        }
        if (decision == AuthResult.ALLOW) {
            return;
        }
        if (decision == AuthResult.UNAUTHENTICATED) {
            throw v3 ? v3Error(401, "unauthenticated", "Unauthenticated", "auth hook reported no identity")
                    : new JaException("unauthorized", "auth hook reported no identity");
        }
        throw v3 ? v3Error(403, "forbidden", "Forbidden", "auth hook denied the upload")
                : new JaException("unauthorized", "auth hook denied the upload");
    }

    private static JaException v3Error(int status, String code, String title, String detail) {
        return JaException.v3(status, code, title, detail);
    }

    static String detectMime(Path file) throws IOException {
        byte[] bytes;
        try (InputStream in = Files.newInputStream(file)) {
            bytes = in.readNBytes(16);
        }
        if (bytes.length >= 8 && bytes[0] == (byte) 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
            return "image/png";
        }
        if (bytes.length >= 3 && bytes[0] == (byte) 0xFF && bytes[1] == (byte) 0xD8 && bytes[2] == (byte) 0xFF) {
            return "image/jpeg";
        }
        if (bytes.length >= 3 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
            return "image/gif";
        }
        if (bytes.length >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
                && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
            return "image/webp";
        }
        if (bytes.length >= 5 && bytes[0] == 0x25 && bytes[1] == 0x50 && bytes[2] == 0x44 && bytes[3] == 0x46 && bytes[4] == 0x2D) {
            return "application/pdf";
        }

        String probe = Files.probeContentType(file);
        if (probe != null && !probe.isBlank()) {
            String normalized = probe.toLowerCase(Locale.ROOT);
            if (!"application/octet-stream".equals(normalized)) {
                return normalized;
            }
        }

        // Plain text fallback (best effort)
        boolean text = bytes.length > 0;
        for (byte b : bytes) {
            if (b == 0) {
                text = false;
                break;
            }
        }
        if (text) {
            return "text/plain";
        }
        return null;
    }

    private static String param(HttpServletRequest request, String name) {
        String value = request.getParameter(name);
        return value == null ? "" : value.trim();
    }

    private static String extensionOf(String name) {
        int dot = name.lastIndexOf('.');
        if (dot < 0 || dot == name.length() - 1) {
            return "";
        }
        return name.substring(dot + 1);
    }

    private static boolean containsIgnoreCase(java.util.List<String> values, String needle) {
        for (String v : values) {
            if (v != null && v.equalsIgnoreCase(needle)) {
                return true;
            }
        }
        return false;
    }

    private static String randomName(String extension) {
        byte[] bytes = new byte[16];
        RANDOM.nextBytes(bytes);
        return HexFormat.of().formatHex(bytes) + "." + extension;
    }

    private static Map<String, String> extractHeaders(HttpServletRequest request) {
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
}

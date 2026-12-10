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
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

public final class UploadHandler {
    private static final SecureRandom RANDOM = new SecureRandom();

    private final AdapterConfig config;
    private final JsonAdapterAuth auth;

    public UploadHandler(AdapterConfig config, JsonAdapterAuth auth) {
        this.config = config;
        this.auth = auth;
    }

    public Map<String, Object> handle(HttpServletRequest request) {
        if (config.authHookClass != null && !config.authHookClass.isBlank()) {
            if (auth == null) {
                throw new JaException("unauthorized", "auth hook could not be loaded");
            }
            Map<String, Object> context = new LinkedHashMap<>();
            context.put("method", "POST");
            context.put("isWrite", true);
            context.put("server", Map.of());
            context.put("headers", extractHeaders(request));
            boolean allowed;
            try {
                allowed = auth.allow(context, request);
            } catch (RuntimeException e) {
                throw new JaException("unauthorized", "auth hook threw: " + e.getMessage());
            }
            if (!allowed) {
                throw new JaException("unauthorized", "auth hook denied the upload");
            }
        } else {
            throw new JaException("unauthorized", "auth hook is not configured; uploads are refused");
        }

        Part filePart;
        try {
            filePart = request.getPart("file");
        } catch (Exception e) {
            throw new JaException("upload refused", "file field missing: " + e.getMessage());
        }
        if (filePart == null || filePart.getSize() <= 0) {
            throw new JaException("upload refused", "file field missing");
        }

        String folderName = param(request, "folder");
        if (folderName.isBlank()) {
            throw new JaException("upload refused", "folder missing");
        }
        AdapterConfig.UploadFolder folder = config.uploadFolders.get(folderName);
        if (folder == null || folder.dir == null || folder.dir.isBlank()) {
            throw new JaException("upload refused", "folder " + folderName + " is not configured");
        }
        Path dir = Path.of(folder.dir);
        if (!Files.isDirectory(dir)) {
            throw new JaException("upload refused", "folder directory missing on disk: " + folder.dir);
        }

        String typeName = param(request, "type");
        if (typeName.isBlank()) {
            typeName = config.uploadDefaultType == null ? "" : config.uploadDefaultType;
        }
        AdapterConfig.UploadType type = config.uploadTypes.get(typeName);
        if (type == null) {
            throw new JaException("upload refused", "upload type is not configured: " + typeName);
        }

        long size = filePart.getSize();
        if (type.maxSize > 0 && size > type.maxSize) {
            throw new JaException("upload refused", "file is " + size + " bytes, max " + type.maxSize);
        }

        String originalName = filePart.getSubmittedFileName() == null ? "" : filePart.getSubmittedFileName();
        String extension = extensionOf(originalName).toLowerCase(Locale.ROOT);
        if (extension.isBlank() || !containsIgnoreCase(type.extensions, extension)) {
            throw new JaException("upload refused", "extension " + extension + " not allowed");
        }

        Path temp = null;
        try {
            temp = Files.createTempFile("ja_upload_", ".bin");
            try (InputStream in = filePart.getInputStream()) {
                Files.copy(in, temp, StandardCopyOption.REPLACE_EXISTING);
            }

            String mime = detectMime(temp);
            if (mime == null || mime.isBlank() || !containsIgnoreCase(type.mimeTypes, mime)) {
                throw new JaException("upload refused", "mime type " + String.valueOf(mime) + " not allowed");
            }

            boolean needsImageCheck = type.maxWidth > 0 || type.maxHeight > 0 || mime.toLowerCase(Locale.ROOT).startsWith("image/");
            if (needsImageCheck) {
                BufferedImage image = ImageIO.read(temp.toFile());
                if (image == null) {
                    throw new JaException("upload refused", "file does not decode as an image");
                }
                int width = image.getWidth();
                int height = image.getHeight();
                if ((type.maxWidth > 0 && width > type.maxWidth) || (type.maxHeight > 0 && height > type.maxHeight)) {
                    throw new JaException("upload refused", "image is " + width + "x" + height + ", max " + type.maxWidth + "x" + type.maxHeight);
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

            Map<String, Object> out = new LinkedHashMap<>();
            out.put("code", 1);
            out.put("data", data);
            return out;
        } catch (JaException e) {
            throw e;
        } catch (Exception e) {
            throw new JaException("server error", "storing the uploaded file failed: " + e.getMessage(), 500);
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

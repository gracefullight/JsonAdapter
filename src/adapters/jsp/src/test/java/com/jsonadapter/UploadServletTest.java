package com.jsonadapter;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import javax.imageio.ImageIO;
import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

import static org.junit.jupiter.api.Assertions.*;

public class UploadServletTest {
    private static final ObjectMapper MAPPER = new ObjectMapper();

    private AdapterConfig config;
    private UploadServlet servlet;
    private Path uploadDir;

    @BeforeEach
    void setUp() throws Exception {
        uploadDir = Files.createTempDirectory("ja_uploads_");
        config = new AdapterConfig();
        config.debug = false;
        config.authHookClass = "test";
        config.uploadDefaultType = "document";

        AdapterConfig.UploadFolder folder = new AdapterConfig.UploadFolder();
        folder.dir = uploadDir.toString();
        folder.url = "/storage/doc";
        config.uploadFolders.put("doc", folder);

        AdapterConfig.UploadType image = new AdapterConfig.UploadType();
        image.extensions.add("png");
        image.mimeTypes.add("image/png");
        image.maxSize = 10_000;
        image.maxWidth = 2;
        image.maxHeight = 2;
        config.uploadTypes.put("image", image);

        AdapterConfig.UploadType doc = new AdapterConfig.UploadType();
        doc.extensions.add("txt");
        doc.mimeTypes.add("text/plain");
        doc.maxSize = 100;
        config.uploadTypes.put("document", doc);

        servlet = new UploadServlet();
        servlet.initForTest(config, (ctx, req) -> true);
    }

    private JsonNode invoke(String folder, String type, String filename, byte[] content, String contentType) throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "2");
        if (folder != null) req.param("folder", folder);
        if (type != null) req.param("type", type);
        req.part("file", new FakeServletSupport.FakePart(filename, content, contentType));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.doPost(req, resp);
        return MAPPER.readTree(resp.body());
    }

    private static byte[] png(int w, int h) throws IOException {
        BufferedImage img = new BufferedImage(w, h, BufferedImage.TYPE_INT_RGB);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        ImageIO.write(img, "png", out);
        return out.toByteArray();
    }

    @Test
    void acceptedUploadStoresServerGeneratedName() throws Exception {
        JsonNode body = invoke("doc", "image", "holiday.png", png(1, 1), "image/png");
        assertEquals(1, body.get("code").asInt());
        String stored = body.get("data").get("file").asText();
        assertTrue(stored.matches("^[0-9a-f]{32}\\.png$"));
        assertEquals("doc", body.get("data").get("folder").asText());
        assertEquals("/storage/doc/" + stored, body.get("data").get("url").asText());
        assertTrue(Files.exists(uploadDir.resolve(stored)));
    }

    @Test
    void badExtensionIsRefused() throws Exception {
        JsonNode body = invoke("doc", "image", "shell.php", "<?php echo 1;".getBytes(), "application/x-php");
        assertEquals(0, body.get("code").asInt());
        assertEquals("upload refused", body.get("message").asText());
        assertEquals(0, Files.list(uploadDir).count());
    }

    @Test
    void spoofedMimeIsRefused() throws Exception {
        // extension allowed, content is not a png
        JsonNode body = invoke("doc", "image", "notes.png", "hello world".getBytes(), "image/png");
        assertEquals(0, body.get("code").asInt());
        assertEquals("upload refused", body.get("message").asText());
    }

    @Test
    void unknownFolderIsRefused() throws Exception {
        JsonNode body = invoke("nope", "image", "x.png", png(1, 1), "image/png");
        assertEquals(0, body.get("code").asInt());
        assertEquals("upload refused", body.get("message").asText());
    }

    @Test
    void oversizeIsRefused() throws Exception {
        byte[] big = new byte[200];
        big[0] = 'h';
        JsonNode body = invoke("doc", "document", "notes.txt", big, "text/plain");
        assertEquals(0, body.get("code").asInt());
        assertEquals("upload refused", body.get("message").asText());
    }

    @Test
    void oversizeImageDimensionsAreRefusedAsTooLarge() throws Exception {
        // A real 2x2 PNG against a 1x1 limit on the v3 wire: the contract maps
        // an over-limit image to 413 too_large, like an oversize file.
        config.uploadTypes.get("image").maxWidth = 1;
        config.uploadTypes.get("image").maxHeight = 1;
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "3");
        req.param("folder", "doc");
        req.param("type", "image");
        req.part("file", new FakeServletSupport.FakePart("wide.png", png(2, 2), "image/png"));
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.doPost(req, resp);
        assertEquals(413, resp.getStatus());
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals("too_large", body.get("code").asText());
        assertEquals(0, Files.list(uploadDir).count());
    }

    @Test
    void uploadWithoutAuthHookIsRefused() throws Exception {
        config.authHookClass = null;
        servlet.initForTest(config, null);
        JsonNode body = invoke("doc", "document", "notes.txt", "hello".getBytes(), "text/plain");
        assertEquals(0, body.get("code").asInt());
        assertEquals("unauthorized", body.get("message").asText());
    }

    @Test
    void missingFileIsRefused() throws Exception {
        FakeServletSupport.FakeRequest req = new FakeServletSupport.FakeRequest("POST", null, null)
                .header("X-JA-Version", "2");
        req.param("folder", "doc");
        req.param("type", "document");
        FakeServletSupport.FakeResponse resp = new FakeServletSupport.FakeResponse();
        servlet.doPost(req, resp);
        JsonNode body = MAPPER.readTree(resp.body());
        assertEquals(0, body.get("code").asInt());
        assertEquals("upload refused", body.get("message").asText());
    }
}

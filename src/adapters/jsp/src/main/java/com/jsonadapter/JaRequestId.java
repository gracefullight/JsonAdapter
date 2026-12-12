package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;

import java.security.SecureRandom;
import java.util.regex.Pattern;

/**
 * The request id of a v3 request (contract B.8): the client-supplied
 * X-Request-Id header verbatim when it is 1 to 64 characters from
 * A-Z a-z 0-9 . _ -, otherwise a generated random id (32 lowercase hex
 * characters from {@link SecureRandom}). The same id rides the response
 * header of every v3 response, every log line for the request and the auth
 * hook context ({@code requestId}); bodies never carry it and v2 is
 * untouched.
 */
public final class JaRequestId {
    private static final Pattern VALID = Pattern.compile("^[A-Za-z0-9._-]{1,64}$");
    private static final SecureRandom RANDOM = new SecureRandom();

    private JaRequestId() {
    }

    /** True when a client-supplied value has the valid request-id shape. */
    public static boolean isValid(String value) {
        return value != null && VALID.matcher(value).matches();
    }

    /** A fresh random request id: 32 lowercase hex characters (16 bytes). */
    public static String generate() {
        byte[] bytes = new byte[16];
        RANDOM.nextBytes(bytes);
        StringBuilder out = new StringBuilder(32);
        for (byte b : bytes) {
            out.append(Character.forDigit((b >> 4) & 0xF, 16));
            out.append(Character.forDigit(b & 0xF, 16));
        }
        return out.toString();
    }

    /** The id for one request: the valid client value, else a generated one. */
    public static String resolve(String headerValue) {
        return isValid(headerValue) ? headerValue : generate();
    }

    /** The request's X-Request-Id header resolved, or a generated id when absent/invalid. */
    public static String resolveFor(HttpServletRequest request) {
        return resolve(request == null ? null : request.getHeader("X-Request-Id"));
    }
}

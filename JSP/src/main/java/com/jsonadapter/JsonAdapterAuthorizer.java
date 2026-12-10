package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;
import java.util.Map;

/**
 * Three-value authentication hook the integrating site implements.
 *
 * <p>The v3 contract (docs/backend-contract.md B.8) needs three outcomes, so this
 * hook returns an {@link AuthResult}: {@link AuthResult#ALLOW} lets the request
 * proceed, {@link AuthResult#DENY} answers 403 forbidden, and
 * {@link AuthResult#UNAUTHENTICATED} answers 401 unauthenticated. This is the
 * Java equivalent of the PHP hook's true / false / null. Use it instead of the
 * boolean {@link JsonAdapterAuth} when the adapter must be able to answer 401.
 *
 * <p>For v2 requests the context carries the v2 fields ({@code isWrite} /
 * {@code is_write}, {@code server}) and a DENY or UNAUTHENTICATED result refuses
 * the request exactly like the boolean hook's {@code false} did; for v3 requests
 * the context carries {@code method}, {@code operation}, {@code name} and
 * {@code headers}.
 *
 * <p>The context map contains:
 * <ul>
 *   <li>{@code method}: HTTP method</li>
 *   <li>{@code operation}: {@code read}, {@code write} or {@code upload}</li>
 *   <li>{@code name}: query name for read/write, absent for upload</li>
 *   <li>{@code headers}: request headers</li>
 *   <li>{@code isWrite} / {@code is_write}: v2 compatibility flag</li>
 *   <li>{@code server}: v2 compatibility server information</li>
 * </ul>
 */
public interface JsonAdapterAuthorizer {
    AuthResult authorize(Map<String, Object> context, HttpServletRequest request);
}

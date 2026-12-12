package com.jsonadapter;

/**
 * The three-value auth hook result from the v3 contract (B.8).
 * <ul>
 *   <li>{@link #ALLOW}: the request proceeds.</li>
 *   <li>{@link #DENY}: the adapter refuses with 403 forbidden.</li>
 *   <li>{@link #UNAUTHENTICATED}: the adapter refuses with 401 unauthenticated.</li>
 * </ul>
 * This is the Java form of the PHP hook's true / false / null.
 */
public enum AuthResult {
    ALLOW,
    DENY,
    UNAUTHENTICATED
}

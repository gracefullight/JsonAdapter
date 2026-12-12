package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;
import java.util.Map;

/**
 * Supplies server parameter values alongside an allow decision (contract
 * B.4/B.8). A hook class implements this in addition to
 * {@link JsonAdapterAuthorizer} (or is adapted from {@link JsonAdapterAuth}
 * only when it implements this too); the adapter calls it only after the
 * hook returned {@link AuthResult#ALLOW}, and binds the returned scalars to
 * the query's declared {@code server_params} through the same named-binding
 * path as client parameters. Names the query does not declare as server
 * parameters are ignored. Hooks that do not implement this interface supply
 * nothing and keep working unchanged.
 */
public interface JsonAdapterServerParams {
    Map<String, Object> serverParams(Map<String, Object> context, HttpServletRequest request);
}

package com.jsonadapter;

import jakarta.servlet.http.HttpServletRequest;
import java.util.Map;

/**
 * Authentication hook the integrating site implements.
 * Return true to allow the request.
 */
public interface JsonAdapterAuth {
    boolean allow(Map<String, Object> context, HttpServletRequest request);
}

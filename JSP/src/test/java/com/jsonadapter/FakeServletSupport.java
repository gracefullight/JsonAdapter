package com.jsonadapter;

import jakarta.servlet.AsyncContext;
import jakarta.servlet.DispatcherType;
import jakarta.servlet.ReadListener;
import jakarta.servlet.RequestDispatcher;
import jakarta.servlet.ServletConnection;
import jakarta.servlet.ServletContext;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletInputStream;
import jakarta.servlet.ServletOutputStream;
import jakarta.servlet.ServletRequest;
import jakarta.servlet.ServletResponse;
import jakarta.servlet.WriteListener;
import jakarta.servlet.http.Cookie;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;
import jakarta.servlet.http.HttpUpgradeHandler;
import jakarta.servlet.http.Part;

import java.io.BufferedReader;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.PrintWriter;
import java.io.StringReader;
import java.io.StringWriter;
import java.nio.charset.StandardCharsets;
import java.security.Principal;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.Enumeration;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

public final class FakeServletSupport {
    private FakeServletSupport() {
    }

    public static final class FakeRequest implements HttpServletRequest {
        private final String method;
        private final String queryString;
        private final byte[] body;
        private final Map<String, String> headers = new LinkedHashMap<>();
        private final Map<String, String> parameters = new LinkedHashMap<>();
        private final Map<String, Part> parts = new LinkedHashMap<>();
        private String contentType;
        private String characterEncoding = "UTF-8";

        public FakeRequest(String method, String queryString, String body) {
            this.method = method;
            this.queryString = queryString;
            this.body = body == null ? new byte[0] : body.getBytes(StandardCharsets.UTF_8);
        }

        public FakeRequest header(String name, String value) {
            headers.put(name, value);
            return this;
        }

        public FakeRequest param(String name, String value) {
            parameters.put(name, value);
            return this;
        }

        public FakeRequest part(String name, Part part) {
            parts.put(name, part);
            return this;
        }

        public FakeRequest contentType(String contentType) {
            this.contentType = contentType;
            return this;
        }

        @Override public String getMethod() { return method; }
        @Override public String getQueryString() { return queryString; }
        @Override public String getContentType() { return contentType; }
        @Override public int getContentLength() { return body.length; }
        @Override public long getContentLengthLong() { return body.length; }
        @Override public String getCharacterEncoding() { return characterEncoding; }
        @Override public void setCharacterEncoding(String env) { this.characterEncoding = env; }
        @Override public ServletInputStream getInputStream() { return new ByteServletInputStream(body); }
        @Override public BufferedReader getReader() { return new BufferedReader(new StringReader(new String(body, StandardCharsets.UTF_8))); }
        @Override public String getHeader(String name) {
            for (Map.Entry<String, String> e : headers.entrySet()) {
                if (e.getKey().equalsIgnoreCase(name)) return e.getValue();
            }
            return null;
        }
        @Override public Enumeration<String> getHeaders(String name) {
            String v = getHeader(name);
            return Collections.enumeration(v == null ? List.of() : List.of(v));
        }
        @Override public Enumeration<String> getHeaderNames() { return Collections.enumeration(new ArrayList<>(headers.keySet())); }
        @Override public String getParameter(String name) { return parameters.get(name); }
        @Override public Map<String, String[]> getParameterMap() {
            Map<String, String[]> map = new LinkedHashMap<>();
            for (Map.Entry<String, String> e : parameters.entrySet()) map.put(e.getKey(), new String[]{e.getValue()});
            return map;
        }
        @Override public Enumeration<String> getParameterNames() { return Collections.enumeration(new ArrayList<>(parameters.keySet())); }
        @Override public String[] getParameterValues(String name) {
            String v = parameters.get(name);
            return v == null ? null : new String[]{v};
        }
        @Override public Part getPart(String name) { return parts.get(name); }
        @Override public Collection<Part> getParts() { return parts.values(); }

        // Unused methods
        @Override public Object getAttribute(String name) { return null; }
        @Override public Enumeration<String> getAttributeNames() { return Collections.emptyEnumeration(); }
        @Override public void setAttribute(String name, Object o) { }
        @Override public void removeAttribute(String name) { }
        @Override public String getProtocol() { return "HTTP/1.1"; }
        @Override public String getScheme() { return "http"; }
        @Override public String getServerName() { return "localhost"; }
        @Override public int getServerPort() { return 80; }
        @Override public String getRemoteAddr() { return "127.0.0.1"; }
        @Override public String getRemoteHost() { return "localhost"; }
        @Override public Locale getLocale() { return Locale.getDefault(); }
        @Override public Enumeration<Locale> getLocales() { return Collections.enumeration(List.of(Locale.getDefault())); }
        @Override public boolean isSecure() { return false; }
        @Override public RequestDispatcher getRequestDispatcher(String path) { return null; }
        @Override public int getRemotePort() { return 0; }
        @Override public String getLocalName() { return "localhost"; }
        @Override public String getLocalAddr() { return "127.0.0.1"; }
        @Override public int getLocalPort() { return 80; }
        @Override public ServletContext getServletContext() { return null; }
        @Override public AsyncContext startAsync() { throw new UnsupportedOperationException(); }
        @Override public AsyncContext startAsync(ServletRequest servletRequest, ServletResponse servletResponse) { throw new UnsupportedOperationException(); }
        @Override public boolean isAsyncStarted() { return false; }
        @Override public boolean isAsyncSupported() { return false; }
        @Override public AsyncContext getAsyncContext() { return null; }
        @Override public DispatcherType getDispatcherType() { return DispatcherType.REQUEST; }
        @Override public String getRequestId() { return "test"; }
        @Override public String getProtocolRequestId() { return ""; }
        @Override public ServletConnection getServletConnection() { return null; }
        @Override public String getAuthType() { return null; }
        @Override public Cookie[] getCookies() { return new Cookie[0]; }
        @Override public long getDateHeader(String name) { return -1; }
        @Override public int getIntHeader(String name) { return -1; }
        @Override public String getPathInfo() { return null; }
        @Override public String getPathTranslated() { return null; }
        @Override public String getContextPath() { return ""; }
        @Override public String getRemoteUser() { return null; }
        @Override public boolean isUserInRole(String role) { return false; }
        @Override public Principal getUserPrincipal() { return null; }
        @Override public String getRequestedSessionId() { return null; }
        @Override public String getRequestURI() { return "/json_adapter"; }
        @Override public StringBuffer getRequestURL() { return new StringBuffer("http://localhost/json_adapter"); }
        @Override public String getServletPath() { return "/json_adapter"; }
        @Override public HttpSession getSession(boolean create) { return null; }
        @Override public HttpSession getSession() { return null; }
        @Override public String changeSessionId() { return null; }
        @Override public boolean isRequestedSessionIdValid() { return false; }
        @Override public boolean isRequestedSessionIdFromCookie() { return false; }
        @Override public boolean isRequestedSessionIdFromURL() { return false; }
        @Override public boolean authenticate(HttpServletResponse response) { return false; }
        @Override public void login(String username, String password) { }
        @Override public void logout() { }
        @Override public <T extends HttpUpgradeHandler> T upgrade(Class<T> handlerClass) { return null; }
    }

    public static final class FakeResponse implements HttpServletResponse {
        private int status = 200;
        private final Map<String, String> headers = new LinkedHashMap<>();
        private String contentType;
        private final ByteArrayOutputStream out = new ByteArrayOutputStream();
        private final ServletOutputStream servletOut = new ServletOutputStream() {
            @Override public boolean isReady() { return true; }
            @Override public void setWriteListener(WriteListener writeListener) { }
            @Override public void write(int b) { out.write(b); }
        };
        private PrintWriter writer;

        @Override public int getStatus() { return status; }
        @Override public void setStatus(int sc) { this.status = sc; }
        @Override public void setHeader(String name, String value) { headers.put(name, value); }
        @Override public void addHeader(String name, String value) { headers.put(name, value); }
        @Override public String getHeader(String name) { return headers.get(name); }
        @Override public Collection<String> getHeaders(String name) { String v = headers.get(name); return v == null ? List.of() : List.of(v); }
        @Override public Collection<String> getHeaderNames() { return headers.keySet(); }
        @Override public void setContentType(String type) { this.contentType = type; }
        @Override public String getContentType() { return contentType; }
        @Override public ServletOutputStream getOutputStream() { return servletOut; }
        @Override public PrintWriter getWriter() {
            if (writer == null) writer = new PrintWriter(out, true, StandardCharsets.UTF_8);
            return writer;
        }
        @Override public void flushBuffer() throws IOException { if (writer != null) writer.flush(); out.flush(); }
        public String body() { if (writer != null) writer.flush(); return out.toString(StandardCharsets.UTF_8); }

        // Unused
        @Override public void addCookie(Cookie cookie) { }
        @Override public boolean containsHeader(String name) { return headers.containsKey(name); }
        @Override public String encodeURL(String url) { return url; }
        @Override public String encodeRedirectURL(String url) { return url; }
        @Override public void sendError(int sc, String msg) throws IOException { this.status = sc; }
        @Override public void sendError(int sc) throws IOException { this.status = sc; }
        @Override public void sendRedirect(String location) throws IOException { this.status = 302; headers.put("Location", location); }
        @Override public void setDateHeader(String name, long date) { headers.put(name, String.valueOf(date)); }
        @Override public void addDateHeader(String name, long date) { headers.put(name, String.valueOf(date)); }
        @Override public void setIntHeader(String name, int value) { headers.put(name, String.valueOf(value)); }
        @Override public void addIntHeader(String name, int value) { headers.put(name, String.valueOf(value)); }
        @Override public String getCharacterEncoding() { return "UTF-8"; }
        @Override public void setCharacterEncoding(String charset) { }
        @Override public void setContentLength(int len) { }
        @Override public void setContentLengthLong(long len) { }
        @Override public void setBufferSize(int size) { }
        @Override public int getBufferSize() { return 8192; }
        @Override public boolean isCommitted() { return false; }
        @Override public void reset() { }
        @Override public void resetBuffer() { }
        @Override public void setLocale(Locale loc) { }
        @Override public Locale getLocale() { return Locale.getDefault(); }
        @Override public void sendRedirect(String location, int sc, boolean clearBuffer) throws IOException { sendRedirect(location); }
    }

    public static final class FakePart implements Part {
        private final String submittedFileName;
        private final byte[] content;
        private final String contentType;

        public FakePart(String submittedFileName, byte[] content, String contentType) {
            this.submittedFileName = submittedFileName;
            this.content = content;
            this.contentType = contentType;
        }

        @Override public InputStream getInputStream() { return new ByteArrayInputStream(content); }
        @Override public String getContentType() { return contentType; }
        @Override public String getName() { return "file"; }
        @Override public String getSubmittedFileName() { return submittedFileName; }
        @Override public long getSize() { return content.length; }
        @Override public void write(String fileName) throws IOException { }
        @Override public void delete() { }
        @Override public String getHeader(String name) { return null; }
        @Override public Collection<String> getHeaders(String name) { return List.of(); }
        @Override public Collection<String> getHeaderNames() { return List.of(); }
    }

    private static final class ByteServletInputStream extends ServletInputStream {
        private final ByteArrayInputStream in;
        ByteServletInputStream(byte[] bytes) { this.in = new ByteArrayInputStream(bytes); }
        @Override public int read() { return in.read(); }
        @Override public boolean isFinished() { return in.available() == 0; }
        @Override public boolean isReady() { return true; }
        @Override public void setReadListener(ReadListener readListener) { }
    }
}

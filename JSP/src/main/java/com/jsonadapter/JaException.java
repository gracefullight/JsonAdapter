package com.jsonadapter;

public class JaException extends RuntimeException {
    private final String clientMessage;
    private final String logDetail;
    private final int status;
    private final String problemCode;
    private final String problemTitle;

    public JaException(String clientMessage, String logDetail) {
        this(clientMessage, logDetail, 200);
    }

    public JaException(String clientMessage, String logDetail, int status) {
        super(clientMessage);
        this.clientMessage = clientMessage;
        this.logDetail = logDetail;
        this.status = status;
        this.problemCode = null;
        this.problemTitle = null;
    }

    public JaException(String clientMessage, String logDetail, int status, String problemCode, String problemTitle) {
        super(clientMessage);
        this.clientMessage = clientMessage;
        this.logDetail = logDetail;
        this.status = status;
        this.problemCode = problemCode;
        this.problemTitle = problemTitle;
    }

    public String getClientMessage() {
        return clientMessage;
    }

    public String getLogDetail() {
        return logDetail;
    }

    public int getStatus() {
        return status;
    }

    public String getProblemCode() {
        return problemCode;
    }

    public String getProblemTitle() {
        return problemTitle;
    }

    public boolean isV3() {
        return problemCode != null && !problemCode.isBlank();
    }

    public static JaException v3(int status, String code, String title, String logDetail) {
        return new JaException(title, logDetail, status, code, title);
    }
}

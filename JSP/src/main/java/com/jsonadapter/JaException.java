package com.jsonadapter;

public class JaException extends RuntimeException {
    private final String clientMessage;
    private final String logDetail;
    private final int status;

    public JaException(String clientMessage, String logDetail) {
        this(clientMessage, logDetail, 200);
    }

    public JaException(String clientMessage, String logDetail, int status) {
        super(clientMessage);
        this.clientMessage = clientMessage;
        this.logDetail = logDetail;
        this.status = status;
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
}

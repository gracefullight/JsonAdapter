<%@LANGUAGE="VBSCRIPT" CODEPAGE="65001"%>
<%
Option Explicit
Response.CodePage = 65001
Response.Charset = "utf-8"

' JsonAdapter query endpoint (Classic ASP / VBScript).
' Deploy next to the built JsonAdapter script, with a config.asp beside it
' (copy config.example.asp). Contract: docs/backend-contract.md.
'
' UNVERIFIED: Classic ASP cannot run in GitHub Actions. Test in a real IIS
' environment before production use.
%>
<!--#include file="inc/ja_json.asp"-->
<!--#include file="inc/ja_http.asp"-->
<!--#include file="inc/ja_request.asp"-->
<!--#include file="inc/ja_db_helpers.asp"-->
<!--#include file="inc/ja_db_filters.asp"-->
<!--#include file="inc/ja_db_exec.asp"-->
<!--#include file="inc/ja_db_paging.asp"-->
<!--#include file="inc/ja_db.asp"-->
<!--#include file="config.asp"-->
<%
Dim cfg, method, payload, result, errDetail

On Error Resume Next
Set cfg = JaGetConfig()
If Err.Number <> 0 Then
    errDetail = Err.Description
    Err.Clear
    On Error GoTo 0
    JaSendJson 500, JaErrorBody(Nothing, "server error", "config load failed: " & errDetail)
    Response.End
End If
On Error GoTo 0

method = CStr(Request.ServerVariables("REQUEST_METHOD"))

On Error Resume Next
Set payload = JaParseRequest(method)
If Err.Number <> 0 Then
    errDetail = Err.Description
    Err.Clear
    On Error GoTo 0
    JaLog cfg, "request parse failed", errDetail
    JaSendJson 200, JaErrorBody(cfg, "bad request", errDetail)
    Response.End
End If
On Error GoTo 0

On Error Resume Next
Set result = JaHandleQuery(cfg, method, payload)
If Err.Number <> 0 Then
    errDetail = Err.Description
    Err.Clear
    On Error GoTo 0
    JaLog cfg, "unhandled exception", errDetail
    JaSendJson 500, JaErrorBody(cfg, "server error", errDetail)
    Response.End
End If
On Error GoTo 0

JaSendJson CInt(result("status")), result("body")
%>

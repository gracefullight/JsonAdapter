<%@LANGUAGE="VBSCRIPT" CODEPAGE="65001"%>
<%
Option Explicit
Response.CodePage = 65001

' JsonAdapter query endpoint (Classic ASP / VBScript).
' Deploy next to the built JsonAdapter script, with a config.asp beside it
' (copy config.example.asp). Contract: docs/backend-contract.md.
'
' Classic ASP cannot run in GitHub Actions, so this adapter is verified
' only by the static checks (scripts/check-asp.py) and by manual runs
' against the shared conformance suite on a Windows/IIS machine (see
' ../../../conformance/README.md). Test in your IIS environment before
' production use.
%>
<!--#include file="inc/ja_json.asp"-->
<!--#include file="inc/ja_http.asp"-->
<!--#include file="inc/ja_request.asp"-->
<!--#include file="inc/ja_db_helpers.asp"-->
<!--#include file="inc/ja_db_filters.asp"-->
<!--#include file="inc/ja_db_exec.asp"-->
<!--#include file="inc/ja_db_paging.asp"-->
<!--#include file="inc/ja_db.asp"-->
<!--#include file="inc/ja_upload_helpers.asp"-->
<!--#include file="inc/ja_v3.asp"-->
<!--#include file="inc/ja_v3_db.asp"-->
<!--#include file="config.asp"-->
<%
Dim cfg, method, payload, result, errDetail, versionProblem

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

' Version gate (B.1): a present X-JA-Version other than 3 or 2 is 400 bad_request.
Set versionProblem = JaVersionProblem(cfg)
If Not versionProblem Is Nothing Then
    JaSendProblem 400, versionProblem
    Response.End
End If

If JaIsV3Request() Then
    JaResolveRequestId cfg
    On Error Resume Next
    Set result = JaHandleQueryV3(cfg, method)
    If Err.Number <> 0 Then
        errDetail = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog cfg, "v3 unhandled exception", errDetail
        JaSendProblem 500, JaProblemBody(cfg, 500, "server_error", "Server error", errDetail)
        Response.End
    End If
    On Error GoTo 0
    If CInt(result("status")) >= 400 Then
        JaSendProblem CInt(result("status")), result("body")
    ElseIf result.Exists("replayed") Then
        ' Idempotency replay (contract B.2.4).
        JaSendReplay result("body")
    Else
        JaSendJson CInt(result("status")), result("body")
    End If
    Response.End
End If

' v2 path (X-JA-Version: 2): unchanged.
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

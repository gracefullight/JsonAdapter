<%@LANGUAGE="VBSCRIPT" CODEPAGE="65001"%>
<%
Option Explicit
Response.CodePage = 65001

' JsonAdapter upload endpoint (Classic ASP / VBScript).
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
<!--#include file="inc/ja_upload_helpers.asp"-->
<!--#include file="inc/ja_upload_image.asp"-->
<!--#include file="inc/ja_upload_multipart.asp"-->
<!--#include file="inc/ja_db_helpers.asp"-->
<!--#include file="inc/ja_db_filters.asp"-->
<!--#include file="inc/ja_db_exec.asp"-->
<!--#include file="inc/ja_db_paging.asp"-->
<!--#include file="inc/ja_db.asp"-->
<!--#include file="inc/ja_v3.asp"-->
<!--#include file="inc/ja_v3_db.asp"-->
<!--#include file="inc/ja_upload.asp"-->
<!--#include file="inc/ja_upload_v3.asp"-->
<!--#include file="config.asp"-->
<%
Dim cfg, method, result, errDetail, versionProblem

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

' Version gate (B.1).
Set versionProblem = JaVersionProblem(cfg)
If Not versionProblem Is Nothing Then
    JaSendProblem 400, versionProblem
    Response.End
End If

If JaIsV3Request() Then
    JaResolveRequestId cfg
    On Error Resume Next
    Set result = JaHandleUploadV3(cfg)
    If Err.Number <> 0 Then
        errDetail = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog cfg, "v3 upload unhandled exception", errDetail
        JaSendProblem 500, JaProblemBody(cfg, 500, "server_error", "Server error", errDetail)
        Response.End
    End If
    On Error GoTo 0
    If CInt(result("status")) >= 400 Then
        JaSendProblem CInt(result("status")), result("body")
    Else
        JaSendJson CInt(result("status")), result("body")
    End If
    Response.End
End If

' v2 path (X-JA-Version: 2): unchanged.
If method <> "POST" Then
    JaSendJson 405, JaErrorBody(cfg, "method not allowed", "upload.asp got " & method)
    Response.End
End If

On Error Resume Next
Set result = JaHandleUpload(cfg)
If Err.Number <> 0 Then
    errDetail = Err.Description
    Err.Clear
    On Error GoTo 0
    JaLog cfg, "upload unhandled exception", errDetail
    JaSendJson 500, JaErrorBody(cfg, "server error", errDetail)
    Response.End
End If
On Error GoTo 0

JaSendJson CInt(result("status")), result("body")
%>

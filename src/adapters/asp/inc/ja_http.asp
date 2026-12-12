<%
' Shared HTTP/helpers for the JsonAdapter Classic ASP adapter.
' Implements the contract in docs/backend-contract.md (repository root):
' JSON responses/headers, UTF-8 body parsing, config loading, logging,
' and the authentication hook gate.

Dim JA_CONFIG
Set JA_CONFIG = Nothing

Function JaGetConfig()
    ' config.asp must be included by the endpoint and must define JaConfig().
    If JA_CONFIG Is Nothing Then
        Set JA_CONFIG = JaConfig()
    End If
    Set JaGetConfig = JA_CONFIG
End Function

Function JaFileExists(path)
    Dim fso
    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    JaFileExists = fso.FileExists(path)
    Set fso = Nothing
End Function

' The request id of the v3 request being handled (contract B.8), or "" outside
' one: v2 requests never set it, so v2 responses, log lines and hook contexts
' stay exactly as before. Set once per v3 request by JaResolveRequestId;
' read by the response senders, JaLog and the v3 auth hook context.
Dim JA_REQUEST_ID
JA_REQUEST_ID = ""

Function JaCurrentRequestId()
    JaCurrentRequestId = CStr(JA_REQUEST_ID)
End Function

' True when a value is a usable client request id (contract B.8): 1 to 64
' characters from A-Z a-z 0-9 . _ -. VBScript RegExp has no POSIX classes,
' so the character test is spelled out per character.
Function JaRequestIdValid(value)
    Dim s, i, ch
    JaRequestIdValid = False
    s = CStr(value)
    If Len(s) < 1 Then Exit Function
    If Len(s) > 64 Then Exit Function
    For i = 1 To Len(s)
        ch = Mid(s, i, 1)
        If ch >= "A" And ch <= "Z" Then
            ' ok
        ElseIf ch >= "a" And ch <= "z" Then
            ' ok
        ElseIf ch >= "0" And ch <= "9" Then
            ' ok
        ElseIf ch = "." Then
            ' ok
        ElseIf ch = "_" Then
            ' ok
        ElseIf ch = "-" Then
            ' ok
        Else
            Exit Function
        End If
    Next
    JaRequestIdValid = True
End Function

' The request id for this v3 request (contract B.8): the valid client header
' verbatim, else a generated random id (JaRandomHex, 16 bytes = 32 lowercase
' hex characters). Resolved once here and stored for the senders, JaLog and
' the auth hook context; bodies never carry it.
Function JaResolveRequestId(config)
    Dim headerValue
    headerValue = ""
    If Not IsEmpty(Request.ServerVariables("HTTP_X_REQUEST_ID")) Then
        headerValue = CStr(Request.ServerVariables("HTTP_X_REQUEST_ID"))
    End If
    If JaRequestIdValid(headerValue) Then
        JA_REQUEST_ID = headerValue
    Else
        JA_REQUEST_ID = JaRandomHex(16, config)
    End If
    JaResolveRequestId = JA_REQUEST_ID
End Function

Sub JaSendJson(statusCode, body)
    Response.Status = CStr(statusCode)
    ' The charset rides in ContentType only: also setting Response.Charset
    ' makes IIS append a second "; Charset=utf-8" to the header.
    Response.ContentType = "application/json; charset=utf-8"
    Response.AddHeader "X-Content-Type-Options", "nosniff"
    ' The CacheControl property, not AddHeader: IIS appends ",private" to a
    ' Cache-Control set through AddHeader, but sends the property verbatim.
    Response.CacheControl = "no-store"
    ' The v3 request id rides every v3 response (contract B.8); outside a v3
    ' request the id is empty and nothing is added (v2 unchanged).
    If JaCurrentRequestId() <> "" Then
        Response.AddHeader "X-Request-Id", JaCurrentRequestId()
    End If
    Response.Write JaJsonStringify(body)
End Sub

Sub JaSendProblem(statusCode, body)
    Response.Status = CStr(statusCode)
    ' Charset only in ContentType, CacheControl property: see JaSendJson.
    Response.ContentType = "application/problem+json; charset=utf-8"
    Response.AddHeader "X-Content-Type-Options", "nosniff"
    Response.CacheControl = "no-store"
    If JaCurrentRequestId() <> "" Then
        Response.AddHeader "X-Request-Id", JaCurrentRequestId()
    End If
    Response.Write JaJsonStringify(body)
End Sub

' Idempotency replay answer (contract B.2.4): the stored success body with
' the Idempotency-Replayed header. Used by the v3 write paths.
Sub JaSendReplay(body)
    ' "__replayed" is an internal transport flag (JaV3ResolveIdempotency
    ' tags the parsed stored body with it so JaHandleQueryV3 picks this
    ' sender); it is not part of the stored response and must not reach
    ' the wire -- the stored body goes out verbatim.
    Dim wireBody
    Set wireBody = body
    If JaIsDict(wireBody) Then
        If wireBody.Exists("__replayed") Then wireBody.Remove "__replayed"
    End If
    Response.Status = "200"
    ' Charset only in ContentType, CacheControl property: see JaSendJson.
    Response.ContentType = "application/json; charset=utf-8"
    Response.AddHeader "X-Content-Type-Options", "nosniff"
    Response.CacheControl = "no-store"
    Response.AddHeader "Idempotency-Replayed", "true"
    If JaCurrentRequestId() <> "" Then
        Response.AddHeader "X-Request-Id", JaCurrentRequestId()
    End If
    Response.Write JaJsonStringify(wireBody)
End Sub

Function JaErrorBody(config, message, detail)
    Dim body
    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "code", 0
    body.Add "message", message
    If Not config Is Nothing Then
        If config.Exists("debug") Then
            If config("debug") = True And CStr(detail) <> "" Then
                body.Add "detail", CStr(detail)
            End If
        End If
    End If
    Set JaErrorBody = body
End Function

Function JaProblemBody(config, statusCode, code, title, detail)
    Set JaProblemBody = JaProblemBodyWithStep(config, statusCode, code, title, detail, Empty)
End Function

' Batch failures (contract B.2.3) name the failing step in "step"; every other
' problem omits it. stepValue is the zero-based index, or Empty for none.
Function JaProblemBodyWithStep(config, statusCode, code, title, detail, stepValue)
    Dim body
    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "type", "about:blank"
    body.Add "title", CStr(title)
    body.Add "status", CInt(statusCode)
    body.Add "code", CStr(code)
    If Not IsEmpty(stepValue) Then
        body.Add "step", CInt(stepValue)
    End If
    If Not config Is Nothing Then
        If config.Exists("debug") Then
            If config("debug") = True And CStr(detail) <> "" Then
                body.Add "detail", CStr(detail)
            End If
        End If
    End If
    Set JaProblemBodyWithStep = body
End Function

Function JaRequestVersion()
    Dim v
    v = ""
    If Not IsEmpty(Request.ServerVariables("HTTP_X_JA_VERSION")) Then
        v = CStr(Request.ServerVariables("HTTP_X_JA_VERSION"))
    End If
    JaRequestVersion = Trim(v)
End Function

' The Idempotency-Key request header (contract B.2.4), verbatim. Empty when
' absent; callers distinguish "absent" from "present but malformed" with
' JaIdempotencyKeyPresent.
Function JaIdempotencyKey()
    Dim v
    v = ""
    If Not IsEmpty(Request.ServerVariables("HTTP_IDEMPOTENCY_KEY")) Then
        v = CStr(Request.ServerVariables("HTTP_IDEMPOTENCY_KEY"))
    End If
    JaIdempotencyKey = v
End Function

' True when the request carries an Idempotency-Key header at all (even an
' empty one, which the shape check then refuses as malformed).
Function JaIdempotencyKeyPresent()
    JaIdempotencyKeyPresent = Not IsEmpty(Request.ServerVariables("HTTP_IDEMPOTENCY_KEY"))
End Function

' True when the key is 1 to 128 visible ASCII characters (bytes 0x21-0x7E),
' the contract B.2.4 shape. Anything else is refused with 400 bad_request.
Function JaIdempotencyKeyValid(keyValue)
    Dim s, i, code
    JaIdempotencyKeyValid = False
    s = CStr(keyValue)
    If Len(s) < 1 Then Exit Function
    If Len(s) > 128 Then Exit Function
    For i = 1 To Len(s)
        code = AscW(Mid(s, i, 1))
        If code < 33 Then Exit Function
        If code > 126 Then Exit Function
    Next
    JaIdempotencyKeyValid = True
End Function

' True for the v3 protocol: the header is missing or "3". "2" selects v2.
Function JaVersionIsV3(versionValue)
    JaVersionIsV3 = (CStr(versionValue) = "" Or CStr(versionValue) = "3")
End Function

' True when the header carries a value that is neither 3 nor 2.
Function JaVersionIsBad(versionValue)
    JaVersionIsBad = False
    If CStr(versionValue) = "" Then Exit Function
    If CStr(versionValue) = "3" Then Exit Function
    If CStr(versionValue) = "2" Then Exit Function
    JaVersionIsBad = True
End Function

' True when path is absolute (drive path or UNC), False for a relative path.
Function JaIsAbsolutePath(path)
    JaIsAbsolutePath = False
    If CStr(path) = "" Then Exit Function
    If Left(path, 2) = "\\" Then
        JaIsAbsolutePath = True
    ElseIf Mid(path, 2, 1) = ":" Then
        JaIsAbsolutePath = True
    End If
End Function

' True when path resolves under the web root, where IIS serves files.
' The web root is Server.MapPath("/"); both sides are normalized and compared
' case-insensitively (Windows paths).
Function JaPathInsideWebRoot(path)
    Dim fso, webRoot, fullPath
    ' Refuse on any doubt: an unresolvable path is treated as inside the root.
    JaPathInsideWebRoot = True
    If CStr(path) = "" Then Exit Function
    On Error Resume Next
    webRoot = Server.MapPath("/")
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    webRoot = LCase(fso.GetAbsolutePathName(webRoot))
    fullPath = LCase(fso.GetAbsolutePathName(CStr(path)))
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    If Right(webRoot, 1) <> "\" Then webRoot = webRoot & "\"
    JaPathInsideWebRoot = (Left(fullPath & "\", Len(webRoot)) = webRoot)
    Set fso = Nothing
    On Error GoTo 0
End Function

Sub JaLog(config, eventName, detail)
    On Error Resume Next
    Dim lineText, logPath, fso, f
    lineText = "[" & JaIsoNowUtc() & "] json_adapter: " & CStr(eventName)
    If JaCurrentRequestId() <> "" Then
        lineText = lineText & " request_id=" & JaCurrentRequestId()
    End If
    If CStr(Request.ServerVariables("REMOTE_ADDR")) <> "" Then
        lineText = lineText & " ip=" & CStr(Request.ServerVariables("REMOTE_ADDR"))
    End If
    If CStr(detail) <> "" Then
        lineText = lineText & " detail=" & Replace(Replace(CStr(detail), vbCr, " "), vbLf, " ")
    End If

    logPath = ""
    If Not config Is Nothing Then
        If config.Exists("log") Then logPath = Trim(CStr(config("log")))
    End If
    ' Never write a log IIS can serve as static content. The default ("") writes
    ' no file at all, and a configured path must be absolute and outside the
    ' web root; a relative path or one inside it is refused.
    If logPath = "" Or Not JaIsAbsolutePath(logPath) Or JaPathInsideWebRoot(logPath) Then
        On Error GoTo 0
        Exit Sub
    End If

    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    Set f = fso.OpenTextFile(logPath, 8, True)
    f.WriteLine lineText
    f.Close
    Set f = Nothing
    Set fso = Nothing
    Err.Clear
    On Error GoTo 0
End Sub

Function JaIsoNowUtc()
    Dim d
    d = Now()
    ' Now() is local time on IIS; emit a simple ISO-like timestamp.
    JaIsoNowUtc = Year(d) & "-" & Right("0" & Month(d), 2) & "-" & Right("0" & Day(d), 2) & _
        "T" & Right("0" & Hour(d), 2) & ":" & Right("0" & Minute(d), 2) & ":" & Right("0" & Second(d), 2)
End Function

' Reads the raw request body as UTF-8 text using ADODB.Stream.
' Request.BinaryRead consumes the body; this must be called once.
Function JaReadRequestBodyUtf8()
    Dim totalBytes, bodyBytes, stm
    totalBytes = Request.TotalBytes
    If totalBytes <= 0 Then
        JaReadRequestBodyUtf8 = ""
        Exit Function
    End If

    bodyBytes = Request.BinaryRead(totalBytes)

    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3 ' adModeReadWrite
    stm.Type = 1 ' adTypeBinary
    stm.Open
    stm.Write bodyBytes
    stm.Position = 0
    stm.Type = 2 ' adTypeText
    stm.Charset = "utf-8"
    JaReadRequestBodyUtf8 = stm.ReadText
    stm.Close
    Set stm = Nothing
End Function

Function JaRequestHeaders()
    Dim headers, key, value, name
    Set headers = Server.CreateObject("Scripting.Dictionary")
    ' Expose every request header to the auth hook, not just a fixed few:
    ' the contract hands the hook the request headers, and a site hook may
    ' key on any custom header (a CSRF token, a conformance selector, ...).
    ' The seven names below were the old fixed set and keep their exact
    ' spelling for existing hooks; enumeration adds the rest.
    JaAddHeader headers, "Origin", Request.ServerVariables("HTTP_ORIGIN")
    JaAddHeader headers, "Referer", Request.ServerVariables("HTTP_REFERER")
    JaAddHeader headers, "Content-Type", Request.ServerVariables("CONTENT_TYPE")
    JaAddHeader headers, "X-Ja-Callfrom", Request.ServerVariables("HTTP_X_JA_CALLFROM")
    JaAddHeader headers, "X-Ja-Calltime", Request.ServerVariables("HTTP_X_JA_CALLTIME")
    JaAddHeader headers, "X-JA-Version", Request.ServerVariables("HTTP_X_JA_VERSION")
    JaAddHeader headers, "Idempotency-Key", Request.ServerVariables("HTTP_IDEMPOTENCY_KEY")
    On Error Resume Next
    For Each key In Request.ServerVariables
        If Left(UCase(CStr(key)), 5) = "HTTP_" Then
            name = JaHeaderNameFromServerVar(CStr(key))
            If name <> "" Then
                If Not headers.Exists(name) Then
                    JaAddHeader headers, name, Request.ServerVariables(CStr(key))
                End If
            End If
        End If
    Next
    Err.Clear
    On Error GoTo 0
    Set JaRequestHeaders = headers
End Function

' HTTP_X_CONFORMANCE_AUTH -> "X-Conformance-Auth": strip the HTTP_ prefix
' and title-case each underscore-separated segment (first letter upper,
' rest lower), so the name matches the header as sent. Single-letter
' segments stay upper-case ("x" -> "X", "ja" -> "Ja" is NOT special-cased;
' the fixed names above keep their historical spelling).
Function JaHeaderNameFromServerVar(serverVar)
    Dim rest, parts, i, seg, out
    JaHeaderNameFromServerVar = ""
    rest = Mid(CStr(serverVar), 6)
    If rest = "" Then Exit Function
    parts = Split(rest, "_")
    out = ""
    For i = 0 To UBound(parts)
        seg = CStr(parts(i))
        If seg <> "" Then
            If out <> "" Then out = out & "-"
            If Len(seg) = 1 Then
                out = out & UCase(seg)
            Else
                out = out & UCase(Left(seg, 1)) & LCase(Mid(seg, 2))
            End If
        End If
    Next
    JaHeaderNameFromServerVar = out
End Function

Sub JaAddHeader(dict, name, value)
    If CStr(value) <> "" Then
        If dict.Exists(name) Then dict.Remove name
        dict.Add name, CStr(value)
    End If
End Sub

' Assigns a value into a Dictionary, creating the key when absent.
' JaAssign cannot do this: it takes its target ByRef, and a Dictionary item
' access (dict("key")) is a property read, so the Sub would receive a
' temporary copy and its assignment would be lost (the read only
' auto-creates the key with Empty). Objects need Set; everything else is
' assigned directly.
Sub JaDictSet(dict, key, value)
    If IsObject(value) Then
        Set dict(key) = value
    Else
        dict(key) = value
    End If
End Sub

Function JaDictGet(dict, key, defaultValue)
    If dict Is Nothing Then
        JaAssign JaDictGet, defaultValue
        Exit Function
    End If
    If dict.Exists(key) Then
        JaAssign JaDictGet, dict(key)
    Else
        JaAssign JaDictGet, defaultValue
    End If
End Function

Function JaIsDict(value)
    JaIsDict = False
    If IsObject(value) Then
        If Not value Is Nothing Then
            If TypeName(value) = "Dictionary" Then
                JaIsDict = True
            End If
        End If
    End If
End Function

Function JaIsArrayValue(value)
    JaIsArrayValue = IsArray(value)
End Function

Function JaToString(value)
    If IsNull(value) Or IsEmpty(value) Then
        JaToString = ""
    Else
        JaToString = CStr(value)
    End If
End Function

Function JaArrayContains(arr, needle)
    Dim i
    JaArrayContains = False
    If Not IsArray(arr) Then Exit Function
    For i = 0 To UBound(arr)
        If CStr(arr(i)) = CStr(needle) Then
            JaArrayContains = True
            Exit Function
        End If
    Next
End Function

Function JaOriginFromUrl(url)
    Dim re, m, scheme, hostName, port, origin
    JaOriginFromUrl = ""
    If CStr(url) = "" Then Exit Function
    Set re = New RegExp
    re.Pattern = "^(https?)://([^/:]+)(:[0-9]+)?"
    re.IgnoreCase = True
    re.Global = False
    If Not re.Test(CStr(url)) Then Exit Function
    Set m = re.Execute(CStr(url))
    scheme = LCase(m(0).SubMatches(0))
    hostName = LCase(m(0).SubMatches(1))
    port = ""
    If m(0).SubMatches.Count > 2 Then
        port = CStr(m(0).SubMatches(2))
    End If
    origin = scheme & "://" & hostName & port
    JaOriginFromUrl = origin
End Function

' Auth gate. Returns True to allow, False to refuse.
' When no hook is configured: reads are allowed, writes/uploads are refused.
Function JaAuthAllowed(config, method, isWrite)
    Dim auth, enabled, ctx, v2Result
    JaAuthAllowed = False

    If config Is Nothing Then Exit Function
    If Not config.Exists("auth") Then
        If isWrite Then Exit Function
        JaAuthAllowed = True
        Exit Function
    End If

    Set auth = config("auth")
    enabled = False
    If auth.Exists("enabled") Then enabled = (auth("enabled") = True)

    If Not enabled Then
        If isWrite Then
            JaAuthAllowed = False
        Else
            JaAuthAllowed = True
        End If
        Exit Function
    End If

    ' Hook enabled: call JaAuthAllow(context). The site defines it in config.asp.
    Set ctx = Server.CreateObject("Scripting.Dictionary")
    ctx.Add "method", CStr(method)
    ctx.Add "is_write", isWrite
    ctx.Add "server", Request.ServerVariables
    ctx.Add "headers", JaRequestHeaders()

    On Error Resume Next
    ' v2 honours the decision of an allow-with-params result and ignores any
    ' supplied server values, exactly like the bare True form.
    JaAssign v2Result, JaAuthAllow(ctx)
    ' VBScript does not short-circuit And: nested Ifs keep .Exists off a
    ' plain True/False hook result (which would raise "Object required").
    If Err.Number = 0 Then
        If JaIsDict(v2Result) Then
            If v2Result.Exists("allow") Then
                JaAssign v2Result, v2Result("allow")
            End If
        End If
    End If
    JaAuthAllowed = (v2Result = True)
    If Err.Number <> 0 Then
        JaLog config, "auth hook failed", Err.Description
        Err.Clear
        JaAuthAllowed = False
    End If
    On Error GoTo 0
End Function

' Builds the allow-with-server-params hook result (contract B.4/B.8): a
' Dictionary { "allow": True, "params": <values Dictionary> } that JaAuthCheckV3
' unwraps on allow. A plain True/False/Null hook supplies nothing and keeps
' working unchanged; JaAuthAllowed (v2) honours only "allow" when present.
Function JaAuthAllowWithParams(paramsDict)
    Dim res
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "allow", True
    If JaIsDict(paramsDict) Then
        res.Add "params", paramsDict
    Else
        res.Add "params", Server.CreateObject("Scripting.Dictionary")
    End If
    Set JaAuthAllowWithParams = res
End Function

' v3 auth gate. Returns a Dictionary: { "ok": bool, "status": int, "code": str, "title": str, "detail": str, "params": Dictionary }
' Hook result convention (documented): True = allow, False = deny, Null = unauthenticated.
' A hook may instead return JaAuthAllowWithParams(values) to allow and supply
' server parameter values. A hook that throws/raises is treated as 403 forbidden (logged).
Function JaAuthCheckV3(config, method, operation, queryName)
    Dim res, auth, enabled, ctx, hookResult, errDetail
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    res.Add "status", 403
    res.Add "code", "forbidden"
    res.Add "title", "Forbidden"
    res.Add "detail", ""
    res.Add "params", Server.CreateObject("Scripting.Dictionary")

    Set auth = Nothing
    enabled = False
    If Not config Is Nothing Then
        If config.Exists("auth") Then
            Set auth = config("auth")
            If auth.Exists("enabled") Then enabled = (auth("enabled") = True)
        End If
    End If

    If Not enabled Then
        If operation = "read" Then
            res("ok") = True
            res("status") = 200
            res("code") = ""
            res("title") = ""
            res("detail") = ""
        Else
            JaLog config, "v3 auth missing", "no hook configured for " & CStr(operation)
            res("detail") = "auth hook is not configured"
        End If
        Set JaAuthCheckV3 = res
        Exit Function
    End If

    Set ctx = Server.CreateObject("Scripting.Dictionary")
    ctx.Add "method", CStr(method)
    ctx.Add "operation", CStr(operation)
    If CStr(queryName) = "" Then
        ctx.Add "name", Null
    Else
        ctx.Add "name", CStr(queryName)
    End If
    ctx.Add "headers", JaRequestHeaders()
    ctx.Add "request_id", JaCurrentRequestId()
    ' v2-compatible context fields
    ctx.Add "is_write", (operation <> "read")
    ctx.Add "server", Request.ServerVariables

    On Error Resume Next
    JaAssign hookResult, JaAuthAllow(ctx)
    If Err.Number = 0 And JaIsDict(hookResult) Then
        ' Unwrap JaAuthAllowWithParams: the decision rides in "allow" and the
        ' server values in "params". A dictionary without that shape is never
        ' an allow (it falls through to deny below).
        If hookResult.Exists("allow") Then
            If hookResult.Exists("params") Then
                If JaIsDict(hookResult("params")) Then
                    Set res("params") = hookResult("params")
                End If
            End If
            JaAssign hookResult, hookResult("allow")
        End If
    End If
    If Err.Number <> 0 Then
        errDetail = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 auth hook failed", errDetail
        res("status") = 403
        res("code") = "forbidden"
        res("title") = "Forbidden"
        res("detail") = "auth hook failed: " & errDetail
        Set JaAuthCheckV3 = res
        Exit Function
    End If
    On Error GoTo 0

    If IsNull(hookResult) Or IsEmpty(hookResult) Then
        res("status") = 401
        res("code") = "unauthenticated"
        res("title") = "Unauthenticated"
        res("detail") = "authentication required"
        Set JaAuthCheckV3 = res
        Exit Function
    End If

    If hookResult = True Then
        res("ok") = True
        res("status") = 200
        res("code") = ""
        res("title") = ""
        res("detail") = ""
    Else
        res("status") = 403
        res("code") = "forbidden"
        res("title") = "Forbidden"
        res("detail") = "auth denied"
    End If

    Set JaAuthCheckV3 = res
End Function

Function JaMethodIsWrite(method, jaType)
    JaMethodIsWrite = False
    If UCase(CStr(method)) = "GET" Then Exit Function
    If CStr(jaType) = "setDBFunc" Then JaMethodIsWrite = True
End Function

Function JaAuthConfigured(config)
    Dim auth
    JaAuthConfigured = False
    If config Is Nothing Then Exit Function
    If Not config.Exists("auth") Then Exit Function
    Set auth = config("auth")
    If auth.Exists("enabled") Then
        JaAuthConfigured = (auth("enabled") = True)
    End If
End Function

Function JaDictGetDict(parent, key)
    Dim v
    If parent Is Nothing Then
        Set JaDictGetDict = Server.CreateObject("Scripting.Dictionary")
        Exit Function
    End If
    If Not parent.Exists(key) Then
        Set JaDictGetDict = Server.CreateObject("Scripting.Dictionary")
        Exit Function
    End If
    If IsObject(parent(key)) Then
        If TypeName(parent(key)) = "Dictionary" Then
            Set JaDictGetDict = parent(key)
            Exit Function
        End If
    End If
    Set JaDictGetDict = Server.CreateObject("Scripting.Dictionary")
End Function
%>

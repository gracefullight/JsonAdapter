<%
' v3 (JsonAdapter 3.0) request handling for the Classic ASP adapter.
' Contract: docs/backend-contract.md Part B and docs/openapi-v3.yaml.
'
' Version selection (B.1):
'   X-JA-Version missing  -> v3 (the default), this file.
'   X-JA-Version: 3       -> v3, this file.
'   X-JA-Version: 2       -> v2, handled by the existing code path unchanged.
'   any other present value -> 400 bad_request (JaVersionProblem).
'
' The auth hook result convention (B.8) is documented in README.md and in
' JaAuthCheckV3 (inc/ja_http.asp): True = allow, False = deny, Null = unauthenticated.

' Version gate for both endpoints. Returns Nothing when the request may proceed
' (v2 or v3), or a problem Dictionary (400 bad_request) the endpoint sends.
Function JaVersionProblem(config)
    Dim version
    Set JaVersionProblem = Nothing
    version = JaRequestVersion()
    If JaVersionIsBad(version) Then
        Set JaVersionProblem = JaProblemBody(config, 400, "bad_request", "Bad request", "unsupported X-JA-Version: " & version)
    End If
End Function

' True when the request selected v3: the header is missing or "3".
Function JaIsV3Request()
    JaIsV3Request = JaVersionIsV3(JaRequestVersion())
End Function

' Entry point for a v3 query request (json_adapter.asp).
' Returns Dictionary { "status": int, "body": Dictionary }, plus
' "replayed": True when the body is a stored idempotency replay (B.2.4).
Function JaHandleQueryV3(config, method)
    Dim result, body, paramsObj, filterObj, payload, rawBody, m
    On Error Resume Next

    ' The v3 configuration check (contract Part B, "configuration check"):
    ' once per application start, on the first v3 request, every v3 query
    ' definition is validated and each problem is logged with JaLog. The
    ' flag is Application-scoped, so a recycle re-runs it; the request itself
    ' proceeds exactly as before either way. JaV3CheckConfigOnce never
    ' raises, and its own Err check follows it immediately.
    JaV3CheckConfigOnce config
    If Err.Number <> 0 Then
        Err.Clear
    End If
    On Error GoTo 0
    On Error Resume Next

    ' The request id (contract B.8): resolved once, before anything runs, so
    ' every log line, the auth hook context and the response header of this
    ' v3 request carry the same id. JaRandomHex lives in ja_upload_helpers.
    JaResolveRequestId config
    If Err.Number <> 0 Then Err.Clear

    Set result = Server.CreateObject("Scripting.Dictionary")
    m = UCase(CStr(method))

    ' B.7: unsupported HTTP methods for the endpoint.
    If Not (m = "GET" Or m = "POST") Then
        JaV3Result config, result, 405, "wrong_method", "Wrong method", "method " & m
        Set JaHandleQueryV3 = result
        Exit Function
    End If

    If m = "GET" Then
        If CStr(Request.QueryString("name")) = "" Then
            JaV3Result config, result, 400, "bad_request", "Bad request", "name is required"
            Set JaHandleQueryV3 = result
            Exit Function
        End If
        Set paramsObj = JaV3ParseQueryParams(CStr(Request.QueryString("params")), filterObj)
        If paramsObj Is Nothing Then
            JaV3Result config, result, 400, "bad_request", "Bad request", "params/filter must be JSON"
            Set JaHandleQueryV3 = result
            Exit Function
        End If
        Set body = JaV3RunRead(config, CStr(Request.QueryString("name")), paramsObj, filterObj, _
            CStr(Request.QueryString("page")), CStr(Request.QueryString("size")), _
            CStr(Request.QueryString("total")), _
            Request.QueryString("after").Count > 0, CStr(Request.QueryString("after")))
    Else
        ' Classify the body shape first (B.2.5): a `read`/`reads` body is a
        ' read over POST and ignores the Idempotency-Key entirely, exactly
        ' like a GET read. The body is read once here; a write keeps its
        ' historical order below (key, content type, body).
        Dim isReadShape, shapeCount
        isReadShape = False
        rawBody = JaReadRequestBodyUtf8()
        If Err.Number <> 0 Then Err.Clear
        Set payload = JaV3ParseWriteBody(rawBody)
        If Not payload Is Nothing Then
            If payload.Exists("read") Or payload.Exists("reads") Then
                isReadShape = True
            End If
        End If
        If isReadShape Then
            If Not JaV3IsJsonContentType(Request.ServerVariables("CONTENT_TYPE")) Then
                JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "write body must be application/json"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            shapeCount = 0
            If payload.Exists("read") Then shapeCount = shapeCount + 1
            If payload.Exists("reads") Then shapeCount = shapeCount + 1
            If payload.Exists("batch") Then shapeCount = shapeCount + 1
            If payload.Exists("name") Then shapeCount = shapeCount + 1
            If shapeCount <> 1 Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "a body must carry exactly one of read, reads, batch, or name"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            If payload.Exists("uploads") Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "uploads applies to writes only"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            If payload.Exists("read") Then
                Set body = JaV3RunBodyRead(config, payload("read"))
            Else
                Set body = JaV3RunBatchReads(config, payload("reads"))
            End If
        Else
        ' A malformed Idempotency-Key is refused before anything runs (B.2.4).
        If JaIdempotencyKeyPresent() Then
            If Not JaIdempotencyKeyValid(JaIdempotencyKey()) Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "Idempotency-Key must be 1 to 128 visible ASCII characters"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
        End If
        ' POST write: a JSON content type is required (B.2.2).
        If Not JaV3IsJsonContentType(Request.ServerVariables("CONTENT_TYPE")) Then
            JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "write body must be application/json"
            Set JaHandleQueryV3 = result
            Exit Function
        End If
        If payload Is Nothing Then
            JaV3Result config, result, 400, "bad_request", "Bad request", "write body must be a JSON object {name, params}"
            Set JaHandleQueryV3 = result
            Exit Function
        End If
        ' Upload claiming (contract B.9): the shape is checked before auth,
        ' like the rest of the body; an explicit null is treated as absent.
        ' Table resolution happens once the write's connection is known, in
        ' JaV3RunWrite / JaV3RunBatch.
        Dim uploadsPresent, uploadsValue, uploadsParsed, uploadsPaths, uploadsCount
        uploadsPresent = False
        ' Empty, never Nothing: a Nothing object passed ByRef into
        ' JaV3RunBatch raises "object variable not set" (91) on entry
        ' paths that never touch uploads (the 51-step refusal included).
        uploadsPaths = Empty
        uploadsCount = 0
        If payload.Exists("uploads") Then
            JaAssign uploadsValue, payload("uploads")
            If Not IsNull(uploadsValue) Then
                Set uploadsParsed = JaV3ParseUploadsClaim(uploadsValue)
                If Not uploadsParsed("ok") Then
                    JaV3Result config, result, 400, "bad_request", "Bad request", "uploads must hold 1 to 50 non-empty string paths"
                    Set JaHandleQueryV3 = result
                    Exit Function
                End If
                uploadsPresent = True
                uploadsPaths = uploadsParsed("paths")
                uploadsCount = CLng(uploadsParsed("count"))
            End If
        End If
        If payload.Exists("batch") Then
            ' Batch write (contract B.2.3): dispatched before the single-write
            ' shape below, which keeps its existing rules unchanged.
            Dim batchValue
            JaAssign batchValue, payload("batch")
            If payload.Exists("name") Or payload.Exists("params") Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "a batch body must not also carry name or params"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            Dim batchUnexpected
            batchUnexpected = JaV3BatchUnexpectedField(payload)
            If batchUnexpected <> "" Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "unexpected body field " & batchUnexpected
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            Set body = JaV3RunBatch(config, batchValue, uploadsPresent, uploadsPaths, uploadsCount)
        Else
            If CStr(JaDictGet(payload, "name", "")) = "" Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "name is required"
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            ' An unknown top-level field is refused, except the one the
            ' claiming rules above accepted ("uploads").
            Dim singleUnexpected
            singleUnexpected = JaV3SingleUnexpectedField(payload)
            If singleUnexpected <> "" Then
                JaV3Result config, result, 400, "bad_request", "Bad request", "unexpected body field " & singleUnexpected
                Set JaHandleQueryV3 = result
                Exit Function
            End If
            Set body = JaV3RunWrite(config, CStr(JaDictGet(payload, "name", "")), JaDictGet(payload, "params", Nothing), uploadsPresent, uploadsPaths, uploadsCount)
        End If
        End If
    End If

    ' A problem Dictionary carries "status"; a success body does not.
    If Not IsObject(body) Then
        JaV3Result config, result, 500, "server_error", "Server error", "no result"
    ElseIf body Is Nothing Then
        JaV3Result config, result, 500, "server_error", "Server error", "no result"
    ElseIf body.Exists("status") Then
        result.Add "status", body("status")
        result.Add "body", body
    Else
        result.Add "status", 200
        result.Add "body", body
        ' An idempotency replay (B.2.4) rides along so the endpoint sends
        ' the Idempotency-Replayed header with the stored body.
        If body.Exists("__replayed") Then
            If body("__replayed") = True Then
                result.Add "replayed", True
            End If
        End If
    End If

    If Err.Number <> 0 Then
        Dim errDetail
        errDetail = Err.Description
        Err.Clear
        JaLog config, "v3 unhandled exception", errDetail
        JaV3Result config, result, 500, "server_error", "Server error", errDetail
    End If
    On Error GoTo 0

    Set JaHandleQueryV3 = result
End Function

' Fills result with { status, body } where body is a problem body.
Sub JaV3Result(ByVal config, ByRef result, ByVal statusCode, ByVal code, ByVal title, ByVal detail)
    result.RemoveAll
    result.Add "status", CInt(statusCode)
    result.Add "body", JaProblemBody(config, statusCode, code, title, detail)
End Sub

' Parses the GET params and filter query values. params must be a JSON object.
' filter (optional) must be a JSON array. Returns the params Dictionary, or
' Nothing on malformed JSON. filterOut receives the filter array (Empty when
' absent).
Function JaV3ParseQueryParams(paramsText, ByRef filterOut)
    Dim parsed, parsedFilter, filterText
    filterOut = Empty
    Set JaV3ParseQueryParams = Nothing

    If Trim(paramsText) = "" Then
        Set JaV3ParseQueryParams = Server.CreateObject("Scripting.Dictionary")
    Else
        On Error Resume Next
        JaAssign parsed, JaJsonParse(paramsText)
        If Err.Number <> 0 Then
            Err.Clear
            On Error GoTo 0
            Exit Function
        End If
        On Error GoTo 0
        If Not JaIsDict(parsed) Then Exit Function
    End If

    filterText = CStr(Request.QueryString("filter"))
    If Trim(filterText) <> "" Then
        On Error Resume Next
        JaAssign parsedFilter, JaJsonParse(filterText)
        If Err.Number <> 0 Then
            Err.Clear
            On Error GoTo 0
            Set JaV3ParseQueryParams = Nothing
            Exit Function
        End If
        On Error GoTo 0
        If Not IsArray(parsedFilter) Then
            Set JaV3ParseQueryParams = Nothing
            Exit Function
        End If
        filterOut = parsedFilter
    End If

    If Trim(paramsText) <> "" Then
        Set JaV3ParseQueryParams = parsed
    End If
End Function

' Parses a v3 write body { "name": str, "params": object? }. Returns the payload
' Dictionary or Nothing when the body is not a JSON object.
Function JaV3ParseWriteBody(rawText)
    Dim parsed
    Set JaV3ParseWriteBody = Nothing
    If Trim(rawText) = "" Then Exit Function
    On Error Resume Next
    JaAssign parsed, JaJsonParse(rawText)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If Not JaIsDict(parsed) Then Exit Function
    Set JaV3ParseWriteBody = parsed
End Function

Function JaV3IsJsonContentType(contentType)
    Dim base
    JaV3IsJsonContentType = False
    base = LCase(Trim(Split(CStr(contentType) & ";", ";")(0)))
    If base = "application/json" Or base = "text/json" Then
        JaV3IsJsonContentType = True
    ElseIf Right(base, 5) = "+json" And Left(base, 12) = "application/" Then
        JaV3IsJsonContentType = True
    End If
End Function
%>

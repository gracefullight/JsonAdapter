<%
' v3 upload handling (B.9). Same server-side safety rules as v2, with the
' v3 success body (HTTP 201) and RFC 9457 problem bodies.
' Error mapping used here:
'   400 bad_request     - missing multipart boundary/body/file/folder/type
'   401/403             - auth hook result (unauthenticated/denied or no hook)
'   413 too_large       - real size over max_size, or image dimensions over the limit
'   415 unsupported_type- extension/MIME not allowed or content does not sniff/decode
'   500 server_error    - storing the file failed
'
' On Error Resume Next is scoped to the individual statements that can raise a
' recoverable runtime error (binary body read, multipart parse, image decode,
' file store); every validation check runs normally, so an unexpected error
' cannot silently skip one.

' Returns Dictionary { "status": int, "body": Dictionary }.
Function JaHandleUploadV3(config)
    Dim result, authRes

    Set result = Server.CreateObject("Scripting.Dictionary")

    ' Idempotency is supported for writes and batches only (contract B.2.4):
    ' an upload carrying the header is refused before auth runs.
    If JaIdempotencyKeyPresent() Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "Idempotency-Key is not supported for uploads"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    If UCase(CStr(Request.ServerVariables("REQUEST_METHOD"))) <> "POST" Then
        JaV3Result config, result, 405, "wrong_method", "Wrong method", "upload requires POST"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    ' The auth hook is required for every upload.
    Set authRes = JaAuthCheckV3(config, "POST", "upload", "")
    If Not authRes("ok") Then
        JaV3Result config, result, authRes("status"), authRes("code"), authRes("title"), authRes("detail")
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim contentType, boundary
    contentType = CStr(Request.ServerVariables("CONTENT_TYPE"))
    boundary = JaMultipartBoundary(contentType)
    If boundary = "" Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "missing multipart boundary"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim totalBytes, maxBody, bodyBytes, readErr
    totalBytes = Request.TotalBytes
    If totalBytes <= 0 Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "empty request body"
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    ' Refuse an oversized body before reading it into memory.
    maxBody = JaMaxUploadBodyBytes(config)
    If maxBody > 0 And CLng(totalBytes) > maxBody Then
        JaV3Result config, result, 413, "too_large", "Upload too large", "request body is " & totalBytes & " bytes, max " & maxBody
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    readErr = ""
    On Error Resume Next
    bodyBytes = Request.BinaryRead(totalBytes)
    If Err.Number <> 0 Then
        readErr = Err.Description
        Err.Clear
    End If
    On Error GoTo 0
    If readErr <> "" Then
        JaLog config, "v3 upload body read failed", readErr
        JaV3Result config, result, 500, "server_error", "Server error", "reading the request body failed"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim parts, parseErr
    parseErr = ""
    On Error Resume Next
    Set parts = JaParseMultipart(bodyBytes, boundary)
    If Err.Number <> 0 Then
        parseErr = Err.Description
        Err.Clear
    End If
    On Error GoTo 0
    If parseErr <> "" Then
        JaLog config, "v3 upload multipart parse failed", parseErr
        JaV3Result config, result, 400, "bad_request", "Bad request", "malformed multipart body"
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    If parts("error") <> "" Then
        JaV3Result config, result, 400, "bad_request", "Bad request", parts("error")
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    If Not parts.Exists("file") Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "file field missing"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim filePart, fileName, fileBytes
    Set filePart = parts("file")
    fileName = CStr(filePart("filename"))
    fileBytes = filePart("bytes")
    If fileName = "" Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "file name missing"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim fileSize
    fileSize = JaBytesLen(fileBytes)
    If fileSize <= 0 Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "file is empty"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim uploads
    Set uploads = JaDictGetDict(config, "uploads")

    ' Folder: configured name mapped to a server directory; the raw client
    ' string is never used as a path.
    Dim folderName
    folderName = ""
    If parts.Exists("folder") Then folderName = CStr(parts("folder")("value"))
    If folderName = "" Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "folder missing"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim folders, folderDef
    Set folders = JaDictGetDict(uploads, "folders")
    If Not folders.Exists(folderName) Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "folder " & folderName & " is not configured"
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    Set folderDef = folders(folderName)

    Dim folderDir
    folderDir = CStr(JaDictGet(folderDef, "dir", ""))
    If folderDir = "" Then
        JaV3Result config, result, 400, "bad_request", "Bad request", "folder dir missing"
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    If Not JaFolderExists(folderDir) Then
        JaLog config, "v3 upload folder missing", folderDir
        JaV3Result config, result, 500, "server_error", "Server error", "upload folder directory is missing"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    ' Type: configured rule group or the configured default.
    Dim typeName, typesDict, typeDef
    typeName = ""
    If parts.Exists("type") Then typeName = CStr(parts("type")("value"))
    If typeName = "" Then typeName = CStr(JaDictGet(uploads, "default_type", ""))
    Set typesDict = JaDictGetDict(uploads, "types")
    If typeName = "" Or Not typesDict.Exists(typeName) Then
        JaV3Result config, result, 415, "unsupported_type", "Unsupported upload type", "upload type is not configured: " & typeName
        Set JaHandleUploadV3 = result
        Exit Function
    End If
    Set typeDef = typesDict(typeName)

    ' Real size from the received bytes, not the client claim.
    Dim maxSize
    maxSize = CLng(JaDictGet(typeDef, "max_size", 0))
    If maxSize > 0 And fileSize > maxSize Then
        JaV3Result config, result, 413, "too_large", "Upload too large", "file is " & fileSize & " bytes, max " & maxSize
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim ext, allowedExt
    ext = LCase(JaFileExtension(fileName))
    allowedExt = JaDictGet(typeDef, "extensions", Empty)
    If ext = "" Or Not JaArrayContainsValue(allowedExt, ext) Then
        JaV3Result config, result, 415, "unsupported_type", "Unsupported upload type", "extension not allowed"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    ' MIME type from content (magic bytes), never from the client.
    Dim detectedMime, allowedMimes
    detectedMime = JaDetectMime(fileBytes)
    allowedMimes = JaDictGet(typeDef, "mime_types", Empty)
    If detectedMime = "" Or Not JaArrayContainsValue(allowedMimes, detectedMime) Then
        JaV3Result config, result, 415, "unsupported_type", "Unsupported upload type", "content type not allowed"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    If CLng(JaDictGet(typeDef, "max_width", 0)) > 0 Or CLng(JaDictGet(typeDef, "max_height", 0)) > 0 Or Left(detectedMime, 6) = "image/" Then
        Dim dims, maxW, maxH, decodeErr
        decodeErr = ""
        On Error Resume Next
        Set dims = JaImageDimensions(fileBytes, detectedMime)
        If Err.Number <> 0 Then
            decodeErr = Err.Description
            Err.Clear
            Set dims = Nothing
        End If
        On Error GoTo 0
        If decodeErr <> "" Then
            JaLog config, "v3 upload image decode failed", decodeErr
            JaV3Result config, result, 415, "unsupported_type", "Unsupported upload type", "file does not decode as an image"
            Set JaHandleUploadV3 = result
            Exit Function
        End If
        If dims Is Nothing Then
            JaV3Result config, result, 415, "unsupported_type", "Unsupported upload type", "file does not decode as an image"
            Set JaHandleUploadV3 = result
            Exit Function
        End If
        maxW = CLng(JaDictGet(typeDef, "max_width", 0))
        maxH = CLng(JaDictGet(typeDef, "max_height", 0))
        If (maxW > 0 And CLng(dims("width")) > maxW) Or (maxH > 0 And CLng(dims("height")) > maxH) Then
            ' The contract maps an over-limit image to 413 too_large, like an oversize file.
            JaV3Result config, result, 413, "too_large", "Upload too large", "image dimensions exceed the configured maximum"
            Set JaHandleUploadV3 = result
            Exit Function
        End If
    End If

    ' Server-generated name.
    Dim storedName, targetPath, tries
    storedName = JaRandomHex(16, config) & "." & ext
    targetPath = JaPathJoin(folderDir, storedName)
    tries = 0
    Do While JaFileExists(targetPath) And tries < 10
        storedName = JaRandomHex(16, config) & "." & ext
        targetPath = JaPathJoin(folderDir, storedName)
        tries = tries + 1
    Loop

    Dim saveErr
    saveErr = JaSaveBytesToFile(fileBytes, targetPath)
    If saveErr <> "" Then
        JaLog config, "v3 upload store failed", saveErr
        JaV3Result config, result, 500, "server_error", "Server error", "storing the uploaded file failed"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    Dim body, urlBase
    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "file", storedName
    body.Add "folder", folderName
    body.Add "size", CLng(fileSize)
    urlBase = CStr(JaDictGet(folderDef, "url", ""))
    If urlBase <> "" Then
        If Right(urlBase, 1) = "/" Then
            body.Add "url", urlBase & storedName
        Else
            body.Add "url", urlBase & "/" & storedName
        End If
    End If

    result.Add "status", 201
    result.Add "body", body
    Set JaHandleUploadV3 = result
End Function
%>

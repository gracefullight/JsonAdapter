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
        JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "upload type is not configured: " & typeName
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
        JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "extension not allowed"
        Set JaHandleUploadV3 = result
        Exit Function
    End If

    ' MIME type from content (magic bytes), never from the client.
    Dim detectedMime, allowedMimes
    detectedMime = JaDetectMime(fileBytes)
    allowedMimes = JaDictGet(typeDef, "mime_types", Empty)
    If detectedMime = "" Or Not JaArrayContainsValue(allowedMimes, detectedMime) Then
        JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "content type not allowed"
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
            JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "file does not decode as an image"
            Set JaHandleUploadV3 = result
            Exit Function
        End If
        If dims Is Nothing Then
            JaV3Result config, result, 415, "unsupported_type", "Unsupported type", "file does not decode as an image"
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

    ' Upload tracking (contract B.9): record the row before answering, so a
    ' tracked file never exists without its row. A recording failure
    ' deletes the file just stored and answers 500. A sweep failure is
    ' logged and never fails the upload.
    If JaUploadTrackingConfigured(config) Then
        Dim trackedPath, recordErr
        trackedPath = folderName & "/" & storedName
        body.Add "path", trackedPath
        recordErr = JaV3RecordUpload(config, trackedPath)
        If recordErr <> "" Then
            JaLog config, "v3 upload recording failed", recordErr
            JaV3DeleteStoredUpload config, trackedPath
            JaV3Result config, result, 500, "server_error", "Server error", "recording the upload failed"
            Set JaHandleUploadV3 = result
            Exit Function
        End If
        JaV3SweepUploads config
    End If

    result.Add "status", 201
    result.Add "body", body
    Set JaHandleUploadV3 = result
End Function

' Inserts the tracking row (path, unclaimed, now) on the tracking
' connection (contract B.9). Returns "" on success, the error text on
' failure (the caller deletes the stored file and answers 500).
Function JaV3RecordUpload(config, trackedPath)
    Dim connStr, conn, cmd, resErr
    JaV3RecordUpload = ""
    On Error Resume Next
    connStr = JaUploadTrackingConnectionString(config, JaUploadTrackingConnection(config))
    If connStr = "" Then
        JaV3RecordUpload = "uploads tracking connection is not configured"
        Exit Function
    End If
    Set conn = Server.CreateObject("ADODB.Connection")
    conn.Open connStr
    If Err.Number <> 0 Then
        JaV3RecordUpload = Err.Description
        Err.Clear
        Set conn = Nothing
        On Error GoTo 0
        Exit Function
    End If
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "INSERT INTO " & JaUploadTrackingTable(config) & " (path, claimed, created_at) VALUES (?, 0, ?)"
    cmd.Parameters.Append JaCreateParam(cmd, "p", CStr(trackedPath))
    cmd.Parameters.Append JaCreateParam(cmd, "c", JaV3IdempotencyCreatedAt())
    cmd.Execute
    If Err.Number <> 0 Then
        resErr = Err.Description
        Err.Clear
        Set cmd = Nothing
        conn.Close
        Set conn = Nothing
        On Error GoTo 0
        JaV3RecordUpload = resErr
        Exit Function
    End If
    On Error GoTo 0
    Set cmd = Nothing
    conn.Close
    Set conn = Nothing
End Function

' Deletes the file a stored upload just wrote (recording failed, B.9),
' resolving its path inside the configured folders first.
Sub JaV3DeleteStoredUpload(config, trackedPath)
    Dim targetPath
    targetPath = JaV3ResolveUploadPath(config, CStr(trackedPath))
    If targetPath <> "" Then
        If JaFileExists(targetPath) Then
            On Error Resume Next
            Dim fso
            Set fso = Server.CreateObject("Scripting.FileSystemObject")
            fso.DeleteFile targetPath, False
            If Err.Number <> 0 Then Err.Clear
            Set fso = Nothing
            On Error GoTo 0
        End If
    End If
End Sub

' The opportunistic unclaimed-file sweep (contract B.9.3): at most once per
' fixed 1-hour interval (Application state here), delete unclaimed files
' older than the time-to-live and their rows, at most 100 per sweep,
' oldest first. Failures are logged and never fail the upload; one bad
' row does not stop the sweep. The slot is claimed before the sweep runs,
' so a failing sweep does not retry on every upload.
Sub JaV3SweepUploads(config)
    On Error Resume Next
    Dim lastSweep, nowValue, due
    lastSweep = Application("ja_uploads_last_sweep")
    nowValue = Now()
    due = True
    If Not IsEmpty(lastSweep) Then
        If Not IsNull(lastSweep) Then
            If DateDiff("h", CDate(lastSweep), nowValue) < 1 Then due = False
        End If
    End If
    If Not due Then
        On Error GoTo 0
        Exit Sub
    End If
    Application.Lock
    If Err.Number <> 0 Then Err.Clear
    Application("ja_uploads_last_sweep") = nowValue
    If Err.Number <> 0 Then Err.Clear
    Application.Unlock
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0

    On Error Resume Next
    Dim connStr, conn, cmd, rs, pathCount, paths, i
    connStr = JaUploadTrackingConnectionString(config, JaUploadTrackingConnection(config))
    If connStr = "" Then
        On Error GoTo 0
        Exit Sub
    End If
    Set conn = Server.CreateObject("ADODB.Connection")
    conn.Open connStr
    If Err.Number <> 0 Then
        JaLog config, "v3 upload sweep failed", Err.Description
        Err.Clear
        Set conn = Nothing
        On Error GoTo 0
        Exit Sub
    End If
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "SELECT path FROM " & JaUploadTrackingTable(config) & " WHERE claimed = 0 AND created_at < ? ORDER BY created_at ASC"
    cmd.Parameters.Append JaCreateParam(cmd, "cutoff", JaV3SweepCutoff(config))
    Set rs = cmd.Execute
    If Err.Number <> 0 Then
        JaLog config, "v3 upload sweep failed", Err.Description
        Err.Clear
        Set cmd = Nothing
        conn.Close
        Set conn = Nothing
        On Error GoTo 0
        Exit Sub
    End If
    pathCount = 0
    ReDim paths(99)
    Do While Not rs.EOF
        If pathCount >= 100 Then Exit Do
        Dim pathVal
        JaAssign pathVal, rs.Fields(0).Value
        paths(pathCount) = CStr(pathVal)
        pathCount = pathCount + 1
        rs.MoveNext
        If Err.Number <> 0 Then
            Err.Clear
            Exit Do
        End If
    Loop
    rs.Close
    Set rs = Nothing
    Set cmd = Nothing
    On Error GoTo 0

    For i = 0 To pathCount - 1
        JaV3SweepOne config, conn, CStr(paths(i))
    Next
    conn.Close
    Set conn = Nothing
End Sub

' One sweep row: resolve inside the folders, delete the file, then the row.
' A path outside the folders is logged and skipped, never followed, and
' its row is left in place.
Sub JaV3SweepOne(config, conn, trackedPath)
    Dim targetPath
    targetPath = JaV3ResolveUploadPath(config, CStr(trackedPath))
    If targetPath = "" Then
        JaLog config, "v3 upload sweep skipped a path outside the upload folders", CStr(trackedPath)
        Exit Sub
    End If
    Dim deleteErr
    deleteErr = ""
    If JaFileExists(targetPath) Then
        On Error Resume Next
        Dim fso
        Set fso = Server.CreateObject("Scripting.FileSystemObject")
        fso.DeleteFile targetPath, False
        If Err.Number <> 0 Then
            deleteErr = Err.Description
            Err.Clear
        End If
        Set fso = Nothing
        On Error GoTo 0
    End If
    If deleteErr <> "" Then
        JaLog config, "v3 upload sweep could not delete a file", CStr(trackedPath) & ": " & deleteErr
        Exit Sub
    End If
    JaV3DeleteTrackingRow conn, CStr(trackedPath), JaUploadTrackingTable(config)
End Sub

' Deletes one tracking row (claimed rows are never selected by the sweep).
Sub JaV3DeleteTrackingRow(conn, trackedPath, tableValue)
    Dim cmd
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "DELETE FROM " & CStr(tableValue) & " WHERE path = ? AND claimed = 0"
    cmd.Parameters.Append JaCreateParam(cmd, "p", CStr(trackedPath))
    On Error Resume Next
    ' Plain Execute (no adExecuteNoRecords): see JaV3ClaimUploads.
    Dim deleteAffected
    cmd.Execute deleteAffected
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0
    Set cmd = Nothing
End Sub

' The sweep cutoff in the same "YYYY-MM-DD HH:MM:SS" shape the tracking
' rows are written with (LOCAL server time, like JaV3IdempotencyCreatedAt).
Function JaV3SweepCutoff(config)
    Dim cutoffDate
    cutoffDate = DateAdd("h", -CLng(JaUploadTrackingTtlHours(config)), Now())
    JaV3SweepCutoff = Year(cutoffDate) & "-" & Right("0" & Month(cutoffDate), 2) & "-" & Right("0" & Day(cutoffDate), 2) & _
        " " & Right("0" & Hour(cutoffDate), 2) & ":" & Right("0" & Minute(cutoffDate), 2) & ":" & Right("0" & Second(cutoffDate), 2)
End Function

' Resolves a tracking row's path (<folder>/<file>) to a filesystem path
' inside the configured upload folders, or "" when it points elsewhere
' (contract B.9.3): the folder name must be configured and the file name a
' plain name resolving directly inside that folder's directory. The
' parent folder is compared as a normalized absolute path (GetAbsolutePath-
' Name through the FSO), so a ".." segment never resolves inside.
Function JaV3ResolveUploadPath(config, trackedPath)
    Dim slashPos, folderName, fileName, uploads, folders, folderDef, folderDir
    JaV3ResolveUploadPath = ""
    slashPos = InStr(1, CStr(trackedPath), "/", vbBinaryCompare)
    If slashPos <= 1 Then Exit Function
    folderName = Left(CStr(trackedPath), slashPos - 1)
    fileName = Mid(CStr(trackedPath), slashPos + 1)
    If fileName = "" Then Exit Function
    If InStr(1, fileName, "/", vbBinaryCompare) > 0 Then Exit Function
    If InStr(1, fileName, "\", vbBinaryCompare) > 0 Then Exit Function
    If Not config.Exists("uploads") Then Exit Function
    Set uploads = config("uploads")
    If Not JaIsDict(uploads) Then Exit Function
    If Not uploads.Exists("folders") Then Exit Function
    Set folders = uploads("folders")
    If Not JaIsDict(folders) Then Exit Function
    If Not folders.Exists(folderName) Then Exit Function
    Set folderDef = folders(folderName)
    folderDir = CStr(JaDictGet(folderDef, "dir", ""))
    If folderDir = "" Then Exit Function
    Dim fso, rootPath, targetPath, parentPath
    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    On Error Resume Next
    rootPath = fso.GetAbsolutePathName(folderDir)
    If Err.Number <> 0 Then
        Err.Clear
        Set fso = Nothing
        On Error GoTo 0
        Exit Function
    End If
    targetPath = fso.GetAbsolutePathName(rootPath & "\" & fileName)
    If Err.Number <> 0 Then
        Err.Clear
        Set fso = Nothing
        On Error GoTo 0
        Exit Function
    End If
    parentPath = fso.GetParentFolderName(targetPath)
    Set fso = Nothing
    On Error GoTo 0
    If LCase(CStr(parentPath)) <> LCase(CStr(rootPath)) Then Exit Function
    JaV3ResolveUploadPath = CStr(targetPath)
End Function
%>

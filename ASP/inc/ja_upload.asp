<%
' Upload handling for the JsonAdapter Classic ASP adapter.
' - Multipart parsing via ADODB.Stream (no third-party upload component)
' - Server-owned policy: configured folders/types, extension allowlist,
'   magic-bytes MIME detection, real size, image dimension verification,
'   server-generated file names.
' Contract: docs/backend-contract.md

Function JaHandleUpload(config)
    On Error Resume Next

    Dim result
    Set result = Server.CreateObject("Scripting.Dictionary")

    ' Uploads are writes: no configured auth hook, no upload.
    If Not JaAuthConfigured(config) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "unauthorized", "auth hook is not configured; uploads are refused")
        Set JaHandleUpload = result
        Exit Function
    End If
    If Not JaAuthAllowed(config, "POST", True) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "unauthorized", "auth hook denied the upload")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim contentType, boundary
    contentType = CStr(Request.ServerVariables("CONTENT_TYPE"))
    boundary = JaMultipartBoundary(contentType)
    If boundary = "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "missing multipart boundary")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim totalBytes, maxBody
    totalBytes = Request.TotalBytes
    If totalBytes <= 0 Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "empty request body")
        Set JaHandleUpload = result
        Exit Function
    End If
    ' Refuse an oversized body before reading it into memory.
    maxBody = JaMaxUploadBodyBytes(config)
    If maxBody > 0 And CLng(totalBytes) > maxBody Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "request body is " & totalBytes & " bytes, max " & maxBody)
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim bodyBytes
    bodyBytes = Request.BinaryRead(totalBytes)

    Dim parts
    Set parts = JaParseMultipart(bodyBytes, boundary)
    If parts("error") <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", parts("error"))
        Set JaHandleUpload = result
        Exit Function
    End If

    If Not parts.Exists("file") Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "file field missing")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim filePart
    Set filePart = parts("file")
    Dim fileName, fileBytes
    fileName = CStr(filePart("filename"))
    fileBytes = filePart("bytes")

    If fileName = "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "file name missing")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim fileSize
    fileSize = JaBytesLen(fileBytes)
    If fileSize <= 0 Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "file is empty")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim uploads
    Set uploads = JaDictGetDict(config, "uploads")

    ' Folder: configured name mapped to server directory. Raw client string never used as path.
    Dim folderName
    folderName = ""
    If parts.Exists("folder") Then folderName = CStr(parts("folder")("value"))
    If folderName = "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "folder missing")
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim folders, folderDef
    Set folders = JaDictGetDict(uploads, "folders")
    If Not folders.Exists(folderName) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "folder " & folderName & " is not configured")
        Set JaHandleUpload = result
        Exit Function
    End If
    Set folderDef = folders(folderName)

    Dim folderDir
    folderDir = CStr(JaDictGet(folderDef, "dir", ""))
    If folderDir = "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "folder dir missing")
        Set JaHandleUpload = result
        Exit Function
    End If
    If Not JaFolderExists(folderDir) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "folder directory missing on disk: " & folderDir)
        Set JaHandleUpload = result
        Exit Function
    End If

    ' Type: configured rule group or default.
    Dim typeName
    typeName = ""
    If parts.Exists("type") Then typeName = CStr(parts("type")("value"))
    If typeName = "" Then typeName = CStr(JaDictGet(uploads, "default_type", ""))
    Dim typesDict, typeDef
    Set typesDict = JaDictGetDict(uploads, "types")
    If typeName = "" Or Not typesDict.Exists(typeName) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "upload type is not configured: " & typeName)
        Set JaHandleUpload = result
        Exit Function
    End If
    Set typeDef = typesDict(typeName)

    ' Real size from received bytes.
    Dim maxSize
    maxSize = CLng(JaDictGet(typeDef, "max_size", 0))
    If maxSize > 0 And fileSize > maxSize Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "file is " & fileSize & " bytes, max " & maxSize)
        Set JaHandleUpload = result
        Exit Function
    End If

    ' Extension from original name.
    Dim ext
    ext = LCase(JaFileExtension(fileName))
    Dim allowedExt
    allowedExt = JaDictGet(typeDef, "extensions", Empty)
    If ext = "" Or Not JaArrayContainsValue(allowedExt, ext) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "extension " & ext & " not allowed")
        Set JaHandleUpload = result
        Exit Function
    End If

    ' MIME detected from content (magic bytes), never from client.
    Dim detectedMime
    detectedMime = JaDetectMime(fileBytes)
    Dim allowedMimes
    allowedMimes = JaDictGet(typeDef, "mime_types", Empty)
    If detectedMime = "" Or Not JaArrayContainsValue(allowedMimes, detectedMime) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "upload refused", "mime type " & detectedMime & " not allowed")
        Set JaHandleUpload = result
        Exit Function
    End If

    ' Image dimension check when type has dimension limits or is image/*.
    If JaDictGet(typeDef, "max_width", 0) > 0 Or JaDictGet(typeDef, "max_height", 0) > 0 Or Left(detectedMime, 6) = "image/" Then
        Dim dims, maxW, maxH
        Set dims = JaImageDimensions(fileBytes, detectedMime)
        If dims Is Nothing Then
            result.Add "status", 200
            result.Add "body", JaErrorBody(config, "upload refused", "file does not decode as an image")
            Set JaHandleUpload = result
            Exit Function
        End If
        maxW = CLng(JaDictGet(typeDef, "max_width", 0))
        maxH = CLng(JaDictGet(typeDef, "max_height", 0))
        If (maxW > 0 And CLng(dims("width")) > maxW) Or (maxH > 0 And CLng(dims("height")) > maxH) Then
            result.Add "status", 200
            result.Add "body", JaErrorBody(config, "upload refused", "image is " & dims("width") & "x" & dims("height") & ", max " & maxW & "x" & maxH)
            Set JaHandleUpload = result
            Exit Function
        End If
    End If

    ' Server-generated name.
    Dim storedName, targetPath
    storedName = JaRandomHex(16, config) & "." & ext
    targetPath = JaPathJoin(folderDir, storedName)
    Dim tries
    tries = 0
    Do While JaFileExists(targetPath) And tries < 10
        storedName = JaRandomHex(16, config) & "." & ext
        targetPath = JaPathJoin(folderDir, storedName)
        tries = tries + 1
    Loop

    Dim saveErr
    saveErr = JaSaveBytesToFile(fileBytes, targetPath)
    If saveErr <> "" Then
        result.Add "status", 500
        result.Add "body", JaErrorBody(config, "server error", "storing the uploaded file failed: " & saveErr)
        Set JaHandleUpload = result
        Exit Function
    End If

    Dim data, urlBase
    Set data = Server.CreateObject("Scripting.Dictionary")
    data.Add "file", storedName
    data.Add "folder", folderName
    data.Add "size", CLng(fileSize)
    urlBase = CStr(JaDictGet(folderDef, "url", ""))
    If urlBase <> "" Then
        If Right(urlBase, 1) = "/" Then
            data.Add "url", urlBase & storedName
        Else
            data.Add "url", urlBase & "/" & storedName
        End If
    End If

    Dim body
    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "code", 1
    body.Add "data", data
    result.Add "status", 200
    result.Add "body", body
    Set JaHandleUpload = result
End Function
%>

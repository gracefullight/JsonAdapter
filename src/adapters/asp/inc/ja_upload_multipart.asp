<%
' Multipart/form-data parser for Classic ASP.
' Parses the raw request body (byte array from Request.BinaryRead) using
' ADODB.Stream. No third-party upload component required.
'
' Returns a Dictionary:
'   parts("error") = "" on success, or message
'   parts("file")  = Dictionary { filename, bytes } (first file field named "file")
'   parts("<name>") = Dictionary { value } for text fields

Function JaParseMultipart(bodyBytes, boundary)
    Dim result
    Set result = Server.CreateObject("Scripting.Dictionary")
    result.Add "error", ""

    On Error Resume Next

    ' The string form is used only to find positions (boundary, header
    ' end): with a single-byte charset one character is one byte, so a
    ' character position in bodyIso IS a byte offset into bodyBytes,
    ' even for a byte whose character is not reversible. Part content
    ' is never taken from the string form — it is sliced out of the
    ' binary stream by position (JaStreamSliceBytes/JaStreamSliceText),
    ' so no file byte ever passes through a text conversion.
    Dim bodyIso, bodyStream
    bodyIso = JaBytesToIso8859(bodyBytes)
    If Err.Number <> 0 Then
        result("error") = "failed to read upload body: " & Err.Description
        Err.Clear
        On Error GoTo 0
        Set JaParseMultipart = result
        Exit Function
    End If
    Set bodyStream = Server.CreateObject("ADODB.Stream")
    bodyStream.Mode = 3
    bodyStream.Type = 1 ' binary
    bodyStream.Open
    bodyStream.Write bodyBytes
    If Err.Number <> 0 Then
        result("error") = "failed to read upload body: " & Err.Description
        Err.Clear
        bodyStream.Close
        Set bodyStream = Nothing
        On Error GoTo 0
        Set JaParseMultipart = result
        Exit Function
    End If

    Dim delim, closeDelim
    delim = "--" & boundary
    closeDelim = delim & "--"

    Dim pos, nextPos, headerEnd, contentStart, contentLen, headerText
    pos = InStr(1, bodyIso, delim, vbBinaryCompare)
    If pos = 0 Then
        result("error") = "multipart boundary not found"
        On Error GoTo 0
        bodyStream.Close
        Set bodyStream = Nothing
        Set JaParseMultipart = result
        Exit Function
    End If

    Do
        pos = pos + Len(delim)
        ' skip CRLF after boundary
        If Mid(bodyIso, pos, 2) = vbCrLf Then pos = pos + 2

        If Mid(bodyIso, pos - Len(delim), Len(closeDelim)) = closeDelim Then Exit Do

        nextPos = InStr(pos, bodyIso, delim, vbBinaryCompare)
        If nextPos = 0 Then Exit Do

        headerEnd = InStr(pos, bodyIso, vbCrLf & vbCrLf, vbBinaryCompare)
        If headerEnd > 0 Then
            ' The header terminator must belong to THIS part, not a
            ' later one: a part without one yields no content.
            If headerEnd < nextPos Then
                headerText = Mid(bodyIso, pos, headerEnd - pos)
                ' Content starts right after the header's CRLF CRLF and
                ' ends before the CRLF preceding the next boundary (the
                ' two characters just before nextPos). An empty part has
                ' length 0; a content trailing CRLF of its own survives,
                ' because exactly one CRLF is the separator.
                contentStart = headerEnd + 4
                contentLen = nextPos - contentStart - 2
                If contentLen < 0 Then contentLen = 0

                Dim fieldName, fileName, contentType
                fieldName = JaMultipartHeaderParam(headerText, "name")
                fileName = JaMultipartFilename(headerText)
                contentType = JaMultipartContentType(headerText)

                If fieldName <> "" Then
                    If fileName <> "" Then
                        Dim fileDict
                        Set fileDict = Server.CreateObject("Scripting.Dictionary")
                        fileDict.Add "filename", fileName
                        fileDict.Add "content_type", contentType
                        ' contentStart is 1-based; Position is 0-based.
                        fileDict.Add "bytes", JaStreamSliceBytes(bodyStream, contentStart - 1, contentLen)
                        If result.Exists("file") Then result.Remove "file"
                        result.Add "file", fileDict
                    Else
                        Dim textDict
                        Set textDict = Server.CreateObject("Scripting.Dictionary")
                        textDict.Add "value", JaStreamSliceText(bodyStream, contentStart - 1, contentLen)
                        If result.Exists(fieldName) Then result.Remove fieldName
                        result.Add fieldName, textDict
                    End If
                End If
            End If
        End If

        pos = nextPos
        ' stop if closing delimiter
        If Mid(bodyIso, pos, Len(closeDelim)) = closeDelim Then Exit Do
    Loop

    On Error GoTo 0
    bodyStream.Close
    Set bodyStream = Nothing
    Set JaParseMultipart = result
End Function

Function JaMultipartBoundary(contentType)
    Dim re, m, value
    JaMultipartBoundary = ""
    If CStr(contentType) = "" Then Exit Function
    Set re = New RegExp
    ' No character classes here by design: VBScript RegExp has no POSIX
    ' [:space:] class (the old pattern's [^;[:space:]] never matched a
    ' real boundary -- curl's and every browser's contain letters the
    ' bogus class excludes -- so every upload was refused). Take
    ' everything up to the next parameter separator instead.
    re.Pattern = "boundary=([^;]+)"
    re.IgnoreCase = True
    re.Global = False
    If re.Test(contentType) Then
        Set m = re.Execute(contentType)
        value = Trim(CStr(m(0).SubMatches(0)))
        ' Strip surrounding quotes when the boundary is quoted.
        If Len(value) >= 2 Then
            If Left(value, 1) = """" And Right(value, 1) = """" Then
                value = Mid(value, 2, Len(value) - 2)
            End If
        End If
        JaMultipartBoundary = value
    End If
End Function

Function JaMultipartHeaderParam(headerText, paramName)
    Dim re, m, pattern
    JaMultipartHeaderParam = ""
    pattern = paramName & "=""([^""]*)"""
    Set re = New RegExp
    re.Pattern = pattern
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartHeaderParam = CStr(m(0).SubMatches(0))
    End If
End Function

Function JaMultipartFilename(headerText)
    Dim re, m
    JaMultipartFilename = ""
    Set re = New RegExp
    re.Pattern = "filename=""([^""]*)"""
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartFilename = CStr(m(0).SubMatches(0))
        ' strip any path component (IE used to send full paths)
        JaMultipartFilename = JaBasename(JaMultipartFilename)
    End If
End Function

Function JaMultipartContentType(headerText)
    Dim re, m
    JaMultipartContentType = ""
    Set re = New RegExp
    re.Pattern = "Content-Type:\s*([^\r\n;]+)"
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartContentType = LCase(Trim(CStr(m(0).SubMatches(0))))
    End If
End Function

Function JaBasename(path)
    Dim p
    p = CStr(path)
    p = Replace(p, "/", "\")
    If InStr(p, "\") > 0 Then
        JaBasename = Mid(p, InStrRev(p, "\") + 1)
    Else
        JaBasename = p
    End If
End Function

' The request body as a string form used ONLY to find positions
' (boundaries, header ends) in JaParseMultipart: the read goes through
' charset windows-1252, a single-byte charset, so one character is one
' byte and a character position is a byte offset into the binary body.
' Content is never taken from this form — a byte whose character is
' not reversible (windows-1252 leaves 0x81/8D/8F/90/9D undefined, and
' how a decoder surfaces those is implementation-defined) would be
' lost here. That is exactly why file and text content are sliced
' from the binary stream by position instead (below).
Function JaBytesToIso8859(bytes)
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1 ' binary
    stm.Open
    stm.Write bytes
    stm.Position = 0
    stm.Type = 2 ' text
    stm.Charset = "windows-1252"
    JaBytesToIso8859 = stm.ReadText
    stm.Close
    Set stm = Nothing
End Function

' The byteLength bytes of bodyStream starting at the 0-based byteOffset,
' copied into a second binary stream and read back: uploaded file
' content is stored byte-exact, never through a text conversion.
Function JaStreamSliceBytes(bodyStream, byteOffset, byteLength)
    Dim slice
    JaStreamSliceBytes = Array()
    On Error Resume Next
    Set slice = Server.CreateObject("ADODB.Stream")
    slice.Mode = 3
    slice.Type = 1 ' binary
    slice.Open
    bodyStream.Position = CLng(byteOffset)
    bodyStream.CopyTo slice, CLng(byteLength)
    slice.Position = 0
    JaStreamSliceBytes = slice.Read
    If Err.Number <> 0 Then
        Err.Clear
        JaStreamSliceBytes = Array()
    End If
    slice.Close
    Set slice = Nothing
    On Error GoTo 0
End Function

' The text-field bytes of bodyStream [byteOffset, byteOffset+byteLength)
' decoded as UTF-8: multipart text fields are UTF-8 by convention, and
' their values are used (folder/type lookups), so they are decoded from
' the binary bytes directly, never through the parser's string form.
Function JaStreamSliceText(bodyStream, byteOffset, byteLength)
    Dim slice
    JaStreamSliceText = ""
    On Error Resume Next
    Set slice = Server.CreateObject("ADODB.Stream")
    slice.Mode = 3
    slice.Type = 1 ' binary
    slice.Open
    bodyStream.Position = CLng(byteOffset)
    bodyStream.CopyTo slice, CLng(byteLength)
    slice.Position = 0
    slice.Type = 2 ' text
    slice.Charset = "utf-8"
    JaStreamSliceText = slice.ReadText
    If Err.Number <> 0 Then
        Err.Clear
        JaStreamSliceText = ""
    End If
    slice.Close
    Set slice = Nothing
    On Error GoTo 0
End Function

Function JaBytesLen(bytes)
    On Error Resume Next
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    JaBytesLen = CLng(stm.Size)
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesLen = 0
    End If
    On Error GoTo 0
End Function
%>

<%
' Minimal image dimension reader for PNG/JPEG/GIF/WEBP.
' Used to enforce configured max_width/max_height. Returns a Dictionary with
' "width" and "height", or Nothing when dimensions cannot be determined.

Function JaImageDimensions(bytes, mimeType)
    Dim dims
    Set dims = Nothing

    Select Case LCase(CStr(mimeType))
        Case "image/png"
            Set dims = JaPngDimensions(bytes)
        Case "image/jpeg"
            Set dims = JaJpegDimensions(bytes)
        Case "image/gif"
            Set dims = JaGifDimensions(bytes)
        Case "image/webp"
            Set dims = JaWebpDimensions(bytes)
    End Select

    Set JaImageDimensions = dims
End Function

Function JaPngDimensions(bytes)
    On Error Resume Next
    Dim hexStr
    ' PNG: 16-byte signature + 4 length + 4 type + 4 width + 4 height
    hexStr = JaBytesToHexPrefix(bytes, 24)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Set JaPngDimensions = Nothing
        Exit Function
    End If
    On Error GoTo 0

    If Len(hexStr) < 48 Then
        Set JaPngDimensions = Nothing
        Exit Function
    End If
    If Left(hexStr, 16) <> "89504E470D0A1A0A" Then
        Set JaPngDimensions = Nothing
        Exit Function
    End If
    ' IHDR chunk type at bytes 12-15 = 49484452
    If Mid(hexStr, 25, 8) <> "49484452" Then
        Set JaPngDimensions = Nothing
        Exit Function
    End If

    Dim w, h
    w = JaHexToLong(Mid(hexStr, 33, 8))
    h = JaHexToLong(Mid(hexStr, 41, 8))
    If w <= 0 Or h <= 0 Then
        Set JaPngDimensions = Nothing
        Exit Function
    End If

    Dim d
    Set d = Server.CreateObject("Scripting.Dictionary")
    d.Add "width", w
    d.Add "height", h
    Set JaPngDimensions = d
End Function

Function JaGifDimensions(bytes)
    On Error Resume Next
    Dim hexStr
    hexStr = JaBytesToHexPrefix(bytes, 10)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Set JaGifDimensions = Nothing
        Exit Function
    End If
    On Error GoTo 0

    If Len(hexStr) < 20 Then
        Set JaGifDimensions = Nothing
        Exit Function
    End If
    If Not (Left(hexStr, 12) = "474946383761" Or Left(hexStr, 12) = "474946383961") Then
        Set JaGifDimensions = Nothing
        Exit Function
    End If

    ' GIF stores width/height as little-endian 16-bit at bytes 6..9
    Dim w, h
    w = JaHexToLongLE(Mid(hexStr, 13, 4))
    h = JaHexToLongLE(Mid(hexStr, 17, 4))
    If w <= 0 Or h <= 0 Then
        Set JaGifDimensions = Nothing
        Exit Function
    End If

    Dim d
    Set d = Server.CreateObject("Scripting.Dictionary")
    d.Add "width", w
    d.Add "height", h
    Set JaGifDimensions = d
End Function

Function JaJpegDimensions(bytes)
    On Error Resume Next
    Dim stm, size, pos, marker, segLen, b1, b2
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    size = CLng(stm.Size)
    If size < 4 Then
        stm.Close
        Set stm = Nothing
        On Error GoTo 0
        Set JaJpegDimensions = Nothing
        Exit Function
    End If

    pos = 0
    ' SOI
    If JaReadByteAt(stm, pos) <> &HFF Or JaReadByteAt(stm, pos + 1) <> &HD8 Then
        stm.Close
        Set stm = Nothing
        On Error GoTo 0
        Set JaJpegDimensions = Nothing
        Exit Function
    End If
    pos = 2

    Dim safety
    safety = 0
    Do While pos + 1 < size And safety < 10000
        safety = safety + 1
        If JaReadByteAt(stm, pos) <> &HFF Then
            pos = pos + 1
        Else
            marker = JaReadByteAt(stm, pos + 1)
            ' Skip fill bytes FF
            Do While marker = &HFF And (pos + 2) < size
                pos = pos + 1
                marker = JaReadByteAt(stm, pos + 1)
            Loop

            ' SOF0..SOF2, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15 contain dimensions
            If (marker >= &HC0 And marker <= &HC3) Or (marker >= &HC5 And marker <= &HC7) Or _
               (marker >= &HC9 And marker <= &HCB) Or (marker >= &HCD And marker <= &HCF) Then
                If pos + 9 >= size Then Exit Do
                segLen = JaReadUInt16BE(stm, pos + 2)
                Dim h, w
                h = JaReadUInt16BE(stm, pos + 5)
                w = JaReadUInt16BE(stm, pos + 7)
                stm.Close
                Set stm = Nothing
                If Err.Number <> 0 Then
                    Err.Clear
                    On Error GoTo 0
                    Set JaJpegDimensions = Nothing
                    Exit Function
                End If
                On Error GoTo 0
                If w > 0 And h > 0 Then
                    Dim d
                    Set d = Server.CreateObject("Scripting.Dictionary")
                    d.Add "width", CLng(w)
                    d.Add "height", CLng(h)
                    Set JaJpegDimensions = d
                Else
                    Set JaJpegDimensions = Nothing
                End If
                Exit Function
            End If

            ' SOS or EOI => stop
            If marker = &HDA Or marker = &HD9 Then Exit Do

            ' Markers without length
            If marker = &HD8 Or marker = &H01 Or (marker >= &HD0 And marker <= &HD7) Then
                pos = pos + 2
            Else
                If pos + 3 >= size Then Exit Do
                segLen = JaReadUInt16BE(stm, pos + 2)
                If segLen < 2 Then Exit Do
                pos = pos + 2 + segLen
            End If
        End If
    Loop

    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0
    Set JaJpegDimensions = Nothing
End Function

Function JaWebpDimensions(bytes)
    On Error Resume Next
    Dim hexStr, chunkType, w, h
    hexStr = JaBytesToHexPrefix(bytes, 30)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Set JaWebpDimensions = Nothing
        Exit Function
    End If
    On Error GoTo 0

    If Len(hexStr) < 60 Then
        Set JaWebpDimensions = Nothing
        Exit Function
    End If
    If Left(hexStr, 8) <> "52494646" Then
        Set JaWebpDimensions = Nothing
        Exit Function
    End If
    If Mid(hexStr, 17, 8) <> "57454250" Then
        Set JaWebpDimensions = Nothing
        Exit Function
    End If

    chunkType = Mid(hexStr, 25, 8)
    Select Case chunkType
        Case "56503820" ' VP8 (lossy): dimensions at offset 26/28 (LE 16-bit, lower 14 bits)
            If Len(hexStr) < 60 Then
                Set JaWebpDimensions = Nothing
                Exit Function
            End If
            w = JaHexToLongLE(Mid(hexStr, 53, 4)) And &H3FFF
            h = JaHexToLongLE(Mid(hexStr, 57, 4)) And &H3FFF
        Case "5650384C" ' VP8L (lossless)
            ' bits: 1(signature 0x2F) + 14(width-1) + 14(height-1) + ...
            Dim b0, b1v, b2v, b3v, bits
            b0 = CInt("&H" & Mid(hexStr, 41, 2))
            b1v = CInt("&H" & Mid(hexStr, 43, 2))
            b2v = CInt("&H" & Mid(hexStr, 45, 2))
            b3v = CInt("&H" & Mid(hexStr, 47, 2))
            If b0 <> &H2F Then
                Set JaWebpDimensions = Nothing
                Exit Function
            End If
            w = 1 + (b1v Or ((b2v And &H3F) * 256))
            h = 1 + (((b2v And &HC0) \ 64) Or (b3v * 4) Or ((CInt("&H" & Mid(hexStr, 49, 2)) And &H0F) * 1024))
        Case "56503858" ' VP8X (extended)
            ' width-1 at bytes 24-26 LE (24 bits), height-1 at 27-29
            w = 1 + JaHexToLongLE24(Mid(hexStr, 49, 6))
            h = 1 + JaHexToLongLE24(Mid(hexStr, 55, 6))
        Case Else
            Set JaWebpDimensions = Nothing
            Exit Function
    End Select

    If w <= 0 Or h <= 0 Then
        Set JaWebpDimensions = Nothing
        Exit Function
    End If

    Dim d
    Set d = Server.CreateObject("Scripting.Dictionary")
    d.Add "width", CLng(w)
    d.Add "height", CLng(h)
    Set JaWebpDimensions = d
End Function

Function JaReadByteAt(stm, pos)
    stm.Position = pos
    JaReadByteAt = AscB(stm.Read(1))
End Function

Function JaReadUInt16BE(stm, pos)
    Dim hiB, loB
    stm.Position = pos
    hiB = AscB(stm.Read(1))
    loB = AscB(stm.Read(1))
    JaReadUInt16BE = (hiB * 256) + loB
End Function

Function JaHexToLong(hexStr)
    On Error Resume Next
    JaHexToLong = CLng("&H" & hexStr)
    If Err.Number <> 0 Then
        Err.Clear
        JaHexToLong = 0
    End If
    On Error GoTo 0
End Function

Function JaHexToLongLE(hexStr)
    ' hexStr is 4 hex chars representing 2 bytes in little-endian order (e.g. GIF).
    Dim b0, b1
    b0 = CInt("&H" & Mid(hexStr, 1, 2))
    b1 = CInt("&H" & Mid(hexStr, 3, 2))
    JaHexToLongLE = b0 + (b1 * 256)
End Function

Function JaHexToLongLE24(hexStr)
    ' 6 hex chars = 3 bytes little-endian
    Dim b0, b1, b2
    b0 = CLng("&H" & Mid(hexStr, 1, 2))
    b1 = CLng("&H" & Mid(hexStr, 3, 2))
    b2 = CLng("&H" & Mid(hexStr, 5, 2))
    JaHexToLongLE24 = b0 + (b1 * 256) + (b2 * 65536)
End Function
%>

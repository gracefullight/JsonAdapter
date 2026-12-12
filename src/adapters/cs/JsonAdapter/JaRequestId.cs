using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace JsonAdapter;

/// <summary>
/// The request id of a v3 request (contract B.8): the client-supplied
/// X-Request-Id header verbatim when it is 1 to 64 characters from
/// A-Z a-z 0-9 . _ -, otherwise a generated random id (32 lowercase hex
/// characters from RandomNumberGenerator). The same id rides the response
/// header of every v3 response, every log line for the request and the
/// auth hook context; bodies never carry it and v2 is untouched.
/// </summary>
public static partial class JaRequestId
{
    [GeneratedRegex(@"^[A-Za-z0-9._-]{1,64}$")]
    private static partial Regex ValidPattern();

    /// <summary>True when a client-supplied value has the valid request-id shape.</summary>
    public static bool IsValid(string? value) => value is not null && ValidPattern().IsMatch(value);

    /// <summary>A fresh random request id: 32 lowercase hex characters (16 bytes).</summary>
    public static string Generate()
    {
        Span<byte> bytes = stackalloc byte[16];
        RandomNumberGenerator.Fill(bytes);
        return Convert.ToHexString(bytes).ToLowerInvariant();
    }

    /// <summary>The id for one request: the valid client value, else a generated one.</summary>
    public static string Resolve(string? headerValue) => IsValid(headerValue) ? headerValue! : Generate();

    /// <summary>The request's X-Request-Id header, or null when absent.</summary>
    public static string ResolveFor(HttpContext http) =>
        Resolve(http.Request.Headers.TryGetValue("X-Request-Id", out var values) ? values.ToString() : null);
}

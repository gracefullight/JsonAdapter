using System.Text.Json;

namespace JsonAdapter;

/// <summary>
/// RFC 9457 problem details for v3 errors (contract B.7): type about:blank,
/// a stable title, the HTTP status and the machine-readable code. detail is
/// present only when debug is on; SQL, exception text and configuration stay
/// in the server log otherwise.
/// </summary>
public static class JaProblem
{
    /// <summary>The content type every v3 error response carries.</summary>
    public const string ContentType = "application/problem+json; charset=utf-8";

    /// <summary>The stable code → title table; the titles match the contract examples.</summary>
    private static readonly Dictionary<string, string> Titles = new(StringComparer.Ordinal)
    {
        ["bad_request"] = "Bad request",
        ["unauthenticated"] = "Unauthenticated",
        ["forbidden"] = "Forbidden",
        ["unknown_query"] = "Unknown query",
        ["wrong_method"] = "Wrong method",
        ["batch_failed"] = "Batch failed",
        ["idempotency_mismatch"] = "Idempotency mismatch",
        ["idempotency_in_progress"] = "Idempotency in progress",
        ["upload_unclaimed"] = "Upload not claimable",
        ["timeout"] = "Query timeout",
        ["too_large"] = "Upload too large",
        ["unsupported_type"] = "Unsupported type",
        ["server_error"] = "Server error",
    };

    public static string TitleFor(string code) =>
        Titles.TryGetValue(code, out var title) ? title : "Error";

    public static Dictionary<string, object?> Body(int status, string code, string detail = "", bool debug = false, int? step = null)
    {
        var body = new Dictionary<string, object?>
        {
            ["type"] = "about:blank",
            ["title"] = TitleFor(code),
            ["status"] = status,
            ["code"] = code,
        };
        // Batch failures (contract B.2.3) name the failing step; other problems omit it.
        if (step is not null)
        {
            body["step"] = step.Value;
        }
        if (debug && detail.Length > 0)
        {
            body["detail"] = detail;
        }
        return body;
    }

    /// <summary>
    /// Maps an expected refusal onto the v3 problem table. Refusals thrown on
    /// the v3 paths carry their code and status; anything else derives both
    /// from the v2-shaped status (405 → wrong_method, 500 → server_error,
    /// everything else → bad_request).
    /// </summary>
    public static (int Status, string Code) OfError(JaError e) =>
        e.ProblemCode is { Length: > 0 } code
            ? (e.ProblemStatus ?? e.Status, code)
            : e.Status switch
            {
                405 => (405, "wrong_method"),
                500 => (500, "server_error"),
                _ => (e.Status, "bad_request"),
            };

    /// <summary>Writes a problem response with the safety headers every v3 response carries.</summary>
    public static async Task WriteAsync(HttpContext http, int status, Dictionary<string, object?> body, CancellationToken cancellationToken, string? requestId = null)
    {
        http.Response.StatusCode = status;
        http.Response.Headers["X-Content-Type-Options"] = "nosniff";
        http.Response.Headers.CacheControl = "no-store";
        if (!string.IsNullOrEmpty(requestId))
        {
            http.Response.Headers["X-Request-Id"] = requestId;
        }
        http.Response.ContentType = ContentType;
        await http.Response.WriteAsync(JsonSerializer.Serialize(body), cancellationToken);
    }
}

/// <summary>
/// A v3 endpoint answer: success JSON written as application/json, or
/// problem details written as application/problem+json.
/// </summary>
public sealed record JaV3Response(int Status, Dictionary<string, object?> Body, bool IsProblem)
{
    /// <summary>
    /// Idempotency replays (contract B.2.4) carry this header: the stored
    /// body is answered without running the write again.
    /// </summary>
    public bool Replayed { get; init; }

    /// <summary>
    /// The request id of this v3 request (contract B.8), answered as the
    /// X-Request-Id response header on success, problem and replay alike.
    /// </summary>
    public string? RequestId { get; init; }

    public async Task WriteAsync(HttpContext http, CancellationToken cancellationToken)
    {
        if (IsProblem)
        {
            await JaProblem.WriteAsync(http, Status, Body, cancellationToken, RequestId);
            return;
        }
        if (!string.IsNullOrEmpty(RequestId))
        {
            http.Response.Headers["X-Request-Id"] = RequestId;
        }
        if (Replayed)
        {
            http.Response.Headers["Idempotency-Replayed"] = "true";
        }
        await JaResponse.WriteAsync(http, Status, Body, cancellationToken);
    }
}

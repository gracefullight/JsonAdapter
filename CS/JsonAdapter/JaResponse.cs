namespace JsonAdapter;

/// <summary>
/// The JSON every endpoint answers with: the error body of the contract
/// (code 0, short generic message; debug adds detail in development) and a
/// writer that sets the headers every response carries.
/// </summary>
public static class JaResponse
{
    public static Dictionary<string, object?> ErrorBody(JsonAdapterOptions config, string message, string detail = "")
    {
        var body = new Dictionary<string, object?>
        {
            ["code"] = 0,
            ["message"] = message,
        };
        if (config.Debug && detail.Length > 0)
        {
            body["detail"] = detail;
        }
        return body;
    }

    public static async Task WriteAsync(HttpContext http, int status, object body, CancellationToken cancellationToken)
    {
        http.Response.StatusCode = status;
        http.Response.Headers["X-Content-Type-Options"] = "nosniff";
        http.Response.Headers.CacheControl = "no-store";
        await http.Response.WriteAsJsonAsync(body, cancellationToken);
    }
}

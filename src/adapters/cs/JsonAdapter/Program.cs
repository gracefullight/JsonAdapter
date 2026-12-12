using JsonAdapter;
using Microsoft.Extensions.Options;

var builder = WebApplication.CreateBuilder(args);
builder.Services.Configure<JsonAdapterOptions>(builder.Configuration.GetSection(JsonAdapterOptions.SectionName));
builder.Services.AddSingleton<JaLogger>();

// The auth hook is the integrating site's own service. While nothing is
// registered here the adapter refuses every write and every upload; reads
// still run. Swap in your implementation (or SameOriginAuth below):
//
//   builder.Services.AddSingleton<IJsonAdapterAuth, SameOriginAuth>();

var app = builder.Build();

// The v3 configuration check (docs/backend-contract.md, Part B): every v3
// query definition is validated at application start and each problem is
// logged at error level, so a broken config is visible in the log before the
// first request. The application keeps running either way: a valid query
// keeps serving, and a broken one still answers its existing 500.
{
    var startupOptions = app.Services.GetRequiredService<IOptionsMonitor<JsonAdapterOptions>>().CurrentValue;
    // The shared query manifest (contract B.3.2) merges into V3.Queries
    // before the check and the request path run; a broken manifest leaves
    // the inline queries serving and is reported by the check below.
    startupOptions.LoadManifest();
    var startupLog = app.Services.GetRequiredService<JaLogger>();
    foreach (var problem in V3ConfigCheck.Check(startupOptions))
    {
        startupLog.ConfigProblem(startupOptions, problem);
    }
}

app.Map("/json_adapter", async (
    HttpContext http,
    IOptionsMonitor<JsonAdapterOptions> options,
    JaLogger jaLog,
    CancellationToken cancellationToken) =>
{
    var config = options.CurrentValue;
    // The hook is resolved here rather than as a handler parameter: an
    // unregistered service-typed parameter would be body-bound into the
    // interface and blow up before the delegate runs.
    var auth = http.RequestServices.GetService<IJsonAdapterAuth>();
    var method = http.Request.Method.ToUpperInvariant();
    var ip = http.Connection.RemoteIpAddress?.ToString();

    // Protocol selection: an absent X-JA-Version selects v3, "3" also selects
    // v3, "2" selects the legacy v2 behavior byte for byte; any other present
    // value is a 400 problem. (An empty header value is dropped by the HTTP
    // stack, so it is indistinguishable from an absent header.)
    var versionHeader = http.Request.Headers["X-JA-Version"];
    var version = versionHeader.Count == 0 ? "" : versionHeader.ToString();
    if (version == "3" || version.Length == 0)
    {
        var v3 = new QueryEngineV3(config, auth, jaLog);
        await (await v3.HandleAsync(http, method, cancellationToken)).WriteAsync(http, cancellationToken);
        return;
    }
    if (version != "2")
    {
        var requestId = JaRequestId.ResolveFor(http);
        jaLog.Event(config, ip, "refused: unsupported X-JA-Version", version, requestId);
        await JaProblem.WriteAsync(http, 400, JaProblem.Body(400, "bad_request", $"X-JA-Version {version}", config.Debug), cancellationToken, requestId);
        return;
    }

    try
    {
        var payload = method == "GET"
            ? RequestPayload.FromQuery(http.Request.Query)
            : await RequestPayload.FromJsonBodyAsync(http.Request, cancellationToken);
        var engine = new QueryEngine(config, auth, jaLog);
        var (status, body) = await engine.HandleAsync(http, method, payload, cancellationToken);
        await JaResponse.WriteAsync(http, status, body, cancellationToken);
    }
    catch (JaError e)
    {
        jaLog.Event(config, ip, "refused: " + e.ClientMessage, e.LogDetail);
        await JaResponse.WriteAsync(http, e.Status, JaResponse.ErrorBody(config, e.ClientMessage, e.LogDetail), cancellationToken);
    }
    catch (Exception e)
    {
        var detail = e.GetType().Name + ": " + e.Message;
        jaLog.Event(config, ip, "uncaught exception", detail);
        await JaResponse.WriteAsync(http, 500, JaResponse.ErrorBody(config, "server error", detail), cancellationToken);
    }
});

app.Map("/upload", async (
    HttpContext http,
    IOptionsMonitor<JsonAdapterOptions> options,
    JaLogger jaLog,
    CancellationToken cancellationToken) =>
{
    var auth = http.RequestServices.GetService<IJsonAdapterAuth>();
    var config = options.CurrentValue;
    var handler = new UploadHandler(config, auth, jaLog);
    var ip = http.Connection.RemoteIpAddress?.ToString();

    var versionHeader = http.Request.Headers["X-JA-Version"];
    var version = versionHeader.Count == 0 ? "" : versionHeader.ToString();
    if (version == "3" || version.Length == 0)
    {
        await (await handler.HandleV3Async(http, cancellationToken)).WriteAsync(http, cancellationToken);
        return;
    }
    if (version != "2")
    {
        var requestId = JaRequestId.ResolveFor(http);
        jaLog.Event(config, ip, "refused: unsupported X-JA-Version", version, requestId);
        await JaProblem.WriteAsync(http, 400, JaProblem.Body(400, "bad_request", $"X-JA-Version {version}", config.Debug), cancellationToken, requestId);
        return;
    }

    var (status, body) = await handler.HandleAsync(http, cancellationToken);
    await JaResponse.WriteAsync(http, status, body, cancellationToken);
});

app.Run();

/// <summary>Exposes the entry point to WebApplicationFactory in JsonAdapter.Tests.</summary>
public partial class Program
{
}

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
    var handler = new UploadHandler(options.CurrentValue, auth, jaLog);
    var (status, body) = await handler.HandleAsync(http, cancellationToken);
    await JaResponse.WriteAsync(http, status, body, cancellationToken);
});

app.Run();

/// <summary>Exposes the entry point to WebApplicationFactory in JsonAdapter.Tests.</summary>
public partial class Program
{
}

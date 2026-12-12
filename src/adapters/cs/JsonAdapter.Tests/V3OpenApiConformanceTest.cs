using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Pins the adapter's real v3 responses to docs/openapi-v3.yaml: reads, paged
/// reads, writes, the upload result and every problem body must match the
/// schemas the v3 description declares.
/// </summary>
public sealed class V3OpenApiConformanceTest
{
    private static readonly JsonObject Spec = OpenApiSpec.Load("openapi-v3.yaml");

    [Fact]
    public async Task ReadResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":2}"""));

        Assert.Equal(200, status);
        OpenApiSpec.AssertConformsToOperation(Spec, "/json_adapter", "get", body);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ReadSuccess", body);
    }

    [Fact]
    public async Task PagedReadResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "2"));

        Assert.Equal(200, status);
        OpenApiSpec.AssertConformsToOperation(Spec, "/json_adapter", "get", body);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3PagedReadSuccess", body);
    }

    [Fact]
    public async Task WriteResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 99 },
        });

        Assert.Equal(200, status);
        OpenApiSpec.AssertConformsToOperation(Spec, "/json_adapter", "post", body);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3WriteSuccess", body);
    }

    [Fact]
    public async Task BatchResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["batch"] = new JsonArray(
                new JsonObject
                {
                    ["name"] = "v3InsertUser",
                    ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 99 },
                },
                new JsonObject
                {
                    ["name"] = "v3InsertUser",
                    ["params"] = new JsonObject { ["name"] = "frank", ["age"] = 98 },
                }),
        });

        Assert.Equal(200, status);
        OpenApiSpec.AssertConformsToOperation(Spec, "/json_adapter", "post", body);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3BatchSuccess", body);
    }

    [Fact]
    public async Task BatchFailedProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"batch":[{"name":"v3InsertUser","params":{"name":"eve","age":99},"expect":{"affected":9}}]}""", "application/json"));

        Assert.Equal(409, (int)response.StatusCode);
        var body = await ProblemBody(response);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", body);
        Assert.Equal("batch_failed", (string?)body["code"]);
        Assert.Equal(0, (int?)body["step"]);
    }

    [Fact]
    public async Task UploadResponseConformsToTheSpec()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadV3Async("notes.txt", "hello\n"u8.ToArray(), ("folder", "doc"));

        Assert.Equal(201, status);
        OpenApiSpec.AssertConformsToResponse(Spec, "/upload", "post", "201", "application/json", body);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3UploadSuccess", body);
    }

    [Fact]
    public async Task UnknownQueryProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "nope")));

        Assert.Equal(404, (int)response.StatusCode);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", await ProblemBody(response));
    }

    [Fact]
    public async Task BadRequestProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser")));

        Assert.Equal(400, (int)response.StatusCode);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", await ProblemBody(response));
    }

    [Fact]
    public async Task WrongMethodProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3InsertUser")));

        Assert.Equal(405, (int)response.StatusCode);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", await ProblemBody(response));
    }

    [Fact]
    public async Task UnsupportedTypeProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("name=v3InsertUser", "application/x-www-form-urlencoded"));

        Assert.Equal(415, (int)response.StatusCode);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", await ProblemBody(response));
    }

    [Fact]
    public async Task ForbiddenProblemConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, DenyAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));

        Assert.Equal(403, (int)response.StatusCode);
        OpenApiSpec.AssertConformsToSchema(Spec, "V3ProblemDetails", await ProblemBody(response));
    }

    private static async Task<JsonObject> ProblemBody(HttpResponseMessage response)
    {
        Assert.Equal("application/problem+json", response.Content.Headers.ContentType?.MediaType);
        return Assert.IsType<JsonObject>(JsonNode.Parse(await response.Content.ReadAsStringAsync()));
    }
}

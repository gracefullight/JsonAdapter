using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Pins the adapter's real responses to docs/openapi.yaml: the OpenAPI
/// description and the implementation must not drift apart. Every response the
/// adapter actually produces — a plain read, a paged read, a write, a refusal
/// and an upload result — is validated against the response schema the spec
/// declares for its operation. src/adapters/php/tests/OpenApiConformanceTest.php is the
/// counterpart.
/// </summary>
public sealed class OpenApiConformanceTest
{
    private static readonly JsonObject Spec = OpenApiSpec.Load("openapi.yaml");

    [Fact]
    public async Task PlainReadResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "2"));

        Assert.Equal(200, status);
        AssertConformsToOperation("/json_adapter", "get", body);
        AssertConformsToSchema("ReadSuccess", body);
    }

    [Fact]
    public async Task PagedReadResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging[page]", "1"), ("ja_paging[size]", "2"));

        Assert.Equal(200, status);
        AssertConformsToOperation("/json_adapter", "get", body);
        AssertConformsToSchema("PagedReadSuccess", body);
    }

    [Fact]
    public async Task WriteResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "insertUser",
            ["ja_param"] = new JsonArray("eve", 99),
        });

        Assert.Equal(200, status);
        AssertConformsToOperation("/json_adapter", "post", body);
        AssertConformsToSchema("WriteSuccess", body);
    }

    [Fact]
    public async Task RefusalResponseConformsToTheSpec()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "nope"));

        Assert.Equal(200, status);
        AssertConformsToOperation("/json_adapter", "get", body);
        AssertConformsToSchema("Error", body);
    }

    [Fact]
    public async Task UploadResponseConformsToTheSpec()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadAsync("notes.txt", "hello\n"u8.ToArray(), ("folder", "doc"));

        Assert.Equal(200, status);
        AssertConformsToOperation("/upload", "post", body);
        AssertConformsToSchema("UploadSuccess", body);
    }

    private static void AssertConformsToOperation(string path, string method, JsonObject body)
    {
        OpenApiSpec.AssertConformsToOperation(Spec, path, method, body);
    }

    private static void AssertConformsToSchema(string name, JsonObject body)
    {
        OpenApiSpec.AssertConformsToSchema(Spec, name, body);
    }
}

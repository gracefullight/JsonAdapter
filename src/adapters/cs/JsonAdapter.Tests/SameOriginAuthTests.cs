using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// SameOriginAuth is the CSRF example shipped with the adapter: it compares the
/// exact Origin (or the scheme+host+port of Referer) against the configured
/// allowlist, and refuses writes when neither header is present. Lookalikes are
/// the point of these tests — a prefix or substring match would let them pass.
/// </summary>
public sealed class SameOriginAuthTests
{
    private const string Site = "https://your-site.example";

    private static AdapterHarness Harness()
        => new(services =>
        {
            services.AddSingleton<IJsonAdapterAuth, SameOriginAuth>();
            services.Configure<JsonAdapterOptions>(options => options.Auth.AllowedOrigins.Add(Site));
        });

    [Fact]
    public async Task WriteFromTheAllowedOriginRuns()
    {
        using var harness = Harness();
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
            request => request.Headers.Add("Origin", Site));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
    }

    [Fact]
    public async Task WriteFromALookalikeOriginIsRefused()
    {
        using var harness = Harness();
        foreach (var origin in (string[])["https://your-site.example.evil.com", "https://evil.example", "http://your-site.example"])
        {
            var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
                request => request.Headers.Add("Origin", origin));
            Assert.Equal(0, body["code"]!.GetValue<int>());
            Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
        }
    }

    [Fact]
    public async Task WriteFromTheAllowedOriginWithItsDefaultPortMatches()
    {
        using var harness = Harness();
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
            request => request.Headers.Add("Origin", Site + ":443"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
    }

    [Fact]
    public async Task WriteFromANonDefaultPortIsRefused()
    {
        using var harness = Harness();
        var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
            request => request.Headers.Add("Origin", Site + ":8443"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task WriteWithoutOriginOrRefererIsRefused()
    {
        using var harness = Harness();
        var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload());
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task WriteFromASiteRefererRuns()
    {
        using var harness = Harness();
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
            request => request.Headers.Add("Referer", Site + "/list?id=7"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
    }

    [Fact]
    public async Task WriteFromALookalikeRefererIsRefused()
    {
        using var harness = Harness();
        foreach (var referer in (string[])["https://your-site.example.evil.com/list", "https://evil.example/"])
        {
            var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload(),
                request => request.Headers.Add("Referer", referer));
            Assert.Equal(0, body["code"]!.GetValue<int>());
            Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
        }
    }

    [Fact]
    public async Task ReadIsNotHeldToAnOrigin()
    {
        using var harness = Harness();
        var (status, body) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(4, AdapterTests.Count(body));
    }

    private static JsonObject InsertUserPayload() => new()
    {
        ["ja_type"] = "setDBFunc",
        ["ja_name"] = "insertUser",
        ["ja_param"] = new JsonArray("csrf", 1),
    };
}

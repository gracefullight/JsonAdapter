using System.Net.Http.Json;
using System.Text;
using System.Text.Json.Nodes;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// HTTP helpers for the v3 endpoints: the v3 protocol is the default, so no
/// X-JA-Version header is sent unless a test overrides it, and the readers pin
/// the exact success and problem content types the contract demands.
/// </summary>
internal static class V3Http
{
    public static async Task<HttpResponseMessage> SendAsync(
        HttpClient client,
        HttpMethod method,
        string uri,
        string? version = null,
        HttpContent? content = null)
    {
        using var request = new HttpRequestMessage(method, uri);
        if (version is not null)
        {
            request.Headers.Add("X-JA-Version", version);
        }
        if (content is not null)
        {
            request.Content = content;
        }
        return await client.SendAsync(request);
    }

    public static async Task<(int Status, JsonObject Body)> GetAsync(HttpClient client, params (string Key, string Value)[] query)
    {
        using var response = await SendAsync(client, HttpMethod.Get, "/json_adapter" + (query.Length == 0 ? "" : "?" + TestHttp.Query(query)));
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> PostAsync(HttpClient client, JsonObject body)
    {
        using var response = await SendAsync(client, HttpMethod.Post, "/json_adapter", content: JsonContent.Create(body));
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> ReadAsync(HttpResponseMessage response)
    {
        Assert.Equal("application/json", response.Content.Headers.ContentType?.MediaType);
        return await TestHttp.ReadAsync(response);
    }

    /// <summary>
    /// Asserts an RFC 9457 problem response: the problem+json content type
    /// with charset, the type/status/code table and — outside debug — no
    /// detail. Returns the body for further checks.
    /// </summary>
    public static async Task<JsonObject> AssertProblemAsync(HttpResponseMessage response, int status, string code, bool withDetail = false)
    {
        Assert.Equal(status, (int)response.StatusCode);
        Assert.Equal("application/problem+json; charset=utf-8", response.Content.Headers.ContentType?.ToString());
        Assert.True(response.Headers.CacheControl?.NoStore);
        var body = Assert.IsType<JsonObject>(JsonNode.Parse(await response.Content.ReadAsStringAsync()));
        Assert.Equal("about:blank", (string?)body["type"]);
        Assert.Equal(status, (int?)body["status"]);
        Assert.Equal(code, (string?)body["code"]);
        Assert.False(string.IsNullOrEmpty((string?)body["title"]));
        if (withDetail)
        {
            Assert.NotEmpty((string?)body["detail"] ?? "");
        }
        else
        {
            Assert.Null(body["detail"]);
        }
        return body;
    }

    /// <summary>Asserts the safety headers every v3 response carries.</summary>
    public static void AssertSafetyHeaders(HttpResponseMessage response)
    {
        Assert.Equal("nosniff", response.Headers.TryGetValues("X-Content-Type-Options", out var values) ? values.FirstOrDefault() : null);
        Assert.True(response.Headers.CacheControl?.NoStore);
    }

    /// <summary>Builds a JSON string content with an explicit media type.</summary>
    public static StringContent Content(string raw, string mediaType)
    {
        return new StringContent(raw, Encoding.UTF8, mediaType);
    }
}

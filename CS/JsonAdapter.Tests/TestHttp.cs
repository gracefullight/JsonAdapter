using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// HTTP helpers for the v2 endpoints: every request opts into the legacy
/// protocol with X-JA-Version: 2, since an absent header now means v3.
/// </summary>
internal static class TestHttp
{
    public static string Query(params (string Key, string Value)[] parts)
    {
        return string.Join("&", parts.Select(p => Uri.EscapeDataString(p.Key) + "=" + Uri.EscapeDataString(p.Value)));
    }

    public static async Task<(int Status, JsonObject Body)> GetAsync(HttpClient client, params (string Key, string Value)[] query)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/json_adapter?" + Query(query));
        request.Headers.Add("X-JA-Version", "2");
        using var response = await client.SendAsync(request);
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> SendAsync(
        HttpClient client,
        HttpMethod method,
        JsonObject payload,
        Action<HttpRequestMessage>? configure = null)
    {
        using var request = new HttpRequestMessage(method, "/json_adapter")
        {
            Content = JsonContent.Create(payload),
        };
        request.Headers.Add("X-JA-Version", "2");
        configure?.Invoke(request);
        using var response = await client.SendAsync(request);
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> PostUploadAsync(
        HttpClient client,
        string? fileName,
        byte[]? content,
        params (string Key, string Value)[] fields)
    {
        return await PostUploadAsync(client, fileName, content, version: null, fields);
    }

    public static async Task<(int Status, JsonObject Body)> PostUploadAsync(
        HttpClient client,
        string? fileName,
        byte[]? content,
        string? version,
        params (string Key, string Value)[] fields)
    {
        using var form = new MultipartFormDataContent();
        if (content is not null && fileName is not null)
        {
            // The declared type is deliberately generic: the adapter must
            // detect the real content type itself.
            var fileContent = new ByteArrayContent(content);
            fileContent.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            form.Add(fileContent, "file", fileName);
        }
        foreach (var (key, value) in fields)
        {
            form.Add(new StringContent(value), key);
        }
        using var request = new HttpRequestMessage(HttpMethod.Post, "/upload") { Content = form };
        if (version is not null)
        {
            request.Headers.Add("X-JA-Version", version);
        }
        using var response = await client.SendAsync(request);
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> ReadAsync(HttpResponseMessage response)
    {
        var json = await response.Content.ReadAsStringAsync();
        var body = Assert.IsType<JsonObject>(JsonNode.Parse(json));
        return ((int)response.StatusCode, body);
    }
}

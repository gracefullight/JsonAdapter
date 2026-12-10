using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>HTTP helpers that return the contract envelope (status plus body).</summary>
internal static class TestHttp
{
    public static string Query(params (string Key, string Value)[] parts)
    {
        return string.Join("&", parts.Select(p => Uri.EscapeDataString(p.Key) + "=" + Uri.EscapeDataString(p.Value)));
    }

    public static async Task<(int Status, JsonObject Body)> GetAsync(HttpClient client, params (string Key, string Value)[] query)
    {
        using var response = await client.GetAsync("/json_adapter?" + Query(query));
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
        using var response = await client.PostAsync("/upload", form);
        return await ReadAsync(response);
    }

    public static async Task<(int Status, JsonObject Body)> ReadAsync(HttpResponseMessage response)
    {
        var json = await response.Content.ReadAsStringAsync();
        JsonNode? parsed;
        try
        {
            parsed = JsonNode.Parse(json);
        }
        catch (JsonException e)
        {
            throw new InvalidOperationException(
                $"[{(int)response.StatusCode}] response is not JSON ({e.Message}): {json}", e);
        }
        if (parsed is not JsonObject body)
        {
            throw new InvalidOperationException($"[{(int)response.StatusCode}] response is not a JSON object: {json}");
        }
        if ((int)response.StatusCode >= 500)
        {
            throw new InvalidOperationException($"[{(int)response.StatusCode}] server error response: {json}");
        }
        return ((int)response.StatusCode, body);
    }
}

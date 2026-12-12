using System.Text.Json;
using System.Text.Json.Nodes;

namespace JsonAdapter;

/// <summary>
/// Builds the request payload the way the client sends it: a query string on
/// GET (jQuery $.param shapes, e.g. ja_filter[0][column]), a JSON body on
/// the write methods. The tree holds strings on GET and typed values on
/// JSON: Dictionary (object), List (array), string, long, double, bool or
/// null.
/// </summary>
public static class RequestPayload
{
    public static Dictionary<string, object?> FromQuery(IQueryCollection query)
    {
        var root = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (rawKey, values) in query)
        {
            var segments = ParseKey(rawKey);
            foreach (var value in values)
            {
                Insert(root, segments, value ?? "");
            }
        }
        return root;
    }

    public static async Task<Dictionary<string, object?>> FromJsonBodyAsync(HttpRequest request, CancellationToken cancellationToken)
    {
        using var reader = new StreamReader(request.Body);
        var raw = await reader.ReadToEndAsync(cancellationToken);
        if (raw.Length == 0)
        {
            throw new JaError("bad request", "request body is empty");
        }
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(raw);
        }
        catch (JsonException e)
        {
            throw new JaError("bad request", $"request body is not valid JSON: {e.Message}");
        }
        if (node is not JsonObject jsonObject)
        {
            throw new JaError("bad request", "request body is not a JSON object");
        }
        return ToDictionary(jsonObject);
    }

    /// <summary>
    /// Parses a v3 request body or the JSON-encoded params/filter values of a
    /// v3 GET query string. Returns null when raw is empty or not a JSON
    /// object — the engine answers 400. The tree holds Dictionary (object),
    /// List (array), string, long, double, bool or null.
    /// </summary>
    public static Dictionary<string, object?>? TryParseJsonObject(string raw)
    {
        if (raw.Length == 0)
        {
            return null;
        }
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(raw);
        }
        catch (JsonException)
        {
            return null;
        }
        return node is JsonObject jsonObject ? ToDictionary(jsonObject) : null;
    }

    /// <summary>
    /// Parses a v3 GET filter value: a JSON array of filter objects. Returns
    /// null when raw is empty or not a JSON array — the engine answers 400.
    /// </summary>
    public static List<object?>? TryParseJsonArray(string raw)
    {
        if (raw.Length == 0)
        {
            return null;
        }
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(raw);
        }
        catch (JsonException)
        {
            return null;
        }
        if (node is not JsonArray array)
        {
            return null;
        }
        var list = new List<object?>(array.Count);
        foreach (var item in array)
        {
            list.Add(ConvertNode(item));
        }
        return list;
    }

    /// <summary>
    /// Splits "ja_filter[0][column]" into ja_filter, 0, column; the empty
    /// bracket of "ja_param[]" stays a trailing empty segment for list
    /// appends.
    /// </summary>
    private static List<string> ParseKey(string key)
    {
        var segments = new List<string>();
        var baseEnd = key.IndexOf('[');
        if (baseEnd < 0)
        {
            segments.Add(key);
            return segments;
        }
        segments.Add(key[..baseEnd]);
        var index = baseEnd;
        while (index < key.Length && key[index] == '[')
        {
            var close = key.IndexOf(']', index);
            if (close < 0)
            {
                segments.Add(key[(index + 1)..]);
                break;
            }
            segments.Add(key[(index + 1)..close]);
            index = close + 1;
        }
        return segments;
    }

    private static void Insert(Dictionary<string, object?> root, List<string> segments, string value)
    {
        object current = root;
        for (var i = 0; i < segments.Count; i++)
        {
            var segment = segments[i];
            var last = i == segments.Count - 1;
            if (last)
            {
                if (segment.Length == 0)
                {
                    ((List<object?>)current).Add(value);
                }
                else
                {
                    ((Dictionary<string, object?>)current)[segment] = value;
                }
                return;
            }
            var childIsList = segments[i + 1].Length == 0;
            if (segment.Length == 0)
            {
                object child = childIsList ? new List<object?>() : new Dictionary<string, object?>(StringComparer.Ordinal);
                ((List<object?>)current).Add(child);
                current = child;
                continue;
            }
            var dictionary = (Dictionary<string, object?>)current;
            if (!dictionary.TryGetValue(segment, out var existing) || existing is not (List<object?> or Dictionary<string, object?>))
            {
                existing = childIsList ? (object)new List<object?>() : new Dictionary<string, object?>(StringComparer.Ordinal);
                dictionary[segment] = existing;
            }
            current = existing;
        }
    }

    private static Dictionary<string, object?> ToDictionary(JsonObject jsonObject)
    {
        var result = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var property in jsonObject)
        {
            result[property.Key] = ConvertNode(property.Value);
        }
        return result;
    }

    private static object? ConvertNode(JsonNode? node)
    {
        if (node is null)
        {
            return null;
        }
        if (node is JsonObject jsonObject)
        {
            return ToDictionary(jsonObject);
        }
        if (node is JsonArray array)
        {
            var list = new List<object?>(array.Count);
            foreach (var item in array)
            {
                list.Add(ConvertNode(item));
            }
            return list;
        }
        var value = (JsonValue)node;
        if (value.TryGetValue<string>(out var text))
        {
            return text;
        }
        if (value.TryGetValue<bool>(out var flag))
        {
            return flag;
        }
        if (value.TryGetValue<long>(out var integer))
        {
            return integer;
        }
        if (value.TryGetValue<double>(out var floating))
        {
            return floating;
        }
        return value.ToJsonString();
    }
}

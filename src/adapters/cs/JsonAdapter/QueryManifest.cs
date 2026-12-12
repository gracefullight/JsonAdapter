using System.Text.Json;
using System.Text.Json.Nodes;

namespace JsonAdapter;

/// <summary>
/// Reads the shared query manifest (docs/backend-contract.md B.3.2): one
/// neutral JSON file whose <c>queries</c> object holds the v3 definitions
/// every adapter can load. This is the single reading of the file, shared
/// by the startup merge (<see cref="JsonAdapterOptions.LoadManifest"/>), the
/// configuration check and the request path's duplicate refusal, so the
/// three cannot drift.
///
/// A missing or unparsable manifest returns null (the check reports it;
/// manifest queries stay unavailable, inline ones keep serving). A field
/// of the wrong shape inside a parsable manifest reads as its absent
/// default (a non-array <c>params</c> as empty, a non-integer
/// <c>timeout</c> through the same whole-seconds rule every adapter
/// applies), so the ordinary per-query rules report it and a request for
/// that query answers its existing 500 instead of silently running
/// something else. The optional <c>param_types</c>/<c>row</c> type hints
/// are generator-only and ignored here.
/// </summary>
public static class QueryManifest
{
    /// <summary>
    /// Loads the manifest at <paramref name="path"/>, or null when it
    /// cannot be read, is not JSON, or carries no <c>queries</c> object —
    /// the three "unparsable" cases of contract B.3.2.
    /// </summary>
    public static Dictionary<string, JsonAdapterV3QueryOptions>? Load(string path)
    {
        try
        {
            if (!File.Exists(path))
            {
                return null;
            }
            var root = JsonNode.Parse(File.ReadAllText(path)) as JsonObject;
            if (root is null || root["queries"] is not JsonObject queries)
            {
                return null;
            }
            var result = new Dictionary<string, JsonAdapterV3QueryOptions>(StringComparer.Ordinal);
            foreach (var (name, node) in queries)
            {
                result[name] = ReadQuery(node);
            }
            return result;
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>True when <paramref name="name"/> is declared both inline and in the manifest (contract B.3.2).</summary>
    internal static bool IsDuplicate(
        HashSet<string>? inlineNames,
        Dictionary<string, JsonAdapterV3QueryOptions>? manifestQueries,
        string name) =>
        inlineNames is not null
        && manifestQueries is not null
        && inlineNames.Contains(name)
        && manifestQueries.ContainsKey(name);

    private static JsonAdapterV3QueryOptions ReadQuery(JsonNode? node)
    {
        var queryDef = new JsonAdapterV3QueryOptions();
        if (node is not JsonObject obj)
        {
            // Not an object: every field reads as its absent default, so
            // the check reports kind/sql/connection and a request answers
            // the adapter's existing invalid-kind 500, never a guess.
            return queryDef;
        }
        queryDef.Kind = Text(obj["kind"]);
        queryDef.Connection = Text(obj["connection"]);
        queryDef.Sql = Text(obj["sql"]);
        queryDef.Params = Strings(obj["params"]);
        queryDef.ArrayParams = Strings(obj["array_params"]);
        queryDef.ServerParams = Strings(obj["server_params"]);
        queryDef.Filters = Strings(obj["filters"]);
        // A fractional or non-numeric timeout: JsonElement's raw text is
        // the check's input, and TryGetInt32 keeps a whole-seconds rule
        // identical to the inline Timeout binding (a present-but-invalid
        // value reads as 0, which the check reports; the request path
        // treats it as unset — exactly the inline behaviour).
        queryDef.Timeout = TimeoutValue(obj["timeout"]);
        if (obj["keyset"] is JsonArray keyset)
        {
            var columns = new List<JsonAdapterKeysetColumnOptions>();
            foreach (var entry in keyset)
            {
                var column = new JsonAdapterKeysetColumnOptions();
                if (entry is JsonObject columnObj)
                {
                    column.Column = Text(columnObj["column"]);
                    column.Order = Text(columnObj["order"]);
                }
                columns.Add(column);
            }
            queryDef.Keyset = columns;
        }
        else if (obj.ContainsKey("keyset"))
        {
            // Present but not an array: an empty declaration, which the
            // check reports (1 to 3 columns) and a keyset read refuses
            // with its existing broken-keyset 500.
            queryDef.Keyset = [];
        }
        return queryDef;
    }

    private static string Text(JsonNode? node) =>
        node is JsonValue value && value.TryGetValue(out string? text) ? text ?? "" : "";

    private static List<string>? Strings(JsonNode? node)
    {
        if (node is not JsonArray array)
        {
            return null;
        }
        var result = new List<string>();
        foreach (var item in array)
        {
            result.Add(Text(item));
        }
        return result;
    }

    private static int? TimeoutValue(JsonNode? node)
    {
        if (node is null || node.GetValueKind() == JsonValueKind.Null)
        {
            return null;
        }
        // JsonNode.Parse numbers: a whole JSON integer binds; anything else
        // (fractional, string) is present-but-invalid, read as 0.
        if (node is JsonValue value && value.TryGetValue(out int seconds))
        {
            return seconds;
        }
        return 0;
    }
}

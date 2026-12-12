using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Json.Schema;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Loads a docs/openapi*.yaml description and validates real adapter bodies
/// against it, shared by the v2 and v3 conformance suites. The spec keeps its
/// schemas under #/components/schemas; the validator sees an extracted schema
/// on its own, so references are resolved in here first.
/// </summary>
internal static class OpenApiSpec
{
    public static JsonObject Load(string fileName)
    {
        var path = FindSpec(fileName);
        Assert.True(File.Exists(path), "the conformance suite reads docs/" + fileName + " relative to src/adapters/cs/JsonAdapter.Tests");
        var stream = new YamlDotNet.RepresentationModel.YamlStream();
        using var reader = new StreamReader(path);
        stream.Load(reader);
        return (JsonObject)Convert(stream.Documents[0].RootNode);
    }

    /// <summary>
    /// The spec's 200 (or any status) response for an operation is a oneOf over
    /// its possible bodies; a real response must match exactly one alternative.
    /// </summary>
    public static void AssertConformsToResponse(JsonObject spec, string path, string method, string statusCode, string contentType, JsonObject body)
    {
        var schema = ResolvePointer(spec, $"paths/{path.Replace("/", "~1")}/{method}/responses/{statusCode}/content/{contentType.Replace("/", "~1")}/schema");
        AssertConformsTo(spec, schema, body, $"{method.ToUpperInvariant()} {path} {statusCode} response");
    }

    public static void AssertConformsToOperation(JsonObject spec, string path, string method, JsonObject body)
    {
        AssertConformsToResponse(spec, path, method, "200", "application/json", body);
    }

    public static void AssertConformsToSchema(JsonObject spec, string name, JsonObject body)
    {
        var schema = ResolvePointer(spec, $"components/schemas/{name}");
        AssertConformsTo(spec, schema, body, name);
    }

    public static void AssertConformsTo(JsonObject spec, JsonNode schema, JsonObject body, string what)
    {
        using var instance = JsonDocument.Parse(body.ToJsonString());
        var result = JsonSchema.FromText(ResolveRefs(spec, schema).ToJsonString()).Evaluate(
            instance.RootElement, new EvaluationOptions { OutputFormat = OutputFormat.List });
        var failingNodes = result.Details is null
            ? string.Empty
            : string.Join("\n", result.Details
                .Where(detail => !detail.IsValid)
                .Select(detail => $"- at {detail.InstanceLocation}: schema {detail.EvaluationPath}"));
        Assert.True(
            result.IsValid,
            $"{what} does not conform to the OpenAPI description.\n{failingNodes}\nbody: {body.ToJsonString()}");
    }

    public static JsonNode ResolveRefs(JsonObject spec, JsonNode node)
    {
        if (node is JsonObject obj)
        {
            if (obj.TryGetPropertyValue("$ref", out var reference)
                && reference is JsonValue value
                && value.TryGetValue<string>(out var pointer)
                && pointer.StartsWith("#/", StringComparison.Ordinal))
            {
                return ResolveRefs(spec, ResolvePointer(spec, pointer[2..]));
            }
            var resolved = new JsonObject();
            foreach (var (key, property) in obj)
            {
                // OpenAPI media keywords the strict JSON Schema dialect rejects.
                if (key is "example" or "examples")
                {
                    continue;
                }
                resolved[key] = property is null ? null : ResolveRefs(spec, property.DeepClone());
            }
            return resolved;
        }
        if (node is JsonArray array)
        {
            var resolved = new JsonArray();
            foreach (var item in array)
            {
                resolved.Add(item is null ? null : ResolveRefs(spec, item.DeepClone()));
            }
            return resolved;
        }
        return node.DeepClone()!;
    }

    public static JsonNode ResolvePointer(JsonObject spec, string pointer)
    {
        JsonNode node = spec;
        foreach (var raw in pointer.Split('/'))
        {
            var segment = raw.Replace("~1", "/").Replace("~0", "~");
            if (node is JsonObject obj && obj.TryGetPropertyValue(segment, out var next) && next is not null)
            {
                node = next;
                continue;
            }
            Assert.Fail("the OpenAPI description has no #/" + pointer + " for the conformance suite");
        }
        return node;
    }

    private static string FindSpec(string fileName)
    {
        var dir = AppContext.BaseDirectory;
        while (!string.IsNullOrEmpty(dir))
        {
            var candidate = Path.Combine(dir, "docs", fileName);
            if (File.Exists(candidate))
            {
                return candidate;
            }
            dir = Path.GetDirectoryName(dir)!;
        }
        return Path.Combine(AppContext.BaseDirectory, "docs", fileName);
    }

    /// <summary>YamlDotNet's event model → System.Text.Json nodes, including ~ escapes untouched.</summary>
    private static JsonNode Convert(YamlDotNet.RepresentationModel.YamlNode node) => node switch
    {
        YamlDotNet.RepresentationModel.YamlMappingNode mapping => Mapping(mapping),
        YamlDotNet.RepresentationModel.YamlSequenceNode sequence => Sequence(sequence),
        YamlDotNet.RepresentationModel.YamlScalarNode scalar => Scalar(scalar),
        _ => throw new InvalidOperationException("unexpected YAML node " + node.GetType().Name),
    };

    private static JsonObject Mapping(YamlDotNet.RepresentationModel.YamlMappingNode mapping)
    {
        var obj = new JsonObject();
        foreach (var (key, value) in mapping)
        {
            var keyText = key is YamlDotNet.RepresentationModel.YamlScalarNode scalar
                ? scalar.Value ?? throw new InvalidOperationException("empty mapping key")
                : throw new InvalidOperationException("non-scalar mapping key");
            obj[keyText] = Convert(value);
        }
        return obj;
    }

    private static JsonArray Sequence(YamlDotNet.RepresentationModel.YamlSequenceNode sequence)
    {
        var array = new JsonArray();
        foreach (var item in sequence)
        {
            array.Add(Convert(item));
        }
        return array;
    }

    private static JsonNode Scalar(YamlDotNet.RepresentationModel.YamlScalarNode scalar)
    {
        var text = scalar.Value ?? "";
        if (scalar.Style == YamlDotNet.Core.ScalarStyle.SingleQuoted
            || scalar.Style == YamlDotNet.Core.ScalarStyle.DoubleQuoted
            || scalar.Style == YamlDotNet.Core.ScalarStyle.Literal
            || scalar.Style == YamlDotNet.Core.ScalarStyle.Folded)
        {
            return JsonValue.Create(text);
        }
        switch (text)
        {
            case "" or "null" or "Null" or "NULL" or "~":
                return JsonValue.Create<string?>(null)!;
            case "true" or "True" or "TRUE":
                return JsonValue.Create(true);
            case "false" or "False" or "FALSE":
                return JsonValue.Create(false);
        }
        if (long.TryParse(text, out var integer))
        {
            return JsonValue.Create(integer);
        }
        if (double.TryParse(text, CultureInfo.InvariantCulture, out var number))
        {
            return JsonValue.Create(number);
        }
        return JsonValue.Create(text);
    }
}

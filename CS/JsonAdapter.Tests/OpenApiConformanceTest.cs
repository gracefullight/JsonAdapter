using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Json.Schema;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Pins the adapter's real responses to docs/openapi.yaml: the OpenAPI
/// description and the implementation must not drift apart. Every response the
/// adapter actually produces — a plain read, a paged read, a write, a refusal
/// and an upload result — is validated against the response schema the spec
/// declares for its operation. PHP/tests/OpenApiConformanceTest.php is the
/// counterpart.
/// </summary>
public sealed class OpenApiConformanceTest
{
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

    /// <summary>
    /// The spec's 200 response for an operation is a oneOf over its possible
    /// bodies; a real response must match exactly one alternative.
    /// </summary>
    private static void AssertConformsToOperation(string path, string method, JsonObject body)
    {
        var schema = ResolvePointer(
            $"paths/{path.Replace("/", "~1")}/{method}/responses/200/content/application~1json/schema");
        AssertConformsTo(schema, body, $"{method.ToUpperInvariant()} {path} 200 response");
    }

    private static void AssertConformsToSchema(string name, JsonObject body)
    {
        var schema = ResolvePointer($"components/schemas/{name}");
        AssertConformsTo(schema, body, name);
    }

    private static void AssertConformsTo(JsonNode schema, JsonObject body, string what)
    {
        // The extracted schema is evaluated alone, so its #/ refs must be
        // resolved first — the same resolution the PHP suite applies.
        using var instance = JsonDocument.Parse(body.ToJsonString());
        var result = JsonSchema.FromText(ResolveRefs(schema).ToJsonString()).Evaluate(
            instance.RootElement, new EvaluationOptions { OutputFormat = OutputFormat.List });
        var failingNodes = result.Details is null
            ? string.Empty
            : string.Join("\n", result.Details
                .Where(detail => !detail.IsValid)
                .Select(detail => $"- at {detail.InstanceLocation}: schema {detail.EvaluationPath}"));
        Assert.True(
            result.IsValid,
            $"{what} does not conform to docs/openapi.yaml.\n{failingNodes}\nbody: {body.ToJsonString()}");
    }

    /// <summary>
    /// The spec keeps its schemas under #/components/schemas; the validator sees
    /// the extracted schema on its own, so references are resolved in here.
    /// </summary>
    private static JsonNode ResolveRefs(JsonNode node)
    {
        if (node is JsonObject obj)
        {
            if (obj.TryGetPropertyValue("$ref", out var reference)
                && reference is JsonValue value
                && value.TryGetValue<string>(out var pointer)
                && pointer.StartsWith("#/", StringComparison.Ordinal))
            {
                return ResolveRefs(ResolvePointer(pointer[2..]));
            }
            var resolved = new JsonObject();
            foreach (var (key, property) in obj)
            {
                resolved[key] = property is null ? null : ResolveRefs(property.DeepClone());
            }
            return resolved;
        }
        if (node is JsonArray array)
        {
            var resolved = new JsonArray();
            foreach (var item in array)
            {
                resolved.Add(item is null ? null : ResolveRefs(item.DeepClone()));
            }
            return resolved;
        }
        return node.DeepClone()!;
    }

    private static JsonNode ResolvePointer(string pointer)
    {
        JsonNode node = Spec();
        foreach (var raw in pointer.Split('/'))
        {
            var segment = raw.Replace("~1", "/").Replace("~0", "~");
            if (node is JsonObject obj && obj.TryGetPropertyValue(segment, out var next) && next is not null)
            {
                node = next;
                continue;
            }
            Assert.Fail("docs/openapi.yaml has no #/" + pointer + " for the conformance suite");
        }
        return node;
    }

    private static JsonObject Spec()
    {
        var path = FindSpec();
        Assert.True(File.Exists(path), "the conformance suite reads docs/openapi.yaml relative to CS/JsonAdapter.Tests");
        var stream = new YamlDotNet.RepresentationModel.YamlStream();
        using var reader = new StreamReader(path);
        stream.Load(reader);
        return (JsonObject)Convert(stream.Documents[0].RootNode);
    }

    private static string FindSpec()
    {
        var dir = AppContext.BaseDirectory;
        for (var i = 0; i < 8; i++)
        {
            var candidate = Path.Combine(dir, "docs", "openapi.yaml");
            if (File.Exists(candidate))
            {
                return candidate;
            }
            dir = Path.GetDirectoryName(dir)!;
        }
        return Path.Combine(AppContext.BaseDirectory, "docs", "openapi.yaml");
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
                ? scalar.Value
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
                return JsonValue.Create<string?>(null);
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

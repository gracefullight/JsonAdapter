using System.Text.Json.Nodes;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Strict v3 paging (contract B.6) against v3ListUsers: paging only when page
/// is present, integers only, size clamped to the configured max, the default
/// size when size is absent, and the {page,size,total} envelope with no
/// total_pages. The factory config sets DefaultSize 2 and MaxSize 3.
/// </summary>
public sealed class V3PagingTests
{
    [Fact]
    public async Task PagedReadReturnsThePageEnvelope()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "2"), ("size", "2"));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        Assert.Equal(2, data.Count);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["page"]);
        Assert.Equal(2, (int?)page["size"]);
        Assert.Equal(4, (int?)page["total"]);
        Assert.Null(page["total_pages"]);
        Assert.Equal("carol", (string?)((JsonObject)data[0]!)["name"]);
    }

    [Fact]
    public async Task MissingSizeUsesTheConfiguredDefault()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"), ("page", "1"));

        Assert.Equal(200, status);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["size"]);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task SizeAboveTheMaxIsClamped()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "50"));

        Assert.Equal(200, status);
        Assert.Equal(3, (int?)((JsonObject)body["page"]!)["size"]);
        Assert.Equal(3, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task SizeWithoutPageIsIgnored()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.NotNull(body["data"]);
        Assert.Null(body["page"]);
        Assert.Equal(4, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task PageBeyondTheLastReturnsNoRowsButTheTotal()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "9"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.Empty((JsonArray)body["data"]!);
        Assert.Equal(4, (int?)((JsonObject)body["page"]!)["total"]);
    }

    [Fact]
    public async Task NonIntegerPageAndSizeAreA400Problem()
    {
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "one", "1.5", "" })
        {
            using var page = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", value)));
            await V3Http.AssertProblemAsync(page, 400, "bad_request");

            using var size = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", value)));
            await V3Http.AssertProblemAsync(size, 400, "bad_request");
        }
    }

    [Fact]
    public async Task PageOrSizeBelowOneIsA400Problem()
    {
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "0", "-1" })
        {
            using var page = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", value)));
            await V3Http.AssertProblemAsync(page, 400, "bad_request");

            using var size = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", value)));
            await V3Http.AssertProblemAsync(size, 400, "bad_request");
        }
    }

    [Fact]
    public async Task PagedReadHonorsFiltersAndCountsTheFilteredSet()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "2"),
            ("filter", """[{"column":"age","op":"gte","value":30}]"""));

        Assert.Equal(200, status);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(3, (int?)page["total"]);
    }
}

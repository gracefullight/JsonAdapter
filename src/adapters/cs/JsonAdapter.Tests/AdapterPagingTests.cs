using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Paging is driven only by ja_paging: an object carries page and size,
/// true/"true"/1 mean page 1 at the default size, anything falsy means no
/// paging, and both values are capped by the configuration.
/// </summary>
public sealed class AdapterPagingTests
{
    [Fact]
    public async Task NoPagingWithoutJaPaging()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(4, AdapterTests.Count(body));
        Assert.False(body.ContainsKey("page"));
    }

    [Fact]
    public async Task JaPagingTrueUsesPageOneAndTheDefaultSize()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"), ("ja_paging", "true"));
        Assert.Equal(200, status);
        Assert.Equal(2, AdapterTests.Count(body));
        var page = Page(body);
        Assert.Equal(1, page["page"]!.GetValue<int>());
        Assert.Equal(2, page["size"]!.GetValue<int>());
        Assert.Equal(4, page["total"]!.GetValue<int>());
        Assert.Equal(2, page["total_pages"]!.GetValue<int>());
    }

    [Fact]
    public async Task JaPagingOneEnablesPagingAtTheDefaults()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"), ("ja_paging", "1"));
        Assert.Equal(2, AdapterTests.Count(body));
        Assert.Equal(1, Page(body)["page"]!.GetValue<int>());
    }

    [Fact]
    public async Task FalsyJaPagingMeansNoPaging()
    {
        using var harness = new AdapterHarness();
        foreach (var value in (string[])["false", "0", ""])
        {
            var (_, body) = await TestHttp.GetAsync(harness.Client,
                ("ja_type", "getDBFunc"), ("ja_name", "listUsers"), ("ja_paging", value));
            Assert.Equal(1, body["code"]!.GetValue<int>());
            Assert.Equal(4, AdapterTests.Count(body));
            Assert.False(body.ContainsKey("page"));
        }
    }

    [Fact]
    public async Task JaPagingObjectServesTheSecondPage()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging[page]", "2"), ("ja_paging[size]", "2"));
        Assert.Equal(200, status);
        Assert.Equal(2, AdapterTests.Count(body));
        var page = Page(body);
        Assert.Equal(2, page["page"]!.GetValue<int>());
        Assert.Equal(2, page["size"]!.GetValue<int>());
        Assert.Equal(4, page["total"]!.GetValue<int>());
        Assert.Equal(2, page["total_pages"]!.GetValue<int>());
    }

    [Fact]
    public async Task ThePageSizeIsCappedByTheConfiguration()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging[page]", "1"), ("ja_paging[size]", "100"));
        var page = Page(body);
        Assert.Equal(3, page["size"]!.GetValue<int>());
        Assert.Equal(3, AdapterTests.Count(body));
        Assert.Equal(2, page["total_pages"]!.GetValue<int>());
    }

    [Fact]
    public async Task ThePageNumberIsCappedAtTenThousand()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging[page]", "20000"), ("ja_paging[size]", "1"));
        var page = Page(body);
        Assert.Equal(10000, page["page"]!.GetValue<int>());
        Assert.Equal(4, page["total"]!.GetValue<int>());
        Assert.Empty(AdapterTests.Names(body));
    }

    [Fact]
    public async Task InvalidPageAndSizeFallBackToTheDefaults()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging[page]", "abc"), ("ja_paging[size]", "1;DROP TABLE users"));
        var page = Page(body);
        Assert.Equal(1, page["page"]!.GetValue<int>());
        Assert.Equal(2, page["size"]!.GetValue<int>());
        Assert.Equal(2, AdapterTests.Count(body));
    }

    [Fact]
    public async Task JaPageAndJaSizeAreNotRead()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_paging", "true"), ("ja_page", "3"), ("ja_size", "100"));
        var page = Page(body);
        Assert.Equal(1, page["page"]!.GetValue<int>());
        Assert.Equal(2, page["size"]!.GetValue<int>());
    }

    [Fact]
    public async Task TheCountReflectsTheSameFiltersAsThePage()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "age"), ("ja_filter[0][sign]", "gt"), ("ja_filter[0][value]", "25"),
            ("ja_paging[page]", "1"), ("ja_paging[size]", "2"));
        var page = Page(body);
        Assert.Equal(3, page["total"]!.GetValue<int>());
        Assert.Equal(2, page["total_pages"]!.GetValue<int>());
        Assert.Equal(2, AdapterTests.Count(body));
    }

    [Fact]
    public async Task PagingLeavesTheQueryParametersBoundInOrder()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBCust"), ("ja_name", "customReport"), ("ja_param[]", "25"),
            ("ja_paging[page]", "1"), ("ja_paging[size]", "2"));
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(2, AdapterTests.Count(body));
        Assert.Equal(3, Page(body)["total"]!.GetValue<int>());
    }

    [Fact]
    public async Task AWriteIsNeverPagedEvenWhenJaPagingIsPresent()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "insertUser",
            ["ja_param"] = new JsonArray("eve", 99),
            ["ja_paging"] = new JsonObject { ["page"] = 1, ["size"] = 2 },
        };
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(1, ((JsonObject)body["data"]!)["affected"]!.GetValue<int>());
        Assert.False(body.ContainsKey("page"));
    }

    private static JsonObject Page(JsonObject body) => (JsonObject)body["page"]!;
}

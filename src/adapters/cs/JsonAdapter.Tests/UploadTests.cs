using System.Text;
using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Upload policy: everything about a file is decided server-side — the folder
/// and type maps, the size, the extension, the content-detected media type and
/// the generated name. The client's declared content type and size are ignored.
/// src/adapters/php/tests/UploadTest.php is the counterpart.
/// </summary>
public sealed class UploadTests
{
    [Fact]
    public async Task AcceptedUploadIsStoredUnderAGeneratedName()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadAsync("holiday.png", PngBuilder.Build(1, 1),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        var data = (JsonObject)body["data"]!;
        var name = data["file"]!.GetValue<string>();
        Assert.Matches("^[0-9a-f]{16}\\.png$", name);
        Assert.Equal("doc", data["folder"]!.GetValue<string>());
        Assert.Equal(PngBuilder.Build(1, 1).Length, data["size"]!.GetValue<long>());
        Assert.Equal("/storage/doc/" + name, data["url"]!.GetValue<string>());
        Assert.True(File.Exists(Path.Combine(harness.UploadDir, name)));
    }

    [Fact]
    public async Task UploadWithoutAuthHookIsRefused()
    {
        using var harness = new UploadHarness(configureServices: _ => { });
        var (status, body) = await harness.UploadAsync("holiday.png", PngBuilder.Build(1, 1),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task UploadDeniedByTheAuthHookIsRefused()
    {
        using var harness = new UploadHarness(services => services.AddSingleton<IJsonAdapterAuth, DenyAllAuth>());
        var (_, body) = await harness.UploadAsync("holiday.png", PngBuilder.Build(1, 1),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task BadExtensionIsRefused()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadAsync("shell.php", "<?php echo 1;"u8.ToArray(),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task SpoofedContentTypeIsRefusedByContentDetection()
    {
        using var harness = new UploadHarness();
        // A repeated PNG magic prefix with a .png name: not a PNG, and the
        // declared multipart content type is application/octet-stream anyway.
        var fake = new byte[40];
        for (var i = 0; i < 10; i++)
        {
            fake[4 * i] = 0x89;
            fake[4 * i + 1] = 0x50;
            fake[4 * i + 2] = 0x4E;
            fake[4 * i + 3] = 0x47;
        }
        var (_, body) = await harness.UploadAsync("holiday.png", fake, ("folder", "doc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task TextContentBehindAnImageNameIsRefused()
    {
        using var harness = new UploadHarness();
        var (_, body) = await harness.UploadAsync("notes.png", Encoding.UTF8.GetBytes("hello world"),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task UnknownFolderIsRefused()
    {
        using var harness = new UploadHarness();
        var (_, body) = await harness.UploadAsync("holiday.png", PngBuilder.Build(1, 1),
            ("folder", "../../etc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task OversizeFileIsRefused()
    {
        using var harness = new UploadHarness();
        var (_, body) = await harness.UploadAsync("big.txt", Encoding.UTF8.GetBytes(new string('A', 200)),
            ("folder", "doc"), ("type", "document"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task OversizeImageDimensionsAreRefused()
    {
        using var harness = new UploadHarness(extraConfig: new Dictionary<string, string?>
        {
            ["JsonAdapter:Uploads:Types:image:MaxWidth"] = "1",
            ["JsonAdapter:Uploads:Types:image:MaxHeight"] = "1",
        });
        var (_, body) = await harness.UploadAsync("wide.png", PngBuilder.Build(2, 2),
            ("folder", "doc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task UnknownTypeIsRefused()
    {
        using var harness = new UploadHarness();
        var (_, body) = await harness.UploadAsync("holiday.exe", PngBuilder.Build(1, 1),
            ("folder", "doc"), ("type", "executable"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task MissingTypeFallsBackToTheDefaultType()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadAsync("notes.txt", "hello\n"u8.ToArray(), ("folder", "doc"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Matches("^[0-9a-f]{16}\\.txt$", ((JsonObject)body["data"]!)["file"]!.GetValue<string>());
    }

    [Fact]
    public async Task MissingFileFieldIsRefused()
    {
        using var harness = new UploadHarness();
        var (_, body) = await harness.UploadAsync(null, null, ("folder", "doc"), ("type", "image"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("upload refused", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task GetIsNotAcceptedByTheUploadEndpoint()
    {
        using var harness = new UploadHarness();
        using var request = new HttpRequestMessage(HttpMethod.Get, "/upload");
        request.Headers.Add("X-JA-Version", "2");
        using var response = await harness.Client.SendAsync(request);
        Assert.Equal(405, (int)response.StatusCode);
        var (_, body) = await TestHttp.ReadAsync(response);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("method not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task UploadErrorBodyCarriesOnlyCodeAndMessage()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadAsync(null, null, ("folder", "doc"));
        Assert.Equal(200, status);
        Assert.Equal(new List<string> { "code", "message" }, body.AsObject().Select(pair => pair.Key));
        Assert.NotEmpty(body["message"]!.GetValue<string>());
    }
}

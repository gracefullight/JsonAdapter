using JsonAdapter;

namespace JsonAdapter.Tests;

/// <summary>Auth hook that allows everything and records the context it last saw.</summary>
public sealed class AllowAllAuth : IJsonAdapterAuth
{
    public JsonAdapterAuthContext? LastContext { get; private set; }

    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        LastContext = context;
        return Task.FromResult(true);
    }
}

/// <summary>Auth hook that refuses everything.</summary>
public sealed class DenyAllAuth : IJsonAdapterAuth
{
    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        return Task.FromResult(false);
    }
}

/// <summary>
/// v3 hook returning a configured three-value result and recording the last
/// v3 context. AuthorizeAsync is never called by v3 paths; it exists so the
/// default mapping can be tested on other hooks.
/// </summary>
public sealed class V3ResultAuth : IJsonAdapterAuth
{
    public JsonAdapterAuthResult Result { get; set; } = JsonAdapterAuthResult.Allow;

    public JsonAdapterAuthContext? LastContext { get; private set; }

    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        LastContext = context;
        return Task.FromResult(Result == JsonAdapterAuthResult.Allow);
    }

    public Task<JsonAdapterAuthResult> AuthorizeV3Async(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        LastContext = context;
        return Task.FromResult(Result);
    }
}

/// <summary>Auth hook whose AuthorizeAsync throws; v2 maps it to 500, v3 to 403.</summary>
public sealed class ThrowingAuth : IJsonAdapterAuth
{
    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        throw new InvalidOperationException("hook exploded");
    }
}

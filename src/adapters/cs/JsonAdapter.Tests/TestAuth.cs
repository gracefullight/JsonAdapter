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
/// v3 hook that denies one named query and allows everything else, so a batch
/// step denial can be exercised against an otherwise-allowed batch. The v2
/// boolean form denies the same name.
/// </summary>
public sealed class DenyNamedAuth(string deniedName) : IJsonAdapterAuth
{
    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
        => Task.FromResult(context.Name != deniedName);

    public Task<JsonAdapterAuthResult> AuthorizeV3Async(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
        => Task.FromResult(context.Name == deniedName ? JsonAdapterAuthResult.Deny : JsonAdapterAuthResult.Allow);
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

/// <summary>
/// v3 hook that allows and supplies server parameters; its AuthorizeAsync
/// (v2) stays a plain allow, so old-style boolean hooks keep working.
/// </summary>
public sealed class ServerParamsAuth : IJsonAdapterAuth
{
    public Dictionary<string, object?> Params { get; set; } = [];

    public JsonAdapterAuthContext? LastContext { get; private set; }

    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        LastContext = context;
        return Task.FromResult(true);
    }

    public Task<JsonAdapterAuthOutcome> AuthorizeV3OutcomeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        LastContext = context;
        return Task.FromResult(new JsonAdapterAuthOutcome
        {
            Result = JsonAdapterAuthResult.Allow,
            ServerParams = Params,
        });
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

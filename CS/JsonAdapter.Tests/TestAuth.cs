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

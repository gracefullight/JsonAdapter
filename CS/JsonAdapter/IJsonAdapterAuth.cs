namespace JsonAdapter;

/// <summary>
/// The authentication hook the integrating site implements (session check,
/// same-origin or token check). It runs for every query request — reads
/// included — and every upload, and returns true to allow the request.
/// While no implementation is registered the adapter refuses every write
/// and every upload; reads still run, unauthenticated.
/// </summary>
public interface IJsonAdapterAuth
{
    Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default);
}

/// <summary>
/// The request context the hook receives. Http carries the request headers
/// (Origin, Referer) and everything else the site's check needs. Neither the
/// x-ja-callfrom header nor any other client claim is trustworthy alone.
/// </summary>
public sealed class JsonAdapterAuthContext
{
    public required string Method { get; init; }

    /// <summary>True for setDBFunc on POST/PUT/DELETE and for every upload.</summary>
    public required bool IsWrite { get; init; }

    public required HttpContext Http { get; init; }
}

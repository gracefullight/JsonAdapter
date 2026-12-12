namespace JsonAdapter;

/// <summary>
/// The v3 auth-hook outcome with server parameters (contract B.4/B.8): Result
/// carries the three-value decision, ServerParams the scalar values the adapter
/// binds to the query's declared server parameters (empty by default). Hooks may
/// keep returning the bare <see cref="JsonAdapterAuthResult"/> enum, which
/// supplies nothing; old-style boolean hooks are unchanged.
/// </summary>
public sealed class JsonAdapterAuthOutcome
{
    /// <summary>Allow runs (binding ServerParams); Deny answers 403; Unauthenticated answers 401.</summary>
    public required JsonAdapterAuthResult Result { get; init; }

    /// <summary>Scalar values keyed by server parameter name; ignored unless the query declares them.</summary>
    public IReadOnlyDictionary<string, object?> ServerParams { get; init; } = new Dictionary<string, object?>();

    public static implicit operator JsonAdapterAuthOutcome(JsonAdapterAuthResult result) =>
        new() { Result = result };
}

/// <summary>
/// The three v3 auth-hook outcomes of contract B.8; the .NET form is this
/// enum (the contract equally allows a nullable boolean). Allow proceeds,
/// Deny answers 403 forbidden, Unauthenticated answers 401 unauthenticated.
/// </summary>
public enum JsonAdapterAuthResult
{
    /// <summary>The request proceeds.</summary>
    Allow,

    /// <summary>The request is refused with 403 forbidden.</summary>
    Deny,

    /// <summary>The request is refused with 401 unauthenticated.</summary>
    Unauthenticated,
}

/// <summary>
/// The authentication hook the integrating site implements (session check,
/// same-origin or token check). It runs for every query request — reads
/// included — and every upload. The v2 contract returns true to allow the
/// request; v3 requests (X-JA-Version: 3) call AuthorizeV3Async, whose
/// three-value result decides between running, 403 and 401. While no
/// implementation is registered the adapter refuses every write and every
/// upload; reads still run, unauthenticated.
/// </summary>
public interface IJsonAdapterAuth
{
    Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default);

    /// <summary>
    /// The v3 hook: Allow lets the request proceed, Deny refuses it with 403
    /// forbidden, Unauthenticated refuses it with 401 unauthenticated. The
    /// default maps the v2 boolean result — true is Allow, false is Deny (a
    /// boolean cannot say "no identity"); implementations that separate 401
    /// from 403 override this method. A throwing hook is a 403 either way.
    /// Override <see cref="AuthorizeV3OutcomeAsync"/> to also supply server
    /// parameter values on Allow (contract B.4).
    /// </summary>
    async Task<JsonAdapterAuthResult> AuthorizeV3Async(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
        => await AuthorizeAsync(context, cancellationToken) ? JsonAdapterAuthResult.Allow : JsonAdapterAuthResult.Deny;

    /// <summary>
    /// The v3 outcome, including server parameter values. The default wraps
    /// <see cref="AuthorizeV3Async"/> (and so the v2 boolean below it) and
    /// supplies nothing, so existing hooks keep working unchanged. Override
    /// this method to bind values to a query's declared server parameters:
    /// return an Allow outcome whose ServerParams holds the scalars keyed by
    /// parameter name. (Overriding only <see cref="AuthorizeV3Async"/> keeps
    /// working and supplies nothing.)
    /// </summary>
    async Task<JsonAdapterAuthOutcome> AuthorizeV3OutcomeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
        => new() { Result = await AuthorizeV3Async(context, cancellationToken) };
}

/// <summary>
/// The request context the hook receives. Http carries the request headers
/// (Origin, Referer) and everything else the site's check needs. Neither the
/// x-ja-callfrom header nor any other client claim is trustworthy alone.
/// </summary>
public sealed class JsonAdapterAuthContext
{
    public required string Method { get; init; }

    /// <summary>True for setDBFunc on POST/PUT/DELETE, for a v3 write query and for every upload.</summary>
    public required bool IsWrite { get; init; }

    public required HttpContext Http { get; init; }

    /// <summary>v3 only: read, write or upload; null on v2 calls, whose hook contract is unchanged.</summary>
    public string? Operation { get; init; }

    /// <summary>v3 only: the query name for read and write; null for uploads and v2 calls.</summary>
    public string? Name { get; init; }

    /// <summary>
    /// v3 only (contract B.8): the request id of this request — the valid
    /// client-supplied X-Request-Id header value, or the generated one the
    /// response carries. Null on v2 calls.
    /// </summary>
    public string? RequestId { get; init; }
}

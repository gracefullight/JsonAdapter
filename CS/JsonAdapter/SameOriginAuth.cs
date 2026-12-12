using Microsoft.Extensions.Options;

namespace JsonAdapter;

/// <summary>
/// Example IJsonAdapterAuth: replace the session comment with the site's
/// real check. On writes it compares the exact request origin — the Origin
/// header, or the scheme + host + port parsed from Referer — against the
/// JsonAdapter:Auth:AllowedOrigins list, and refuses when neither header is
/// present. Exact equality only: a prefix or substring check would let
/// https://your-site.example.evil.com through.
/// </summary>
public sealed class SameOriginAuth(IOptionsMonitor<JsonAdapterOptions> options) : IJsonAdapterAuth
{
    public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
    {
        // Replace with the real session check of the integrating site.
        // This example reads no session state, so it holds no session lock
        // (unlike a PHP session_start() left open, which serializes the
        // user's parallel requests); keep any session read read-only.
        if (!context.IsWrite)
        {
            return Task.FromResult(true);
        }

        var headers = context.Http.Request.Headers;
        var origin = CanonicalOrigin(headers.Origin.ToString());
        if (origin.Length == 0)
        {
            origin = CanonicalOrigin(headers.Referer.ToString());
        }
        if (origin.Length == 0)
        {
            return Task.FromResult(false);
        }

        var allowed = options.CurrentValue.Auth.AllowedOrigins.Any(candidate => IsSameOrigin(origin, candidate));
        return Task.FromResult(allowed);
    }

    /// <summary>
    /// Reduces a URL or origin to scheme + host + port; default ports are
    /// dropped so https://site and https://site:443 compare equal. Anything
    /// that is not an absolute http(s) value (an opaque "null" origin, for
    /// example) reduces to nothing and is refused.
    /// </summary>
    public static string CanonicalOrigin(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https"))
        {
            return "";
        }
        return uri.IsDefaultPort ? $"{uri.Scheme}://{uri.Host}" : $"{uri.Scheme}://{uri.Host}:{uri.Port}";
    }

    private static bool IsSameOrigin(string origin, string allowed)
    {
        var allowedOrigin = CanonicalOrigin(allowed);
        return allowedOrigin.Length > 0 && string.Equals(origin, allowedOrigin, StringComparison.OrdinalIgnoreCase);
    }
}

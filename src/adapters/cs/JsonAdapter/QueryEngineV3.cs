using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace JsonAdapter;

/// <summary>
/// The v3 query engine (JsonAdapter 3.0, docs/backend-contract.md Part B).
/// X-JA-Version: 3 selects it; the operation comes from the query
/// configuration — kind read runs on GET, kind write on POST — and the client
/// never sends a host, a type or SQL. Parameters bind by name, filters use
/// the canonical operators, paging is strict, and every failure answers with
/// RFC 9457 problem details. Requests without the version header keep the
/// QueryEngine (v2) rules.
/// </summary>
public sealed partial class QueryEngineV3(JsonAdapterOptions config, IJsonAdapterAuth? auth, JaLogger logger)
{
    /// <summary>The only v3 filter operators, mapped to fixed SQL. Canonical lowercase names; anything else is refused.</summary>
    private static readonly Dictionary<string, string> FilterOperators = new(StringComparer.Ordinal)
    {
        ["eq"] = "=",
        ["ne"] = "<>",
        ["lt"] = "<",
        ["lte"] = "<=",
        ["gt"] = ">",
        ["gte"] = ">=",
        ["like"] = "LIKE",
        ["in"] = "IN",
        ["notin"] = "NOT IN",
        ["between"] = "BETWEEN",
    };

    // The column identifier pattern lives in V3ConfigCheck (the configuration
    // check shares it, so the request path and the check cannot drift).
    private static bool ColumnValid(string column) => V3ConfigCheck.ColumnValid(column);

    /// <summary>
    /// The :name tokens of the configured SQL. A double colon is a cast, not
    /// a parameter; the allowlisted SQL is server-authored, so colons inside
    /// string literals stay out of scope. V3ConfigCheck.SqlPlaceholders is
    /// the same scan for the configuration check.
    /// </summary>
    [GeneratedRegex(@"(?<!:):[A-Za-z_][A-Za-z0-9_]*")]
    private static partial Regex NamedParameterPattern();

    /// <summary>The page number never exceeds this even when the client asks for more (contract B.6, the v2 bound).</summary>
    public const int MaxPage = 10000;

    /// <summary>
    /// A valid Idempotency-Key (contract B.2.4): 1 to 128 visible ASCII
    /// characters. Anything else is 400 bad_request before anything runs.
    /// </summary>
    [GeneratedRegex(@"^[!-~]{1,128}$")]
    private static partial Regex IdempotencyKeyPattern();

    // The idempotency table identifier pattern lives in V3ConfigCheck too
    // (IdempotencyTableValid); the check and the request path share it.

    public async Task<JaV3Response> HandleAsync(HttpContext http, string method, CancellationToken cancellationToken)
    {
        var ip = http.Connection.RemoteIpAddress?.ToString();
        // The request id (contract B.8) is resolved once, before anything
        // runs: a valid client id is echoed, anything else generates a
        // fresh one. It rides the response header, every log line and the
        // auth hook context below.
        var requestId = JaRequestId.ResolveFor(http);
        try
        {
            var response = await RunAsync(http, method, cancellationToken, requestId);
            return responseRequestId(response, requestId);
        }
        catch (JaError e)
        {
            var (status, code) = JaProblem.OfError(e);
            logger.Event(config, ip, "query refused: " + code, e.LogDetail, requestId);
            return new JaV3Response(status, JaProblem.Body(status, code, e.LogDetail, config.Debug, e.Step), IsProblem: true) { RequestId = requestId };
        }
        catch (Exception e)
        {
            var detail = e.GetType().Name + ": " + e.Message;
            logger.Event(config, ip, "query failed", detail, requestId);
            return new JaV3Response(500, JaProblem.Body(500, "server_error", detail, config.Debug), IsProblem: true) { RequestId = requestId };
        }
    }

    private static JaV3Response responseRequestId(JaV3Response response, string requestId) =>
        response.RequestId is null ? response with { RequestId = requestId } : response;

    private async Task<JaV3Response> RunAsync(HttpContext http, string method, CancellationToken cancellationToken, string requestId)
    {
        if (method is not ("GET" or "POST"))
        {
            throw new JaError("wrong method", $"method {method}", 405, "wrong_method");
        }

        // Body reads (contract B.2.5/B.2.6) are classified before the
        // idempotency-key gate below: reads ignore the header entirely (even
        // a malformed one), exactly like a GET read. A malformed key is
        // captured here and refused below only when the body turns out to be
        // a write, preserving the write path's historical precedence (the
        // 400 still precedes the content-type and body checks). The body is
        // read once here and reused by the write path; the JSON
        // content-type gate applies to reads like any POST.
        string? malformedKey = null;
        string? idempotencyKey = null;
        if (method == "POST" && http.Request.Headers.TryGetValue("Idempotency-Key", out var keyValues))
        {
            idempotencyKey = keyValues.ToString();
            if (!IdempotencyKeyPattern().IsMatch(idempotencyKey))
            {
                malformedKey = idempotencyKey;
            }
        }
        Dictionary<string, object?>? parsedPostBody = null;
        if (method == "POST")
        {
            using var reader = new StreamReader(http.Request.Body);
            var rawBody = await reader.ReadToEndAsync(cancellationToken);
            parsedPostBody = RequestPayload.TryParseJsonObject(rawBody);
            if (parsedPostBody is not null && (parsedPostBody.ContainsKey("read") || parsedPostBody.ContainsKey("reads")))
            {
                if (!Microsoft.Net.Http.Headers.MediaTypeHeaderValue.TryParse(http.Request.ContentType, out var mediaType)
                    || !mediaType.MediaType.Equals("application/json", StringComparison.OrdinalIgnoreCase))
                {
                    throw new JaError("unsupported type", $"content type {http.Request.ContentType} is not JSON", 415, "unsupported_type");
                }
                var shapes = 0;
                foreach (var shape in new[] { "read", "reads", "batch", "name" })
                {
                    if (parsedPostBody.ContainsKey(shape))
                    {
                        shapes++;
                    }
                }
                if (shapes != 1)
                {
                    throw new JaError("bad request", "a body must carry exactly one of read, reads, batch, or name", 400, "bad_request");
                }
                if (parsedPostBody.ContainsKey("uploads"))
                {
                    throw new JaError("bad request", "uploads applies to writes only", 400, "bad_request");
                }
                if (parsedPostBody.ContainsKey("read"))
                {
                    return await RunBodyReadAsync(http, parsedPostBody["read"], cancellationToken, requestId);
                }
                return await RunBatchReadsAsync(http, parsedPostBody["reads"], cancellationToken, requestId);
            }
        }

        // Idempotency keys (contract B.2.4) apply to writes and batches only;
        // reads ignore the header entirely. A malformed key captured above is
        // refused here, before anything runs — for writes only, since body
        // reads returned above and GET reads never carry the gate.
        if (malformedKey is not null)
        {
            throw new JaError("bad request", "Idempotency-Key must be 1 to 128 visible ASCII characters", 400, "bad_request");
        }

        string name;
        List<string>? uploadsClaim = null;
        Dictionary<string, object?> requestParams = [];
        List<object?>? rawFilters = null;
        string? pageText = null;
        string? sizeText = null;
        string? totalText = null;
        string? afterText = null;
        var hasAfter = false;

        if (method == "GET")
        {
            var query = http.Request.Query;
            if (!query.ContainsKey("name"))
            {
                throw new JaError("bad request", "name is missing", 400, "bad_request");
            }
            name = query["name"].ToString();
            if (query.ContainsKey("params") && query["params"].ToString() is { Length: > 0 } paramsText)
            {
                requestParams = RequestPayload.TryParseJsonObject(paramsText)
                    ?? throw new JaError("bad request", "params is not a JSON object", 400, "bad_request");
            }
            if (query.ContainsKey("filter") && query["filter"].ToString() is { Length: > 0 } filterText)
            {
                rawFilters = RequestPayload.TryParseJsonArray(filterText)
                    ?? throw new JaError("bad request", "filter is not a JSON array", 400, "bad_request");
            }
            if (query.ContainsKey("page"))
            {
                pageText = query["page"].ToString();
            }
            if (query.ContainsKey("size"))
            {
                sizeText = query["size"].ToString();
            }
            if (query.ContainsKey("total"))
            {
                totalText = query["total"].ToString();
            }
            if (query.ContainsKey("after"))
            {
                // Keyset paging is selected by the presence of `after`
                // (contract B.6): empty is the first page.
                hasAfter = true;
                afterText = query["after"].ToString();
            }
        }
        else
        {
            if (!Microsoft.Net.Http.Headers.MediaTypeHeaderValue.TryParse(http.Request.ContentType, out var mediaType)
                || !mediaType.MediaType.Equals("application/json", StringComparison.OrdinalIgnoreCase))
            {
                throw new JaError("unsupported type", $"content type {http.Request.ContentType} is not JSON", 415, "unsupported_type");
            }
            // The body was already read once above to classify the read
            // shapes; a malformed body is refused here, exactly as before.
            var body = parsedPostBody
                ?? throw new JaError("bad request", "request body is not a JSON object", 400, "bad_request");
            // Upload claiming (contract B.9): the shape is checked before
            // auth, like the rest of the body; anything but null/absent means
            // the caller asked to claim files. Table resolution happens once
            // the write's connection is known, below and in the batch path.
            if (body.TryGetValue("uploads", out var uploadsValue))
            {
                uploadsClaim = ParseUploadsClaim(uploadsValue);
            }
            if (body.ContainsKey("batch"))
            {
                // Batch write (contract B.2.3): dispatched before the single-write
                // shape below, which keeps its existing rules unchanged.
                if (body.ContainsKey("name") || body.ContainsKey("params"))
                {
                    throw new JaError("bad request", "a batch body must not also carry name or params", 400, "bad_request");
                }
                foreach (var key in body.Keys)
                {
                    if (key is not ("batch" or "uploads"))
                    {
                        throw new JaError("bad request", $"unexpected body field {key}", 400, "bad_request");
                    }
                }
                return await RunBatchAsync(http, method, body["batch"], idempotencyKey, uploadsClaim, cancellationToken, requestId);
            }
            foreach (var key in body.Keys)
            {
                if (key is not ("name" or "params" or "uploads"))
                {
                    throw new JaError("bad request", $"unexpected body field {key}", 400, "bad_request");
                }
            }
            if (!body.TryGetValue("name", out var nameValue))
            {
                throw new JaError("bad request", "name is missing", 400, "bad_request");
            }
            if (nameValue is not string nameText)
            {
                throw new JaError("bad request", "name is not a string", 400, "bad_request");
            }
            name = nameText;
            if (body.TryGetValue("params", out var paramsValue))
            {
                requestParams = paramsValue as Dictionary<string, object?>
                    ?? throw new JaError("bad request", "params is not an object", 400, "bad_request");
            }
        }

        return await ExecuteSingleAsync(http, method, name, requestParams, rawFilters, pageText, sizeText, totalText, idempotencyKey, cancellationToken, requestId, null, false, hasAfter, afterText, uploadsClaim);
    }

    /// <summary>
    /// The shared tail of one GET read / POST write (and, through the same
    /// kind/auth/validation helpers, one body read): resolve the query, run
    /// the auth hook, validate parameters and filters, then execute — with
    /// the keyed-write path (contract B.2.4) for writes. Paging arrives as
    /// the GET texts, or nulls plus the pre-parsed native values of a body
    /// read.
    /// </summary>
    private async Task<JaV3Response> ExecuteSingleAsync(
        HttpContext http, string method, string name,
        Dictionary<string, object?> requestParams, List<object?>? rawFilters,
        string? pageText, string? sizeText, string? totalText,
        string? idempotencyKey, CancellationToken cancellationToken, string requestId,
        Func<(Dictionary<string, object?> Params, List<object?>? Filters, bool Paged, long? Page, long? Size, bool? WantTotal, bool HasAfter, string? After, bool HasTotal)>? deferredParse = null,
        bool isBodyRead = false,
        bool hasAfter = false,
        string? afterText = null,
        List<string>? uploadsClaim = null)
    {

        if (name.Length == 0 || !config.V3.Queries.TryGetValue(name, out var queryDef))
        {
            throw new JaError("unknown query", $"query name {name}", 404, "unknown_query");
        }

        // A name declared both inline and in the shared manifest is a
        // configuration problem (contract B.3.2): 500, never a guess.
        if (config.V3.IsManifestDuplicate(name))
        {
            throw new JaError("server error", $"query {name} is declared both inline and in the query manifest", 500, "server_error");
        }

        var kind = queryDef.Kind;
        if (kind is not ("read" or "write"))
        {
            throw new JaError("server error", $"query {name} declares no valid kind", 500, "server_error");
        }
        // A body read legitimately arrives over POST (contract B.2.5) — but
        // only for a read query: naming a write query in `read` is 405, the
        // way a write called with GET is refused, never a write execution.
        // Every other method/kind pairing keeps its existing rule, including
        // a read query sent as a single write, which stays 405.
        var expectedMethod = kind == "read" && !isBodyRead ? "GET" : "POST";
        if (method != expectedMethod || (isBodyRead && kind != "read"))
        {
            throw new JaError("wrong method", $"{kind} query {name} called with {method}", 405, "wrong_method");
        }

        // Auth runs before connection and parameter work so refusals leak
        // nothing (contract B.8). The batch path authorizes every step through
        // the same helper.
        var serverParams = await AuthorizeAsync(http, method, kind, name, cancellationToken, requestId);

        // A body read's shape/type validation runs after the hook decides,
        // exactly like a GET read's parameter validation (contract B.8): a
        // denied caller learns nothing about the values it sent.
        long? pageValue = null;
        long? sizeValue = null;
        bool? wantTotalValue = null;
        var bodyPaged = false;
        var bodyHasTotal = false;
        if (deferredParse is not null)
        {
            var parsed = deferredParse();
            requestParams = parsed.Params;
            rawFilters = parsed.Filters;
            bodyPaged = parsed.Paged;
            pageValue = parsed.Page;
            sizeValue = parsed.Size;
            wantTotalValue = parsed.WantTotal;
            hasAfter = parsed.HasAfter;
            afterText = parsed.After;
            bodyHasTotal = parsed.HasTotal;
        }

        // Keyset paging (contract B.6) is selected by the presence of
        // `after`; it never mixes with page paging or a total, and it needs
        // a declared keyset. The refusals run before parameter validation,
        // like every other read refusal (after the hook decided).
        var keysetActive = kind == "read" && hasAfter;
        if (keysetActive)
        {
            if (pageText is not null || bodyPaged)
            {
                throw new JaError("bad request", "after cannot be combined with page", 400, "bad_request");
            }
            if (totalText is not null || bodyHasTotal)
            {
                throw new JaError("bad request", "after cannot be combined with total", 400, "bad_request");
            }
            if (queryDef.Keyset is null)
            {
                throw new JaError("bad request", $"query {name} does not declare a keyset", 400, "bad_request");
            }
        }

        if (!config.V3.Connections.TryGetValue(queryDef.Connection, out var connectionOptions))
        {
            throw new JaError("server error", $"query {name} names no configured connection", 500, "server_error");
        }
        await using var connection = JaDatabase.OpenConnection(connectionOptions.Provider, connectionOptions.ConnectionString);
        var timeoutSeconds = EffectiveTimeout(queryDef);

        var sql = queryDef.Sql;
        var fragment = "1 = 1";
        var validated = ValidateParameters(name, queryDef, requestParams, serverParams);
        var bindings = validated.Bindings;
        var arrayValues = validated.ArrayValues;
        if (V3ConfigCheck.CountMarkers(sql) > 1)
        {
            throw new JaError("server error", $"query {name} has more than one {{filters}} marker", 500, "server_error");
        }
        if (kind == "write" && sql.Contains("{filters}", StringComparison.Ordinal))
        {
            // Writes take no client filters, so the marker could never be
            // filled; it would reach the database as literal text.
            throw new JaError("server error", $"write query {name} must not contain a {{filters}} marker", 500, "server_error");
        }
        if (kind == "read" && rawFilters is { Count: > 0 })
        {
            if (queryDef.Filters is not { Count: > 0 } allowed || !sql.Contains("{filters}", StringComparison.Ordinal))
            {
                // Refusing beats dropping a condition: without its WHERE a
                // read would silently widen.
                throw new JaError("bad request", $"query {name} does not accept filters", 400, "bad_request");
            }
            // A declared name colliding with a filter binding this branch
            // generates would be overwritten silently when the filter
            // bindings merge; refuse it as the configuration error it is.
            // This stays the ja_f guard the branch always had, narrowed to
            // the real generated shapes (V3ConfigCheck.FilterParamNameReserved);
            // ja_limit/ja_offset/ja_a… names are left to the configuration
            // check's report, so this refusal is no wider than before and a
            // filtered read declaring one keeps answering as it always did.
            if (requestParams.Keys.Any(key => V3ConfigCheck.FilterParamNameReserved(key)))
            {
                throw new JaError("server error", "a parameter name collides with a filter binding the engine generates (ja_f…)", 500, "server_error");
            }
            var (filterFragment, filterBindings) = BuildFilters(allowed, rawFilters, Math.Max(1, config.Filters.MaxInValues));
            fragment = filterFragment;
            foreach (var (parameterName, value) in filterBindings)
            {
                bindings[parameterName] = value;
            }
        }

        if (kind == "write")
        {
            // Upload claiming (contract B.9): resolved after auth and
            // parameter validation, before anything runs — absent tracking
            // or tracking on another connection refuses the request (400).
            string? uploadsTable = null;
            if (uploadsClaim is not null)
            {
                uploadsTable = UploadsTableFor(queryDef.Connection);
            }
            if (idempotencyKey is null && uploadsTable is null)
            {
                return await ExecuteWriteAsync(connection, sql, bindings, arrayValues, cancellationToken, timeoutSeconds: timeoutSeconds);
            }
            if (idempotencyKey is null)
            {
                // Claiming write without a key: still transactional, so the
                // write and its claims commit or roll back together (B.9).
                await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
                var committed = false;
                try
                {
                    var response = await ExecuteWriteAsync(connection, sql, bindings, arrayValues, cancellationToken, transaction, timeoutSeconds);
                    await ClaimUploadsAsync(connection, transaction, uploadsTable!, uploadsClaim!, cancellationToken);
                    await transaction.CommitAsync(cancellationToken);
                    committed = true;
                    return response;
                }
                catch
                {
                    if (!committed)
                    {
                        await transaction.RollbackAsync(CancellationToken.None);
                    }
                    throw;
                }
            }
            // Keyed write (contract B.2.4): auth and validation already ran
            // above, so a replay reaches here only for an allowed caller. The
            // key row and the write commit or roll back together.
            var table = IdempotencyTableFor(connectionOptions);
            var fingerprintStep = new Dictionary<string, object?>
            {
                ["name"] = name,
                ["params"] = requestParams,
                ["server"] = BoundServerValues(queryDef, serverParams),
            };
            if (uploadsClaim is not null)
            {
                // The fingerprint covers `uploads`, so the same key with
                // different paths is a mismatch and a replay never claims
                // twice (contract B.9).
                fingerprintStep["uploads"] = uploadsClaim.Cast<object?>().ToList();
            }
            var fingerprint = Fingerprint([fingerprintStep]);
            var body = await RunIdempotentAsync(
                connection, table, idempotencyKey, fingerprint,
                async transaction =>
                {
                    var response = await ExecuteWriteAsync(connection, sql, bindings, arrayValues, cancellationToken, transaction, timeoutSeconds);
                    if (uploadsTable is not null)
                    {
                        await ClaimUploadsAsync(connection, transaction, uploadsTable, uploadsClaim!, cancellationToken);
                    }
                    return response.Body;
                },
                cancellationToken);
            return body;
        }
        if (keysetActive)
        {
            // A GET size arrives as text (parsed like page paging's); a body
            // size keeps its JSON number (already range-checked by the body
            // parser). The default and the clamp apply in the keyset executor.
            long? keysetSize = sizeValue;
            if (keysetSize is null && sizeText is not null)
            {
                keysetSize = ParseInteger(sizeText, "size");
                if (keysetSize < 1)
                {
                    throw new JaError("bad request", "size is below 1", 400, "bad_request");
                }
            }
            return await ExecuteKeysetAsync(connection, connectionOptions.Provider, sql, fragment, bindings, arrayValues, queryDef, afterText, keysetSize, cancellationToken, timeoutSeconds);
        }
        if (pageText is not null)
        {
            return await ExecutePagedAsync(connection, connectionOptions.Provider, sql, fragment, bindings, arrayValues, pageText, sizeText, totalText, cancellationToken, timeoutSeconds);
        }
        if (bodyPaged)
        {
            return await ExecutePagedAsync(connection, connectionOptions.Provider, sql, fragment, bindings, arrayValues, pageValue!.Value, sizeValue, wantTotalValue ?? true, cancellationToken, timeoutSeconds);
        }
        return await ExecuteReadAsync(connection, sql, fragment, bindings, arrayValues, cancellationToken, timeoutSeconds);
    }

    /// <summary>
    /// POST body read (contract B.2.5): one read object with real JSON types,
    /// answered exactly like the same GET read. Page/size/total keep their
    /// JSON types — a string "1" or "false" is refused, never guessed; the
    /// native values are range-checked here and the default/clamps apply in
    /// the paged executor. Without page, size/total are ignored exactly as
    /// on GET, types included.
    /// </summary>
    private async Task<JaV3Response> RunBodyReadAsync(HttpContext http, object? readValue, CancellationToken cancellationToken, string requestId)
    {
        if (readValue is not Dictionary<string, object?> read)
        {
            throw new JaError("bad request", "read must be a JSON object", 400, "bad_request");
        }
        if (!read.TryGetValue("name", out var nameValue) || nameValue is not string name || name.Length == 0)
        {
            throw new JaError("bad request", "name is required", 400, "bad_request");
        }

        // Shape/type validation is deferred until after the auth hook runs
        // (inside ExecuteSingleAsync), exactly like a GET read's validation.
        (Dictionary<string, object?> Params, List<object?>? Filters, bool Paged, long? Page, long? Size, bool? WantTotal, bool HasAfter, string? After, bool HasTotal) Parse()
        {
            foreach (var key in read.Keys)
            {
                if (key is not ("name" or "params" or "filter" or "page" or "size" or "total" or "after"))
                {
                    throw new JaError("bad request", $"unknown read field {key}", 400, "bad_request");
                }
            }
            Dictionary<string, object?> requestParams = [];
            if (read.TryGetValue("params", out var paramsValue))
            {
                requestParams = paramsValue as Dictionary<string, object?>
                    ?? throw new JaError("bad request", "params is not an object", 400, "bad_request");
            }
            List<object?>? rawFilters = null;
            if (read.TryGetValue("filter", out var filterValue))
            {
                rawFilters = filterValue as List<object?>
                    ?? throw new JaError("bad request", "filter is not an array", 400, "bad_request");
            }

            long? page = null;
            long? size = null;
            bool? wantTotal = null;
            var paged = read.ContainsKey("page");
            if (paged)
            {
                page = NativeInteger(read["page"], "page");
                if (page < 1)
                {
                    throw new JaError("bad request", "page is below 1", 400, "bad_request");
                }
                if (read.TryGetValue("size", out var sizeValue))
                {
                    size = NativeInteger(sizeValue, "size");
                    if (size < 1)
                    {
                        throw new JaError("bad request", "size is below 1", 400, "bad_request");
                    }
                }
                if (read.TryGetValue("total", out var totalValue))
                {
                    wantTotal = totalValue as bool?
                        ?? throw new JaError("bad request", "total must be a JSON boolean", 400, "bad_request");
                }
            }
            // Keyset paging (contract B.2.5/B.6): `after` is null (first
            // page) or a cursor string; size beside it keeps its JSON type.
            var hasAfter = read.ContainsKey("after");
            string? after = null;
            var hasTotal = read.ContainsKey("total");
            if (hasAfter)
            {
                var afterValue = read["after"];
                if (afterValue is not null)
                {
                    after = afterValue as string
                        ?? throw new JaError("bad request", "after must be a string or null", 400, "bad_request");
                }
                if (!paged && read.TryGetValue("size", out var keysetSizeValue))
                {
                    size = NativeInteger(keysetSizeValue, "size");
                    if (size < 1)
                    {
                        throw new JaError("bad request", "size is below 1", 400, "bad_request");
                    }
                }
            }
            return (requestParams, rawFilters, paged, page, size, wantTotal, hasAfter, after, hasTotal);
        }

        return await ExecuteSingleAsync(http, "POST", name, [], null,
            null, null, null, null, cancellationToken, requestId, Parse, isBodyRead: true);
    }

    /// <summary>An integer JSON number passes through; anything else (a string included) is refused — body reads never guess types.</summary>
    private static long NativeInteger(object? value, string field) => value switch
    {
        long integer => integer,
        int integer => integer,
        _ => throw new JaError("bad request", $"{field} must be an integer", 400, "bad_request"),
    };

    /// <summary>
    /// POST batch read (contract B.2.6): 1 to 20 independent entries, each
    /// authorized, validated and run on its own in order — no transaction
    /// across entries, and one entry failing does not stop the others. The
    /// response is 200 with one {status, body} result per entry; only a
    /// malformed envelope is a whole-request 400.
    /// </summary>
    private async Task<JaV3Response> RunBatchReadsAsync(HttpContext http, object? readsValue, CancellationToken cancellationToken, string requestId)
    {
        if (readsValue is not List<object?> entries)
        {
            throw new JaError("bad request", "reads must be a JSON array", 400, "bad_request");
        }
        if (entries.Count < 1 || entries.Count > 20)
        {
            throw new JaError("bad request", "reads must hold 1 to 20 entries", 400, "bad_request");
        }
        foreach (var entry in entries)
        {
            if (entry is not Dictionary<string, object?>)
            {
                throw new JaError("bad request", "each reads entry must be a JSON object", 400, "bad_request");
            }
        }

        var results = new List<object?>(entries.Count);
        foreach (var entry in entries)
        {
            JaV3Response response;
            try
            {
                response = await RunBodyReadAsync(http, entry, cancellationToken, requestId);
            }
            catch (JaError e)
            {
                var (status, code) = JaProblem.OfError(e);
                logger.Event(config, http.Connection.RemoteIpAddress?.ToString(), "batch-read entry refused: " + code, e.LogDetail, requestId);
                response = new JaV3Response(status, JaProblem.Body(status, code, e.LogDetail, config.Debug, e.Step), IsProblem: true);
            }
            results.Add(new Dictionary<string, object?>
            {
                ["status"] = response.Status,
                ["body"] = response.Body,
            });
        }
        return new JaV3Response(200, new Dictionary<string, object?> { ["results"] = results }, IsProblem: false);
    }

    /// <summary>
    /// Validates every filter against the query's column allowlist and the
    /// canonical operator table, then builds the SQL fragment for the
    /// {filters} marker plus its named bindings (:ja_f0, :ja_f1, …). Every
    /// value is bound, never concatenated.
    /// </summary>
    private static (string Fragment, Dictionary<string, object?> Bindings) BuildFilters(List<string> allowed, List<object?> filters, int maxInValues)
    {
        var parts = new List<string>();
        var bindings = new Dictionary<string, object?>();

        foreach (var entry in filters)
        {
            if (entry is not Dictionary<string, object?> filter)
            {
                throw new JaError("bad request", "filter entry is not an object", 400, "bad_request");
            }
            var column = filter.TryGetValue("column", out var columnValue) ? columnValue as string : null;
            var op = filter.TryGetValue("op", out var opValue) ? opValue as string : null;
            filter.TryGetValue("value", out var value);

            if (column is null || op is null)
            {
                throw new JaError("bad request", "filter needs column and op", 400, "bad_request");
            }
            if (!allowed.Contains(column) || !ColumnValid(column))
            {
                throw new JaError("bad request", $"column {column} is not allowed", 400, "bad_request");
            }
            if (!FilterOperators.TryGetValue(op, out var sqlOperator))
            {
                throw new JaError("bad request", $"operator {op} is not allowed", 400, "bad_request");
            }

            List<object?> scalars;
            if (sqlOperator == "BETWEEN")
            {
                if (value is not List<object?> pair || pair.Count != 2)
                {
                    throw new JaError("bad request", "between needs exactly 2 values", 400, "bad_request");
                }
                scalars = ScalarValues(pair);
            }
            else if (sqlOperator is "IN" or "NOT IN")
            {
                if (value is not List<object?> list || list.Count < 1 || list.Count > maxInValues)
                {
                    throw new JaError("bad request", $"in lists hold 1 to {maxInValues} values", 400, "bad_request");
                }
                scalars = ScalarValues(list);
            }
            else
            {
                if (value is not (null or string or long or double or bool))
                {
                    throw new JaError("bad request", "filter value must be scalar", 400, "bad_request");
                }
                scalars = [value];
            }

            var placeholders = new List<string>(scalars.Count);
            foreach (var scalar in scalars)
            {
                var parameterName = "ja_f" + bindings.Count.ToString(CultureInfo.InvariantCulture);
                bindings[parameterName] = scalar;
                placeholders.Add(":" + parameterName);
            }
            parts.Add(sqlOperator switch
            {
                "BETWEEN" => $"{column} BETWEEN {placeholders[0]} AND {placeholders[1]}",
                "IN" or "NOT IN" => $"{column} {sqlOperator} ({string.Join(", ", placeholders)})",
                _ => $"{column} {sqlOperator} {placeholders[0]}",
            });
        }

        return (parts.Count == 0 ? "1 = 1" : string.Join(" AND ", parts), bindings);
    }

    private static List<object?> ScalarValues(List<object?> values)
    {
        foreach (var value in values)
        {
            if (value is not (null or string or long or double or bool))
            {
                throw new JaError("bad request", "filter values must be scalar", 400, "bad_request");
            }
        }
        return values;
    }

    private static async Task<JaV3Response> ExecuteWriteAsync(DbConnection connection, string sql, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, CancellationToken cancellationToken, DbTransaction? transaction = null, int? timeoutSeconds = null)
    {
        await using var command = Prepare(connection, sql, bindings, arrayValues, transaction, timeoutSeconds);
        var affected = await command.ExecuteNonQueryAsync(cancellationToken);
        var body = new Dictionary<string, object?>
        {
            ["affected"] = affected,
        };
        // Insert ids are connection-scoped on these drivers
        // (LastInsertRowId / last_insert_rowid()): on a pooled connection an
        // UPDATE would otherwise report a stale id from an earlier request.
        // A single write reports insertId only for INSERT/REPLACE statements
        // (contract B.2.2), exactly as a batch step does (B.2.3).
        if (SqlFirstKeyword(sql) is "insert" or "replace")
        {
            var insertId = await JaDatabase.GetInsertIdAsync(connection, cancellationToken, transaction);
            if (insertId is not null)
            {
                body["insertId"] = insertId.Value;
            }
        }
        return new JaV3Response(200, body, IsProblem: false);
    }

    private static async Task<JaV3Response> ExecuteReadAsync(DbConnection connection, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, CancellationToken cancellationToken, int? timeoutSeconds = null)
    {
        await using var command = Prepare(connection, sql.Replace("{filters}", fragment), bindings, arrayValues, timeoutSeconds: timeoutSeconds);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var rows = await JaDatabase.ReadRowsAsync(reader);
        return new JaV3Response(200, new Dictionary<string, object?> { ["data"] = rows }, IsProblem: false);
    }

    /// <summary>
    /// The keyset columns a query declares, validated the way the
    /// configuration check (V3ConfigCheck.KeysetProblems) validates them:
    /// 1 to 3 entries, identifier-pattern columns, none repeated, order
    /// asc|desc. A broken declaration on a keyset read is a configuration
    /// error (500) so SQL is never built from a bad column.
    /// </summary>
    private static List<(string Column, string Order)> KeysetColumns(JsonAdapterV3QueryOptions queryDef)
    {
        var declared = queryDef.Keyset;
        if (declared is null || declared.Count < 1 || declared.Count > 3)
        {
            throw new JaError("server error", "keyset must declare 1 to 3 columns", 500, "server_error");
        }
        var columns = new List<(string, string)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in declared)
        {
            var column = entry.Column ?? "";
            if (!ColumnValid(column))
            {
                throw new JaError("server error", "keyset column is not a valid identifier", 500, "server_error");
            }
            if (!seen.Add(column))
            {
                throw new JaError("server error", $"keyset column {column} is repeated", 500, "server_error");
            }
            if (entry.Order is not ("asc" or "desc"))
            {
                throw new JaError("server error", "keyset order must be asc or desc", 500, "server_error");
            }
            columns.Add((column, entry.Order));
        }
        return columns;
    }

    /// <summary>
    /// Decodes and validates a received keyset cursor: base64url of the small
    /// JSON object { "v": 1, "values": [...] } — the exact shape
    /// <see cref="MintCursor"/> produces. Anything else (not base64url,
    /// another version or shape, the wrong number of values, a null or
    /// non-scalar value) is 400 bad_request (contract B.6).
    /// </summary>
    private static List<object?> CursorValues(string cursor, int arity)
    {
        JaError Bad() => new("bad request", "after is not a valid cursor", 400, "bad_request");
        var text = cursor.Trim();
        foreach (var ch in text)
        {
            var valid = ch is >= 'A' and <= 'Z' or >= 'a' and <= 'z' or >= '0' and <= '9' or '-' or '_';
            if (!valid)
            {
                throw Bad();
            }
        }
        if (text.Length % 4 == 1)
        {
            throw Bad();
        }
        var standard = text.Replace('-', '+').Replace('_', '/');
        standard += new string('=', (4 - standard.Length % 4) % 4);
        byte[] bytes;
        try
        {
            bytes = Convert.FromBase64String(standard);
        }
        catch (FormatException)
        {
            throw Bad();
        }
        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(bytes);
        }
        catch (JsonException)
        {
            throw Bad();
        }
        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("v", out var version) || version.ValueKind != JsonValueKind.Number
                || !version.TryGetInt32(out var versionNumber) || versionNumber != 1
                || !root.TryGetProperty("values", out var valuesElement) || valuesElement.ValueKind != JsonValueKind.Array
                || root.EnumerateObject().Count() != 2
                || valuesElement.GetArrayLength() != arity)
            {
                throw Bad();
            }
            var values = new List<object?>();
            foreach (var element in valuesElement.EnumerateArray())
            {
                object? value = element.ValueKind switch
                {
                    JsonValueKind.String => element.GetString(),
                    JsonValueKind.Number => element.TryGetInt64(out var integer) ? (object)integer : element.GetDouble(),
                    JsonValueKind.True => true,
                    JsonValueKind.False => false,
                    _ => throw Bad(),
                };
                values.Add(value);
            }
            return values;
        }
    }

    /// <summary>
    /// Mints the opaque cursor of one row: base64url of
    /// { "v": 1, "values": [...] } with the row's keyset values. The row MUST
    /// carry every keyset column with a non-NULL scalar — anything else is a
    /// configuration error (500), never a guessed page position (B.6).
    /// </summary>
    private static string MintCursor(List<(string Column, string Order)> columns, Dictionary<string, object?> row)
    {
        var values = new List<object?>();
        foreach (var (column, _) in columns)
        {
            if (!row.TryGetValue(column, out var value) || value is null or DBNull
                || value is not (string or long or int or double or float or decimal or bool or short or byte or uint or ulong))
            {
                throw new JaError("server error", $"keyset column {column} is missing or NULL in a result row", 500, "server_error");
            }
            values.Add(value);
        }
        var payload = new Dictionary<string, object?> { ["v"] = 1, ["values"] = values };
        var base64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(payload)));
        return base64.Replace('+', '-').Replace('/', '_').TrimEnd('=');
    }

    /// <summary>
    /// Runs one keyset page (contract B.6): the filtered SQL wrapped exactly
    /// as page paging wraps it, plus the portable row-value condition
    /// (c1 &gt; ?) OR (c1 = ? AND c2 &gt; ?) (with &lt; for desc columns), the
    /// keyset ORDER BY, and a size + 1 row limit in the configured paging
    /// dialect. All cursor values are bound. No COUNT ever runs and no
    /// OFFSET grows with depth.
    /// </summary>
    private async Task<JaV3Response> ExecuteKeysetAsync(DbConnection connection, string provider, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, JsonAdapterV3QueryOptions queryDef, string? afterText, long? sizeValue, CancellationToken cancellationToken, int? timeoutSeconds = null)
    {
        var columns = KeysetColumns(queryDef);
        var cursorValues = string.IsNullOrEmpty(afterText) ? null : CursorValues(afterText, columns.Count);
        // Values are always ints here (.NET integers come back as long/int).
        var size = sizeValue is null
            ? Math.Max(1, config.Paging.DefaultSize)
            : Math.Min(sizeValue.Value, Math.Max(1, config.Paging.MaxSize));

        var withFilters = sql.Replace("{filters}", fragment);
        var dialect = (config.Paging.Dialect ?? "").Trim().ToLowerInvariant();
        var pageBindings = new Dictionary<string, object?>(bindings);
        var condition = "";
        if (cursorValues is not null)
        {
            var terms = new List<string>();
            for (var i = 0; i < columns.Count; i++)
            {
                var equals = new List<string>();
                for (var j = 0; j < i; j++)
                {
                    equals.Add($"{columns[j].Column} = @ja_k{j}_{i}");
                    pageBindings[$"ja_k{j}_{i}"] = cursorValues[j];
                }
                var comparison = columns[i].Order == "desc" ? "<" : ">";
                equals.Add($"{columns[i].Column} {comparison} @ja_k{i}_{i}");
                pageBindings[$"ja_k{i}_{i}"] = cursorValues[i];
                terms.Add("(" + string.Join(" AND ", equals) + ")");
            }
            condition = " WHERE " + string.Join(" OR ", terms);
        }
        var orderBy = string.Join(", ", columns.Select(column => $"{column.Column} {column.Order.ToUpperInvariant()}"));
        pageBindings["ja_limit"] = size + 1;
        // The wrapper's own bindings are written with the @ prefix above (the
        // one Prepare binds generated names with), so Prepare's :name
        // rewrite of the configured SQL leaves them untouched.
        var limitSql = dialect == "offset_fetch"
            ? $"ORDER BY {orderBy} OFFSET 0 ROWS FETCH NEXT @ja_limit ROWS ONLY"
            : $"ORDER BY {orderBy} LIMIT @ja_limit";
        var pageSql = $"SELECT * FROM ({withFilters}) AS ja_page{condition} {limitSql}";
        await using var pageCommand = Prepare(connection, pageSql, pageBindings, arrayValues, timeoutSeconds: timeoutSeconds);
        await using var reader = await pageCommand.ExecuteReaderAsync(cancellationToken);
        var fetched = await JaDatabase.ReadRowsAsync(reader);
        var hasMore = fetched.Count > size;
        if (hasMore)
        {
            fetched.RemoveAt(fetched.Count - 1);
        }
        string? next = null;
        if (hasMore)
        {
            next = MintCursor(columns, fetched[fetched.Count - 1]);
        }
        return new JaV3Response(200, new Dictionary<string, object?>
        {
            ["data"] = fetched,
            ["page"] = new Dictionary<string, object?>
            {
                ["size"] = size,
                ["hasMore"] = hasMore,
                ["next"] = next,
            },
        }, IsProblem: false);
    }

    /// <summary>
    /// Strict v3 paging (contract B.6): paging happens only when page is
    /// present; page and size must be integers, page below 1 or size below 1
    /// is refused, size above the maximum is clamped, a missing size uses the
    /// configured default, and the envelope reports the applied values and
    /// the COUNT(*) over the same filtered statement. size and total without
    /// page never reach this path (total is ignored exactly as size is).
    /// With a total requested (the default) the COUNT and the page query run
    /// on this connection inside one transaction, ended on every path, at
    /// REPEATABLE READ only where the database gives a consistent snapshot
    /// without read locks (MySQL/MariaDB, PostgreSQL, SQLite — detected from
    /// the provider setting); on every other provider the default isolation
    /// level is kept, never raised, because REPEATABLE READ there (SQL
    /// Server) takes shared locks on everything the COUNT reads. With
    /// total=false no COUNT runs: size + 1 rows are fetched, at most size
    /// returned, and the envelope carries hasMore instead of total.
    /// </summary>
    private async Task<JaV3Response> ExecutePagedAsync(DbConnection connection, string provider, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, string pageText, string? sizeText, string? totalText, CancellationToken cancellationToken, int? timeoutSeconds = null)
    {
        var page = ParseInteger(pageText, "page");
        if (page < 1)
        {
            throw new JaError("bad request", "page is below 1", 400, "bad_request");
        }
        page = Math.Min(page, MaxPage);
        long? size = null;
        if (sizeText is not null)
        {
            size = ParseInteger(sizeText, "size");
            if (size < 1)
            {
                throw new JaError("bad request", "size is below 1", 400, "bad_request");
            }
        }

        var wantTotal = true;
        if (totalText is not null)
        {
            var totalValue = totalText.Trim();
            if (totalValue.Equals("true", StringComparison.OrdinalIgnoreCase))
            {
                wantTotal = true;
            }
            else if (totalValue.Equals("false", StringComparison.OrdinalIgnoreCase))
            {
                wantTotal = false;
            }
            else
            {
                throw new JaError("bad request", "total must be true or false", 400, "bad_request");
            }
        }
        return await ExecutePagedAsync(connection, provider, sql, fragment, bindings, arrayValues, page, size, wantTotal, cancellationToken, timeoutSeconds);
    }

    /// <summary>
    /// The paged execution shared by the GET texts and the body read's native
    /// values (contract B.2.5): page/size already parsed and range-checked by
    /// the caller; the default size and the clamps apply here in both cases.
    /// </summary>
    private async Task<JaV3Response> ExecutePagedAsync(DbConnection connection, string provider, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, long page, long? sizeValue, bool wantTotal, CancellationToken cancellationToken, int? timeoutSeconds = null)
    {
        page = Math.Min(page, MaxPage);
        var size = sizeValue is null
            ? Math.Max(1, config.Paging.DefaultSize)
            : Math.Min(sizeValue.Value, Math.Max(1, config.Paging.MaxSize));

        var withFilters = sql.Replace("{filters}", fragment);
        var offset = checked((page - 1) * size);
        // The dialect option (Paging.Dialect) picks the provider's paging
        // syntax: LIMIT/OFFSET for SQLite, PostgreSQL and MySQL, OFFSET/FETCH
        // for SQL Server. OFFSET is bound before the FETCH size there.
        var dialect = (config.Paging.Dialect ?? "").Trim().ToLowerInvariant();

        if (!wantTotal)
        {
            var pageBindings = new Dictionary<string, object?>(bindings)
            {
                ["ja_limit"] = size + 1,
                ["ja_offset"] = offset,
            };
            var pageSql = dialect == "offset_fetch"
                ? $"SELECT * FROM ({withFilters}) AS ja_page ORDER BY (SELECT NULL) OFFSET :ja_offset ROWS FETCH NEXT :ja_limit ROWS ONLY"
                : $"SELECT * FROM ({withFilters}) AS ja_page LIMIT :ja_limit OFFSET :ja_offset";
            await using var pageCommand = Prepare(connection, pageSql, pageBindings, arrayValues, timeoutSeconds: timeoutSeconds);
            await using var reader = await pageCommand.ExecuteReaderAsync(cancellationToken);
            var fetched = await JaDatabase.ReadRowsAsync(reader);
            var hasMore = fetched.Count > size;
            if (hasMore)
            {
                fetched.RemoveAt(fetched.Count - 1);
            }
            return new JaV3Response(200, new Dictionary<string, object?>
            {
                ["data"] = fetched,
                ["page"] = new Dictionary<string, object?>
                {
                    ["page"] = page,
                    ["size"] = size,
                    ["hasMore"] = hasMore,
                },
            }, IsProblem: false);
        }

        await using var transaction = await BeginPagedTransactionAsync(connection, provider, cancellationToken);
        try
        {
            long total;
            await using (var countCommand = Prepare(connection, $"SELECT COUNT(*) FROM ({withFilters}) AS ja_count", bindings, arrayValues, transaction, timeoutSeconds))
            {
                total = Convert.ToInt64(await countCommand.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
            }

            var pageBindings = new Dictionary<string, object?>(bindings)
            {
                ["ja_limit"] = size,
                ["ja_offset"] = offset,
            };
            var pageSql = dialect == "offset_fetch"
                ? $"SELECT * FROM ({withFilters}) AS ja_page ORDER BY (SELECT NULL) OFFSET :ja_offset ROWS FETCH NEXT :ja_limit ROWS ONLY"
                : $"SELECT * FROM ({withFilters}) AS ja_page LIMIT :ja_limit OFFSET :ja_offset";
            List<Dictionary<string, object?>> rows;
            await using (var pageCommand = Prepare(connection, pageSql, pageBindings, arrayValues, transaction, timeoutSeconds))
            {
                await using var reader = await pageCommand.ExecuteReaderAsync(cancellationToken);
                rows = await JaDatabase.ReadRowsAsync(reader);
            }

            await transaction.CommitAsync(cancellationToken);
            return new JaV3Response(200, new Dictionary<string, object?>
            {
                ["data"] = rows,
                ["page"] = new Dictionary<string, object?>
                {
                    ["page"] = page,
                    ["size"] = size,
                    ["total"] = total,
                },
            }, IsProblem: false);
        }
        catch
        {
            try
            {
                await transaction.RollbackAsync(cancellationToken);
            }
            catch
            {
                // The original failure is the one to report.
            }
            throw;
        }
    }

    /// <summary>
    /// Begins the paged-read transaction (contract B.6): REPEATABLE READ only
    /// where the database gives a consistent snapshot without read locks —
    /// MySQL/MariaDB and PostgreSQL (detected from the configured provider
    /// name, the only signal the adapter already has) and SQLite, where a
    /// transaction is already a snapshot. Every other provider (SQL Server
    /// included) keeps its default isolation level; it is never raised,
    /// because REPEATABLE READ there takes shared locks on everything the
    /// COUNT reads and would block writers.
    /// </summary>
    private static async Task<DbTransaction> BeginPagedTransactionAsync(DbConnection connection, string provider, CancellationToken cancellationToken)
    {
        var name = (provider ?? "").Trim().ToLowerInvariant();
        var snapshot = name.Contains("mysql")
            || name.Contains("maria")
            || name.Contains("npgsql")
            || name.Contains("postgres")
            || name.Contains("sqlite");
        return snapshot
            ? await connection.BeginTransactionAsync(IsolationLevel.RepeatableRead, cancellationToken)
            : await connection.BeginTransactionAsync(cancellationToken);
    }

    /// <summary>An integer passes through; anything else is refused — v3 never guesses paging values.</summary>
    private static long ParseInteger(string text, string field)
    {
        if (!long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var value))
        {
            throw new JaError("bad request", $"{field} is not an integer", 400, "bad_request");
        }
        return value;
    }

    /// <summary>
    /// The ADO.NET parameter prefix: @name is the marker SqlClient,
    /// MySqlConnector, Microsoft.Data.Sqlite and Npgsql all accept, while
    /// bare :name works only on SQLite and Npgsql.
    /// </summary>
    private const string ParameterPrefix = "@";

    /// <summary>
    /// Rewrites the :name tokens of the SQL to @name so every common ADO.NET
    /// provider binds them. A double colon is a cast (::text), not a
    /// parameter, and is left alone; the configured SQL is server-authored,
    /// so colons inside string literals stay out of scope.
    /// </summary>
    internal static string RewriteParameters(string sql)
    {
        return NamedParameterPattern().Replace(sql, match => ParameterPrefix + match.Value[1..]);
    }

    /// <summary>
    /// Binds by name: the rewritten @name tokens of the configured SQL match
    /// the request's named parameters, @ja_f0… the filter values and
    /// @ja_limit/@ja_offset the paging. An array parameter expands at bind
    /// time: each occurrence becomes one @ja_a{occurrence}_{position}
    /// placeholder per element, bound like any scalar (values never
    /// concatenated), so the same name used twice in one statement works.
    /// </summary>
    private static DbCommand Prepare(DbConnection connection, string sql, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, DbTransaction? transaction = null, int? timeoutSeconds = null)
    {
        var command = connection.CreateCommand();
        if (transaction is not null)
        {
            command.Transaction = transaction;
        }
        if (timeoutSeconds is > 0)
        {
            // The per-statement time limit (contract B.3.1): DbCommand's
            // CommandTimeout is in whole seconds, exactly the configured
            // shape. Bookkeeping commands never come through Prepare, so
            // they never carry a limit.
            command.CommandTimeout = timeoutSeconds.Value;
        }
        var occurrence = 0;
        command.CommandText = NamedParameterPattern().Replace(sql, match =>
        {
            var name = match.Value[1..];
            if (!arrayValues.TryGetValue(name, out var elements))
            {
                return ParameterPrefix + name;
            }
            occurrence++;
            var placeholders = new List<string>(elements.Count);
            for (var position = 0; position < elements.Count; position++)
            {
                var generated = $"ja_a{occurrence}_{position}";
                var parameter = command.CreateParameter();
                parameter.ParameterName = ParameterPrefix + generated;
                parameter.Value = elements[position] ?? DBNull.Value;
                command.Parameters.Add(parameter);
                placeholders.Add(ParameterPrefix + generated);
            }
            return string.Join(", ", placeholders);
        });
        foreach (var (parameterName, value) in bindings)
        {
            var parameter = command.CreateParameter();
            parameter.ParameterName = ParameterPrefix + parameterName;
            parameter.Value = value ?? DBNull.Value;
            command.Parameters.Add(parameter);
        }
        return command;
    }

    /// <summary>
    /// The first SQL keyword of a statement, lowercased, after leading
    /// whitespace and comments (line comments starting with -- or #, and
    /// C-style block comments). Empty when no keyword is found. Used by the
    /// batch insert-id rule (contract B.2.3): only INSERT/REPLACE steps may
    /// report a connection-scoped insert id.
    /// </summary>
    private static string SqlFirstKeyword(string sql)
    {
        var index = 0;
        while (index < sql.Length)
        {
            var ch = sql[index];
            if (char.IsWhiteSpace(ch))
            {
                index++;
                continue;
            }
            if (ch == '-' && index + 1 < sql.Length && sql[index + 1] == '-'
                || ch == '#')
            {
                index += ch == '#' ? 1 : 2;
                while (index < sql.Length && sql[index] != '\n')
                {
                    index++;
                }
                continue;
            }
            if (ch == '/' && index + 1 < sql.Length && sql[index + 1] == '*')
            {
                var end = sql.IndexOf("*/", index + 2, StringComparison.Ordinal);
                if (end < 0)
                {
                    return "";
                }
                index = end + 2;
                continue;
            }
            break;
        }
        var start = index;
        while (index < sql.Length && (char.IsLetter(sql[index]) || sql[index] == '_'))
        {
            index++;
        }
        return sql[start..index].ToLowerInvariant();
    }

    /// <summary>
    /// The v3 auth gate (contract B.8), shared by single requests and batch
    /// steps: without a hook, writes are refused (logged) and reads run; a
    /// throwing hook is 403; deny is 403; unauthenticated is 401. On allow the
    /// hook's supplied server parameter values are returned.
    /// </summary>
    private async Task<IReadOnlyDictionary<string, object?>> AuthorizeAsync(HttpContext http, string method, string kind, string name, CancellationToken cancellationToken, string? requestId = null)
    {
        if (auth is null)
        {
            if (kind == "write")
            {
                throw new JaError("forbidden", "auth hook is not configured; v3 writes are refused", 403, "forbidden");
            }
            return new Dictionary<string, object?>();
        }
        JsonAdapterAuthOutcome outcome;
        try
        {
            outcome = await auth.AuthorizeV3OutcomeAsync(new JsonAdapterAuthContext
            {
                Method = method,
                IsWrite = kind == "write",
                Http = http,
                Operation = kind,
                Name = name,
                RequestId = requestId,
            }, cancellationToken);
        }
        catch (Exception e)
        {
            // A throwing hook is a refusal; the exception stays server-side.
            throw new JaError("forbidden", $"auth hook failed: {e.GetType().Name}: {e.Message}", 403, "forbidden");
        }
        if (outcome.Result == JsonAdapterAuthResult.Unauthenticated)
        {
            throw new JaError("unauthenticated", "auth hook reports no authenticated identity", 401, "unauthenticated");
        }
        if (outcome.Result == JsonAdapterAuthResult.Deny)
        {
            throw new JaError("forbidden", "auth hook denied the request", 403, "forbidden");
        }
        return outcome.ServerParams ?? new Dictionary<string, object?>();
    }

    /// <summary>
    /// The effective per-statement time limit in whole seconds for one
    /// query (contract B.3.1): the query's own Timeout when positive, else
    /// the adapter-wide V3.QueryTimeout default, else null (no limit). An
    /// invalid configured value is treated as unset at request time; the
    /// configuration check reports it.
    /// </summary>
    private int? EffectiveTimeout(JsonAdapterV3QueryOptions queryDef) =>
        PositiveTimeout(queryDef.Timeout) ?? PositiveTimeout(config.V3.QueryTimeout);

    private static int? PositiveTimeout(int? value) => value is > 0 ? value : null;

    /// <summary>
    /// True when a provider failure reports a command stopped by its
    /// CommandTimeout (contract B.3.1) — and only these signals, nothing
    /// more:
    /// <list type="bullet">
    /// <item>a <see cref="TimeoutException"/> anywhere in the inner-exception
    /// chain (Npgsql reports a command timeout as an NpgsqlException
    /// wrapping a TimeoutException; SqlClient surfaces its timeout
    /// exceptions the same way);</item>
    /// <item>a provider exception whose type name contains "TimeoutExpired"
    /// (matched by name so no provider reference is needed: SqlClient's
    /// query-timeout exception and Npgsql's CommandTimeoutExpired);</item>
    /// <item>provider error number -2 (SqlClient's timeout-expired number)
    /// or 3024 (MySqlException.Number for MAX_EXECUTION_TIME expiry),
    /// read by reflection without a provider reference.</item>
    /// </list>
    /// SQL Server error 105 is deliberately NOT one ("Unclosed quotation
    /// mark after the character string" — a syntax error). Anything else
    /// keeps the generic 500.
    /// </summary>
    internal static bool IsTimeoutError(Exception e)
    {
        for (var current = e; current is not null; current = current.InnerException)
        {
            if (current is TimeoutException)
            {
                return true;
            }
            var typeName = current.GetType().Name;
            if (typeName.Contains("TimeoutExpired", StringComparison.OrdinalIgnoreCase)
                || typeName is "DbTimeoutException" or "SqlTimeoutException")
            {
                return true;
            }
            // Provider error numbers, read without a provider reference:
            // MySqlException.Number, SqlException.Number (both int).
            foreach (var propertyName in (string[])["Number", "ErrorCode"])
            {
                var property = current.GetType().GetProperty(propertyName);
                if (property?.PropertyType == typeof(int)
                    && property.GetValue(current) is int number
                    && number is 3024 or -2)
                {
                    return true;
                }
            }
            // A 57014 (PostgreSQL query_canceled) is deliberately not
            // matched here: it is a SQLSTATE, not these error numbers, and
            // SQLite surfaces SQLITE_INTERRUPT (9) for aborts -- neither
            // names this contract's limit.
        }
        return false;
    }

    /// <summary>One step's validated parameter bindings, ready to execute.</summary>
    private sealed record ValidatedParams(
        Dictionary<string, object?> Bindings,
        Dictionary<string, List<object?>> ArrayValues,
        Dictionary<string, int> InsertIdRefs);

    /// <summary>
    /// Validates one request's (or one batch step's) parameters against the
    /// query definition and returns the named bindings plus array expansions:
    /// declaration/SQL agreement, unknown/missing client names, a client-sent
    /// server name (400), a declared server name with no hook-supplied scalar
    /// (403), array-parameter shapes (400) and scalar requirements. In a batch
    /// (stepIndex &gt;= 0) a `{ "$insertId": k }` object is the one object allowed
    /// as a parameter value: it is recorded as a reference to an earlier step
    /// and its binding is substituted at execution time; a reference to a
    /// later step, or one for an array parameter, is 400 before anything runs.
    /// </summary>
    private ValidatedParams ValidateParameters(string name, JsonAdapterV3QueryOptions queryDef, Dictionary<string, object?> requestParams, IReadOnlyDictionary<string, object?> serverParams, int stepIndex = -1)
    {
        var declared = queryDef.Params ?? [];
        var serverDeclared = queryDef.ServerParams ?? [];
        var arrayDeclared = queryDef.ArrayParams ?? [];
        foreach (var serverName in serverDeclared)
        {
            if (declared.Contains(serverName))
            {
                throw new JaError("server error", $"query {name} declares server parameter {serverName} also as a client parameter", 500, "server_error");
            }
        }
        foreach (var arrayName in arrayDeclared)
        {
            if (!declared.Contains(arrayName) || serverDeclared.Contains(arrayName))
            {
                throw new JaError("server error", $"query {name} declares array parameter {arrayName} that is not a client parameter", 500, "server_error");
            }
        }
        foreach (var key in requestParams.Keys)
        {
            if (serverDeclared.Contains(key))
            {
                throw new JaError("bad request", $"server-supplied parameter must not be sent: {key}", 400, "bad_request");
            }
            if (!declared.Contains(key))
            {
                throw new JaError("bad request", $"unknown parameter {key}", 400, "bad_request");
            }
        }
        foreach (var required in declared)
        {
            if (!requestParams.ContainsKey(required))
            {
                throw new JaError("bad request", $"missing declared parameter {required}", 400, "bad_request");
            }
        }
        // Array parameters take a JSON array of scalars (expanded per element
        // at bind time); scalar parameters keep refusing arrays/objects.
        var arrayValues = new Dictionary<string, List<object?>>();
        var references = new Dictionary<string, int>();
        var maxInValues = Math.Max(1, config.Filters.MaxInValues);
        foreach (var (parameterName, value) in requestParams)
        {
            if (arrayDeclared.Contains(parameterName))
            {
                if (value is Dictionary<string, object?> referenceObject && stepIndex >= 0)
                {
                    // A $insertId reference cannot be expanded ahead of
                    // execution; batch parameters carry it only as scalars.
                    throw new JaError("bad request", $"parameter {parameterName} is an array parameter and cannot carry a $insertId reference", 400, "bad_request");
                }
                if (value is not List<object?> elements)
                {
                    throw new JaError("bad request", $"parameter {parameterName} must be an array", 400, "bad_request");
                }
                if (elements.Count < 1 || elements.Count > maxInValues)
                {
                    throw new JaError("bad request", $"parameter {parameterName} must hold 1 to {maxInValues} values", 400, "bad_request");
                }
                foreach (var element in elements)
                {
                    if (element is not (null or string or long or double or bool))
                    {
                        throw new JaError("bad request", $"parameter {parameterName} elements must be scalar", 400, "bad_request");
                    }
                }
                arrayValues[parameterName] = elements;
                continue;
            }
            if (stepIndex >= 0 && value is Dictionary<string, object?> reference)
            {
                var refIndex = InsertIdReferenceIndex(reference)
                    ?? throw new JaError("bad request", $"parameter {parameterName} is not a valid $insertId reference", 400, "bad_request");
                if (refIndex >= stepIndex)
                {
                    throw new JaError("bad request", $"parameter {parameterName} references step {refIndex}, which is not earlier", 400, "bad_request");
                }
                references[parameterName] = refIndex;
                continue;
            }
            if (value is not (null or string or long or double or bool))
            {
                throw new JaError("bad request", "parameter values must be scalar", 400, "bad_request");
            }
        }

        var sql = queryDef.Sql;
        var tokens = V3ConfigCheck.SqlPlaceholders(sql);
        foreach (var token in tokens)
        {
            if (!declared.Contains(token) && !serverDeclared.Contains(token))
            {
                throw new JaError("server error", $"query {name} uses undeclared parameter :{token}", 500, "server_error");
            }
        }

        var bindings = new Dictionary<string, object?>();
        foreach (var (parameterName, value) in requestParams)
        {
            if (!arrayValues.ContainsKey(parameterName) && !references.ContainsKey(parameterName))
            {
                bindings[parameterName] = value;
            }
        }
        // Server parameters bind through the same named path as client ones,
        // but only from the hook. A declared name with no hook-supplied
        // scalar is refused before the query runs; a supplied value for an
        // undeclared name is ignored, and one for a client parameter is
        // never bound (the client's own value already won above).
        foreach (var serverName in serverDeclared)
        {
            if (!serverParams.TryGetValue(serverName, out var serverValue)
                || serverValue is not (null or string or long or double or bool or int or float or decimal or short))
            {
                throw new JaError("forbidden", $"missing server parameter {serverName}", 403, "forbidden");
            }
            bindings[serverName] = serverValue;
        }
        return new ValidatedParams(bindings, arrayValues, references);
    }

    /// <summary>The step index of a `{ "$insertId": k }` object, or null when it is not exactly that shape.</summary>
    private static int? InsertIdReferenceIndex(Dictionary<string, object?> value)
    {
        if (value.Count != 1 || !value.TryGetValue("$insertId", out var indexValue))
        {
            return null;
        }
        return indexValue switch
        {
            long index when index >= 0 && index <= int.MaxValue => (int)index,
            int index when index >= 0 => index,
            _ => null,
        };
    }

    /// <summary>One prepared batch step: everything needed to execute it in the transaction.</summary>
    private sealed record PreparedBatchStep(
        string Sql,
        int? TimeoutSeconds,
        Dictionary<string, object?> Bindings,
        Dictionary<string, List<object?>> ArrayValues,
        Dictionary<string, int> InsertIdRefs,
        long? ExpectedAffected,
        // Fingerprint input only (contract B.2.4): the client's own step
        // shape, with $insertId references as sent.
        Dictionary<string, object?> FingerprintStep);

    /// <summary>
    /// Batch write (contract B.2.3): 1 to 50 write steps in one database
    /// transaction, all or nothing. The auth hook runs for every step and
    /// every step's parameters are validated before the transaction starts;
    /// then the steps run in order on one connection. Any database error, a
    /// failed expect.affected, or a missing referenced insert id rolls the
    /// whole batch back; refusals carry the failing step index.
    /// </summary>
    private async Task<JaV3Response> RunBatchAsync(HttpContext http, string method, object? batchValue, string? idempotencyKey, List<string>? uploadsClaim, CancellationToken cancellationToken, string requestId)
    {
        if (batchValue is not List<object?> steps)
        {
            throw new JaError("bad request", "batch must be a JSON array", 400, "bad_request");
        }
        if (steps.Count < 1 || steps.Count > 50)
        {
            throw new JaError("bad request", "batch must hold 1 to 50 steps", 400, "bad_request");
        }

        // Phase 1 (before any statement runs): resolve and validate every
        // step, authorize it, and bind its parameters.
        var prepared = new List<PreparedBatchStep>(steps.Count);
        string? connectionName = null;
        JsonAdapterConnectionOptions? connectionOptions = null;
        for (var index = 0; index < steps.Count; index++)
        {
            try
            {
                var preparedStep = await PrepareBatchStepAsync(http, method, steps[index], index, connectionName, cancellationToken, requestId);
                prepared.Add(preparedStep.Step);
                connectionName = preparedStep.ConnectionName;
                connectionOptions = preparedStep.ConnectionOptions;
            }
            catch (JaError e) when (e.Step is null)
            {
                throw new JaError(e.ClientMessage, e.LogDetail, e.Status, e.ProblemCode, e.ProblemStatus, index);
            }
        }

        // Upload claiming (contract B.9): resolved for the batch's shared
        // connection before anything runs.
        string? uploadsTable = null;
        if (uploadsClaim is not null)
        {
            uploadsTable = UploadsTableFor(connectionName!);
        }

        // Phase 2: one transaction on the shared connection. Every failure
        // rolls back; the transaction never stays open. A keyed batch inserts
        // its key row inside this same transaction (contract B.2.4).
        string? idempotencyTable = null;
        string? fingerprint = null;
        if (idempotencyKey is not null)
        {
            idempotencyTable = IdempotencyTableFor(connectionOptions!);
            var fingerprintSteps = prepared.Select(step => step.FingerprintStep).ToList();
            if (uploadsClaim is not null)
            {
                fingerprintSteps.Add(new Dictionary<string, object?>
                {
                    ["uploads"] = uploadsClaim.Cast<object?>().ToList(),
                });
            }
            fingerprint = Fingerprint(fingerprintSteps);
        }
        await using var connection = JaDatabase.OpenConnection(connectionOptions!.Provider, connectionOptions.ConnectionString);
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
        var results = new List<Dictionary<string, object?>>(prepared.Count);
        var committed = false;
        var idempotencyRolledBack = false;
        try
        {
            if (idempotencyKey is not null)
            {
                // First touch of the key inside the batch transaction. A
                // duplicate rolls back and is resolved by lookup (contract
                // B.2.4), never by driver error codes alone.
                try
                {
                    await InsertIdempotencyKeyAsync(connection, transaction, idempotencyTable!, idempotencyKey, fingerprint!, cancellationToken);
                }
                catch (Exception insertFailure)
                {
                    await transaction.RollbackAsync(CancellationToken.None);
                    idempotencyRolledBack = true;
                    return await ResolveIdempotencyConflictAsync(connection, idempotencyTable!, idempotencyKey, fingerprint!, insertFailure, cancellationToken);
                }
            }
            for (var index = 0; index < prepared.Count; index++)
            {
                var step = prepared[index];
                var bindings = new Dictionary<string, object?>(step.Bindings);
                foreach (var (parameterName, refIndex) in step.InsertIdRefs)
                {
                    if (refIndex >= results.Count || !results[refIndex].TryGetValue("insertId", out var insertId))
                    {
                        throw new JaError("batch failed", $"parameter {parameterName} references step {refIndex}, which reported no insert id", 409, "batch_failed", 409, index);
                    }
                    bindings[parameterName] = insertId;
                }
                Dictionary<string, object?> result;
                try
                {
                    await using var command = Prepare(connection, step.Sql, bindings, step.ArrayValues, transaction, step.TimeoutSeconds);
                    var affected = await command.ExecuteNonQueryAsync(cancellationToken);
                    result = new Dictionary<string, object?> { ["affected"] = affected };
                    // The insert id is connection-scoped on these drivers
                    // (LastInsertRowId / last_insert_rowid()): inside a batch it
                    // still holds an earlier step's id after a step that
                    // inserted nothing, so read it only for INSERT/REPLACE
                    // statements (contract B.2.3); single writes apply the
                    // same rule (contract B.2.2).
                    if (SqlFirstKeyword(step.Sql) is "insert" or "replace")
                    {
                        var insertId = await JaDatabase.GetInsertIdAsync(connection, cancellationToken, transaction);
                        if (insertId is not null)
                        {
                            result["insertId"] = insertId.Value;
                        }
                    }
                }
                catch (JaError)
                {
                    throw;
                }
                catch (Exception e)
                {
                    // A step stopped by its time limit (contract B.3.1)
                    // answers 504 timeout with its step index; any other
                    // database failure keeps the generic 500.
                    if (step.TimeoutSeconds is > 0 && IsTimeoutError(e))
                    {
                        throw new JaError("query timeout", $"database error at step {index}: {e.GetType().Name}: {e.Message} (query timeout after {step.TimeoutSeconds.Value}s)", 504, "timeout", 504, index);
                    }
                    throw new JaError("server error", $"database error at step {index}: {e.GetType().Name}: {e.Message}", 500, "server_error", 500, index);
                }
                if (step.ExpectedAffected is not null && Convert.ToInt64(result["affected"], CultureInfo.InvariantCulture) != step.ExpectedAffected.Value)
                {
                    throw new JaError("batch failed", $"step {index} affected {result["affected"]} rows, expected {step.ExpectedAffected.Value}", 409, "batch_failed", 409, index);
                }
                results.Add(result);
            }
            if (uploadsTable is not null)
            {
                await ClaimUploadsAsync(connection, transaction, uploadsTable, uploadsClaim!, cancellationToken);
            }
            if (idempotencyKey is not null)
            {
                await StoreIdempotencyBodyAsync(connection, transaction, idempotencyTable!, idempotencyKey,
                    new Dictionary<string, object?> { ["results"] = results }, cancellationToken);
            }
            await transaction.CommitAsync(cancellationToken);
            committed = true;
        }
        catch
        {
            if (!committed && !idempotencyRolledBack)
            {
                await transaction.RollbackAsync(CancellationToken.None);
            }
            throw;
        }

        return new JaV3Response(200, new Dictionary<string, object?> { ["results"] = results }, IsProblem: false);
    }

    /// <summary>
    /// Phase 1 of one batch step: shape checks, allowlist/kind/{filters}
    /// resolution, the shared-connection rule, the per-step auth hook and
    /// parameter validation (with $insertId references recorded). Returns the
    /// prepared step plus the batch's shared connection name/options (resolved
    /// from the first step, then enforced for every later one).
    /// </summary>
    private async Task<(PreparedBatchStep Step, string ConnectionName, JsonAdapterConnectionOptions? ConnectionOptions)> PrepareBatchStepAsync(HttpContext http, string method, object? stepValue, int index, string? sharedConnectionName, CancellationToken cancellationToken, string requestId)
    {
        if (stepValue is not Dictionary<string, object?> step)
        {
            throw new JaError("bad request", "batch step must be a JSON object", 400, "bad_request");
        }
        foreach (var key in step.Keys)
        {
            if (key is not ("name" or "params" or "expect"))
            {
                throw new JaError("bad request", $"unexpected step field {key}", 400, "bad_request");
            }
        }
        if (!step.TryGetValue("name", out var nameValue) || nameValue is not string name)
        {
            throw new JaError("bad request", "step name is missing or not a string", 400, "bad_request");
        }
        if (name.Length == 0 || !config.V3.Queries.TryGetValue(name, out var queryDef))
        {
            throw new JaError("unknown query", $"query name {name}", 404, "unknown_query");
        }
        // A name declared both inline and in the shared manifest is a
        // configuration problem (contract B.3.2), step-indexed like every
        // other batch failure tied to one step.
        if (config.V3.IsManifestDuplicate(name))
        {
            throw new JaError("server error", $"query {name} is declared both inline and in the query manifest", 500, "server_error", 500, index);
        }
        var kind = queryDef.Kind;
        if (kind is not ("read" or "write"))
        {
            throw new JaError("server error", $"query {name} declares no valid kind", 500, "server_error");
        }
        if (kind != "write")
        {
            throw new JaError("bad request", $"query {name} is a read", 400, "bad_request");
        }
        if (string.IsNullOrEmpty(queryDef.Sql))
        {
            throw new JaError("server error", $"query {name} has no sql", 500, "server_error");
        }
        if (queryDef.Sql.Contains("{filters}", StringComparison.Ordinal))
        {
            // Writes take no client filters; the marker would reach the
            // database as literal text. Refuse it as the configuration error it is.
            throw new JaError("server error", $"write query {name} must not contain a {{filters}} marker", 500, "server_error");
        }
        if (sharedConnectionName is not null && queryDef.Connection != sharedConnectionName)
        {
            throw new JaError("bad request", "all batch steps must use the same connection", 400, "bad_request");
        }
        var connectionName = sharedConnectionName ?? queryDef.Connection;
        if (!config.V3.Connections.TryGetValue(connectionName, out var connectionOptions))
        {
            throw new JaError("server error", $"query {name} names no configured connection", 500, "server_error");
        }

        var serverParams = await AuthorizeAsync(http, method, "write", name, cancellationToken, requestId);

        Dictionary<string, object?> requestParams = [];
        if (step.TryGetValue("params", out var paramsValue))
        {
            requestParams = paramsValue as Dictionary<string, object?>
                ?? throw new JaError("bad request", "params is not an object", 400, "bad_request");
        }

        long? expectedAffected = null;
        if (step.TryGetValue("expect", out var expectValue))
        {
            if (expectValue is not Dictionary<string, object?> expect
                || !expect.TryGetValue("affected", out var affectedValue)
                || expect.Count != 1)
            {
                throw new JaError("bad request", "expect must be an object with affected", 400, "bad_request");
            }
            expectedAffected = affectedValue switch
            {
                long count when count >= 0 => count,
                int count when count >= 0 => count,
                _ => throw new JaError("bad request", "expect.affected must be a non-negative integer", 400, "bad_request"),
            };
        }

        var validated = ValidateParameters(name, queryDef, requestParams, serverParams, index);
        var fingerprintStep = new Dictionary<string, object?>
        {
            ["name"] = name,
            ["params"] = requestParams,
            ["expect"] = step.TryGetValue("expect", out var expectForFingerprint) ? expectForFingerprint : null,
            ["server"] = BoundServerValues(queryDef, serverParams),
        };
        var preparedStep = new PreparedBatchStep(queryDef.Sql, EffectiveTimeout(queryDef), validated.Bindings, validated.ArrayValues, validated.InsertIdRefs, expectedAffected, fingerprintStep);
        return (preparedStep, connectionName, connectionOptions);
    }

    // --- upload claiming (contract B.9) -------------------------------------

    /// <summary>
    /// The <c>uploads</c> field of a v3 write/batch body (contract B.9): 1
    /// to 50 non-empty string paths, duplicates collapsed (claiming the same
    /// path twice in one request is one claim). An explicit null is treated
    /// as absent; any other shape is 400 bad_request before anything runs.
    /// </summary>
    private static List<string>? ParseUploadsClaim(object? value)
    {
        if (value is null)
        {
            return null;
        }
        if (value is not List<object?> items || items.Count < 1 || items.Count > 50)
        {
            throw new JaError("bad request", "uploads must hold 1 to 50 paths", 400, "bad_request");
        }
        var paths = new List<string>();
        foreach (var item in items)
        {
            if (item is not string path || path.Length == 0)
            {
                throw new JaError("bad request", "uploads entries must be non-empty strings", 400, "bad_request");
            }
            if (!paths.Contains(path))
            {
                paths.Add(path);
            }
        }
        return paths;
    }

    /// <summary>
    /// The configured upload tracking (contract B.9), or null when tracking
    /// is not configured: Uploads.Tracking names its connection and table.
    /// A table name that is not a plain or schema-qualified identifier is a
    /// configuration error (500) here, so the upload recorder, the claim
    /// path and the config check share one ruling; a non-positive
    /// TtlHours falls back to 24 (the check reports it).
    /// </summary>
    private static JsonAdapterUploadTrackingOptions? UploadTracking(JsonAdapterOptions config)
    {
        var tracking = config.Uploads.Tracking;
        if (tracking is null
            || string.IsNullOrEmpty(tracking.Connection)
            || string.IsNullOrEmpty(tracking.Table))
        {
            return null;
        }
        if (!V3ConfigCheck.IdempotencyTableValid(tracking.Table))
        {
            throw new JaError("server error", "configured uploads tracking table name is not a valid identifier", 500, "server_error");
        }
        return tracking;
    }

    /// <summary>Test seam mirror of the tracking read, for the upload handler.</summary>
    internal static JsonAdapterUploadTrackingOptions? TrackingForTest(JsonAdapterOptions config) => UploadTracking(config);

    /// <summary>
    /// The tracking table for a write on <paramref name="connection"/>
    /// (contract B.9): no tracking configured, or tracking on another
    /// connection, refuses the claim with 400 bad_request before anything
    /// runs. An invalid identifier answers 500 (see UploadTracking).
    /// </summary>
    private string UploadsTableFor(string connection)
    {
        var tracking = UploadTracking(config);
        if (tracking is null || tracking.Connection != connection)
        {
            throw new JaError("bad request", "uploads sent but upload tracking is not configured for this connection", 400, "bad_request");
        }
        return tracking.Table;
    }

    /// <summary>
    /// Marks the named rows claimed inside the caller's transaction (contract
    /// B.9). One UPDATE over the deduplicated paths must affect exactly as
    /// many rows as there are paths: an unknown or already-claimed path
    /// affects fewer, so the caller rolls back and answers 409
    /// upload_unclaimed. A database error answers 500 server_error.
    /// </summary>
    private static async Task ClaimUploadsAsync(DbConnection connection, DbTransaction transaction, string table, List<string> paths, CancellationToken cancellationToken)
    {
        var placeholders = new List<string>(paths.Count);
        for (var i = 0; i < paths.Count; i++)
        {
            placeholders.Add($"@ja_upload_{i}");
        }
        int affected;
        try
        {
            await using var command = IdempotencyCommand(connection, transaction,
                $"UPDATE {table} SET claimed = 1 WHERE claimed = 0 AND path IN ({string.Join(", ", placeholders)})");
            for (var i = 0; i < paths.Count; i++)
            {
                AddParameter(command, $"ja_upload_{i}", paths[i]);
            }
            affected = await command.ExecuteNonQueryAsync(cancellationToken);
        }
        catch (Exception e)
        {
            throw new JaError("server error", $"database error: {e.GetType().Name}: {e.Message}", 500, "server_error");
        }
        if (affected != paths.Count)
        {
            throw new JaError("upload not claimable", "an uploads path is unknown or already claimed", 409, "upload_unclaimed", 409);
        }
    }

    // --- idempotency keys (contract B.2.4) -----------------------------------

    /// <summary>
    /// The configured idempotency table of a connection: the site creates it
    /// and names it as IdempotencyTable on the V3 connection. No table
    /// configured means a keyed request is refused (400) before the write
    /// runs; a name that is not a plain or schema-qualified identifier is a
    /// configuration error (500).
    /// </summary>
    private static string IdempotencyTableFor(JsonAdapterConnectionOptions connectionOptions)
    {
        var table = connectionOptions.IdempotencyTable;
        if (string.IsNullOrEmpty(table))
        {
            throw new JaError("bad request", "Idempotency-Key sent but no idempotency table is configured for this connection", 400, "bad_request");
        }
        if (!V3ConfigCheck.IdempotencyTableValid(table))
        {
            throw new JaError("server error", "configured idempotency table name is not a valid identifier", 500, "server_error");
        }
        return table;
    }

    /// <summary>The server parameter values actually bound for one query, so the fingerprint covers them.</summary>
    private static Dictionary<string, object?> BoundServerValues(JsonAdapterV3QueryOptions queryDef, IReadOnlyDictionary<string, object?> serverParams)
    {
        var values = new Dictionary<string, object?>();
        foreach (var name in queryDef.ServerParams ?? [])
        {
            if (serverParams.TryGetValue(name, out var value))
            {
                values[name] = value;
            }
        }
        return values;
    }

    /// <summary>
    /// The opaque request fingerprint: a SHA-256 hash of the canonical JSON
    /// (object keys sorted, values tagged by type) of the query name(s),
    /// client parameter values, expectations and bound server values, in
    /// order. Adapter-defined and opaque (contract B.2.4).
    /// </summary>
    private static string Fingerprint(List<Dictionary<string, object?>> steps)
    {
        var canonical = steps.Select(step => Canonicalize(step)).ToList();
        var json = JsonSerializer.Serialize(canonical);
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(json))).ToLowerInvariant();
    }

    private static object? Canonicalize(object? value) => value switch
    {
        null => new Dictionary<string, object?> { ["t"] = "null" },
        string text => new Dictionary<string, object?> { ["t"] = "s", ["v"] = text },
        bool flag => new Dictionary<string, object?> { ["t"] = "b", ["v"] = flag },
        long integer => new Dictionary<string, object?> { ["t"] = "i", ["v"] = integer.ToString(CultureInfo.InvariantCulture) },
        int integer => new Dictionary<string, object?> { ["t"] = "i", ["v"] = integer.ToString(CultureInfo.InvariantCulture) },
        double floating => new Dictionary<string, object?> { ["t"] = "d", ["v"] = floating.ToString("R", CultureInfo.InvariantCulture) },
        float floating => new Dictionary<string, object?> { ["t"] = "d", ["v"] = floating.ToString("R", CultureInfo.InvariantCulture) },
        decimal number => new Dictionary<string, object?> { ["t"] = "d", ["v"] = number.ToString(CultureInfo.InvariantCulture) },
        Dictionary<string, object?> map => SortedCanonicalMap(map),
        List<object?> list => list.Select(Canonicalize).ToList(),
        _ => new Dictionary<string, object?> { ["t"] = "s", ["v"] = Convert.ToString(value, CultureInfo.InvariantCulture) },
    };

    /// <summary>Test seam: the fingerprint a keyed write with these steps produces.</summary>
    internal static string ComputeFingerprintForTest(List<Dictionary<string, object?>> steps) => Fingerprint(steps);

    private static Dictionary<string, object?> SortedCanonicalMap(Dictionary<string, object?> map)
    {
        var sorted = new Dictionary<string, object?>();
        foreach (var key in map.Keys.OrderBy(key => key, StringComparer.Ordinal))
        {
            sorted[key] = Canonicalize(map[key]);
        }
        return sorted;
    }

    private static DbCommand IdempotencyCommand(DbConnection connection, DbTransaction transaction, string sql)
    {
        var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = sql;
        return command;
    }

    private static void AddParameter(DbCommand command, string name, object? value)
    {
        var parameter = command.CreateParameter();
        parameter.ParameterName = ParameterPrefix + name;
        parameter.Value = value ?? DBNull.Value;
        command.Parameters.Add(parameter);
    }

    private static async Task InsertIdempotencyKeyAsync(DbConnection connection, DbTransaction transaction, string table, string key, string fingerprint, CancellationToken cancellationToken)
    {
        await using var command = IdempotencyCommand(connection, transaction,
            $"INSERT INTO {table} (idempotency_key, fingerprint, response_body, created_at) VALUES (@ja_key, @ja_fingerprint, NULL, @ja_created_at)");
        AddParameter(command, "ja_key", key);
        AddParameter(command, "ja_fingerprint", fingerprint);
        AddParameter(command, "ja_created_at", DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture));
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private static async Task StoreIdempotencyBodyAsync(DbConnection connection, DbTransaction transaction, string table, string key, Dictionary<string, object?> body, CancellationToken cancellationToken)
    {
        await using var command = IdempotencyCommand(connection, transaction,
            $"UPDATE {table} SET response_body = @ja_body WHERE idempotency_key = @ja_key");
        AddParameter(command, "ja_body", JsonSerializer.Serialize(body));
        AddParameter(command, "ja_key", key);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /// <summary>
    /// Reads the stored row for a key after the surrounding transaction has
    /// rolled back, or null when there is none. The read runs outside any
    /// transaction on the same connection.
    /// </summary>
    private static async Task<(string Fingerprint, string? Body)?> LookupIdempotencyAsync(DbConnection connection, string table, string key, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = $"SELECT fingerprint, response_body FROM {table} WHERE idempotency_key = @ja_key";
        AddParameter(command, "ja_key", key);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        if (!await reader.ReadAsync(cancellationToken))
        {
            return null;
        }
        var storedFingerprint = reader.IsDBNull(0) ? "" : reader.GetString(0);
        var storedBody = reader.IsDBNull(1) ? null : reader.GetString(1);
        return (storedFingerprint, storedBody);
    }

    /// <summary>
    /// Resolves a keyed request whose key insert failed, by looking the key
    /// up (contract B.2.4): same fingerprint with a body is a replay, a
    /// different fingerprint a mismatch, a body-less row a request still
    /// running. No row (or an unreadable table) answers the original error.
    /// The caller has already rolled its transaction back.
    /// </summary>
    private static async Task<JaV3Response> ResolveIdempotencyConflictAsync(DbConnection connection, string table, string key, string fingerprint, Exception failure, CancellationToken cancellationToken)
    {
        (string Fingerprint, string? Body)? row;
        try
        {
            row = await LookupIdempotencyAsync(connection, table, key, cancellationToken);
        }
        catch (Exception)
        {
            row = null;
        }
        if (row is not null)
        {
            if (!string.Equals(row.Value.Fingerprint, fingerprint, StringComparison.Ordinal))
            {
                throw new JaError("idempotency mismatch", "Idempotency-Key was already used for a different request", 409, "idempotency_mismatch", 409);
            }
            if (!string.IsNullOrEmpty(row.Value.Body)
                && JsonSerializer.Deserialize<Dictionary<string, object?>>(row.Value.Body!) is { } storedBody)
            {
                return new JaV3Response(200, storedBody, IsProblem: false) { Replayed = true };
            }
            throw new JaError("idempotency in progress", "another request with this Idempotency-Key is still running", 409, "idempotency_in_progress", 409);
        }
        throw new JaError("server error", $"database error: {failure.GetType().Name}: {failure.Message}", 500, "server_error");
    }

    /// <summary>
    /// Runs one keyed single write in a transaction with its key row
    /// (contract B.2.4): insert the key, run the write, store the success
    /// body, commit. Any failure rolls back, so a failed request leaves no
    /// key behind. A failed key insert rolls back and is resolved by lookup.
    /// </summary>
    private static async Task<JaV3Response> RunIdempotentAsync(
        DbConnection connection,
        string table,
        string key,
        string fingerprint,
        Func<DbTransaction, Task<Dictionary<string, object?>>> run,
        CancellationToken cancellationToken)
    {
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
        var committed = false;
        var rolledBack = false;
        try
        {
            try
            {
                await InsertIdempotencyKeyAsync(connection, transaction, table, key, fingerprint, cancellationToken);
            }
            catch (Exception insertFailure)
            {
                await transaction.RollbackAsync(CancellationToken.None);
                rolledBack = true;
                return await ResolveIdempotencyConflictAsync(connection, table, key, fingerprint, insertFailure, cancellationToken);
            }
            var body = await run(transaction);
            await StoreIdempotencyBodyAsync(connection, transaction, table, key, body, cancellationToken);
            await transaction.CommitAsync(cancellationToken);
            committed = true;
            return new JaV3Response(200, body, IsProblem: false);
        }
        catch
        {
            if (!committed && !rolledBack)
            {
                await transaction.RollbackAsync(CancellationToken.None);
            }
            throw;
        }
    }
}

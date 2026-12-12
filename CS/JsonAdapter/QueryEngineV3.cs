using System.Data.Common;
using System.Globalization;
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

    [GeneratedRegex(@"^[A-Za-z_][A-Za-z0-9_.]*$")]
    private static partial Regex ColumnPattern();

    /// <summary>
    /// The :name tokens of the configured SQL. A double colon is a cast, not
    /// a parameter; the allowlisted SQL is server-authored, so colons inside
    /// string literals stay out of scope.
    /// </summary>
    [GeneratedRegex(@"(?<!:):[A-Za-z_][A-Za-z0-9_]*")]
    private static partial Regex NamedParameterPattern();

    /// <summary>The page number never exceeds this even when the client asks for more (contract B.6, the v2 bound).</summary>
    public const int MaxPage = 10000;

    public async Task<JaV3Response> HandleAsync(HttpContext http, string method, CancellationToken cancellationToken)
    {
        var ip = http.Connection.RemoteIpAddress?.ToString();
        try
        {
            return await RunAsync(http, method, cancellationToken);
        }
        catch (JaError e)
        {
            var (status, code) = JaProblem.OfError(e);
            logger.Event(config, ip, "query refused: " + code, e.LogDetail);
            return new JaV3Response(status, JaProblem.Body(status, code, e.LogDetail, config.Debug, e.Step), IsProblem: true);
        }
        catch (Exception e)
        {
            var detail = e.GetType().Name + ": " + e.Message;
            logger.Event(config, ip, "query failed", detail);
            return new JaV3Response(500, JaProblem.Body(500, "server_error", detail, config.Debug), IsProblem: true);
        }
    }

    private async Task<JaV3Response> RunAsync(HttpContext http, string method, CancellationToken cancellationToken)
    {
        if (method is not ("GET" or "POST"))
        {
            throw new JaError("wrong method", $"method {method}", 405, "wrong_method");
        }

        string name;
        Dictionary<string, object?> requestParams = [];
        List<object?>? rawFilters = null;
        string? pageText = null;
        string? sizeText = null;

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
        }
        else
        {
            if (!Microsoft.Net.Http.Headers.MediaTypeHeaderValue.TryParse(http.Request.ContentType, out var mediaType)
                || !mediaType.MediaType.Equals("application/json", StringComparison.OrdinalIgnoreCase))
            {
                throw new JaError("unsupported type", $"content type {http.Request.ContentType} is not JSON", 415, "unsupported_type");
            }
            using var reader = new StreamReader(http.Request.Body);
            var raw = await reader.ReadToEndAsync(cancellationToken);
            var body = RequestPayload.TryParseJsonObject(raw)
                ?? throw new JaError("bad request", "request body is not a JSON object", 400, "bad_request");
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
                    if (key != "batch")
                    {
                        throw new JaError("bad request", $"unexpected body field {key}", 400, "bad_request");
                    }
                }
                return await RunBatchAsync(http, method, body["batch"], cancellationToken);
            }
            foreach (var key in body.Keys)
            {
                if (key is not ("name" or "params"))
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

        if (name.Length == 0 || !config.V3.Queries.TryGetValue(name, out var queryDef))
        {
            throw new JaError("unknown query", $"query name {name}", 404, "unknown_query");
        }

        var kind = queryDef.Kind;
        if (kind is not ("read" or "write"))
        {
            throw new JaError("server error", $"query {name} declares no valid kind", 500, "server_error");
        }
        if (method != (kind == "read" ? "GET" : "POST"))
        {
            throw new JaError("wrong method", $"{kind} query {name} called with {method}", 405, "wrong_method");
        }

        // Auth runs before connection and parameter work so refusals leak
        // nothing (contract B.8). The batch path authorizes every step through
        // the same helper.
        var serverParams = await AuthorizeAsync(http, method, kind, name, cancellationToken);

        if (!config.V3.Connections.TryGetValue(queryDef.Connection, out var connectionOptions))
        {
            throw new JaError("server error", $"query {name} names no configured connection", 500, "server_error");
        }
        await using var connection = JaDatabase.OpenConnection(connectionOptions.Provider, connectionOptions.ConnectionString);

        var sql = queryDef.Sql;
        var fragment = "1 = 1";
        var validated = ValidateParameters(name, queryDef, requestParams, serverParams);
        var bindings = validated.Bindings;
        var arrayValues = validated.ArrayValues;
        if (CountOccurrences(sql, "{filters}") > 1)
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
            if (requestParams.Keys.Any(key => key.StartsWith("ja_f", StringComparison.Ordinal)))
            {
                throw new JaError("server error", "parameter names starting with ja_f are reserved for filters", 500, "server_error");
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
            return await ExecuteWriteAsync(connection, sql, bindings, arrayValues, cancellationToken);
        }
        if (pageText is not null)
        {
            return await ExecutePagedAsync(connection, sql, fragment, bindings, arrayValues, pageText, sizeText, cancellationToken);
        }
        return await ExecuteReadAsync(connection, sql, fragment, bindings, arrayValues, cancellationToken);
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
            if (!allowed.Contains(column) || !ColumnPattern().IsMatch(column))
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

    private static async Task<JaV3Response> ExecuteWriteAsync(DbConnection connection, string sql, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, CancellationToken cancellationToken)
    {
        await using var command = Prepare(connection, sql, bindings, arrayValues);
        var affected = await command.ExecuteNonQueryAsync(cancellationToken);
        var body = new Dictionary<string, object?>
        {
            ["affected"] = affected,
        };
        var insertId = await JaDatabase.GetInsertIdAsync(connection, cancellationToken);
        if (insertId is not null)
        {
            body["insertId"] = insertId.Value;
        }
        return new JaV3Response(200, body, IsProblem: false);
    }

    private static async Task<JaV3Response> ExecuteReadAsync(DbConnection connection, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, CancellationToken cancellationToken)
    {
        await using var command = Prepare(connection, sql.Replace("{filters}", fragment), bindings, arrayValues);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var rows = await JaDatabase.ReadRowsAsync(reader);
        return new JaV3Response(200, new Dictionary<string, object?> { ["data"] = rows }, IsProblem: false);
    }

    /// <summary>
    /// Strict v3 paging (contract B.6): paging happens only when page is
    /// present; page and size must be integers, page below 1 or size below 1
    /// is refused, size above the maximum is clamped, a missing size uses the
    /// configured default, and the envelope reports the applied values and
    /// the COUNT(*) over the same filtered statement. size without page never
    /// reaches this path.
    /// </summary>
    private async Task<JaV3Response> ExecutePagedAsync(DbConnection connection, string sql, string fragment, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, string pageText, string? sizeText, CancellationToken cancellationToken)
    {
        var page = ParseInteger(pageText, "page");
        if (page < 1)
        {
            throw new JaError("bad request", "page is below 1", 400, "bad_request");
        }
        page = Math.Min(page, MaxPage);
        long size;
        if (sizeText is null)
        {
            size = Math.Max(1, config.Paging.DefaultSize);
        }
        else
        {
            size = ParseInteger(sizeText, "size");
            if (size < 1)
            {
                throw new JaError("bad request", "size is below 1", 400, "bad_request");
            }
            size = Math.Min(size, Math.Max(1, config.Paging.MaxSize));
        }

        var withFilters = sql.Replace("{filters}", fragment);
        long total;
        await using (var countCommand = Prepare(connection, $"SELECT COUNT(*) FROM ({withFilters}) AS ja_count", bindings, arrayValues))
        {
            total = Convert.ToInt64(await countCommand.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
        }

        var offset = checked((page - 1) * size);
        var pageBindings = new Dictionary<string, object?>(bindings)
        {
            ["ja_limit"] = size,
            ["ja_offset"] = offset,
        };
        // The dialect option (Paging.Dialect) picks the provider's paging
        // syntax: LIMIT/OFFSET for SQLite, PostgreSQL and MySQL, OFFSET/FETCH
        // for SQL Server. OFFSET is bound before the FETCH size there.
        var dialect = (config.Paging.Dialect ?? "").Trim().ToLowerInvariant();
        var pageSql = dialect == "offset_fetch"
            ? $"SELECT * FROM ({withFilters}) AS ja_page ORDER BY (SELECT NULL) OFFSET :ja_offset ROWS FETCH NEXT :ja_limit ROWS ONLY"
            : $"SELECT * FROM ({withFilters}) AS ja_page LIMIT :ja_limit OFFSET :ja_offset";
        await using var pageCommand = Prepare(connection, pageSql, pageBindings, arrayValues);
        await using var reader = await pageCommand.ExecuteReaderAsync(cancellationToken);
        var rows = await JaDatabase.ReadRowsAsync(reader);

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
    private static DbCommand Prepare(DbConnection connection, string sql, Dictionary<string, object?> bindings, Dictionary<string, List<object?>> arrayValues, DbTransaction? transaction = null)
    {
        var command = connection.CreateCommand();
        if (transaction is not null)
        {
            command.Transaction = transaction;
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

    private static int CountOccurrences(string text, string needle)
    {
        var count = 0;
        var index = 0;
        while ((index = text.IndexOf(needle, index, StringComparison.Ordinal)) >= 0)
        {
            count++;
            index += needle.Length;
        }
        return count;
    }

    /// <summary>
    /// The v3 auth gate (contract B.8), shared by single requests and batch
    /// steps: without a hook, writes are refused (logged) and reads run; a
    /// throwing hook is 403; deny is 403; unauthenticated is 401. On allow the
    /// hook's supplied server parameter values are returned.
    /// </summary>
    private async Task<IReadOnlyDictionary<string, object?>> AuthorizeAsync(HttpContext http, string method, string kind, string name, CancellationToken cancellationToken)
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
        var tokens = NamedParameterPattern().Matches(sql).Select(match => match.Value[1..]).Distinct().ToList();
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
        Dictionary<string, object?> Bindings,
        Dictionary<string, List<object?>> ArrayValues,
        Dictionary<string, int> InsertIdRefs,
        long? ExpectedAffected);

    /// <summary>
    /// Batch write (contract B.2.3): 1 to 50 write steps in one database
    /// transaction, all or nothing. The auth hook runs for every step and
    /// every step's parameters are validated before the transaction starts;
    /// then the steps run in order on one connection. Any database error, a
    /// failed expect.affected, or a missing referenced insert id rolls the
    /// whole batch back; refusals carry the failing step index.
    /// </summary>
    private async Task<JaV3Response> RunBatchAsync(HttpContext http, string method, object? batchValue, CancellationToken cancellationToken)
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
                var preparedStep = await PrepareBatchStepAsync(http, method, steps[index], index, connectionName, cancellationToken);
                prepared.Add(preparedStep.Step);
                connectionName = preparedStep.ConnectionName;
                connectionOptions = preparedStep.ConnectionOptions;
            }
            catch (JaError e) when (e.Step is null)
            {
                throw new JaError(e.ClientMessage, e.LogDetail, e.Status, e.ProblemCode, e.ProblemStatus, index);
            }
        }

        // Phase 2: one transaction on the shared connection. Every failure
        // rolls back; the transaction never stays open.
        await using var connection = JaDatabase.OpenConnection(connectionOptions!.Provider, connectionOptions.ConnectionString);
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
        var results = new List<Dictionary<string, object?>>(prepared.Count);
        var committed = false;
        try
        {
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
                    await using var command = Prepare(connection, step.Sql, bindings, step.ArrayValues, transaction);
                    var affected = await command.ExecuteNonQueryAsync(cancellationToken);
                    result = new Dictionary<string, object?> { ["affected"] = affected };
                    // The insert id is connection-scoped on these drivers
                    // (LastInsertRowId / last_insert_rowid()): inside a batch it
                    // still holds an earlier step's id after a step that
                    // inserted nothing, so read it only for INSERT/REPLACE
                    // statements (contract B.2.3). Single writes keep reading
                    // it unconditionally, exactly as before.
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
                    throw new JaError("server error", $"database error at step {index}: {e.GetType().Name}: {e.Message}", 500, "server_error", 500, index);
                }
                if (step.ExpectedAffected is not null && Convert.ToInt64(result["affected"], CultureInfo.InvariantCulture) != step.ExpectedAffected.Value)
                {
                    throw new JaError("batch failed", $"step {index} affected {result["affected"]} rows, expected {step.ExpectedAffected.Value}", 409, "batch_failed", 409, index);
                }
                results.Add(result);
            }
            await transaction.CommitAsync(cancellationToken);
            committed = true;
        }
        catch
        {
            if (!committed)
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
    private async Task<(PreparedBatchStep Step, string ConnectionName, JsonAdapterConnectionOptions? ConnectionOptions)> PrepareBatchStepAsync(HttpContext http, string method, object? stepValue, int index, string? sharedConnectionName, CancellationToken cancellationToken)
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

        var serverParams = await AuthorizeAsync(http, method, "write", name, cancellationToken);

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
        var preparedStep = new PreparedBatchStep(queryDef.Sql, validated.Bindings, validated.ArrayValues, validated.InsertIdRefs, expectedAffected);
        return (preparedStep, connectionName, connectionOptions);
    }
}

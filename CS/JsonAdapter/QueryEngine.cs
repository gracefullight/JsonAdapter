using System.Data.Common;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace JsonAdapter;

/// <summary>
/// The query engine: allowlisted queries per host, bound parameters,
/// validated filters and bounded paging, mirrored from the PHP reference
/// implementation (PHP/src/database.php). The contract is
/// docs/backend-contract.md.
/// </summary>
public sealed partial class QueryEngine(JsonAdapterOptions config, IJsonAdapterAuth? auth, JaLogger logger)
{
    /// <summary>The page number never exceeds this even when the client asks for more.</summary>
    public const int MaxPage = 10000;

    /// <summary>
    /// The only signs an adapter accepts, mapped to fixed SQL operators. The
    /// client already sends value arrays for in/i, notin/ni and btw/between;
    /// the adapter re-validates everything regardless.
    /// </summary>
    private static readonly Dictionary<string, string> SignOperators = new(StringComparer.Ordinal)
    {
        ["eq"] = "=",
        ["ne"] = "<>",
        ["lt"] = "<",
        ["le"] = "<=",
        ["gt"] = ">",
        ["ge"] = ">=",
        ["like"] = "LIKE",
        ["in"] = "IN",
        ["i"] = "IN",
        ["notin"] = "NOT IN",
        ["ni"] = "NOT IN",
        ["btw"] = "BETWEEN",
        ["between"] = "BETWEEN",
    };

    [GeneratedRegex(@"^[A-Za-z_][A-Za-z0-9_.]*$")]
    private static partial Regex ColumnPattern();

    /// <summary>
    /// Entry point of the query endpoint: an HTTP status and a response body.
    /// Expected refusals are HTTP 200 with code 0 so the client's success
    /// handler can read the message; only unhandled failures answer 5xx.
    /// </summary>
    public async Task<(int Status, Dictionary<string, object?> Body)> HandleAsync(HttpContext http, string method, Dictionary<string, object?> payload, CancellationToken cancellationToken)
    {
        var ip = http.Connection.RemoteIpAddress?.ToString();
        try
        {
            return await RunAsync(http, method, payload, cancellationToken);
        }
        catch (JaError e)
        {
            logger.Event(config, ip, "query refused: " + e.ClientMessage, e.LogDetail);
            return (e.Status, JaResponse.ErrorBody(config, e.ClientMessage, e.LogDetail));
        }
        catch (Exception e)
        {
            var detail = e.GetType().Name + ": " + e.Message;
            logger.Event(config, ip, "query failed", detail);
            return (500, JaResponse.ErrorBody(config, "server error", detail));
        }
    }

    private async Task<(int, Dictionary<string, object?>)> RunAsync(HttpContext http, string method, Dictionary<string, object?> payload, CancellationToken cancellationToken)
    {
        if (method is not ("GET" or "POST" or "PUT" or "DELETE"))
        {
            throw new JaError("method not allowed", $"method {method}", 405);
        }

        var type = Field(payload, "ja_type") as string;
        if (type is not ("getDBFunc" or "getDBCust" or "setDBFunc"))
        {
            throw new JaError("bad request", $"ja_type {type ?? "NULL"}");
        }

        // Auth runs before host and name lookups so refusals leak nothing.
        var isWrite = type == "setDBFunc" && method != "GET";
        if (auth is not null)
        {
            var allowed = await auth.AuthorizeAsync(new JsonAdapterAuthContext { Method = method, IsWrite = isWrite, Http = http }, cancellationToken);
            if (!allowed)
            {
                throw new JaError("unauthorized", $"auth hook denied {method} {type}");
            }
        }
        else if (isWrite)
        {
            throw new JaError("unauthorized", "auth hook is not configured; writes are refused");
        }

        var hostName = Field(payload, "ja_host") as string ?? "";
        var hostKey = hostName.Length == 0 ? config.DefaultHost : hostName;
        if (hostKey.Length == 0 || !config.Hosts.TryGetValue(hostKey, out var host))
        {
            throw new JaError("unknown host", $"ja_host {(hostName.Length == 0 ? "missing" : hostName)}");
        }

        var name = Field(payload, "ja_name") as string;
        if (string.IsNullOrEmpty(name))
        {
            throw new JaError("unknown query", "ja_name missing");
        }
        if (!host.Queries.TryGetValue(name, out var queryDef) || string.IsNullOrEmpty(queryDef.Sql))
        {
            throw new JaError("unknown query", $"ja_name {name} on host {hostKey}");
        }

        CheckMethodType(method, type, queryDef, name);

        var sql = queryDef.Sql.TrimEnd(' ', '\t', '\r', '\n', ';');
        var filters = NormalizeFilters(Field(payload, "ja_filter"));
        var markerCount = CountOccurrences(sql, "{filters}");
        if (markerCount > 1)
        {
            throw new JaError("server error", $"query {name} has more than one {{filters}} marker", 500);
        }
        if (filters.Count > 0 && markerCount == 0)
        {
            // Refusing beats dropping a condition: without its WHERE a targeted
            // update or delete becomes a full-table write.
            throw new JaError("invalid filter", $"query {name} does not accept filters");
        }

        var (fragment, filterValues) = BuildFilters(queryDef, filters, Math.Max(1, config.Filters.MaxInValues));
        var bindings = MergeBindings(sql, NormalizeParams(Field(payload, "ja_param")), filterValues);

        await using var connection = OpenDatabase(host);

        if (isWrite)
        {
            return await ExecuteWriteAsync(connection, sql, fragment, bindings, cancellationToken);
        }
        if (method != "GET" || !PagingRequested(payload))
        {
            return await ExecuteReadAsync(connection, sql, fragment, bindings, cancellationToken);
        }
        return await ExecutePagedAsync(connection, payload, sql, fragment, bindings, cancellationToken);
    }

    /// <summary>GET reads only; writes need setDBFunc and a write-marked query; getDBCust needs the custom flag (off by default).</summary>
    private static void CheckMethodType(string method, string type, JsonAdapterQueryOptions queryDef, string name)
    {
        if (method == "GET")
        {
            if (type == "setDBFunc" || queryDef.Write)
            {
                throw new JaError("query type not allowed", $"GET cannot run {type} query {name}");
            }
            if (type == "getDBCust" && !queryDef.Custom)
            {
                throw new JaError("query type not allowed", $"getDBCust refused for {name}");
            }
            return;
        }

        if (type != "setDBFunc")
        {
            throw new JaError("query type not allowed", $"{method} needs setDBFunc, got {type}");
        }
        if (!queryDef.Write)
        {
            throw new JaError("query type not allowed", $"query {name} is not marked as a write");
        }
    }

    /// <summary>
    /// Validates every filter and builds the SQL fragment for the {filters}
    /// marker plus its bound values. Columns come from the query's allowed
    /// list and are regex-checked; signs map through SignOperators; every
    /// value is bound, never concatenated.
    /// </summary>
    private static (string Fragment, List<object?> Values) BuildFilters(JsonAdapterQueryOptions queryDef, List<object?> filters, int maxInValues)
    {
        var allowed = queryDef.Filters ?? [];
        var parts = new List<string>();
        var values = new List<object?>();

        foreach (var entry in filters)
        {
            if (entry is not Dictionary<string, object?> filter)
            {
                throw new JaError("invalid filter", "filter entry is not an object");
            }
            var column = Field(filter, "column") as string;
            var sign = Field(filter, "sign") as string;
            var value = Field(filter, "value") ?? "";
            var format = Field(filter, "format") ?? "";

            if (column is null || sign is null)
            {
                throw new JaError("invalid filter", "column or sign missing");
            }
            if (!allowed.Contains(column) || !ColumnPattern().IsMatch(column))
            {
                throw new JaError("invalid filter", $"column {column} not allowed");
            }

            if (!SignOperators.TryGetValue(sign.ToLowerInvariant(), out var op))
            {
                throw new JaError("invalid filter", $"sign {sign} not allowed");
            }

            List<object?> scalarValues;
            if (op == "BETWEEN")
            {
                var list = ValueList(value);
                if (list.Count != 2)
                {
                    throw new JaError("invalid filter", "BETWEEN needs exactly 2 values");
                }
                scalarValues = ScalarList(list);
            }
            else if (op is "IN" or "NOT IN")
            {
                var list = ValueList(value);
                if (list.Count < 1 || list.Count > maxInValues)
                {
                    throw new JaError("invalid filter", $"IN list must hold 1 to {maxInValues} values");
                }
                scalarValues = ScalarList(list);
            }
            else
            {
                if (value is not (null or string or long or double or bool))
                {
                    throw new JaError("invalid filter", "value must be scalar");
                }
                scalarValues = [value];
            }

            scalarValues = FormatValues(scalarValues, format);

            parts.Add(op switch
            {
                "BETWEEN" => $"{column} BETWEEN ? AND ?",
                "IN" or "NOT IN" => $"{column} {op} ({string.Join(", ", Enumerable.Repeat("?", scalarValues.Count))})",
                _ => $"{column} {op} ?",
            });
            values.AddRange(scalarValues);
        }

        return (parts.Count == 0 ? "1 = 1" : string.Join(" AND ", parts), values);
    }

    /// <summary>BETWEEN and IN take an array; a flat object binds as its values in key order, the shape the JSON body allows.</summary>
    private static List<object?> ValueList(object? value) => value switch
    {
        List<object?> list => list,
        Dictionary<string, object?> dictionary => dictionary.Values.ToList(),
        _ => [],
    };

    private static List<object?> ScalarList(List<object?> values)
    {
        foreach (var value in values)
        {
            if (value is not (null or string or long or double or bool))
            {
                throw new JaError("invalid filter", "filter values must be scalar");
            }
        }
        return values;
    }

    /// <summary>Applies the DATE formatting hint; unknown hints are ignored and never change the operator or the column.</summary>
    private static List<object?> FormatValues(List<object?> values, object? format)
    {
        if (format is not string hint || !hint.Equals("DATE", StringComparison.OrdinalIgnoreCase))
        {
            return values;
        }
        for (var i = 0; i < values.Count; i++)
        {
            if (values[i] is string text)
            {
                if (DateTime.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsed))
                {
                    values[i] = parsed.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                }
            }
            else if (values[i] is long number
                && number is >= 10000000 and <= 99999999
                && DateTime.TryParseExact(number.ToString(CultureInfo.InvariantCulture), "yyyyMMdd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var compact))
            {
                values[i] = compact.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            }
        }
        return values;
    }

    /// <summary>
    /// ja_param is a flat list of scalars; a flat object binds as its values
    /// in key order (the shape the README examples send). Deeper nesting is
    /// refused.
    /// </summary>
    private static List<object?> NormalizeParams(object? ps)
    {
        // No ja_param at all binds nothing (PHP passes $payload['ja_param'] ?? []).
        if (ps is null)
        {
            return [];
        }
        // PHP's parse_str hands indexed keys as an array too, so a Dictionary
        // is accepted here the same way ja_normalize_filters accepts one.
        var list = ps switch
        {
            List<object?> items => items,
            Dictionary<string, object?> entries => entries.Values.ToList(),
            _ => throw new JaError("invalid parameter", "ja_param must be an array"),
        };
        var values = new List<object?>(list.Count);
        foreach (var param in list)
        {
            if (param is null or string or long or double or bool)
            {
                values.Add(param);
                continue;
            }
            var items = param switch
            {
                List<object?> nested => nested,
                Dictionary<string, object?> dictionary => dictionary.Values.ToList(),
                _ => throw new JaError("invalid parameter", "ja_param element is not scalar or a flat object"),
            };
            foreach (var item in items)
            {
                if (item is List<object?> or Dictionary<string, object?>)
                {
                    throw new JaError("invalid parameter", "ja_param is nested too deep");
                }
                values.Add(item);
            }
        }
        return values;
    }

    private static List<object?> NormalizeFilters(object? filters) => filters switch
    {
        null => [],
        List<object?> list => list,
        Dictionary<string, object?> dictionary => dictionary.Values.ToList(),
        _ => throw new JaError("invalid filter", "ja_filter must be an array"),
    };

    /// <summary>Textual placeholder order decides binding order: parameters bound before the {filters} marker, then the filter values, then the rest.</summary>
    private static List<object?> MergeBindings(string originalSql, List<object?> ps, List<object?> filterValues)
    {
        var markerPos = originalSql.IndexOf("{filters}", StringComparison.Ordinal);
        var before = markerPos < 0 ? 0 : CountPlaceholders(originalSql.AsSpan(0, markerPos));
        var merged = new List<object?>(ps.Count + filterValues.Count);
        merged.AddRange(ps.Take(before));
        merged.AddRange(filterValues);
        merged.AddRange(ps.Skip(before));
        return merged;
    }

    private static DbConnection OpenDatabase(JsonAdapterHostOptions host)
    {
        if (string.IsNullOrEmpty(host.Provider))
        {
            throw new JaError("server error", "host provider is missing", 500);
        }
        if (string.IsNullOrEmpty(host.ConnectionString))
        {
            throw new JaError("server error", "host connection string is missing", 500);
        }
        DbProviderFactory factory;
        try
        {
            factory = DbProviderFactories.GetFactory(host.Provider);
        }
        catch (Exception e)
        {
            throw new JaError("server error", $"provider {host.Provider} is not registered: {e.Message}", 500);
        }
        var connection = factory.CreateConnection();
        if (connection is null)
        {
            throw new JaError("server error", $"provider {host.Provider} created no connection", 500);
        }
        connection.ConnectionString = host.ConnectionString;
        try
        {
            connection.Open();
        }
        catch (Exception e)
        {
            connection.Dispose();
            throw new JaError("server error", $"database connection failed: {e.Message}", 500);
        }
        return connection;
    }

    /// <summary>
    /// Prepares after checking the placeholder count, so a config/client mismatch is a refusal instead of a database error.
    /// The config's ? placeholders are rewritten to named @p0… parameters: Microsoft.Data.Sqlite only binds
    /// collection parameters by name, so an unnamed ? would stay unbound ("Must add values for the
    /// following parameters"). Named parameters work across the common ADO.NET providers.
    /// </summary>
    private static DbCommand Prepare(DbConnection connection, string sql, List<object?> bindings)
    {
        var placeholderCount = CountPlaceholders(sql);
        if (placeholderCount != bindings.Count)
        {
            throw new JaError("invalid parameter", $"statement needs {placeholderCount} bound values, got {bindings.Count}");
        }
        var command = connection.CreateCommand();
        command.CommandText = NamePlaceholders(sql);
        for (var i = 0; i < bindings.Count; i++)
        {
            var parameter = command.CreateParameter();
            parameter.ParameterName = "@p" + i.ToString(CultureInfo.InvariantCulture);
            parameter.Value = bindings[i] ?? DBNull.Value;
            command.Parameters.Add(parameter);
        }
        return command;
    }

    /// <summary>Rewrites every ? into the named @p0, @p1, … parameter, in occurrence order — the same occurrences CountPlaceholders counts.</summary>
    private static string NamePlaceholders(string sql)
    {
        var named = new StringBuilder(sql.Length);
        var index = 0;
        foreach (var character in sql)
        {
            if (character == '?')
            {
                named.Append("@p").Append(index.ToString(CultureInfo.InvariantCulture));
                index++;
                continue;
            }
            named.Append(character);
        }
        return named.ToString();
    }

    private static async Task<(int, Dictionary<string, object?>)> ExecuteWriteAsync(DbConnection connection, string sql, string fragment, List<object?> bindings, CancellationToken cancellationToken)
    {
        await using var command = Prepare(connection, sql.Replace("{filters}", fragment), bindings);
        var affected = await command.ExecuteNonQueryAsync(cancellationToken);
        var data = new Dictionary<string, object?>
        {
            ["affected"] = affected,
        };
        var insertId = await TryGetInsertIdAsync(connection, cancellationToken);
        if (insertId is not null)
        {
            data["insert_id"] = insertId;
        }
        return (200, new Dictionary<string, object?> { ["code"] = 1, ["data"] = data });
    }

    private static async Task<(int, Dictionary<string, object?>)> ExecuteReadAsync(DbConnection connection, string sql, string fragment, List<object?> bindings, CancellationToken cancellationToken)
    {
        await using var command = Prepare(connection, sql.Replace("{filters}", fragment), bindings);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var rows = await ReadRowsAsync(reader);
        return (200, new Dictionary<string, object?> { ["code"] = 1, ["data"] = rows });
    }

    /// <summary>
    /// Bounded paging. Everything the client sends lives inside ja_paging: an
    /// object (the GET query-string shape ja_paging[page]/ja_paging[size], or
    /// the JSON body shape {"page":..,"size":..}) carries the requested page
    /// and size, while true/"true"/1 means page 1 at the default size. Unknown
    /// or invalid fields fall back to the defaults; the size is capped at
    /// paging.MaxSize and the page at MaxPage. The total comes from COUNT(*)
    /// over the same filtered statement, and the page adds LIMIT/OFFSET
    /// bindings after the rest.
    /// </summary>
    private async Task<(int, Dictionary<string, object?>)> ExecutePagedAsync(DbConnection connection, Dictionary<string, object?> payload, string sql, string fragment, List<object?> bindings, CancellationToken cancellationToken)
    {
        var defaultSize = Math.Max(1, config.Paging.DefaultSize);
        var maxSize = Math.Max(1, config.Paging.MaxSize);

        int size;
        int page;
        if (Field(payload, "ja_paging") is Dictionary<string, object?> requested)
        {
            size = IntParam(Field(requested, "size"), defaultSize);
            page = IntParam(Field(requested, "page"), 1);
        }
        else
        {
            size = defaultSize;
            page = 1;
        }

        size = Math.Max(1, Math.Min(size, maxSize));
        page = Math.Max(1, Math.Min(page, MaxPage));
        var offset = (page - 1) * size;

        var withFilters = sql.Replace("{filters}", fragment);

        long total;
        await using (var countCommand = Prepare(connection, $"SELECT COUNT(*) FROM ({withFilters}) AS ja_count", bindings))
        {
            total = Convert.ToInt64(await countCommand.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
        }

        List<object?> pageBindings = [..bindings, size, offset];
        await using var pageCommand = Prepare(connection, $"SELECT * FROM ({withFilters}) AS ja_page LIMIT ? OFFSET ?", pageBindings);
        await using var reader = await pageCommand.ExecuteReaderAsync(cancellationToken);
        var rows = await ReadRowsAsync(reader);

        return (200, new Dictionary<string, object?>
        {
            ["code"] = 1,
            ["data"] = rows,
            ["page"] = new Dictionary<string, object?>
            {
                ["page"] = page,
                ["size"] = size,
                ["total"] = total,
                ["total_pages"] = (int)Math.Ceiling(total / (double)size),
            },
        });
    }

    /// <summary>
    /// ja_paging decides whether a read pages: an object carries page and
    /// size, the scalar forms true/"true"/1 request page 1 at the default
    /// size, and everything falsy or unlisted means no paging.
    /// </summary>
    private static bool PagingRequested(Dictionary<string, object?> payload) => Field(payload, "ja_paging") switch
    {
        Dictionary<string, object?> => true,
        bool flag => flag,
        string text => text.Trim().ToLowerInvariant() is "true" or "1",
        long number => number == 1,
        double number => number == 1,
        _ => false,
    };

    private static async Task<List<Dictionary<string, object?>>> ReadRowsAsync(DbDataReader reader)
    {
        var rows = new List<Dictionary<string, object?>>();
        while (await reader.ReadAsync())
        {
            var row = new Dictionary<string, object?>(reader.FieldCount, StringComparer.Ordinal);
            for (var i = 0; i < reader.FieldCount; i++)
            {
                row[reader.GetName(i)] = reader.IsDBNull(i) ? null : reader.GetValue(i);
            }
            rows.Add(row);
        }
        return rows;
    }

    /// <summary>
    /// DbCommand has no portable last-insert-id. The well-known driver
    /// properties cover MySQL (LastInsertedId); Microsoft.Data.Sqlite exposes
    /// none at all, so there the engine's own last_insert_rowid() is read on
    /// the same connection. Providers with neither report no insert_id, as
    /// the contract allows.
    /// </summary>
    private static async Task<string?> TryGetInsertIdAsync(DbConnection connection, CancellationToken cancellationToken)
    {
        foreach (var propertyName in (string[])["LastInsertRowId", "LastInsertedId", "LastInsertId"])
        {
            var property = connection.GetType().GetProperty(propertyName);
            if (property is null || property.GetIndexParameters().Length > 0 || !typeof(IConvertible).IsAssignableFrom(property.PropertyType))
            {
                continue;
            }
            if (property.GetValue(connection) is IConvertible convertible)
            {
                var value = convertible.ToInt64(CultureInfo.InvariantCulture);
                if (value != 0)
                {
                    return value.ToString(CultureInfo.InvariantCulture);
                }
            }
        }
        if (!connection.GetType().FullName.StartsWith("Microsoft.Data.Sqlite", StringComparison.Ordinal))
        {
            return null;
        }
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT last_insert_rowid()";
        var reported = await command.ExecuteScalarAsync(cancellationToken);
        if (reported is null or DBNull)
        {
            return null;
        }
        var rowId = Convert.ToInt64(reported, CultureInfo.InvariantCulture);
        return rowId == 0 ? null : rowId.ToString(CultureInfo.InvariantCulture);
    }

    private static object? Field(Dictionary<string, object?> payload, string key) => payload.TryGetValue(key, out var value) ? value : null;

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

    private static int CountPlaceholders(ReadOnlySpan<char> text)
    {
        var count = 0;
        foreach (var character in text)
        {
            if (character == '?')
            {
                count++;
            }
        }
        return count;
    }

    /// <summary>An integer passes through, a digits-only string parses, anything else falls back to the default.</summary>
    private static int IntParam(object? value, int defaultValue) => value switch
    {
        int number => number,
        long number => number is >= int.MinValue and <= int.MaxValue ? (int)number : defaultValue,
        string text when text.Length is > 0 and <= 18 && DigitsOnly(text)
            && long.TryParse(text, CultureInfo.InvariantCulture, out var parsed)
            && parsed is >= int.MinValue and <= int.MaxValue => (int)parsed,
        _ => defaultValue,
    };

    private static bool DigitsOnly(string text)
    {
        foreach (var character in text)
        {
            if (character is < '0' or > '9')
            {
                return false;
            }
        }
        return true;
    }
}

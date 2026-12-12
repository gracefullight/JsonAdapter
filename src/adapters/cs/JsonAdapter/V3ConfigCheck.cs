using System.Text.RegularExpressions;

namespace JsonAdapter;

/// <summary>
/// The v3 configuration check (docs/backend-contract.md Part B, "configuration
/// check"): validates every v3 query definition ahead of requests and returns
/// the complete list of problems — one plain sentence per problem, prefixed
/// with the query name — instead of reporting the first failure at request
/// time. The request path is unchanged: QueryEngineV3 keeps refusing the same
/// broken query with the same 500; this routine only reports the same problems
/// earlier (logged at application start, never fatal).
///
/// The helpers here are the single reading of the placeholder tokens, the
/// column identifier pattern and the idempotency table identifier pattern;
/// QueryEngineV3 calls them too, so the two cannot drift.
/// </summary>
public static partial class V3ConfigCheck
{
    /// <summary>
    /// The :name tokens of a statement. A double colon is a cast, not a
    /// parameter; the allowlisted SQL is server-authored, so colons inside
    /// string literals stay out of scope.
    /// </summary>
    [GeneratedRegex(@"(?<!:):[A-Za-z_][A-Za-z0-9_]*")]
    private static partial Regex NamedParameterPattern();

    /// <summary>The filter column identifier the engine enforces (contract B.5).</summary>
    [GeneratedRegex(@"^[A-Za-z_][A-Za-z0-9_.]*$")]
    private static partial Regex ColumnPattern();

    /// <summary>
    /// The configured idempotency table name (contract B.2.4): a plain or
    /// schema-qualified identifier, interpolated into the key SQL only after
    /// this check.
    /// </summary>
    [GeneratedRegex(@"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$")]
    private static partial Regex IdempotencyTablePattern();

    /// <summary>The distinct :name placeholder names of a statement, in first-use order, without the colon.</summary>
    internal static List<string> SqlPlaceholders(string sql)
    {
        var names = new List<string>();
        foreach (Match match in NamedParameterPattern().Matches(sql ?? ""))
        {
            var name = match.Value[1..];
            if (!names.Contains(name))
            {
                names.Add(name);
            }
        }
        return names;
    }

    /// <summary>True when a configured idempotency table name is a valid identifier (contract B.2.4).</summary>
    internal static bool IdempotencyTableValid(string table) => IdempotencyTablePattern().IsMatch(table);

    /// <summary>True when a filter column name matches the identifier pattern the engine enforces.</summary>
    internal static bool ColumnValid(string column) => ColumnPattern().IsMatch(column);

    /// <summary>Counts the {filters} markers of a statement.</summary>
    internal static int CountMarkers(string sql) => CountOccurrences(sql ?? "", "{filters}");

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
    /// True when a declared parameter name collides with a name the engine
    /// generates itself: the filter bindings (ja_f0, ja_f1, … — plus their
    /// BETWEEN/IN splits ja_f0a/ja_f0b/ja_f0_0), the paging bindings
    /// (ja_limit, ja_offset) and the array-expansion bindings (ja_a1_0, …).
    /// Binding by that name would silently overwrite the generated value, so
    /// the check reports it instead — the same ja_f prefix QueryEngineV3
    /// refuses when a filtered read carries one, and the paging bindings it
    /// adds under those two exact names.
    /// </summary>
    internal static bool ParamNameReserved(string name) =>
        name is "ja_limit" or "ja_offset" || FilterParamNameReserved(name)
        || Regex.IsMatch(name, @"^ja_a\d+_\d+$")
        || Regex.IsMatch(name, @"^ja_k\d+_\d+$");

    /// <summary>
    /// True when a name collides with a filter binding QueryEngineV3.BuildFilters
    /// generates (ja_f&lt;digits&gt;, plus BETWEEN/IN splits ja_f0a/ja_f0b/ja_f0_0
    /// in the shared families). This is the request path's refusal only: it
    /// stays no wider than the ja_f guard the branch always had (narrowed to
    /// the real generated shapes), so a filtered read declaring ja_limit,
    /// ja_offset or a ja_a… name — reported by the configuration check —
    /// keeps answering as before instead of becoming a new 500.
    /// </summary>
    internal static bool FilterParamNameReserved(string name) =>
        Regex.IsMatch(name, @"^ja_f\d+(?:[ab]|_\d+)?$");

    /// <summary>
    /// The configuration problems of one query's Keyset declaration (contract
    /// B.3/B.6): a read-only declaration of 1 to 3 columns, each matching the
    /// filter column identifier, none repeated, order asc|desc. The columns
    /// must be NOT NULL and together identify a row uniquely (end with a
    /// unique key) — a schema requirement documented wherever a keyset is
    /// declared. QueryEngineV3.KeysetColumns applies the same rules at
    /// request time, so the two cannot drift.
    /// </summary>
    internal static List<string> KeysetProblems(JsonAdapterV3QueryOptions queryDef)
    {
        var problems = new List<string>();
        if (queryDef.Keyset is null)
        {
            return problems;
        }
        if (queryDef.Kind == "write")
        {
            problems.Add("a write query must not declare a keyset.");
            return problems;
        }
        if (queryDef.Keyset.Count < 1 || queryDef.Keyset.Count > 3)
        {
            problems.Add("the keyset must declare 1 to 3 columns.");
            return problems;
        }
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in queryDef.Keyset)
        {
            var column = entry.Column ?? "";
            if (!ColumnValid(column))
            {
                problems.Add("a keyset column is not a valid identifier.");
                continue;
            }
            if (!seen.Add(column))
            {
                problems.Add($"keyset column {column} is repeated.");
            }
            if (entry.Order is not ("asc" or "desc"))
            {
                problems.Add($"keyset column {column} must declare order asc or desc.");
            }
        }
        return problems;
    }

    /// <summary>
    /// The complete list of v3 configuration problems: one plain sentence
    /// each, prefixed with the query name (<c>name: sentence</c>); connection
    /// problems name the connection instead (<c>connection name: …</c>); the
    /// paging dialect problem carries no prefix. An empty list means the
    /// configuration is valid.
    /// </summary>
    public static List<string> Check(JsonAdapterOptions config)
    {
        var problems = new List<string>();

        // The shared query manifest (contract B.3.2): a missing or
        // unparsable manifest is reported (inline queries are still checked
        // and still serve); a name declared in both places is reported once
        // here and skipped in the per-query loop below by keeping the
        // inline definition there, so it is not double-reported.
        if (config.V3.ManifestBroken)
        {
            problems.Add($"the configured query manifest ({config.V3.Manifest}) could not be read or parsed.");
        }
        if (config.V3.ManifestQueries is not null)
        {
            foreach (var name in config.V3.ManifestQueries.Keys)
            {
                if (config.V3.IsManifestDuplicate(name))
                {
                    problems.Add($"{name}: the query is declared both inline and in the query manifest.");
                }
            }
        }

        // A configured idempotency table name must be a plain or
        // schema-qualified identifier (the rule IdempotencyTableFor applies
        // at request time); an unset one is fine (keyed writes then refuse
        // 400).
        foreach (var (connectionName, connection) in config.V3.Connections)
        {
            var table = connection.IdempotencyTable;
            if (!string.IsNullOrEmpty(table) && !IdempotencyTableValid(table))
            {
                problems.Add($"connection {connectionName}: the configured idempotency table name is not a valid identifier.");
            }
        }

        // Upload tracking (contract B.9.1): the configured table name must
        // be a plain or schema-qualified identifier (the rule the upload
        // recorder and the claim path apply at request time), its
        // connection must exist, and TtlHours must be positive when the
        // block is present. Unset tracking is fine.
        if (config.Uploads.Tracking is { } tracking)
        {
            if (string.IsNullOrEmpty(tracking.Table) || !IdempotencyTableValid(tracking.Table))
            {
                problems.Add("the configured uploads tracking table name is not a valid identifier.");
            }
            if (string.IsNullOrEmpty(tracking.Connection) || !config.V3.Connections.ContainsKey(tracking.Connection))
            {
                problems.Add("the uploads tracking connection it names does not exist.");
            }
            if (tracking.TtlHours <= 0)
            {
                problems.Add("the configured uploads tracking ttl_hours must be a positive number.");
            }
        }

        // The paging dialect (.NET Paging.Dialect, Classic ASP
        // paging.dialect) must name a known dialect; adapters without the
        // setting page with LIMIT/OFFSET only. An unknown value falls back
        // to LIMIT at request time (V3PortabilityTests), so this only
        // reports it.
        var dialect = (config.Paging.Dialect ?? "").Trim().ToLowerInvariant();
        if (dialect.Length > 0 && dialect is not ("limit" or "offset_fetch"))
        {
            problems.Add($"the configured paging dialect \"{config.Paging.Dialect}\" is not valid; use \"limit\" or \"offset_fetch\".");
        }

        // Query time limits (contract B.3.1): the adapter-wide default and
        // every per-query Timeout must be positive integers in whole
        // seconds when set. Unset means no limit.
        if (config.V3.QueryTimeout is <= 0)
        {
            problems.Add("the configured default query timeout (V3.QueryTimeout) must be a positive integer in whole seconds.");
        }

        foreach (var (name, queryDef) in config.V3.Queries)
        {
            if (queryDef.Timeout is <= 0)
            {
                problems.Add($"{name}: timeout must be a positive integer in whole seconds.");
            }
            var kind = queryDef.Kind;
            if (kind is not ("read" or "write"))
            {
                problems.Add($"{name}: kind must be read or write.");
            }
            var sql = queryDef.Sql ?? "";
            var hasSql = !string.IsNullOrWhiteSpace(sql);
            if (!hasSql)
            {
                problems.Add($"{name}: sql is missing or empty.");
            }
            var connection = queryDef.Connection ?? "";
            if (connection.Length == 0 || !config.V3.Connections.ContainsKey(connection))
            {
                problems.Add($"{name}: the connection it names does not exist.");
            }

            var declared = queryDef.Params ?? [];
            var serverDeclared = queryDef.ServerParams ?? [];
            var arrayDeclared = queryDef.ArrayParams ?? [];
            foreach (var serverName in serverDeclared)
            {
                if (declared.Contains(serverName))
                {
                    problems.Add($"{name}: server parameter {serverName} is also declared as a client parameter.");
                }
            }
            foreach (var arrayName in arrayDeclared)
            {
                if (!declared.Contains(arrayName))
                {
                    problems.Add($"{name}: array parameter {arrayName} is not a declared client parameter.");
                }
                else if (serverDeclared.Contains(arrayName))
                {
                    problems.Add($"{name}: array parameter {arrayName} is also declared as a server parameter.");
                }
            }
            foreach (var parameter in declared.Concat(serverDeclared))
            {
                if (ParamNameReserved(parameter))
                {
                    problems.Add($"{name}: parameter {parameter} collides with a name the engine generates.");
                }
            }

            var filters = queryDef.Filters ?? [];
            var markerCount = hasSql ? CountMarkers(sql) : 0;
            if (kind == "write" && markerCount > 0)
            {
                problems.Add($"{name}: a write query must not contain a {{filters}} marker.");
            }
            if (kind == "read")
            {
                if (filters.Count > 0 && markerCount != 1)
                {
                    problems.Add($"{name}: a read that lists filter columns must contain exactly one {{filters}} marker.");
                }
                if (markerCount > 0 && filters.Count == 0)
                {
                    problems.Add($"{name}: a read with a {{filters}} marker must list at least one filter column.");
                }
            }
            foreach (var column in filters)
            {
                if (!ColumnValid(column))
                {
                    problems.Add($"{name}: filter column {column} is not a valid identifier.");
                }
            }
            foreach (var problem in KeysetProblems(queryDef))
            {
                problems.Add($"{name}: {problem}");
            }

            if (hasSql)
            {
                var placeholders = SqlPlaceholders(sql);
                foreach (var placeholder in placeholders)
                {
                    if (!declared.Contains(placeholder) && !serverDeclared.Contains(placeholder))
                    {
                        problems.Add($"{name}: placeholder :{placeholder} is not declared.");
                    }
                }
                foreach (var parameter in declared.Concat(serverDeclared))
                {
                    if (!placeholders.Contains(parameter))
                    {
                        problems.Add($"{name}: declared parameter {parameter} is not used in the sql.");
                    }
                }
            }
        }

        return problems;
    }
}

namespace JsonAdapter;

/// <summary>
/// Adapter configuration, bound from the "JsonAdapter" section of
/// appsettings.json. It mirrors src/adapters/php/config.example.php: the query allowlist,
/// the paging and filter bounds and the upload policy — every rule the
/// client cannot influence. The contract is docs/backend-contract.md.
/// </summary>
public sealed class JsonAdapterOptions
{
    public const string SectionName = "JsonAdapter";

    /// <summary>true adds a detail field to error responses so setup problems are visible. Development only: production keeps details in the log.</summary>
    public bool Debug { get; set; }

    /// <summary>Path to a log file; when unset the details stay in the logger only.</summary>
    public string? Log { get; set; }

    /// <summary>Host used when a request carries no ja_host (1.x pages never sent it).</summary>
    public string DefaultHost { get; set; } = "main";

    /// <summary>Configuration the SameOriginAuth example reads: the origins a write may come from.</summary>
    public JsonAdapterAuthOptions Auth { get; set; } = new();

    public JsonAdapterPagingOptions Paging { get; set; } = new();

    public JsonAdapterFilterOptions Filters { get; set; } = new();

    /// <summary>Databases and their allowlisted queries, keyed by the ja_host name.</summary>
    public Dictionary<string, JsonAdapterHostOptions> Hosts { get; set; } = new(StringComparer.Ordinal);

    /// <summary>Protocol v3 (JsonAdapter 3.0): connections and the v3 query allowlist, selected by the X-JA-Version: 3 header.</summary>
    public JsonAdapterV3Options V3 { get; set; } = new();

    /// <summary>
    /// Loads the shared query manifest (contract B.3.2) from
    /// <c>V3.Manifest</c> into <see cref="JsonAdapterV3Options.Queries"/> when
    /// it is present and parsable, before the configuration check and the
    /// request path run. A missing or unparsable manifest leaves Queries
    /// exactly as configured inline (the check reports it; manifest queries
    /// stay unknown). A name declared both inline and in the manifest is
    /// left inline here; the check reports it and the request path answers
    /// 500 for it (see ManifestQueries).
    /// </summary>
    public void LoadManifest()
    {
        if (string.IsNullOrWhiteSpace(V3.Manifest))
        {
            return;
        }
        var loaded = QueryManifest.Load(V3.Manifest);
        if (loaded is null)
        {
            V3.ManifestBroken = true;
            return;
        }
        // Remember which names the configuration declared inline, before
        // the merge: a name in both sets is a configuration problem
        // (contract B.3.2), reported by the check and answered 500.
        V3.InlineNames = new HashSet<string>(V3.Queries.Keys, StringComparer.Ordinal);
        V3.ManifestQueries = loaded;
        foreach (var (name, queryDef) in loaded)
        {
            if (!V3.Queries.ContainsKey(name))
            {
                V3.Queries[name] = queryDef;
            }
        }
    }

    public JsonAdapterUploadsOptions Uploads { get; set; } = new();
}

public sealed class JsonAdapterAuthOptions
{
    /// <summary>
    /// The exact origins (scheme + host + port) SameOriginAuth accepts on
    /// writes. Register an IJsonAdapterAuth implementation of your own for a
    /// session or token check instead.
    /// </summary>
    public List<string> AllowedOrigins { get; set; } = [];
}

public sealed class JsonAdapterPagingOptions
{
    public int DefaultSize { get; set; } = 20;

    /// <summary>The page size the adapter caps ja_paging[size] at.</summary>
    public int MaxSize { get; set; } = 100;

    /// <summary>
    /// How pages are requested from the database: "limit" (default) emits
    /// LIMIT ? OFFSET ? for SQLite, PostgreSQL and MySQL; "offset_fetch" emits
    /// OFFSET ? ROWS FETCH NEXT ? ROWS ONLY for SQL Server 2012+.
    /// </summary>
    public string Dialect { get; set; } = "limit";
}

public sealed class JsonAdapterFilterOptions
{
    /// <summary>Longest value list an in/notin filter may carry.</summary>
    public int MaxInValues { get; set; } = 100;
}

/// <summary>
/// One database: its provider, connection string and allowlist. SQL uses ?
/// placeholders; every value is bound, never concatenated. A query that
/// accepts dynamic conditions contains the {filters} marker exactly once —
/// filters sent to a query without the marker are refused.
/// </summary>
public sealed class JsonAdapterHostOptions
{
    /// <summary>The DbProviderFactories invariant name, e.g. Microsoft.Data.Sqlite.</summary>
    public string Provider { get; set; } = "";

    public string ConnectionString { get; set; } = "";

    public Dictionary<string, JsonAdapterQueryOptions> Queries { get; set; } = new(StringComparer.Ordinal);
}

public sealed class JsonAdapterQueryOptions
{
    public string Sql { get; set; } = "";

    /// <summary>setDBFunc on POST/PUT/DELETE runs only write-marked queries.</summary>
    public bool Write { get; set; }

    /// <summary>getDBCust runs only queries explicitly marked custom; off by default.</summary>
    public bool Custom { get; set; }

    /// <summary>Columns dynamic conditions may use; null refuses every filter.</summary>
    public List<string>? Filters { get; set; }
}

/// <summary>
/// Protocol v3 configuration (contract B.3): the connections v3 queries may
/// use and the v3 query allowlist. The client never names a connection — each
/// query declares its own — and there is no custom/raw mode in v3.
/// </summary>
public sealed class JsonAdapterV3Options
{
    /// <summary>Databases keyed by connection name; a v3 query references one of these names.</summary>
    public Dictionary<string, JsonAdapterConnectionOptions> Connections { get; set; } = new(StringComparer.Ordinal);

    /// <summary>The v3 query allowlist, keyed by the query name the client sends.</summary>
    public Dictionary<string, JsonAdapterV3QueryOptions> Queries { get; set; } = new(StringComparer.Ordinal);

    /// <summary>
    /// Optional path to the shared query manifest (contract B.3.2): one
    /// neutral JSON file whose <c>queries</c> object holds the v3
    /// definitions (Kind/Connection/Sql/Params/ArrayParams/ServerParams/
    /// Filters/Keyset/Timeout, spelled as their JSON names). Connections are
    /// named in the file — no secrets belong there; this configuration keeps
    /// the connection strings and credentials. Inline <see cref="Queries"/>
    /// keep working alongside it; a name declared in both places is a
    /// configuration problem (the check reports it, that query answers 500).
    /// A missing or unparsable manifest is reported by the check and makes
    /// only the manifest queries unavailable. The JSON Schema lives at
    /// docs/query-manifest.schema.json.
    /// </summary>
    public string? Manifest { get; set; }

    /// <summary>
    /// The manifest's queries as last loaded by <see cref="QueryManifest"/>,
    /// keyed by name; null while no manifest was loaded successfully.
    /// <see cref="Queries"/> holds the merge (inline wins the slot), so
    /// this set is the duplicate-detection surface: the names the
    /// configuration declared inline before the merge are exactly
    /// <see cref="Queries"/> minus the manifest-only names, and a name in
    /// both sets is a configuration problem (contract B.3.2). The check
    /// derives the inline set that way; the request path refuses a name
    /// present in both with 500.
    /// </summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public Dictionary<string, JsonAdapterV3QueryOptions>? ManifestQueries { get; set; }

    /// <summary>
    /// True when the configured manifest could not be read or parsed at
    /// startup (contract B.3.2). Set by the Program startup merge together
    /// with <see cref="ManifestQueries"/> staying null; the configuration
    /// check reports it by name and inline queries keep serving.
    /// </summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public bool ManifestBroken { get; set; }

    /// <summary>
    /// The query names the configuration declared inline, captured by
    /// <see cref="JsonAdapterOptions.LoadManifest"/> before the manifest
    /// merge; null while no manifest was loaded. A name in both this set
    /// and <see cref="ManifestQueries"/> is declared in both places
    /// (contract B.3.2). Tests that build options by hand set it (or
    /// <see cref="ManifestQueries"/>) directly.
    /// </summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public HashSet<string>? InlineNames { get; set; }

    /// <summary>True when <paramref name="name"/> is declared both inline and in the manifest (contract B.3.2).</summary>
    public bool IsManifestDuplicate(string name) => QueryManifest.IsDuplicate(InlineNames, ManifestQueries, name);

    /// <summary>
    /// The default per-statement time limit in whole seconds for every v3
    /// query (contract B.3.1), applied as DbCommand.CommandTimeout. A
    /// query's own Timeout overrides it; null means no limit. A
    /// non-positive value is reported by the configuration check and
    /// treated as unset at request time.
    /// </summary>
    public int? QueryTimeout { get; set; }
}

/// <summary>One v3 database connection.</summary>
public sealed class JsonAdapterConnectionOptions
{
    /// <summary>The DbProviderFactories invariant name, e.g. Microsoft.Data.Sqlite.</summary>
    public string Provider { get; set; } = "";

    public string ConnectionString { get; set; } = "";

    /// <summary>
    /// The idempotency table for v3 keyed writes on this connection
    /// (contract B.2.4): the site creates it in this database and names it
    /// here; the adapter never creates or cleans it. Null while unset: a
    /// write or batch carrying an Idempotency-Key header is refused with 400.
    /// </summary>
    public string? IdempotencyTable { get; set; }
}

/// <summary>
/// One v3 query. Kind decides the operation — read runs on GET, write on
/// POST; a mismatch is refused with 405. SQL carries only named :name
/// placeholders, and a read that accepts dynamic conditions contains the
/// {filters} marker exactly once, directly after WHERE.
/// </summary>
public sealed class JsonAdapterV3QueryOptions
{
    /// <summary>read or write.</summary>
    public string Kind { get; set; } = "";

    /// <summary>The connection (a V3.Connections name) this query runs on.</summary>
    public string Connection { get; set; } = "";

    /// <summary>Fixed SQL with named :name placeholders; values are bound, never concatenated.</summary>
    public string Sql { get; set; } = "";

    /// <summary>The client parameter names the query accepts. A request value outside this list (a server parameter included), or a declared name the request omits, is refused with 400.</summary>
    public List<string>? Params { get; set; }

    /// <summary>
    /// The subset of Params sent as a JSON array of scalars (contract B.4).
    /// Each :name occurrence expands into one bound placeholder per element —
    /// for reads and writes, and when the name appears twice. An empty list,
    /// more than Filters.MaxInValues elements, a non-scalar element, a scalar
    /// sent here, or an array sent for a scalar parameter is refused with 400.
    /// A name outside Params (or in ServerParams) is a 500 configuration error.
    /// </summary>
    public List<string>? ArrayParams { get; set; }

    /// <summary>Server parameter names whose values come only from the auth hook (contract B.4); a declared name overlapping Params is a 500 configuration error, and one the hook did not supply is refused with 403.</summary>
    public List<string>? ServerParams { get; set; }

    /// <summary>Columns read filters may use; null or empty refuses every filter.</summary>
    public List<string>? Filters { get; set; }

    /// <summary>
    /// Keyset (cursor) paging declaration (contract B.6): 1 to 3 ordered
    /// columns with a direction each. The columns MUST be NOT NULL and
    /// together identify a row uniquely — end with a unique key. Null while
    /// unset: a read carrying `after` is refused with 400.
    /// </summary>
    public List<JsonAdapterKeysetColumnOptions>? Keyset { get; set; }

    /// <summary>
    /// The per-statement time limit in whole seconds for this query
    /// (contract B.3.1), applied as DbCommand.CommandTimeout on every
    /// statement the query runs (a paged read's COUNT and page query each
    /// get it). Null falls back to V3.QueryTimeout; both unset means no
    /// limit. A non-positive value is reported by the configuration check
    /// and treated as unset at request time.
    /// </summary>
    public int? Timeout { get; set; }
}

/// <summary>One keyset column with its sort direction (contract B.6).</summary>
public sealed class JsonAdapterKeysetColumnOptions
{
    public string Column { get; set; } = "";

    /// <summary>asc or desc.</summary>
    public string Order { get; set; } = "";
}

/// <summary>The upload policy; client claims are ignored.</summary>
public sealed class JsonAdapterUploadsOptions
{
    /// <summary>The client folder name mapped to a server directory (and an optional public url served by the application). Keep Dir outside the web root, or disable script execution in it.</summary>
    public Dictionary<string, JsonAdapterFolderOptions> Folders { get; set; } = new(StringComparer.Ordinal);

    /// <summary>The type hint used when the client sends no type.</summary>
    public string DefaultType { get; set; } = "document";

    /// <summary>Rule groups keyed by the client type hint.</summary>
    public Dictionary<string, JsonAdapterUploadTypeOptions> Types { get; set; } = new(StringComparer.Ordinal);

    /// <summary>
    /// Opt-in upload tracking for v3 (contract B.9): the site creates the
    /// table in the named connection's database. While set, a successful v3
    /// upload inserts its row before answering 201 (the response gains a
    /// <c>path</c> field a later write/batch claims), a write carrying
    /// <c>uploads</c> claims those rows in its transaction, and each v3
    /// upload opportunistically sweeps unclaimed files older than the TTL.
    /// Null while unset: uploads behave exactly as before.
    /// </summary>
    public JsonAdapterUploadTrackingOptions? Tracking { get; set; }
}

/// <summary>
/// Upload tracking configuration (contract B.9): the tracking table and the
/// connection whose database holds it (a V3.Connections name), plus the
/// unclaimed-file time-to-live in hours (default 24).
/// </summary>
public sealed class JsonAdapterUploadTrackingOptions
{
    /// <summary>The V3.Connections name whose database holds the tracking table.</summary>
    public string Connection { get; set; } = "";

    /// <summary>The tracking table the site created; an invalid identifier is 500 (and the configuration check reports it).</summary>
    public string Table { get; set; } = "";

    /// <summary>Hours an unclaimed file lives before the sweep removes it; 24 by default. A non-positive value falls back to the default at request time (the check reports it).</summary>
    public double TtlHours { get; set; } = 24;
}

public sealed class JsonAdapterFolderOptions
{
    public string Dir { get; set; } = "";

    public string? Url { get; set; }
}

public sealed class JsonAdapterUploadTypeOptions
{
    public List<string> Extensions { get; set; } = [];

    public List<string> MimeTypes { get; set; } = [];

    /// <summary>Maximum size in bytes; 0 means unlimited.</summary>
    public long MaxSize { get; set; }

    public int? MaxWidth { get; set; }

    public int? MaxHeight { get; set; }
}

/// <summary>
/// An expected refusal: the client message answers the request as the
/// contract error body, the detail goes to the server log only. Refusals
/// answer 200; only configuration failures and unhandled errors use 405/500.
/// Refusals thrown on the v3 paths also carry the problem code and status of
/// contract B.7; the v2 paths leave them unset and keep the v2 body.
/// </summary>
public sealed class JaError(
    string clientMessage,
    string logDetail = "",
    int status = 200,
    string? problemCode = null,
    int? problemStatus = null,
    int? step = null)
    : Exception(logDetail.Length > 0 ? logDetail : clientMessage)
{
    public string ClientMessage { get; } = clientMessage;

    public string LogDetail { get; } = logDetail;

    public int Status { get; } = status;

    /// <summary>The v3 problem code, e.g. "bad_request"; null keeps the refusal v2-shaped.</summary>
    public string? ProblemCode { get; } = problemCode;

    /// <summary>The v3 HTTP status; defaults to Status when unset.</summary>
    public int? ProblemStatus { get; } = problemStatus;

    /// <summary>Batch failures only (contract B.2.3): the zero-based failing step index, emitted as the problem body's step field when set.</summary>
    public int? Step { get; } = step;
}

namespace JsonAdapter;

/// <summary>
/// Adapter configuration, bound from the "JsonAdapter" section of
/// appsettings.json. It mirrors PHP/config.example.php: the query allowlist,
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

/// <summary>The upload policy; client claims are ignored.</summary>
public sealed class JsonAdapterUploadsOptions
{
    /// <summary>The client folder name mapped to a server directory (and an optional public url served by the application). Keep Dir outside the web root, or disable script execution in it.</summary>
    public Dictionary<string, JsonAdapterFolderOptions> Folders { get; set; } = new(StringComparer.Ordinal);

    /// <summary>The type hint used when the client sends no type.</summary>
    public string DefaultType { get; set; } = "document";

    /// <summary>Rule groups keyed by the client type hint.</summary>
    public Dictionary<string, JsonAdapterUploadTypeOptions> Types { get; set; } = new(StringComparer.Ordinal);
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
/// </summary>
public sealed class JaError(string clientMessage, string logDetail = "", int status = 200)
    : Exception(logDetail.Length > 0 ? logDetail : clientMessage)
{
    public string ClientMessage { get; } = clientMessage;

    public string LogDetail { get; } = logDetail;

    public int Status { get; } = status;
}

using System.Data.Common;
using System.Globalization;

namespace JsonAdapter;

/// <summary>
/// Database plumbing shared by the v2 and v3 engines: opening a configured
/// ADO.NET connection, reading the driver's last-insert-id and mapping result
/// rows to dictionaries. Failures surface as JaError("server error", …, 500);
/// the detail reaches the client only when debug is on.
/// </summary>
internal static class JaDatabase
{
    public static DbConnection OpenConnection(string provider, string connectionString)
    {
        if (string.IsNullOrEmpty(provider))
        {
            throw new JaError("server error", "host provider is missing", 500);
        }
        if (string.IsNullOrEmpty(connectionString))
        {
            throw new JaError("server error", "host connection string is missing", 500);
        }
        DbProviderFactory factory;
        try
        {
            factory = DbProviderFactories.GetFactory(provider);
        }
        catch (Exception e)
        {
            throw new JaError("server error", $"provider {provider} is not registered: {e.Message}", 500);
        }
        var connection = factory.CreateConnection();
        if (connection is null)
        {
            throw new JaError("server error", $"provider {provider} created no connection", 500);
        }
        connection.ConnectionString = connectionString;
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
    /// DbCommand has no portable last-insert-id. The well-known driver
    /// properties cover MySQL (LastInsertedId); Microsoft.Data.Sqlite exposes
    /// none at all, so there the engine's own last_insert_rowid() is read on
    /// the same connection. Providers with neither report no insert id, as
    /// the contract allows.
    /// </summary>
    public static async Task<long?> GetInsertIdAsync(DbConnection connection, CancellationToken cancellationToken, DbTransaction? transaction = null)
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
                    return value;
                }
            }
        }
        var typeName = connection.GetType().FullName;
        if (typeName is null || !typeName.StartsWith("Microsoft.Data.Sqlite", StringComparison.Ordinal))
        {
            return null;
        }
        await using var command = connection.CreateCommand();
        if (transaction is not null)
        {
            // Providers (Microsoft.Data.Sqlite included) refuse a command that
            // is not enlisted while the connection has an active transaction.
            command.Transaction = transaction;
        }
        command.CommandText = "SELECT last_insert_rowid()";
        var reported = await command.ExecuteScalarAsync(cancellationToken);
        if (reported is null or DBNull)
        {
            return null;
        }
        var rowId = Convert.ToInt64(reported, CultureInfo.InvariantCulture);
        return rowId == 0 ? null : rowId;
    }

    public static async Task<List<Dictionary<string, object?>>> ReadRowsAsync(DbDataReader reader)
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
}

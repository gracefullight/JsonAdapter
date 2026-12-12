using System.Globalization;

namespace JsonAdapter;

/// <summary>
/// Logs to the ASP.NET logger and, when configured, to the JsonAdapter:Log
/// file. Details live here only; clients get the generic messages of
/// JaResponse.ErrorBody.
/// </summary>
public sealed class JaLogger(ILogger<JaLogger> logger)
{
    private static readonly object Gate = new();

    /// <summary>
    /// Logs one v3 configuration problem at error level (the configuration
    /// check, docs/backend-contract.md Part B): the problem is a deployment
    /// mistake the site must see, so it reaches the application log at error
    /// level and the configured log file, without stopping the application.
    /// </summary>
    public void ConfigProblem(JsonAdapterOptions config, string problem)
    {
        var line = $"[{DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture)}] json_adapter: v3 configuration problem: {problem.Replace('\r', ' ').Replace('\n', ' ')}";
        logger.LogError("{Line}", line);

        var file = config.Log;
        if (string.IsNullOrEmpty(file))
        {
            return;
        }
        try
        {
            lock (Gate)
            {
                File.AppendAllText(file, line + Environment.NewLine);
            }
        }
        catch (Exception e)
        {
            logger.LogError(e, "json_adapter could not write the log file");
        }
    }

    public void Event(JsonAdapterOptions config, string? ip, string evt, string detail = "", string? requestId = null)
    {
        var line = $"[{DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture)}] json_adapter: {evt}";
        if (!string.IsNullOrEmpty(requestId))
        {
            line += $" request_id={requestId}";
        }
        if (!string.IsNullOrEmpty(ip))
        {
            line += $" ip={ip}";
        }
        if (detail.Length > 0)
        {
            line += $" detail={detail.Replace('\r', ' ').Replace('\n', ' ')}";
        }

        logger.LogInformation("{Line}", line);

        var file = config.Log;
        if (string.IsNullOrEmpty(file))
        {
            return;
        }
        try
        {
            lock (Gate)
            {
                File.AppendAllText(file, line + Environment.NewLine);
            }
        }
        catch (Exception e)
        {
            logger.LogError(e, "json_adapter could not write the log file");
        }
    }
}

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace Getly.UI.Services;

/// <summary>
/// Thread-safe, Native AOT-safe persistent file logger writing to %LOCALAPPDATA%\Getly\logs\ui.log
/// with simple 2 MB rotation and lightweight UI-thread operation breadcrumbs.
/// </summary>
public static class AppLogger
{
    private const long MaxLogBytes = 2 * 1024 * 1024;
    private const int MaxRecentBreadcrumbs = 8;

    private static readonly object LogLock = new();
    private static readonly object BreadcrumbLock = new();
    private static readonly Queue<string> RecentBreadcrumbs = new(MaxRecentBreadcrumbs + 1);

    private static string? _logFilePath;
    private static string? _prevLogFilePath;
    private static bool _initialized;

    private static string? _currentActivity;
    private static long _currentActivityStartTicks;

    public static string LogFilePath
    {
        get
        {
            EnsurePaths();
            return _logFilePath!;
        }
    }

    public static void Initialize(string context)
    {
        try
        {
            EnsurePaths();
            lock (LogLock)
            {
                if (_initialized && context == "startup")
                {
                    return;
                }
                _initialized = true;
            }

            string version = typeof(AppLogger).Assembly.GetName().Version?.ToString() ?? "1.0.0";
            Info("Lifecycle", $"=== Getly UI started (context={context}, pid={Environment.ProcessId}, version={version}) ===");
        }
        catch
        {
        }
    }

    public static void Info(string category, string message)
        => WriteEntry("INFO", category, message, null);

    public static void Warn(string category, string message)
        => WriteEntry("WARN", category, message, null);

    public static void Error(string category, string message, Exception? ex = null)
        => WriteEntry("ERROR", category, message, ex);

    public static void SetUiBreadcrumb(string activity)
    {
        if (string.IsNullOrWhiteSpace(activity)) return;
        long now = Stopwatch.GetTimestamp();
        lock (BreadcrumbLock)
        {
            _currentActivity = activity;
            _currentActivityStartTicks = now;
            if (RecentBreadcrumbs.Count >= MaxRecentBreadcrumbs)
            {
                RecentBreadcrumbs.Dequeue();
            }
            RecentBreadcrumbs.Enqueue(activity);
        }
    }

    public static void ClearUiBreadcrumb(string activity)
    {
        lock (BreadcrumbLock)
        {
            if (string.Equals(_currentActivity, activity, StringComparison.Ordinal))
            {
                _currentActivity = null;
                _currentActivityStartTicks = 0;
            }
        }
    }

    public static string GetUiBreadcrumbSummary()
    {
        long now = Stopwatch.GetTimestamp();
        lock (BreadcrumbLock)
        {
            string currentText;
            if (!string.IsNullOrEmpty(_currentActivity) && _currentActivityStartTicks > 0)
            {
                double elapsedMs = (now - _currentActivityStartTicks) * 1000.0 / Stopwatch.Frequency;
                currentText = $"{_currentActivity} ({elapsedMs:F0} ms)";
            }
            else
            {
                currentText = "idle";
            }

            string recent = RecentBreadcrumbs.Count > 0
                ? string.Join(" -> ", RecentBreadcrumbs)
                : "none";

            return $"current={currentText} | recent=[{recent}]";
        }
    }

    private static void EnsurePaths()
    {
        if (_logFilePath is not null) return;

        lock (LogLock)
        {
            if (_logFilePath is not null) return;

            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(localAppData))
            {
                localAppData = AppContext.BaseDirectory;
            }

            string logsDir = Path.Combine(localAppData, "Getly", "logs");
            Directory.CreateDirectory(logsDir);
            _logFilePath = Path.Combine(logsDir, "ui.log");
            _prevLogFilePath = Path.Combine(logsDir, "ui.prev.log");
        }
    }

    private static void WriteEntry(string level, string category, string message, Exception? ex)
    {
        try
        {
            EnsurePaths();
            var sb = new StringBuilder(160);
            sb.Append(DateTimeOffset.Now.ToString("yyyy-MM-dd HH:mm:ss.fff zzz", CultureInfo.InvariantCulture));
            sb.Append(" [").Append(level).Append("] [T").Append(Environment.CurrentManagedThreadId).Append("] [").Append(category).Append("] ");
            sb.Append(message);
            if (ex is not null)
            {
                sb.AppendLine();
                sb.Append(ex.ToString());
            }
            sb.AppendLine();

            lock (LogLock)
            {
                RotateIfNeededLocked();
                File.AppendAllText(_logFilePath!, sb.ToString(), Encoding.UTF8);
            }
        }
        catch
        {
        }
    }

    private static void RotateIfNeededLocked()
    {
        if (_logFilePath is null || _prevLogFilePath is null) return;
        var info = new FileInfo(_logFilePath);
        if (info.Exists && info.Length >= MaxLogBytes)
        {
            File.Move(_logFilePath, _prevLogFilePath, overwrite: true);
        }
    }
}

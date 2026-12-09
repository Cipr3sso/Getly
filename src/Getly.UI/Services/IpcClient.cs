using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Getly.UI.Models;

namespace Getly.UI.Services;

/// <summary>
/// Reactive Windows Named Pipe IPC Client for communicating with the Getly headless engine.
/// Provides Line-Delimited JSON (NDJSON) streaming, RPC request-response correlation,
/// and live 10 Hz telemetry dispatch.
/// </summary>
public sealed partial class IpcClient : IAsyncDisposable, IDisposable
{
    private readonly string _pipeName;
    private NamedPipeClientStream? _pipeStream;
    private StreamWriter? _writer;
    private StreamReader? _reader;
    private CancellationTokenSource? _cts;
    private Task? _readLoopTask;
    private long _requestIdCounter;

    private readonly ConcurrentDictionary<string, TaskCompletionSource<JsonElement>> _pendingRequests = new();
    private readonly SemaphoreSlim _writeLock = new(1, 1);

    public bool IsConnected => _pipeStream is { IsConnected: true };

    public event Action? OnConnected;
    public event Action? OnDisconnected;
    public event Action<TelemetryTickDto>? OnTelemetryReceived;
    public event Action<string>? OnLog;

    public IpcClient(string pipeName = "GetlyEngine")
    {
        // Strip \\.\pipe\ prefix if present for NamedPipeClientStream constructor
        _pipeName = pipeName.StartsWith(@"\\.\pipe\", StringComparison.OrdinalIgnoreCase)
            ? pipeName.Substring(@"\\.\pipe\".Length)
            : pipeName;
    }

    /// <summary>
    /// Connects to the named pipe with explicit timeout and starts background reading.
    /// Retries transparently until the pipe server is initialized or timeout expires.
    /// If the pipe does not respond within the timeout, raises an explicit TimeoutException.
    /// </summary>
    public async Task ConnectAsync(TimeSpan timeout, CancellationToken cancellationToken = default)
    {
        if (IsConnected)
            return;

        _cts = new CancellationTokenSource();
        using var timeoutCts = new CancellationTokenSource(timeout);
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token, _cts.Token);

        OnLog?.Invoke($"[IPC] Connessione a \\\\.\\pipe\\{_pipeName} (timeout {timeout.TotalSeconds:F1}s)...");

        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        Exception? lastException = null;

        while (!linkedCts.Token.IsCancellationRequested && stopwatch.Elapsed < timeout)
        {
            try
            {
                var pipe = new NamedPipeClientStream(".", _pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
                int remainingMs = Math.Max(100, (int)(timeout - stopwatch.Elapsed).TotalMilliseconds);
                await pipe.ConnectAsync(remainingMs, linkedCts.Token);

                _pipeStream = pipe;
                _writer = new StreamWriter(_pipeStream, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true };
                _reader = new StreamReader(_pipeStream, Encoding.UTF8, detectEncodingFromByteOrderMarks: false, leaveOpen: true);

                _readLoopTask = Task.Run(() => ReadLoopAsync(_cts.Token));
                OnLog?.Invoke($"[IPC] Connesso con successo al server Named Pipe.");
                OnConnected?.Invoke();
                return;
            }
            catch (OperationCanceledException) when (timeoutCts.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                lastException = ex;
                try
                {
                    await Task.Delay(150, linkedCts.Token);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
            }
        }

        throw new TimeoutException($"Timeout durante la connessione alla Named Pipe '{_pipeName}' ({timeout.TotalSeconds:F1}s). Ultimo errore: {lastException?.Message}", lastException);
    }

    /// <summary>
    /// Connects to the named pipe with timeout in milliseconds.
    /// </summary>
    public Task ConnectAsync(int timeoutMs = 5000, CancellationToken cancellationToken = default)
        => ConnectAsync(TimeSpan.FromMilliseconds(timeoutMs), cancellationToken);

    /// <summary>
    /// Background loop processing incoming NDJSON messages from the pipe.
    /// </summary>
    private async Task ReadLoopAsync(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested && _reader is not null)
            {
                string? line = await _reader.ReadLineAsync(token);
                if (line is null)
                {
                    // Pipe closed or server disconnected
                    break;
                }

                if (string.IsNullOrWhiteSpace(line))
                    continue;

                ProcessIncomingMessage(line);
            }
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
        catch (Exception ex)
        {
            OnLog?.Invoke($"[IPC-ERR] Errore nel ciclo di lettura: {ex.Message}");
        }
        finally
        {
            OnLog?.Invoke("[IPC] Connessione Named Pipe chiusa.");
            FailAllPendingRequests("Connessione IPC interrotta.");
            OnDisconnected?.Invoke();
        }
    }

    private void ProcessIncomingMessage(string line)
    {
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;

            // 1. Check if it's an asynchronous broadcast event (e.g. telemetry tick)
            if (root.TryGetProperty("event", out var eventProp))
            {
                string eventName = eventProp.GetString() ?? "";
                if (eventName == "tick")
                {
                    var tick = JsonSerializer.Deserialize(root.GetRawText(), AppJsonContext.Default.TelemetryTickDto);
                    if (tick is not null)
                    {
                        OnTelemetryReceived?.Invoke(tick);
                    }
                }
                return;
            }

            // 2. Check if it's an RPC response (correlated by 'id')
            if (root.TryGetProperty("id", out var idProp))
            {
                string reqId = idProp.GetString() ?? "";
                if (!string.IsNullOrEmpty(reqId) && _pendingRequests.TryRemove(reqId, out var tcs))
                {
                    if (root.TryGetProperty("error", out var errorProp) && errorProp.ValueKind != JsonValueKind.Null)
                    {
                        string errMsg = errorProp.GetString() ?? "Errore RPC sconosciuto";
                        tcs.TrySetException(new InvalidOperationException(errMsg));
                    }
                    else if (root.TryGetProperty("result", out var resultProp))
                    {
                        tcs.TrySetResult(resultProp.Clone());
                    }
                    else
                    {
                        tcs.TrySetResult(default);
                    }
                }
            }
        }
        catch (Exception ex)
        {
            OnLog?.Invoke($"[IPC-ERR] Errore decodifica frame NDJSON: {ex.Message}");
        }
    }

    /// <summary>
    /// Sends an RPC request over the pipe and awaits the correlated response.
    /// </summary>
    public async Task<JsonElement> InvokeAsync(string method, JsonObject? parameters = null, int timeoutMs = 8000, CancellationToken cancellationToken = default)
    {
        if (_writer is null || !IsConnected)
        {
            throw new InvalidOperationException("Il client IPC non è attualmente connesso al server Named Pipe.");
        }

        string reqId = Interlocked.Increment(ref _requestIdCounter).ToString();
        var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingRequests[reqId] = tcs;

        var requestObj = new JsonObject
        {
            ["id"] = reqId,
            ["method"] = method,
            ["params"] = parameters ?? new JsonObject()
        };

        string jsonPayload = requestObj.ToJsonString();

        using var timeoutCts = new CancellationTokenSource(timeoutMs);
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token);

        try
        {
            await _writeLock.WaitAsync(linkedCts.Token).ConfigureAwait(false);
            try
            {
                await _writer.WriteLineAsync(jsonPayload.AsMemory(), linkedCts.Token).ConfigureAwait(false);
            }
            finally
            {
                try { _writeLock.Release(); } catch (ObjectDisposedException) { }
            }
            return await tcs.Task.WaitAsync(linkedCts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (timeoutCts.IsCancellationRequested)
        {
            _pendingRequests.TryRemove(reqId, out _);
            throw new TimeoutException($"Timeout della chiamata RPC '{method}' (nessuna risposta dopo {timeoutMs}ms).");
        }
        catch
        {
            _pendingRequests.TryRemove(reqId, out _);
            throw;
        }
    }

    private void FailAllPendingRequests(string reason)
    {
        foreach (var kvp in _pendingRequests)
        {
            if (_pendingRequests.TryRemove(kvp.Key, out var tcs))
            {
                tcs.TrySetException(new IOException(reason));
            }
        }
    }

    #region Strongly-Typed RPC API

    public async Task<List<TaskItemDto>> GetTasksAsync(CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("tasks.list", null, cancellationToken: cancellationToken);
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.ListTaskItemDto) ?? [];
    }

    public async Task<TaskItemDto?> GetTaskAsync(string taskId, CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("task.get", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
        if (result.ValueKind == JsonValueKind.Null) return null;
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.TaskItemDto);
    }

    public async Task<TaskItemDto> AddTaskAsync(
        string url,
        string? category = null,
        string? destDir = null,
        string? filename = null,
        bool startPaused = false,
        int priority = 4,
        List<int>? selectedFiles = null,
        string? infoHash = null,
        long totalSize = 0,
        CancellationToken cancellationToken = default)
    {
        JsonArray? selectedFilesArray = null;
        if (selectedFiles is not null)
        {
            selectedFilesArray = new JsonArray();
            foreach (int idx in selectedFiles)
            {
                selectedFilesArray.Add((JsonNode?)JsonValue.Create(idx));
            }
        }

        var parameters = new JsonObject
        {
            ["url"] = url,
            ["category"] = category,
            ["dest_dir"] = destDir,
            ["filename"] = filename,
            ["start_paused"] = startPaused,
            ["priority"] = priority,
            ["selected_files"] = selectedFilesArray,
            ["info_hash"] = infoHash,
            ["total_size"] = totalSize
        };

        var result = await InvokeAsync("task.add", parameters, cancellationToken: cancellationToken);

        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.TaskItemDto)
            ?? throw new InvalidOperationException("Risposta non valida da task.add");
    }

    public async Task<List<TaskItemDto>> AddTasksBatchAsync(
        IReadOnlyList<BatchTaskRequest> items,
        int timeoutMs = 30000,
        CancellationToken cancellationToken = default)
    {
        if (items.Count == 0)
            return [];

        var jsonItems = new JsonArray();
        foreach (var item in items)
        {
            jsonItems.Add((JsonNode?)new JsonObject
            {
                ["url"] = item.Url,
                ["category"] = item.Category,
                ["dest_dir"] = item.DestDir,
                ["filename"] = item.Filename,
                ["start_paused"] = item.StartPaused,
                ["priority"] = item.Priority,
                ["total_size"] = item.TotalSize
            });
        }

        var result = await InvokeAsync(
            "tasks.add_batch",
            new JsonObject { ["items"] = jsonItems },
            timeoutMs: timeoutMs,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.ListTaskItemDto) ?? [];
    }

    public async Task PauseTaskAsync(string taskId, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.pause", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
    }

    public async Task ResumeTaskAsync(string taskId, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.resume", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
    }

    public async Task RedownloadTaskAsync(string taskId, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.redownload", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
    }

    public async Task<IntegrityCheckResultDto?> VerifyTaskIntegrityAsync(string taskId, CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync(
            "task.verify_integrity",
            new JsonObject { ["task_id"] = taskId },
            timeoutMs: 60000,
            cancellationToken: cancellationToken).ConfigureAwait(false);
        if (result.ValueKind == JsonValueKind.Null) return null;
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.IntegrityCheckResultDto);
    }

    public async Task DownloadNowAsync(string taskId, bool pauseOthers = true, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.download_now", new JsonObject { ["task_id"] = taskId, ["pause_others"] = pauseOthers }, cancellationToken: cancellationToken);
    }

    public async Task DeleteTaskAsync(string taskId, bool deleteFiles = false, bool permanent = false, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.delete", new JsonObject { ["task_id"] = taskId, ["delete_files"] = deleteFiles, ["permanent"] = permanent }, cancellationToken: cancellationToken);
    }

    public async Task RestoreTaskAsync(string taskId, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.restore", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
    }

    public async Task ClearDeletedTasksAsync(bool deleteFiles = false, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.clear_deleted", new JsonObject { ["delete_files"] = deleteFiles }, cancellationToken: cancellationToken);
    }

    public async Task<SystemHealthReportDto?> HealthCheckAsync(CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("system.health_check", null, cancellationToken: cancellationToken);
        if (result.ValueKind == JsonValueKind.Null) return null;
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.SystemHealthReportDto);
    }

    public async Task UpdateTaskUrlAsync(string taskId, string newUrl, bool restart = true, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("task.update_url", new JsonObject { ["task_id"] = taskId, ["new_url"] = newUrl, ["restart"] = restart }, cancellationToken: cancellationToken);
    }

    public async Task SetSpeedLimitAsync(long bytesPerSec, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("system.set_speed_limit", new JsonObject { ["limit_bps"] = bytesPerSec }, cancellationToken: cancellationToken);
    }

    public async Task SetSettingsAsync(
        bool requireConfirmation,
        int confirmationThresholdMb,
        bool autoCategorize,
        string? defaultDownloadDir = null,
        int? maxConcurrentConnections = null,
        CancellationToken cancellationToken = default)
    {
        await InvokeAsync("system.set_settings", new JsonObject
        {
            ["require_confirmation"] = requireConfirmation,
            ["confirmation_threshold_mb"] = confirmationThresholdMb,
            ["auto_categorize"] = autoCategorize,
            ["default_download_dir"] = defaultDownloadDir,
            ["max_concurrent_connections"] = maxConcurrentConnections
        }, cancellationToken: cancellationToken);
    }

    public async Task<SystemStatsDto> GetStatsAsync(CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("system.get_stats", null, cancellationToken: cancellationToken);
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.SystemStatsDto) ?? new();
    }

    public async Task<List<TorrentFileDto>> GetTorrentFilesAsync(string taskId, CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("torrent.get_files", new JsonObject { ["task_id"] = taskId }, cancellationToken: cancellationToken);
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.ListTorrentFileDto) ?? [];
    }

    public async Task SetTorrentPriorityAsync(string taskId, int fileIndex, int priority, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("torrent.set_priority", new JsonObject { ["task_id"] = taskId, ["file_index"] = fileIndex, ["priority"] = priority }, cancellationToken: cancellationToken);
    }

    public async Task<TorrentMetadataDto> ResolveTorrentMetadataAsync(string source, double timeoutSec = 25.0, CancellationToken cancellationToken = default)
    {
        int timeoutMs = (int)((timeoutSec + 10.0) * 1000);
        var result = await InvokeAsync("torrent.resolve_metadata", new JsonObject { ["url"] = source, ["timeout"] = timeoutSec }, timeoutMs: timeoutMs, cancellationToken: cancellationToken);
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.TorrentMetadataDto) ?? new();
    }

    public async Task ToggleAdapterAsync(string adapterName, bool enabled, CancellationToken cancellationToken = default)
    {
        await InvokeAsync("system.toggle_adapter", new JsonObject { ["adapter_name"] = adapterName, ["enabled"] = enabled }, cancellationToken: cancellationToken);
    }

    public async Task RefreshNetworkAsync(CancellationToken cancellationToken = default)
    {
        await InvokeAsync("system.refresh_network", new JsonObject(), cancellationToken: cancellationToken);
    }

    public async Task<SiteGrabResultDto> GrabSiteAsync(string url, int depth = 1, int maxPages = 40, int timeoutMs = 60000, CancellationToken cancellationToken = default)
    {
        var result = await InvokeAsync("site.grab", new JsonObject { ["url"] = url, ["depth"] = depth, ["max_pages"] = maxPages }, timeoutMs: timeoutMs, cancellationToken: cancellationToken);
        return JsonSerializer.Deserialize(result.GetRawText(), AppJsonContext.Default.SiteGrabResultDto) ?? new();
    }

    #endregion

    private bool _disposed;

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;

        try { _cts?.Cancel(); } catch { }

        // Disposing pipeStream and reader immediately unblocks ReadLineAsync
        try { _pipeStream?.Dispose(); } catch { }
        try { _writer?.Dispose(); } catch { }
        try { _reader?.Dispose(); } catch { }

        if (_readLoopTask is not null)
        {
            try { await _readLoopTask.WaitAsync(TimeSpan.FromMilliseconds(500)); } catch { }
        }

        try { _cts?.Dispose(); } catch { }
        try { _writeLock.Dispose(); } catch { }
        _cts = null;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        try { _cts?.Cancel(); } catch { }
        try { _pipeStream?.Dispose(); } catch { }
        try { _writer?.Dispose(); } catch { }
        try { _reader?.Dispose(); } catch { }
        try { _cts?.Dispose(); } catch { }
        try { _writeLock.Dispose(); } catch { }
        _cts = null;
    }
}

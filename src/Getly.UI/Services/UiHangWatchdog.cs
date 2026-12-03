using System;
using System.Diagnostics;
using System.Threading;
using Microsoft.UI.Dispatching;

namespace Getly.UI.Services;

/// <summary>
/// Background watchdog that periodically pings the WinUI 3 DispatcherQueue to detect UI thread stalls
/// and logs diagnostics (stall duration, active UI breadcrumb, memory, threadpool state) via AppLogger.
/// </summary>
public sealed partial class UiHangWatchdog : IDisposable
{
    private const int PollIntervalMs = 2000;
    private const int HangThresholdMs = 5000;
    private const int ReminderIntervalMs = 15000;

    private readonly DispatcherQueue _dispatcherQueue;
    private readonly Func<string>? _diagnosticsProvider;
    private readonly ManualResetEventSlim _stopEvent = new(false);
    private readonly Thread _thread;

    private long _pingSentTicks;
    private long _lastResponseTicks;
    private long _lastHangReportTicks;
    private int _pingInFlight;
    private int _hangReported;
    private int _disposed;

    public UiHangWatchdog(DispatcherQueue dispatcherQueue, Func<string>? diagnosticsProvider = null)
    {
        _dispatcherQueue = dispatcherQueue ?? throw new ArgumentNullException(nameof(dispatcherQueue));
        _diagnosticsProvider = diagnosticsProvider;
        _lastResponseTicks = Stopwatch.GetTimestamp();

        _thread = new Thread(MonitorLoop)
        {
            IsBackground = true,
            Name = "Getly.UiHangWatchdog"
        };
        _thread.Start();
    }

    private void MonitorLoop()
    {
        while (!_stopEvent.Wait(PollIntervalMs))
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                break;
            }

            long now = Stopwatch.GetTimestamp();

            if (Volatile.Read(ref _pingInFlight) == 0)
            {
                Volatile.Write(ref _pingSentTicks, now);
                Volatile.Write(ref _pingInFlight, 1);

                bool enqueued = false;
                try
                {
                    enqueued = _dispatcherQueue.TryEnqueue(DispatcherQueuePriority.Normal, OnUiPingAck);
                }
                catch
                {
                    enqueued = false;
                }

                if (!enqueued)
                {
                    Volatile.Write(ref _pingInFlight, 0);
                }
                continue;
            }

            long sent = Volatile.Read(ref _pingSentTicks);
            double stallMs = (now - sent) * 1000.0 / Stopwatch.Frequency;
            if (stallMs >= HangThresholdMs)
            {
                bool firstReport = Interlocked.Exchange(ref _hangReported, 1) == 0;
                long lastReport = Volatile.Read(ref _lastHangReportTicks);
                double sinceLastReportMs = lastReport > 0
                    ? (now - lastReport) * 1000.0 / Stopwatch.Frequency
                    : ReminderIntervalMs;

                if (firstReport || sinceLastReportMs >= ReminderIntervalMs)
                {
                    Volatile.Write(ref _lastHangReportTicks, now);
                    ReportHang(stallMs);
                }
            }
        }
    }

    private void OnUiPingAck()
    {
        long now = Stopwatch.GetTimestamp();
        Volatile.Write(ref _lastResponseTicks, now);
        long sent = Volatile.Read(ref _pingSentTicks);
        Volatile.Write(ref _pingInFlight, 0);

        if (Interlocked.Exchange(ref _hangReported, 0) == 1)
        {
            double totalStallMs = (now - sent) * 1000.0 / Stopwatch.Frequency;
            AppLogger.Warn("UI-HANG-RECOVERED", $"UI thread responsive again after {totalStallMs:F0} ms | {AppLogger.GetUiBreadcrumbSummary()}");
        }
    }

    private void ReportHang(double stallMs)
    {
        try
        {
            long workingSetMb = Environment.WorkingSet / (1024 * 1024);
            long gcMemMb = GC.GetTotalMemory(false) / (1024 * 1024);
            ThreadPool.GetAvailableThreads(out int availWorker, out int availIo);
            ThreadPool.GetMaxThreads(out int maxWorker, out int maxIo);

            string extra = string.Empty;
            if (_diagnosticsProvider is not null)
            {
                try
                {
                    extra = _diagnosticsProvider();
                }
                catch (Exception ex)
                {
                    extra = $"diagError={ex.Message}";
                }
            }

            AppLogger.Warn(
                "UI-HANG",
                $"UI thread unresponsive for {stallMs:F0} ms | {AppLogger.GetUiBreadcrumbSummary()} | mem={workingSetMb}MB (gc={gcMemMb}MB) | tp={availWorker}/{maxWorker} worker, {availIo}/{maxIo} io | {extra}");
        }
        catch
        {
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        _stopEvent.Set();
        try
        {
            if (_thread.IsAlive && Thread.CurrentThread != _thread)
            {
                _thread.Join(1000);
            }
        }
        catch
        {
        }
        _stopEvent.Dispose();
    }
}

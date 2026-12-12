using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using Getly.UI.Models;
using Getly.UI.Services;
using Microsoft.UI.Dispatching;

namespace Getly.UI.ViewModels;

public partial class MainViewModel : ObservableObject
{
    private readonly IpcClient _ipcClient;
    private readonly EngineSupervisor _supervisor;
    private readonly DispatcherQueue? _dispatcherQueue;
    private readonly Dictionary<string, TaskItemViewModel> _taskIndex = new();
    private readonly Dictionary<string, NetworkAdapterItemViewModel> _adapterIndex = new();
    private readonly object _telemetryLock = new();
    private TelemetryStatsDto? _pendingStats;
    private readonly Dictionary<string, TaskItemDto> _pendingTaskDeltas = new(StringComparer.Ordinal);
    private bool _telemetryDrainScheduled;
    private long _telemetryTicksReceived;
    private long _telemetryTicksCoalesced;
    private int _taskCountSnapshot;
    private int _filteredCountSnapshot;
    private int _isBackendConnectedSnapshot;

    public ObservableCollection<TaskItemViewModel> Tasks { get; } = [];
    public ObservableCollection<TaskItemViewModel> FilteredTasks { get; } = [];
    public ObservableCollection<NetworkAdapterItemViewModel> NetworkAdapters { get; } = [];
    public IpcClient IpcClient => _ipcClient;
    public event Action<TaskItemViewModel>? TaskNotificationTriggered;

    public void NotifyTaskActive(TaskItemViewModel task)
    {
        TaskNotificationTriggered?.Invoke(task);
    }

    [ObservableProperty]
    private string _defaultDownloadDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "Getly");

    [ObservableProperty]
    private int _maxConcurrentConnections = 8;

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(GlobalSpeedLimitKBps))]
    private long _globalSpeedLimitBps = 0;

    public double GlobalSpeedLimitKBps
    {
        get => GlobalSpeedLimitBps / 1024.0;
        set
        {
            long bps = double.IsNaN(value) || value <= 0 ? 0 : (long)(value * 1024.0);
            if (GlobalSpeedLimitBps != bps)
            {
                GlobalSpeedLimitBps = bps;
                OnPropertyChanged();
            }
        }
    }

    [ObservableProperty]
    private bool _requireConfirmation = false;

    [ObservableProperty]
    private double _confirmationThresholdMB = 100;

    [ObservableProperty]
    private bool _autoCategorize = true;

    [ObservableProperty]
    private bool _enableFloatingWindow = true;

    public LocalizationService L => LocalizationService.Instance;

    [ObservableProperty]
    private string _appTheme = "System";

    [ObservableProperty]
    private string _appLanguage = "it";

    [ObservableProperty]
    private string _accentPalette = "Ocean";

    [ObservableProperty]
    private bool _autostartEnabled = IsAutostartConfigured();

    partial void OnAutostartEnabledChanged(bool value)
    {
        SetAutostartRegistry(value);
    }

    private static bool IsAutostartConfigured()
    {
        try
        {
            if (!OperatingSystem.IsWindows()) return false;
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", false);
            return key?.GetValue("Getly") != null;
        }
        catch { return false; }
    }

    private static void SetAutostartRegistry(bool enable)
    {
        try
        {
            if (!OperatingSystem.IsWindows()) return;
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true);
            if (key is null) return;
            if (enable)
            {
                string? exe = Environment.ProcessPath;
                if (!string.IsNullOrEmpty(exe))
                {
                    key.SetValue("Getly", $"\"{exe}\" --minimized");
                }
            }
            else
            {
                key.DeleteValue("Getly", false);
            }
        }
        catch { }
    }

    [ObservableProperty]
    private TaskItemViewModel? _selectedTask;

    [ObservableProperty]
    private string _selectedNavCategory = "ALL";

    [ObservableProperty]
    private string _searchText = string.Empty;

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(IsSortedByName))]
    [NotifyPropertyChangedFor(nameof(IsSortedByCategory))]
    [NotifyPropertyChangedFor(nameof(IsSortedBySize))]
    [NotifyPropertyChangedFor(nameof(IsSortedByStatus))]
    [NotifyPropertyChangedFor(nameof(IsSortedByProgress))]
    [NotifyPropertyChangedFor(nameof(IsSortedByDate))]
    private string _sortColumn = "Date";

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(SortDirectionGlyph))]
    private bool _isSortDescending = true;

    public bool IsSortedByName => string.Equals(SortColumn, "Name", StringComparison.OrdinalIgnoreCase);
    public bool IsSortedByCategory => string.Equals(SortColumn, "Category", StringComparison.OrdinalIgnoreCase);
    public bool IsSortedBySize => string.Equals(SortColumn, "Size", StringComparison.OrdinalIgnoreCase);
    public bool IsSortedByStatus => string.Equals(SortColumn, "Status", StringComparison.OrdinalIgnoreCase);
    public bool IsSortedByProgress => string.Equals(SortColumn, "Progress", StringComparison.OrdinalIgnoreCase);
    public bool IsSortedByDate => string.Equals(SortColumn, "Date", StringComparison.OrdinalIgnoreCase);
    public string SortDirectionGlyph => IsSortDescending ? "\uE70D" : "\uE70E";

    [RelayCommand]
    public void ToggleSort(string? column)
    {
        if (string.IsNullOrWhiteSpace(column)) return;

        if (string.Equals(SortColumn, column, StringComparison.OrdinalIgnoreCase))
        {
            IsSortDescending = !IsSortDescending;
        }
        else
        {
            SortColumn = column;
            IsSortDescending = !(string.Equals(column, "Name", StringComparison.OrdinalIgnoreCase)
                                 || string.Equals(column, "Category", StringComparison.OrdinalIgnoreCase));
        }

        ApplyFilters();
    }

    [ObservableProperty]
    private bool _hasNoTasks;

    [ObservableProperty]
    private string _aggregateDownloadSpeed = "0 B/s";

    [ObservableProperty]
    private string _aggregateUploadSpeed = "0 B/s";

    [ObservableProperty]
    private string _totalDownloaded = "0 B";

    [ObservableProperty]
    private bool _vpnShieldActive = true;

    [ObservableProperty]
    private string _vpnShieldStatusText = LocalizationService.Instance.VpnShieldActiveShort;

    [ObservableProperty]
    private string _activeAdaptersSummary = LocalizationService.Instance.DetectingNetworks;

    [ObservableProperty]
    private bool _isBackendConnected;

    [ObservableProperty]
    private string _statusMessage = LocalizationService.Instance.StatusReady;

    [ObservableProperty]
    private bool _minimizeToTrayOnClose = true;

    [ObservableProperty]
    private bool _warnOnTorrentWithoutVpn = true;

    [ObservableProperty]
    private bool _autoCheckUpdates = true;

    public UpdateService UpdateService { get; } = new();

    public string AppVersion => UpdateService.CurrentVersion;
    public string AppVersionBadge => $"v{AppVersion}";

    private Velopack.UpdateInfo? _pendingUpdateInfo;

    [ObservableProperty]
    private bool _isUpdateBannerOpen;

    [ObservableProperty]
    private string _updateBannerTitle = string.Empty;

    [ObservableProperty]
    private string _updateBannerMessage = string.Empty;

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CanCheckUpdates))]
    private bool _isCheckingUpdates;

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CanCheckUpdates))]
    private bool _isDownloadingUpdate;

    [ObservableProperty]
    private int _updateDownloadProgress;

    [ObservableProperty]
    private string _updateStatusText = string.Empty;

    [ObservableProperty]
    private bool _hasPendingUpdate;

    public bool CanCheckUpdates => !IsCheckingUpdates && !IsDownloadingUpdate;

    public Func<string, Task<bool>>? ConfirmTorrentWithoutVpnPromptAsync;

    public bool HasActiveVpn => NetworkAdapters.Any(a => a.IsVpn && a.IsUp && a.IsEnabled);

    public MainViewModel(IpcClient? ipcClient = null, EngineSupervisor? supervisor = null)
    {
        _supervisor = supervisor ?? new EngineSupervisor(
            Program.AllowMultiInstance
                ? $@"\\.\pipe\GetlyEngine_{Environment.ProcessId}"
                : @"\\.\pipe\GetlyEngine");
        _ipcClient = ipcClient ?? new IpcClient(_supervisor.PipeName);
        try
        {
            _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
        }
        catch
        {
            _dispatcherQueue = null;
        }

        LoadSettings();
        UpdateStatusText = UpdateService.IsInstalledViaVelopack
            ? string.Empty
            : L.UpdateDevModeNote;

        _ipcClient.OnConnected += () =>
        {
            Volatile.Write(ref _isBackendConnectedSnapshot, 1);
            AppLogger.Info("IPC", "Connected to engine.");
            RunOnUI(() => IsBackendConnected = true);
        };
        _ipcClient.OnDisconnected += () =>
        {
            Volatile.Write(ref _isBackendConnectedSnapshot, 0);
            AppLogger.Warn("IPC", "Disconnected from engine.");
            RunOnUI(() => IsBackendConnected = false);
        };
        _ipcClient.OnTelemetryReceived += HandleTelemetryTick;
    }

    /// <summary>
    /// Initializes background engine supervisor, connects IPC client and loads initial tasks.
    /// </summary>
    public async Task InitializeAsync()
    {
        try
        {
            StatusMessage = "Avvio motore di download...";
            await _supervisor.StartEngineAsync();

            StatusMessage = "Connessione al canale IPC...";
            await _ipcClient.ConnectAsync(timeoutMs: 8000);

            // Synchronize settings with Python backend
            try
            {
                await _ipcClient.SetSettingsAsync(
                    RequireConfirmation,
                    (int)ConfirmationThresholdMB,
                    AutoCategorize,
                    DefaultDownloadDir,
                    MaxConcurrentConnections
                );
            }
            catch (Exception ex)
            {
                Debug.WriteLine($"[Settings] Sync error: {ex.Message}");
            }

            StatusMessage = L.StatusLoading;
            var initialTasks = await _ipcClient.GetTasksAsync();
            RunOnUI(() =>
            {
                Tasks.Clear();
                _taskIndex.Clear();
                foreach (var dto in initialTasks)
                {
                    var vm = new TaskItemViewModel(dto);
                    _taskIndex[vm.TaskId] = vm;
                    Tasks.Add(vm);
                }
                ApplyFilters();
                StatusMessage = L.StatusReady;
            });

            // Initial stats query
            var stats = await _ipcClient.GetStatsAsync();
            UpdateSystemStats(stats);

            // Startup health check for database and directories
            try
            {
                var health = await _ipcClient.HealthCheckAsync();
                if (health != null && (health.IndexedFiles > 0 || health.MissingFilesDetected > 0))
                {
                    StatusMessage = $"Avvio: {health.IndexedFiles} file indicizzati, {health.MissingFilesDetected} file aggiornati in Eliminati.";
                }
            }
            catch { }
        }
        catch (Exception ex)
        {
            AppLogger.Error("Init", "InitializeAsync failed", ex);
            StatusMessage = $"Errore inizializzazione: {ex.Message}";
        }
    }

    partial void OnSearchTextChanged(string value) => ApplyFilters();
    partial void OnSelectedNavCategoryChanged(string value) => ApplyFilters();

    public void ApplyFilters()
    {
        AppLogger.SetUiBreadcrumb("ApplyFilters");
        try
        {
            var query = SearchText.Trim();
            var category = SelectedNavCategory;

            var filtered = Tasks.Where(t =>
            {
                // Category / Tab filter
                bool catMatch = category switch
                {
                    "DOWNLOADING" => (t.IsActive || t.IsPendingConfirmation || string.Equals(t.Status, "PENDING", StringComparison.OrdinalIgnoreCase)) && !t.IsDeleted,
                    "COMPLETED" => t.IsCompleted && !t.IsDeleted,
                    "FAILED" => t.IsError && !t.IsDeleted,
                    "TORRENT" => t.IsTorrent && !t.IsDeleted,
                    "DELETED" => t.IsDeleted,
                    _ => !t.IsDeleted // "ALL"
                };

                if (!catMatch) return false;

                // Search query filter
                if (!string.IsNullOrEmpty(query))
                {
                    bool fnMatch = t.Filename.Contains(query, StringComparison.OrdinalIgnoreCase);
                    bool urlMatch = t.Url.Contains(query, StringComparison.OrdinalIgnoreCase);
                    bool tagMatch = t.Category.Contains(query, StringComparison.OrdinalIgnoreCase);
                    return fnMatch || urlMatch || tagMatch;
                }

                return true;
            });

            IEnumerable<TaskItemViewModel> ordered = SortColumn.ToUpperInvariant() switch
            {
                "NAME" => IsSortDescending
                    ? filtered.OrderByDescending(t => t.Filename, StringComparer.OrdinalIgnoreCase).ThenByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.Filename, StringComparer.OrdinalIgnoreCase).ThenByDescending(t => t.CreatedAt),
                "CATEGORY" => IsSortDescending
                    ? filtered.OrderByDescending(t => t.Category, StringComparer.OrdinalIgnoreCase).ThenByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.Category, StringComparer.OrdinalIgnoreCase).ThenByDescending(t => t.CreatedAt),
                "SIZE" => IsSortDescending
                    ? filtered.OrderByDescending(t => t.EffectiveSortSize).ThenByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.EffectiveSortSize).ThenByDescending(t => t.CreatedAt),
                "STATUS" => IsSortDescending
                    ? filtered.OrderByDescending(t => t.SpeedBps).ThenByDescending(t => t.StatusSortRank).ThenByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.SpeedBps).ThenBy(t => t.StatusSortRank).ThenByDescending(t => t.CreatedAt),
                "PROGRESS" => IsSortDescending
                    ? filtered.OrderByDescending(t => t.Progress).ThenByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.Progress).ThenByDescending(t => t.CreatedAt),
                _ => IsSortDescending
                    ? filtered.OrderByDescending(t => t.CreatedAt)
                    : filtered.OrderBy(t => t.CreatedAt),
            };

            var matching = ordered.ToList();

            if (FilteredTasks.Count == matching.Count && FilteredTasks.SequenceEqual(matching))
            {
                HasNoTasks = FilteredTasks.Count == 0;
                return;
            }

            var prevSelected = SelectedTask;
            var targetSet = new System.Collections.Generic.HashSet<TaskItemViewModel>(matching);

            for (int i = FilteredTasks.Count - 1; i >= 0; i--)
            {
                if (!targetSet.Contains(FilteredTasks[i]))
                {
                    FilteredTasks.RemoveAt(i);
                }
            }

            for (int targetIndex = 0; targetIndex < matching.Count; targetIndex++)
            {
                var desired = matching[targetIndex];
                if (targetIndex < FilteredTasks.Count && ReferenceEquals(FilteredTasks[targetIndex], desired))
                {
                    continue;
                }

                int currentIndex = FilteredTasks.IndexOf(desired);
                if (currentIndex >= 0)
                {
                    FilteredTasks.Move(currentIndex, targetIndex);
                }
                else
                {
                    FilteredTasks.Insert(targetIndex, desired);
                }
            }

            if (prevSelected is not null && targetSet.Contains(prevSelected) && SelectedTask != prevSelected)
            {
                SelectedTask = prevSelected;
            }
            HasNoTasks = FilteredTasks.Count == 0;
        }
        finally
        {
            Volatile.Write(ref _taskCountSnapshot, Tasks.Count);
            Volatile.Write(ref _filteredCountSnapshot, FilteredTasks.Count);
            AppLogger.ClearUiBreadcrumb("ApplyFilters");
        }
    }

    public void SelectAllTasks(bool isSelected)
    {
        foreach (var task in FilteredTasks)
        {
            task.IsSelected = isSelected;
        }
    }

    public async Task DeleteTasksAsync(IEnumerable<TaskItemViewModel> tasksToDelete, bool deleteFiles)
    {
        int count = 0;
        bool isAlreadyInDeleted = SelectedNavCategory == "DELETED";
        bool permanent = isAlreadyInDeleted || deleteFiles;

        foreach (var task in tasksToDelete.ToList())
        {
            try
            {
                await _ipcClient.DeleteTaskAsync(task.TaskId, deleteFiles: deleteFiles, permanent: permanent);
                RunOnUI(() =>
                {
                    if (permanent)
                    {
                        _taskIndex.Remove(task.TaskId);
                        Tasks.Remove(task);
                        FilteredTasks.Remove(task);
                        if (SelectedTask == task) SelectedTask = null;
                    }
                    else
                    {
                        task.Status = "DELETED";
                        task.IsDeleted = true;
                        task.IsActive = false;
                        task.StatusDisplay = "Eliminato";
                        task.StatusColor = "#9CA3AF";
                        task.StatusIconGlyph = "\uE74D";
                    }
                });
                count++;
            }
            catch (Exception ex)
            {
                StatusMessage = $"Errore eliminazione {task.Filename}: {ex.Message}";
            }
        }
        ApplyFilters();
        StatusMessage = permanent
            ? $"Eliminati definitivamente {count} download."
            : $"Spostati in Eliminati {count} download.";
    }

    private void HandleTelemetryTick(TelemetryTickDto tick)
    {
        bool shouldEnqueue = false;
        lock (_telemetryLock)
        {
            _pendingStats = tick.Stats;
            foreach (var taskDto in tick.Tasks)
            {
                if (!string.IsNullOrEmpty(taskDto.TaskId))
                {
                    _pendingTaskDeltas[taskDto.TaskId] = taskDto;
                }
            }

            _telemetryTicksReceived++;
            if (!_telemetryDrainScheduled)
            {
                _telemetryDrainScheduled = true;
                shouldEnqueue = true;
            }
            else
            {
                _telemetryTicksCoalesced++;
            }
        }

        if (!shouldEnqueue)
        {
            return;
        }

        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
        {
            bool enqueued = false;
            try
            {
                enqueued = _dispatcherQueue.TryEnqueue(DispatcherQueuePriority.Normal, DrainPendingTelemetryOnUI);
            }
            catch
            {
                enqueued = false;
            }

            if (!enqueued)
            {
                lock (_telemetryLock)
                {
                    _telemetryDrainScheduled = false;
                }
            }
        }
        else
        {
            DrainPendingTelemetryOnUI();
        }
    }

    private void DrainPendingTelemetryOnUI()
    {
        TelemetryStatsDto? stats;
        List<TaskItemDto> tasks;

        lock (_telemetryLock)
        {
            stats = _pendingStats;
            _pendingStats = null;
            tasks = _pendingTaskDeltas.Count > 0
                ? new List<TaskItemDto>(_pendingTaskDeltas.Values)
                : [];
            _pendingTaskDeltas.Clear();
            _telemetryDrainScheduled = false;
        }

        if (stats is null && tasks.Count == 0)
        {
            return;
        }

        AppLogger.SetUiBreadcrumb("TelemetryTick");
        try
        {
            ApplyTelemetrySnapshotOnUI(stats, tasks);
        }
        finally
        {
            AppLogger.ClearUiBreadcrumb("TelemetryTick");
        }
    }

    private void ApplyTelemetrySnapshotOnUI(TelemetryStatsDto? stats, List<TaskItemDto> tasks)
    {
        if (stats is not null)
        {
            AggregateDownloadSpeed = TaskItemViewModel.FormatBytes((long)stats.DownloadSpeedBps) + "/s";
            AggregateUploadSpeed = TaskItemViewModel.FormatBytes((long)stats.UploadSpeedBps) + "/s";
            TotalDownloaded = TaskItemViewModel.FormatBytes(stats.TotalDownloadedBytes);
        }

        // Delta update: apply merged task deltas accumulated since the last UI drain
        bool listStructureChanged = false;
        TaskItemViewModel? firstNotifiable = null;
        foreach (var taskDto in tasks)
        {
            if (_taskIndex.TryGetValue(taskDto.TaskId, out var existing))
            {
                double prevCreatedAt = existing.CreatedAt;
                string prevStatus = existing.Status;
                string prevCategory = existing.Category;
                string prevFilename = existing.Filename;
                long prevSize = existing.EffectiveSortSize;
                double prevProgress = existing.Progress;
                existing.UpdateFrom(taskDto);
                if (Math.Abs(existing.CreatedAt - prevCreatedAt) > 0.001
                    || !string.Equals(existing.Status, prevStatus, StringComparison.OrdinalIgnoreCase)
                    || !string.Equals(existing.Category, prevCategory, StringComparison.OrdinalIgnoreCase)
                    || (IsSortedByName && !string.Equals(existing.Filename, prevFilename, StringComparison.OrdinalIgnoreCase))
                    || (IsSortedBySize && existing.EffectiveSortSize != prevSize)
                    || (IsSortedByProgress && Math.Abs(existing.Progress - prevProgress) >= 1.0))
                {
                    listStructureChanged = true;
                }
            }
            else
            {
                var newVm = new TaskItemViewModel(taskDto);
                _taskIndex[newVm.TaskId] = newVm;
                Tasks.Insert(0, newVm);
                listStructureChanged = true;
                if (firstNotifiable is null && (newVm.IsActive || newVm.IsPendingConfirmation))
                {
                    firstNotifiable = newVm;
                }
            }
        }

        Volatile.Write(ref _taskCountSnapshot, Tasks.Count);

        if (listStructureChanged)
        {
            ApplyFilters();
        }

        if (firstNotifiable is not null)
        {
            TaskNotificationTriggered?.Invoke(firstNotifiable);
        }

        // Update network adapters summary and collection - strictly active internet/VPN adapters only
        if (stats is not null && stats.Interfaces.Count > 0)
        {
            var activeList = stats.Interfaces
                .Where(i => !IsExcludedVirtualInterface(i))
                .ToList();

            var enabledActive = activeList.Where(i => i.IsEnabled).Select(i => i.FriendlyName ?? i.Name).ToList();
            ActiveAdaptersSummary = enabledActive.Count > 0 ? string.Join(" + ", enabledActive) : "Nessuna interfaccia attiva";

            var incomingNames = new System.Collections.Generic.HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var ifDto in activeList)
            {
                incomingNames.Add(ifDto.Name);
                if (_adapterIndex.TryGetValue(ifDto.Name, out var existingAdapter))
                {
                    existingAdapter.UpdateFrom(ifDto);
                }
                else
                {
                    var newAdapter = new NetworkAdapterItemViewModel(ifDto);
                    _adapterIndex[newAdapter.Name] = newAdapter;
                    NetworkAdapters.Add(newAdapter);
                }
            }

            for (int i = NetworkAdapters.Count - 1; i >= 0; i--)
            {
                var existing = NetworkAdapters[i];
                if (!incomingNames.Contains(existing.Name))
                {
                    NetworkAdapters.RemoveAt(i);
                    _adapterIndex.Remove(existing.Name);
                }
            }
        }
    }

    public string GetDiagnosticsSummary()
    {
        return $"ipcConnected={Volatile.Read(ref _isBackendConnectedSnapshot) != 0}, tasks={Volatile.Read(ref _taskCountSnapshot)}, filtered={Volatile.Read(ref _filteredCountSnapshot)}, ticks={Volatile.Read(ref _telemetryTicksReceived)}, coalesced={Volatile.Read(ref _telemetryTicksCoalesced)}";
    }

    public static bool IsExcludedVirtualInterface(NetworkInterfaceDto ifDto)
    {
        if (ifDto == null) return true;
        if (!ifDto.IsUp) return true;
        if (string.IsNullOrWhiteSpace(ifDto.Ip) || ifDto.Ip == "0.0.0.0" || ifDto.Ip.StartsWith("169.254.", StringComparison.Ordinal) || ifDto.Ip.StartsWith("127.", StringComparison.Ordinal))
            return true;

        string combined = $"{ifDto.Name} {ifDto.FriendlyName}".ToLowerInvariant();
        if (combined.Contains("vmware") ||
            combined.Contains("vmnet") ||
            combined.Contains("virtualbox") ||
            combined.Contains("vbox") ||
            combined.Contains("loopback") ||
            combined.Contains("pseudo-interface") ||
            combined.Contains("vethernet") ||
            combined.Contains("default switch") ||
            combined.Contains("bluetooth") ||
            combined.Contains("wsl") ||
            combined.Contains("host-only") ||
            combined.Contains("hyper-v") ||
            combined.Contains("wi-fi direct") ||
            combined.Contains("hosted network"))
        {
            return true;
        }

        // Exclude Wi-Fi Direct virtual miniports (e.g. LAN* 5, LAN* 6)
        if (ifDto.Name.Contains("*") || (ifDto.FriendlyName != null && ifDto.FriendlyName.Contains("*")))
        {
            return true;
        }

        return false;
    }

    private void UpdateSystemStats(SystemStatsDto stats)
    {
        RunOnUI(() =>
        {
            VpnShieldActive = stats.VpnShieldEnabled;
            VpnShieldStatusText = stats.VpnShieldEnabled ? L.VpnShieldActive : L.VpnShieldInactive;
            var validAdapters = stats.ActiveAdapters.Where(a => !IsExcludedVirtualInterface(a)).ToList();
            if (validAdapters.Count > 0)
            {
                var activeNames = validAdapters.Select(a => a.FriendlyName ?? a.Name);
                ActiveAdaptersSummary = string.Join(" + ", activeNames);

                foreach (var ifDto in validAdapters)
                {
                    if (_adapterIndex.TryGetValue(ifDto.Name, out var existingAdapter))
                    {
                        existingAdapter.UpdateFrom(ifDto);
                    }
                    else
                    {
                        var newAdapter = new NetworkAdapterItemViewModel(ifDto);
                        _adapterIndex[newAdapter.Name] = newAdapter;
                        NetworkAdapters.Add(newAdapter);
                    }
                }
            }
        });
    }

    #region Relay Commands

    [RelayCommand]
    public async Task AddDownloadAsync(string url)
    {
        await AddDownloadWithParamsAsync(url);
    }

    public async Task AddDownloadWithParamsAsync(
        string url,
        string? category = null,
        bool startPaused = false,
        string? filename = null,
        string? destDir = null,
        List<int>? selectedFiles = null,
        string? infoHash = null,
        long totalSize = 0,
        bool skipVpnWarning = false)
    {
        if (string.IsNullOrWhiteSpace(url)) return;

        string cleanUrl = url.Trim();
        bool isTorrent = cleanUrl.StartsWith("magnet:", StringComparison.OrdinalIgnoreCase)
            || cleanUrl.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase)
            || (filename != null && filename.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase))
            || string.Equals(category, "Torrents", StringComparison.OrdinalIgnoreCase);

        // Privacy check: intercept torrent/magnet BEFORE initiating any connection or announcing IP if not protected by a VPN
        if (!skipVpnWarning && isTorrent && WarnOnTorrentWithoutVpn && !HasActiveVpn)
        {
            if (ConfirmTorrentWithoutVpnPromptAsync != null)
            {
                bool userAgreed = await ConfirmTorrentWithoutVpnPromptAsync(cleanUrl);
                if (!userAgreed)
                {
                    StatusMessage = "Aggiunta torrent annullata (VPN non connessa).";
                    return;
                }
            }
        }

        try
        {
            StatusMessage = "Aggiunta download...";
            string targetDir = string.IsNullOrWhiteSpace(destDir) ? DefaultDownloadDir : destDir;
            var task = await _ipcClient.AddTaskAsync(
                cleanUrl,
                category: category,
                destDir: targetDir,
                filename: filename,
                startPaused: startPaused,
                selectedFiles: selectedFiles,
                infoHash: infoHash,
                totalSize: totalSize);
            RunOnUI(() =>
            {
                TaskItemViewModel vm;
                if (!_taskIndex.TryGetValue(task.TaskId, out var existing))
                {
                    vm = new TaskItemViewModel(task);
                    _taskIndex[vm.TaskId] = vm;
                    Tasks.Insert(0, vm);
                    ApplyFilters();
                }
                else
                {
                    existing.UpdateFrom(task);
                    ApplyFilters();
                    vm = existing;
                }
                StatusMessage = "Download aggiunto alla coda.";
                TaskNotificationTriggered?.Invoke(vm);
            });
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore aggiunta: {ex.Message}";
        }
    }

    public async Task<int> AddDownloadsBatchAsync(IReadOnlyList<BatchTaskRequest> items, bool startPaused = false)
    {
        if (items.Count == 0)
            return 0;

        try
        {
            StatusMessage = $"Aggiunta di {items.Count} download in corso...";
            var addedDtos = new List<TaskItemDto>(items.Count);

            const int chunkSize = 150;
            for (int offset = 0; offset < items.Count; offset += chunkSize)
            {
                int count = Math.Min(chunkSize, items.Count - offset);
                var slice = new List<BatchTaskRequest>(count);
                for (int i = 0; i < count; i++)
                {
                    var src = items[offset + i];
                    string targetDir = string.IsNullOrWhiteSpace(src.DestDir) ? DefaultDownloadDir : src.DestDir;
                    slice.Add(src with
                    {
                        DestDir = targetDir,
                        StartPaused = startPaused || src.StartPaused
                    });
                }

                var chunkResult = await _ipcClient.AddTasksBatchAsync(slice, timeoutMs: 30000);
                addedDtos.AddRange(chunkResult);
            }

            RunOnUI(() =>
            {
                TaskItemViewModel? firstNotifiable = null;
                foreach (var dto in addedDtos)
                {
                    TaskItemViewModel vm;
                    if (!_taskIndex.TryGetValue(dto.TaskId, out var existing))
                    {
                        vm = new TaskItemViewModel(dto);
                        _taskIndex[vm.TaskId] = vm;
                        Tasks.Insert(0, vm);
                    }
                    else
                    {
                        existing.UpdateFrom(dto);
                        vm = existing;
                    }

                    if (firstNotifiable is null && !vm.IsPaused)
                    {
                        firstNotifiable = vm;
                    }
                }

                ApplyFilters();
                StatusMessage = startPaused
                    ? $"Aggiunti in pausa {addedDtos.Count} download."
                    : $"Aggiunti {addedDtos.Count} download alla coda.";

                if (firstNotifiable is not null)
                {
                    TaskNotificationTriggered?.Invoke(firstNotifiable);
                }
            });

            return addedDtos.Count;
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore aggiunta multipla: {ex.Message}";
            return 0;
        }
    }

    [RelayCommand]
    private async Task PauseTaskAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.PauseTaskAsync(target.TaskId);
            target.Status = "PAUSED";
            target.IsActive = false;
            target.IsPaused = true;
            target.StatusDisplay = L.IsEnglish ? "Paused" : "In pausa";
            ApplyFilters();
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore pausa: {ex.Message}";
        }
    }

    public async Task PauseTasksAsync(IEnumerable<TaskItemViewModel> tasksToPause)
    {
        int count = 0;
        foreach (var target in tasksToPause.ToList())
        {
            try
            {
                await _ipcClient.PauseTaskAsync(target.TaskId);
                target.Status = "PAUSED";
                target.IsActive = false;
                target.IsPaused = true;
                target.StatusDisplay = L.IsEnglish ? "Paused" : "In pausa";
                count++;
            }
            catch (Exception ex)
            {
                StatusMessage = $"Errore pausa {target.Filename}: {ex.Message}";
            }
        }
        ApplyFilters();
        if (count > 0)
        {
            StatusMessage = count == 1 ? "Download messo in pausa." : $"Messi in pausa {count} download.";
        }
    }

    [RelayCommand]
    private async Task ResumeTaskAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.ResumeTaskAsync(target.TaskId);
            target.Status = "PENDING";
            target.IsActive = false;
            target.IsPaused = false;
            target.IsError = false;
            target.ErrorMessage = null;
            target.StatusDisplay = L.IsEnglish ? "Waiting" : "In attesa";
            target.StatusColor = "#60CDFF";
            target.StatusIconGlyph = "\uE823";
            ApplyFilters();
            TaskNotificationTriggered?.Invoke(target);
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore avvio: {ex.Message}";
        }
    }

    public async Task ResumeTasksAsync(IEnumerable<TaskItemViewModel> tasksToResume)
    {
        int count = 0;
        TaskItemViewModel? firstResumed = null;
        foreach (var target in tasksToResume.ToList())
        {
            try
            {
                await _ipcClient.ResumeTaskAsync(target.TaskId);
                target.Status = "PENDING";
                target.IsActive = false;
                target.IsPaused = false;
                target.IsError = false;
                target.ErrorMessage = null;
                target.StatusDisplay = L.IsEnglish ? "Waiting" : "In attesa";
                target.StatusColor = "#60CDFF";
                target.StatusIconGlyph = "\uE823";
                firstResumed ??= target;
                count++;
            }
            catch (Exception ex)
            {
                StatusMessage = $"Errore ripresa {target.Filename}: {ex.Message}";
            }
        }
        ApplyFilters();
        if (count > 0)
        {
            StatusMessage = count == 1
                ? $"Ripreso download '{firstResumed!.Filename}'."
                : $"Ripresi {count} download in coda.";
            if (firstResumed is not null)
            {
                TaskNotificationTriggered?.Invoke(firstResumed);
            }
        }
    }

    [RelayCommand]
    public async Task DownloadNowAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.DownloadNowAsync(target.TaskId, pauseOthers: true);
            foreach (var other in Tasks.Where(t => t.TaskId != target.TaskId && t.IsActive && !t.IsPaused))
            {
                other.IsActive = false;
                other.IsPaused = true;
                other.StatusDisplay = "In pausa";
            }
            target.Status = "DOWNLOADING";
            target.IsActive = true;
            target.IsPaused = false;
            target.StatusDisplay = "In download";
            StatusMessage = $"Priorità assoluta assegnata a '{target.Filename}'. Download avviato.";
            TaskNotificationTriggered?.Invoke(target);
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore avvio prioritario: {ex.Message}";
        }
    }

    [RelayCommand]
    public async Task PauseAllTasksAsync()
    {
        var targets = Tasks.Where(t => t.IsActive && !t.IsPaused).ToList();
        foreach (var task in targets)
        {
            await PauseTaskAsync(task);
        }
    }

    [RelayCommand]
    public async Task ResumeAllTasksAsync()
    {
        var targets = Tasks.Where(t => t.IsPaused).ToList();
        foreach (var task in targets)
        {
            await ResumeTaskAsync(task);
        }
    }

    [RelayCommand]
    private async Task RedownloadTaskAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.RedownloadTaskAsync(target.TaskId);
            target.Status = "PENDING";
            target.DownloadedBytes = 0;
            target.Progress = 0;
            target.ProgressPercentageFormatted = "0%";
            target.ProgressRatio = 0;
            target.SpeedBps = 0;
            target.SpeedFormatted = "0 B/s";
            target.DownloadedFormatted = TaskItemViewModel.FormatSize(0, target.TotalSize);
            target.IsActive = false;
            target.IsPaused = false;
            target.IsCompleted = false;
            target.IsError = false;
            target.IsIntegrityError = false;
            target.ErrorMessage = null;
            target.ErrorToolTip = string.Empty;
            target.StatusDisplay = L.IsEnglish ? "Waiting" : "In attesa";
            target.StatusColor = "#60CDFF";
            target.StatusIconGlyph = "\uE823";
            ApplyFilters();
            StatusMessage = L.IsEnglish
                ? $"Redownloading '{target.Filename}'..."
                : $"Riscaricamento avviato per '{target.Filename}'...";
            TaskNotificationTriggered?.Invoke(target);
        }
        catch (Exception ex)
        {
            StatusMessage = L.IsEnglish ? $"Redownload error: {ex.Message}" : $"Errore riscaricamento: {ex.Message}";
        }
    }

    public async Task<IntegrityCheckResultDto?> VerifyTaskIntegrityAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return null;
        try
        {
            StatusMessage = L.IsEnglish
                ? $"Verifying integrity of '{target.Filename}'..."
                : $"Verifica integrità di '{target.Filename}'...";
            var res = await _ipcClient.VerifyTaskIntegrityAsync(target.TaskId);
            if (res is not null)
            {
                if (!res.Ok)
                {
                    var fresh = await _ipcClient.GetTaskAsync(target.TaskId);
                    if (fresh is not null)
                    {
                        RunOnUI(() =>
                        {
                            target.UpdateFrom(fresh);
                            ApplyFilters();
                        });
                    }
                }
                StatusMessage = res.Ok
                    ? (L.IsEnglish ? $"Integrity OK: {target.Filename}" : $"Integrità valida: {target.Filename}")
                    : (L.IsEnglish ? $"Integrity failed: {res.Message}" : $"Integrità non valida: {res.Message}");
            }
            return res;
        }
        catch (Exception ex)
        {
            StatusMessage = L.IsEnglish ? $"Integrity check error: {ex.Message}" : $"Errore verifica integrità: {ex.Message}";
            return null;
        }
    }

    public async Task CheckForUpdatesAsync(bool silent = false)
    {
        if (IsCheckingUpdates || IsDownloadingUpdate) return;
        RunOnUI(() =>
        {
            IsCheckingUpdates = true;
            UpdateStatusText = L.UpdateChecking;
        });

        try
        {
            var outcome = await UpdateService.CheckForUpdatesAsync();
            RunOnUI(() =>
            {
                switch (outcome.Status)
                {
                    case UpdateCheckStatus.NotInstalled:
                        _pendingUpdateInfo = null;
                        HasPendingUpdate = false;
                        UpdateStatusText = L.UpdateDevModeNote;
                        if (!silent)
                        {
                            StatusMessage = L.UpdateDevModeNote;
                        }
                        break;

                    case UpdateCheckStatus.UpToDate:
                        _pendingUpdateInfo = null;
                        HasPendingUpdate = false;
                        IsUpdateBannerOpen = false;
                        UpdateStatusText = L.UpdateUpToDate;
                        if (!silent)
                        {
                            StatusMessage = L.UpdateUpToDate;
                        }
                        break;

                    case UpdateCheckStatus.UpdateAvailable:
                        _pendingUpdateInfo = outcome.UpdateInfo;
                        HasPendingUpdate = outcome.UpdateInfo is not null;
                        string verLabel = string.IsNullOrWhiteSpace(outcome.TargetVersion)
                            ? ""
                            : $"v{outcome.TargetVersion}";
                        UpdateBannerTitle = string.IsNullOrEmpty(verLabel)
                            ? L.UpdateAvailableTitle
                            : $"{L.UpdateAvailableTitle}: Getly {verLabel}";
                        UpdateBannerMessage = L.IsEnglish
                            ? $"A new version ({verLabel}) is ready to download and install."
                            : $"È disponibile una nuova versione ({verLabel}) pronta per il download.";
                        UpdateStatusText = UpdateBannerTitle;
                        IsUpdateBannerOpen = true;
                        StatusMessage = UpdateBannerTitle;
                        break;

                    case UpdateCheckStatus.Error:
                        UpdateStatusText = L.IsEnglish
                            ? $"Update check error: {outcome.ErrorMessage}"
                            : $"Errore controllo aggiornamenti: {outcome.ErrorMessage}";
                        if (!silent)
                        {
                            StatusMessage = UpdateStatusText;
                        }
                        break;
                }
            });
        }
        finally
        {
            RunOnUI(() => IsCheckingUpdates = false);
        }
    }

    public async Task DownloadAndApplyUpdateAsync(Action? onBeforeRestart = null)
    {
        var pending = _pendingUpdateInfo;
        if (pending is null || IsDownloadingUpdate) return;

        RunOnUI(() =>
        {
            IsDownloadingUpdate = true;
            UpdateDownloadProgress = 0;
            UpdateStatusText = L.UpdateDownloading;
            StatusMessage = L.UpdateDownloading;
        });

        try
        {
            await UpdateService.DownloadUpdatesAsync(pending, progress =>
            {
                RunOnUI(() =>
                {
                    UpdateDownloadProgress = progress;
                    UpdateStatusText = $"{L.UpdateDownloading} ({progress}%)";
                    UpdateBannerMessage = UpdateStatusText;
                });
            });

            await PrepareForUpdateShutdownAsync();
            onBeforeRestart?.Invoke();
            UpdateService.ApplyUpdatesAndRestart(pending);
        }
        catch (Exception ex)
        {
            AppLogger.Error("Update", "DownloadAndApplyUpdateAsync failed", ex);
            RunOnUI(() =>
            {
                UpdateStatusText = L.IsEnglish
                    ? $"Update failed: {ex.Message}"
                    : $"Aggiornamento fallito: {ex.Message}";
                StatusMessage = UpdateStatusText;
            });
        }
        finally
        {
            RunOnUI(() => IsDownloadingUpdate = false);
        }
    }

    private async Task PrepareForUpdateShutdownAsync()
    {
        try
        {
            if (_ipcClient.IsConnected)
            {
                await PauseAllTasksAsync();
                await Task.Delay(350);
            }
        }
        catch { }

        try { await _ipcClient.DisposeAsync(); } catch { }

        try
        {
            await _supervisor.StopEngineAsync(3000);
        }
        catch { }
    }

    [RelayCommand]
    private async Task DeleteTaskAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            bool isAlreadyInDeleted = SelectedNavCategory == "DELETED" || target.IsDeleted;
            await _ipcClient.DeleteTaskAsync(target.TaskId, deleteFiles: false, permanent: isAlreadyInDeleted);
            RunOnUI(() =>
            {
                if (isAlreadyInDeleted)
                {
                    _taskIndex.Remove(target.TaskId);
                    Tasks.Remove(target);
                    FilteredTasks.Remove(target);
                    if (SelectedTask == target) SelectedTask = null;
                    StatusMessage = $"Download rimosso definitivamente: {target.Filename}";
                }
                else
                {
                    target.Status = "DELETED";
                    target.IsDeleted = true;
                    target.IsActive = false;
                    target.StatusDisplay = "Eliminato";
                    target.StatusColor = "#9CA3AF";
                    target.StatusIconGlyph = "\uE74D";
                    ApplyFilters();
                    if (SelectedTask == target) SelectedTask = null;
                    StatusMessage = $"Spostato in Eliminati: {target.Filename}";
                }
            });
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore eliminazione: {ex.Message}";
        }
    }

    [RelayCommand]
    private async Task RestoreTaskAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.RestoreTaskAsync(target.TaskId);
            RunOnUI(() =>
            {
                target.IsDeleted = false;
                if (target.TotalSize > 0 && target.DownloadedBytes >= target.TotalSize)
                {
                    target.Status = "COMPLETED";
                    target.StatusDisplay = "Completato";
                    target.StatusColor = "#10B981";
                    target.StatusIconGlyph = "\uE73E";
                }
                else
                {
                    target.Status = "PAUSED";
                    target.StatusDisplay = "In pausa";
                    target.StatusColor = "#F59E0B";
                    target.StatusIconGlyph = "\uE769";
                }
                target.ErrorMessage = null;
                ApplyFilters();
                StatusMessage = $"Ripristinato: {target.Filename}";
            });
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore ripristino: {ex.Message}";
        }
    }

    [RelayCommand]
    private async Task ClearDeletedTasksAsync()
    {
        try
        {
            await _ipcClient.ClearDeletedTasksAsync(deleteFiles: false);
            RunOnUI(() =>
            {
                var deletedList = Tasks.Where(t => t.IsDeleted).ToList();
                foreach (var t in deletedList)
                {
                    _taskIndex.Remove(t.TaskId);
                    Tasks.Remove(t);
                }
                ApplyFilters();
                StatusMessage = "Cestino svuotato con successo.";
            });
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore svuotamento cestino: {ex.Message}";
        }
    }

    [RelayCommand]
    private async Task DeleteTaskWithFilesAsync(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;
        try
        {
            await _ipcClient.DeleteTaskAsync(target.TaskId, deleteFiles: true);
            RunOnUI(() =>
            {
                _taskIndex.Remove(target.TaskId);
                Tasks.Remove(target);
                FilteredTasks.Remove(target);
                if (SelectedTask == target) SelectedTask = null;
            });
            StatusMessage = $"Download e file rimossi: {target.Filename}";
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore eliminazione file: {ex.Message}";
        }
    }

    [RelayCommand]
    private void OpenContainingFolder(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;

        string folder = target.DestinationDir;
        string file = Path.Combine(folder, target.Filename);

        if (File.Exists(file))
        {
            Process.Start("explorer.exe", $"/select,\"{file}\"");
        }
        else if (Directory.Exists(folder))
        {
            Process.Start("explorer.exe", $"\"{folder}\"");
        }
    }

    [RelayCommand]
    private void OpenFile(TaskItemViewModel? task)
    {
        var target = task ?? SelectedTask;
        if (target is null) return;

        string file = Path.Combine(target.DestinationDir, target.Filename);
        try
        {
            if (File.Exists(file))
            {
                Process.Start(new ProcessStartInfo(file) { UseShellExecute = true });
            }
            else if (Directory.Exists(file))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{file}\"") { UseShellExecute = true });
            }
            else if (Directory.Exists(target.DestinationDir))
            {
                StatusMessage = $"File non trovato su disco: {target.Filename}. Apertura cartella...";
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{target.DestinationDir}\"") { UseShellExecute = true });
            }
            else
            {
                StatusMessage = $"File non trovato: {target.Filename}";
            }
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore nell'apertura di {target.Filename}: {ex.Message}";
        }
    }

    [RelayCommand]
    public async Task ToggleAdapterAsync(NetworkAdapterItemViewModel? adapter)
    {
        if (adapter is null) return;
        try
        {
            await _ipcClient.ToggleAdapterAsync(adapter.Name, adapter.IsEnabled);
            StatusMessage = $"Scheda '{adapter.DisplayName}' {(adapter.IsEnabled ? "abilitata" : "esclusa")}";
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore modifica scheda {adapter.DisplayName}: {ex.Message}";
        }
    }

    [RelayCommand]
    public async Task RefreshNetworkAdaptersAsync()
    {
        try
        {
            await _ipcClient.RefreshNetworkAsync();
            var stats = await _ipcClient.GetStatsAsync();
            UpdateSystemStats(stats);
        }
        catch (Exception ex)
        {
            StatusMessage = $"Errore aggiornamento rete: {ex.Message}";
        }
    }

    public async Task<List<TorrentFileDto>> GetTorrentFilesAsync(string taskId)
    {
        try
        {
            return await _ipcClient.GetTorrentFilesAsync(taskId);
        }
        catch
        {
            return [];
        }
    }

    public Task<TorrentMetadataDto> ResolveTorrentMetadataAsync(string source, double timeoutSec = 25.0, CancellationToken cancellationToken = default)
    {
        return _ipcClient.ResolveTorrentMetadataAsync(source, timeoutSec, cancellationToken);
    }

    public static string GetSettingsFilePath()
    {
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(localAppData, "Getly", "settings.json");
    }

    public void LoadSettings()
    {
        try
        {
            var filePath = GetSettingsFilePath();
            if (File.Exists(filePath))
            {
                var json = File.ReadAllText(filePath);
                var settings = JsonSerializer.Deserialize(json, AppJsonContext.Default.GetlySettingsModel);
                if (settings != null)
                {
                    if (!string.IsNullOrWhiteSpace(settings.DefaultDownloadDir))
                        DefaultDownloadDir = settings.DefaultDownloadDir;
                    if (settings.MaxConcurrentConnections > 0)
                        MaxConcurrentConnections = settings.MaxConcurrentConnections;
                    GlobalSpeedLimitBps = settings.GlobalSpeedLimitBps;
                    RequireConfirmation = settings.RequireConfirmation;
                    ConfirmationThresholdMB = settings.ConfirmationThresholdMB;
                    AutoCategorize = settings.AutoCategorize;
                    VpnShieldActive = settings.VpnShieldActive;
                    WarnOnTorrentWithoutVpn = settings.WarnOnTorrentWithoutVpn;
                    AutoCheckUpdates = settings.AutoCheckUpdates;
                    AutostartEnabled = settings.AutostartEnabled;
                    EnableFloatingWindow = settings.EnableFloatingWindow;
                    MinimizeToTrayOnClose = settings.MinimizeToTrayOnClose;
                    if (!string.IsNullOrWhiteSpace(settings.AppTheme))
                        AppTheme = settings.AppTheme;
                    if (!string.IsNullOrWhiteSpace(settings.AppLanguage))
                        AppLanguage = LocalizationService.Normalize(settings.AppLanguage);
                    if (!string.IsNullOrWhiteSpace(settings.AccentPalette))
                        AccentPalette = settings.AccentPalette;
                }
            }
            LocalizationService.Instance.SetLanguage(AppLanguage);
        }
        catch (Exception ex)
        {
            Debug.WriteLine($"[Settings] Load error: {ex.Message}");
        }
    }

    [RelayCommand]
    public async Task SaveSettingsAsync()
    {
        try
        {
            var settings = new GetlySettingsModel
            {
                DefaultDownloadDir = DefaultDownloadDir,
                MaxConcurrentConnections = MaxConcurrentConnections,
                GlobalSpeedLimitBps = GlobalSpeedLimitBps,
                RequireConfirmation = RequireConfirmation,
                ConfirmationThresholdMB = ConfirmationThresholdMB,
                AutoCategorize = AutoCategorize,
                VpnShieldActive = VpnShieldActive,
                WarnOnTorrentWithoutVpn = WarnOnTorrentWithoutVpn,
                AutoCheckUpdates = AutoCheckUpdates,
                AutostartEnabled = AutostartEnabled,
                EnableFloatingWindow = EnableFloatingWindow,
                MinimizeToTrayOnClose = MinimizeToTrayOnClose,
                AppTheme = AppTheme,
                AppLanguage = AppLanguage,
                AccentPalette = AccentPalette
            };

            var filePath = GetSettingsFilePath();
            var dir = Path.GetDirectoryName(filePath);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            var json = JsonSerializer.Serialize(settings, IndentedSettingsJsonContext.Default.GetlySettingsModel);
            await File.WriteAllTextAsync(filePath, json);

            if (_ipcClient.IsConnected)
            {
                if (GlobalSpeedLimitBps >= 0)
                {
                    await _ipcClient.SetSpeedLimitAsync(GlobalSpeedLimitBps);
                }

                await _ipcClient.SetSettingsAsync(
                    RequireConfirmation,
                    (int)ConfirmationThresholdMB,
                    AutoCategorize,
                    DefaultDownloadDir,
                    MaxConcurrentConnections
                );
            }

            StatusMessage = L.SettingsAppliedSuccess;
        }
        catch (Exception ex)
        {
            StatusMessage = L.IsEnglish ? $"Settings error: {ex.Message}" : $"Errore applicazione impostazioni: {ex.Message}";
        }
    }

    #endregion

    private void RunOnUI(Action action)
    {
        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
        {
            _dispatcherQueue.TryEnqueue(() => action());
        }
        else
        {
            action();
        }
    }

    public void Dispose()
    {
        try { _ipcClient?.Dispose(); } catch { }
        try { _supervisor?.Dispose(); } catch { }
    }
}

public class GetlySettingsModel
{
    public string? DefaultDownloadDir { get; set; }
    public int MaxConcurrentConnections { get; set; } = 8;
    public long GlobalSpeedLimitBps { get; set; } = 0;
    public bool RequireConfirmation { get; set; } = false;
    public double ConfirmationThresholdMB { get; set; } = 100;
    public bool AutoCategorize { get; set; } = true;
    public bool VpnShieldActive { get; set; } = true;
    public bool WarnOnTorrentWithoutVpn { get; set; } = true;
    public bool AutoCheckUpdates { get; set; } = true;
    public bool AutostartEnabled { get; set; } = false;
    public bool EnableFloatingWindow { get; set; } = true;
    public bool MinimizeToTrayOnClose { get; set; } = true;
    public string AppTheme { get; set; } = "System";
    public string AppLanguage { get; set; } = "it";
    public string AccentPalette { get; set; } = "Ocean";
}

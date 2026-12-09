using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Getly.UI.Services;
using Microsoft.Win32;
using Velopack;

namespace Getly.UI;

public static class Program
{
    private const string SingleInstanceMutexName = @"Local\Getly.SingleInstance.Mutex.9F82C10E-63A5-47B2-B67F-301C02D157A3";
    private const string ActivateEventName = @"Local\Getly.SingleInstance.ActivateEvent.9F82C10E-63A5-47B2-B67F-301C02D157A3";
    private const string LegacyInnoUninstallSubKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{9F82C10E-63A5-47B2-B67F-301C02D157A3}_is1";
    private const string GetlyUninstallSubKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Getly";
    private const int ASFW_ANY = -1;

    [DllImport("Microsoft.ui.xaml.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static extern void XamlCheckProcessRequirements();

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllowSetForegroundWindow(int dwProcessId);

    [DllImport("shell32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsUserAnAdmin();

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr ShellExecuteW(
        IntPtr hwnd,
        string lpOperation,
        string lpFile,
        string? lpParameters,
        string? lpDirectory,
        int nShowCmd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(IntPtr hWnd, string lpText, string lpCaption, uint uType);

    private static Mutex? _singleInstanceMutex;
    private static EventWaitHandle? _activateEvent;
    private static ManualResetEvent? _shutdownEvent;
    private static int _listenerStarted;

    public static bool AllowMultiInstance { get; private set; }

    [STAThread]
    private static void Main(string[] args)
    {
        VelopackApp.Build()
            .OnBeforeUninstallFastCallback(_ =>
            {
                StopProcessesInDir(AppContext.BaseDirectory);
                RemoveAutostartEntries();
            })
            .Run();

        if (args.Any(a => string.Equals(a, "--uninstall", StringComparison.OrdinalIgnoreCase)))
        {
            HandleUninstall();
            return;
        }

        AllowMultiInstance = args.Any(a => string.Equals(a, "--allow-multi-instance", StringComparison.OrdinalIgnoreCase));

        if (!AllowMultiInstance)
        {
            _singleInstanceMutex = new Mutex(initiallyOwned: true, SingleInstanceMutexName, out bool createdNew);
            bool acquired = createdNew;

            if (!acquired)
            {
                try
                {
                    acquired = _singleInstanceMutex.WaitOne(0, false);
                }
                catch (AbandonedMutexException)
                {
                    acquired = true;
                }
            }

            if (!acquired)
            {
                bool isMinimizedLaunch = args.Any(a => string.Equals(a, "--minimized", StringComparison.OrdinalIgnoreCase));
                if (!isMinimizedLaunch)
                {
                    try
                    {
                        AllowSetForegroundWindow(ASFW_ANY);
                        using var evt = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateEventName);
                        evt.Set();
                    }
                    catch
                    {
                    }
                }

                _singleInstanceMutex.Dispose();
                _singleInstanceMutex = null;
                return;
            }

            _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateEventName);
            _shutdownEvent = new ManualResetEvent(false);
        }

        AppLogger.Initialize("startup");
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
            AppLogger.Error("AppDomainUnhandled", $"IsTerminating={e.IsTerminating}", e.ExceptionObject as Exception);
        TaskScheduler.UnobservedTaskException += (_, e) =>
        {
            AppLogger.Error("UnobservedTask", "Unobserved task exception", e.Exception);
            e.SetObserved();
        };

        try
        {
            XamlCheckProcessRequirements();

            global::WinRT.ComWrappersSupport.InitializeComWrappers();
            global::Microsoft.UI.Xaml.Application.Start(_ =>
            {
                var context = new global::Microsoft.UI.Dispatching.DispatcherQueueSynchronizationContext(
                    global::Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread());
                SynchronizationContext.SetSynchronizationContext(context);
                new App();
            });
        }
        catch (Exception ex)
        {
            AppLogger.Error("Fatal", "Unhandled exception in Main", ex);
            throw;
        }
        finally
        {
            AppLogger.Info("Lifecycle", "Getly UI exiting cleanly.");
            try { _shutdownEvent?.Set(); } catch { }
            _activateEvent?.Dispose();
            _activateEvent = null;
            _shutdownEvent?.Dispose();
            _shutdownEvent = null;

            try { _singleInstanceMutex?.ReleaseMutex(); } catch { }
            _singleInstanceMutex?.Dispose();
            _singleInstanceMutex = null;
        }
    }

    public static void StartActivationListener(Action onActivateRequested)
    {
        if (Interlocked.Exchange(ref _listenerStarted, 1) != 0)
        {
            return;
        }

        var activate = _activateEvent;
        var shutdown = _shutdownEvent;
        if (activate is null || shutdown is null)
        {
            return;
        }

        var thread = new Thread(() =>
        {
            WaitHandle[] handles = [activate, shutdown];
            while (true)
            {
                int index;
                try
                {
                    index = WaitHandle.WaitAny(handles);
                }
                catch
                {
                    break;
                }

                if (index == 0)
                {
                    try
                    {
                        onActivateRequested();
                    }
                    catch
                    {
                    }
                }
                else
                {
                    break;
                }
            }
        })
        {
            IsBackground = true,
            Name = "Getly.SingleInstanceListener"
        };

        thread.Start();
    }

    private static string DetectUninstallLanguage()
    {
        try
        {
            var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrWhiteSpace(localAppData))
            {
                var settingsPath = Path.Combine(localAppData, "Getly", "settings.json");
                if (File.Exists(settingsPath))
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(settingsPath));
                    if (doc.RootElement.TryGetProperty("AppLanguage", out var langProp) &&
                        langProp.ValueKind == JsonValueKind.String)
                    {
                        var val = langProp.GetString();
                        if (string.Equals(val, "en", StringComparison.OrdinalIgnoreCase))
                        {
                            return "en";
                        }

                        if (string.Equals(val, "it", StringComparison.OrdinalIgnoreCase))
                        {
                            return "it";
                        }
                    }
                }
            }
        }
        catch
        {
        }

        return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName.Equals("it", StringComparison.OrdinalIgnoreCase)
            ? "it"
            : "en";
    }

    private static void HandleUninstall()
    {
        bool isIt = DetectUninstallLanguage() == "it";
        string title = isIt ? "Disinstalla Getly" : "Uninstall Getly";
        string uacTitle = isIt ? "Permessi insufficienti" : "Administrator Privileges Required";
        string uacBody = isIt
            ? "La disinstallazione di Getly richiede i privilegi di amministratore."
            : "Uninstalling Getly requires administrator privileges.";
        string confirmBody = isIt
            ? "Vuoi disinstallare Getly da questa cartella?\n\nI tuoi file scaricati non verranno eliminati."
            : "Uninstall Getly from this folder?\n\nYour downloaded files will not be deleted.";
        string doneBody = isIt
            ? "Getly è stato disinstallato correttamente."
            : "Getly has been uninstalled cleanly.";

        if (!IsUserAnAdmin())
        {
            string exePath = Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "Getly.exe");
            IntPtr ret = ShellExecuteW(IntPtr.Zero, "runas", exePath, "--uninstall", null, 1);
            if (ret.ToInt64() <= 32)
            {
                MessageBoxW(IntPtr.Zero, uacBody, uacTitle, 0x10);
            }

            return;
        }

        const int idYes = 6;
        if (MessageBoxW(IntPtr.Zero, confirmBody, title, 0x24) != idYes)
        {
            return;
        }

        string installDir = Path.GetFullPath(
            AppContext.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));

        StopProcessesInDir(installDir);
        RemoveAutostartEntries();
        DeleteShortcuts();
        DeleteUninstallRegistryKeys();

        MessageBoxW(IntPtr.Zero, doneBody, title, 0x40);

        if (string.Equals(Path.GetFileName(installDir), "Getly", StringComparison.OrdinalIgnoreCase) &&
            Directory.Exists(installDir))
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = "cmd.exe",
                    Arguments = $"/c ping 127.0.0.1 -n 3 >nul & rmdir /s /q \"{installDir}\"",
                    CreateNoWindow = true,
                    UseShellExecute = false,
                    WorkingDirectory = Environment.GetFolderPath(Environment.SpecialFolder.System),
                };
                Process.Start(psi);
            }
            catch
            {
            }
        }
    }

    private static void StopProcessesInDir(string installDir)
    {
        foreach (string procName in new[] { "Getly", "GetlyEngine" })
        {
            Process[] processes;
            try
            {
                processes = Process.GetProcessesByName(procName);
            }
            catch
            {
                continue;
            }

            foreach (Process proc in processes)
            {
                try
                {
                    if (proc.Id == Environment.ProcessId)
                    {
                        continue;
                    }

                    string? fileName = proc.MainModule?.FileName;
                    if (!string.IsNullOrEmpty(fileName) &&
                        fileName.StartsWith(installDir, StringComparison.OrdinalIgnoreCase))
                    {
                        proc.Kill(entireProcessTree: true);
                        proc.WaitForExit(3000);
                    }
                }
                catch
                {
                }
                finally
                {
                    proc.Dispose();
                }
            }
        }
    }

    private static void RemoveAutostartEntries()
    {
        try
        {
            using RegistryKey? key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Run",
                writable: true);
            if (key is null)
            {
                return;
            }

            key.DeleteValue("Getly", throwOnMissingValue: false);
            key.DeleteValue("ResilientDownloader", throwOnMissingValue: false);
        }
        catch
        {
        }
    }

    private static void DeleteShortcuts()
    {
        string[] shortcutPaths =
        [
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory), "Getly.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "Getly.lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms), "Getly.lnk"),
        ];

        foreach (string path in shortcutPaths)
        {
            try
            {
                if (File.Exists(path))
                {
                    File.Delete(path);
                }
            }
            catch
            {
            }
        }
    }

    private static void DeleteUninstallRegistryKeys()
    {
        foreach (RegistryView view in new[] { RegistryView.Registry64, RegistryView.Registry32 })
        {
            foreach (string subKey in new[] { GetlyUninstallSubKey, LegacyInnoUninstallSubKey })
            {
                try
                {
                    using RegistryKey baseKey = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, view);
                    baseKey.DeleteSubKeyTree(subKey, throwOnMissingSubKey: false);
                }
                catch
                {
                }
            }
        }
    }
}

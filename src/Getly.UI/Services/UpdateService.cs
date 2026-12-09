using System;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using Velopack;
using Velopack.Sources;

namespace Getly.UI.Services;

public enum UpdateCheckStatus
{
    NotInstalled,
    UpToDate,
    UpdateAvailable,
    Error
}

public sealed record UpdateCheckOutcome(
    UpdateCheckStatus Status,
    string CurrentVersion,
    string? TargetVersion = null,
    UpdateInfo? UpdateInfo = null,
    string? ReleaseNotesMarkdown = null,
    string? ErrorMessage = null);

public sealed class UpdateService
{
    public const string GitHubRepoUrl = "https://github.com/Cipr3sso/Getly";

    private static UpdateManager CreateManager()
    {
        var source = new GithubSource(GitHubRepoUrl, accessToken: null, prerelease: false);
        return new UpdateManager(source);
    }

    public bool IsInstalledViaVelopack
    {
        get
        {
            try
            {
                return CreateManager().IsInstalled;
            }
            catch
            {
                return false;
            }
        }
    }

    public string CurrentVersion
    {
        get
        {
            try
            {
                var mgr = CreateManager();
                if (mgr.IsInstalled && mgr.CurrentVersion is not null)
                {
                    return mgr.CurrentVersion.ToString();
                }
            }
            catch
            {
            }

            try
            {
                var infoAttr = Assembly.GetExecutingAssembly()
                    .GetCustomAttribute<AssemblyInformationalVersionAttribute>();
                if (!string.IsNullOrWhiteSpace(infoAttr?.InformationalVersion))
                {
                    string v = infoAttr.InformationalVersion;
                    int plusIdx = v.IndexOf('+');
                    return plusIdx >= 0 ? v[..plusIdx] : v;
                }

                var ver = Assembly.GetExecutingAssembly().GetName().Version;
                if (ver is not null)
                {
                    return $"{ver.Major}.{ver.Minor}.{Math.Max(0, ver.Build)}";
                }
            }
            catch
            {
            }

            return "1.1.0";
        }
    }

    public async Task<UpdateCheckOutcome> CheckForUpdatesAsync(CancellationToken cancellationToken = default)
    {
        string current = CurrentVersion;
        try
        {
            var mgr = CreateManager();
            if (!mgr.IsInstalled)
            {
                return new UpdateCheckOutcome(UpdateCheckStatus.NotInstalled, current);
            }

            var updateInfo = await mgr.CheckForUpdatesAsync().ConfigureAwait(false);
            if (updateInfo is null)
            {
                return new UpdateCheckOutcome(UpdateCheckStatus.UpToDate, current);
            }

            string? targetVer = updateInfo.TargetFullRelease?.Version?.ToString();
            string? notes = updateInfo.TargetFullRelease?.NotesMarkdown;
            return new UpdateCheckOutcome(
                UpdateCheckStatus.UpdateAvailable,
                current,
                TargetVersion: targetVer,
                UpdateInfo: updateInfo,
                ReleaseNotesMarkdown: notes);
        }
        catch (Exception ex)
        {
            AppLogger.Error("Update", "CheckForUpdatesAsync failed", ex);
            return new UpdateCheckOutcome(
                UpdateCheckStatus.Error,
                current,
                ErrorMessage: ex.Message);
        }
    }

    public async Task DownloadUpdatesAsync(
        UpdateInfo info,
        Action<int>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        var mgr = CreateManager();
        await mgr.DownloadUpdatesAsync(info, progress => onProgress?.Invoke(progress), cancellationToken)
            .ConfigureAwait(false);
    }

    public void ApplyUpdatesAndRestart(UpdateInfo info)
    {
        var mgr = CreateManager();
        mgr.ApplyUpdatesAndRestart(info);
    }
}

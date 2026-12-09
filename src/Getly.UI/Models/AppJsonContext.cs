using System.Collections.Generic;
using System.Text.Json.Serialization;
using Getly.UI.ViewModels;

namespace Getly.UI.Models;

[JsonSourceGenerationOptions(WriteIndented = false)]
[JsonSerializable(typeof(TelemetryTickDto))]
[JsonSerializable(typeof(List<TaskItemDto>))]
[JsonSerializable(typeof(TaskItemDto))]
[JsonSerializable(typeof(SystemHealthReportDto))]
[JsonSerializable(typeof(SystemStatsDto))]
[JsonSerializable(typeof(List<TorrentFileDto>))]
[JsonSerializable(typeof(TorrentMetadataDto))]
[JsonSerializable(typeof(SiteGrabResultDto))]
[JsonSerializable(typeof(IntegrityCheckResultDto))]
[JsonSerializable(typeof(GetlySettingsModel))]
internal partial class AppJsonContext : JsonSerializerContext
{
}

[JsonSourceGenerationOptions(WriteIndented = true)]
[JsonSerializable(typeof(GetlySettingsModel))]
internal partial class IndentedSettingsJsonContext : JsonSerializerContext
{
}

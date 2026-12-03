using System;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Getly.UI.ViewModels;

public partial class TorrentFileSelectionItem : ObservableObject
{
    [ObservableProperty]
    private bool _isSelected = true;

    public int Index { get; init; }
    public string Name { get; init; } = string.Empty;
    public string Path { get; init; } = string.Empty;
    public long Size { get; init; }

    public string SizeFormatted => TaskItemViewModel.FormatBytes(Size);

    public Action? SelectionChangedCallback { get; set; }

    partial void OnIsSelectedChanged(bool value) => SelectionChangedCallback?.Invoke();
}

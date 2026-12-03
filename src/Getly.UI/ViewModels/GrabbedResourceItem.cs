using CommunityToolkit.Mvvm.ComponentModel;

namespace Getly.UI.ViewModels;

public partial class GrabbedResourceItem : ObservableObject
{
    [ObservableProperty]
    private bool _isSelected = true;

    [ObservableProperty]
    private string _url = string.Empty;

    [ObservableProperty]
    private string _filename = string.Empty;

    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CategoryBackground))]
    private string _category = "Altro";

    [ObservableProperty]
    private string _sourceTag = "link";

    public string CategoryBackground => (Category ?? string.Empty).ToLowerInvariant() switch
    {
        "compressi" or "archivio" or "zip" or "rar" or "7z" => "#D83B01",
        "documenti" or "pdf" or "ebook" or "doc" => "#C42B1C",
        "video" or "film" => "#0078D4",
        "audio" or "musica" or "mp3" => "#8764B8",
        "immagini_iso" or "immagini" or "iso" => "#107C10",
        "programmi" or "software" or "exe" => "#008272",
        "torrents" or "torrent" or "p2p" => "#A855F7",
        _ => "#475569"
    };
}

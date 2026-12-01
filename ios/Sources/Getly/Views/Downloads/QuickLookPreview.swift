import AVKit
import QuickLook
import SwiftUI
import UIKit

public struct PreviewURLItem: Identifiable, Hashable {
    public let id = UUID()
    public let url: URL

    public init(url: URL) {
        self.url = url
    }
}

public struct FilePreviewSheet: View {
    public let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }

    private static let mediaExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "mp3", "aac", "wav"
    ]

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private var isMediaFile: Bool {
        Self.mediaExtensions.contains(fileURL.pathExtension.lowercased())
    }

    private var formattedFileSize: String {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return size > 0 ? ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : ""
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Persistent header bar: large X button always stays responsive even if file preview is loading
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(fileURL.lastPathComponent)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !formattedFileSize.isEmpty {
                        Text(formattedFileSize)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                ShareLink(item: fileURL) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(width: 40, height: 40)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(Circle())
                }
                .accessibilityLabel(l10n.share)

                Button {
                    player?.pause()
                    player = nil
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color(.systemGray))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(l10n.close)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
            .overlay(alignment: .bottom) {
                Divider()
            }

            if isMediaFile {
                VideoPlayer(player: player)
                    .background(Color.black)
                    .ignoresSafeArea(edges: .bottom)
                    .onAppear {
                        let avPlayer = AVPlayer(url: fileURL)
                        self.player = avPlayer
                        avPlayer.play()
                    }
                    .onDisappear {
                        player?.pause()
                        player = nil
                    }
            } else {
                QuickLookPreview(fileURL: fileURL)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .background(Color(.systemBackground))
        .tint(settings.accentPalette.primaryColor)
    }
}

public struct QuickLookPreview: UIViewControllerRepresentable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL)
    }

    public func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    public func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.fileURL = fileURL
        uiViewController.reloadData()
    }

    public final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var fileURL: URL

        init(fileURL: URL) {
            self.fileURL = fileURL
        }

        public func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        public func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            fileURL as NSURL
        }
    }
}

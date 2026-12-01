import SwiftUI

public struct DownloadsListView: View {
    private var engine: DownloadEngine { DownloadEngine.shared }
    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }

    @State private var selectedCategory: MediaCategory?
    @State private var showAddURLAlert = false
    @State private var manualURLInput = ""
    @State private var previewItem: PreviewURLItem?
    @State private var alertMessage: String?

    public init() {}

    private var filteredTasks: [DownloadTaskItem] {
        guard let cat = selectedCategory else {
            return engine.tasks
        }
        return engine.tasks.filter { $0.category == cat }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if engine.totalDownloadSpeedBps > 10 {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(settings.accentPalette.secondaryColor)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(engine.totalDownloadSpeedBps), countStyle: .file) + "/s")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(engine.activeCount) " + (l10n.isEnglish ? "active" : "attivi"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(settings.accentPalette.primaryColor.opacity(0.10))
                }

                categoryChips
                    .padding(.vertical, 8)

                if filteredTasks.isEmpty {
                    emptyView
                } else {
                    List {
                        ForEach(filteredTasks) { task in
                            DownloadRowView(
                                task: task,
                                onPreview: { url in previewItem = PreviewURLItem(url: url) },
                                onSavePhotos: { url, isVideo in saveToPhotos(url: url, isVideo: isVideo) }
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    engine.delete(taskID: task.id, deleteFile: true)
                                } label: {
                                    Label(l10n.delete, systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(l10n.downloadsTitle)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if engine.tasks.contains(where: { $0.status == .completed || $0.status == .cancelled }) {
                        Button(l10n.clearCompleted) {
                            engine.clearCompleted()
                        }
                        .font(.subheadline)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        manualURLInput = ""
                        showAddURLAlert = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert(l10n.addURLTitle, isPresented: $showAddURLAlert) {
                TextField(l10n.addURLPlaceholder, text: $manualURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(l10n.cancel, role: .cancel) {}
                Button(l10n.add) {
                    _ = engine.enqueueManualURL(manualURLInput)
                }
            }
            .alert("Getly", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .sheet(item: $previewItem) { item in
                QuickLookPreview(fileURL: item.url)
                    .ignoresSafeArea()
            }
        }
        .tint(settings.accentPalette.primaryColor)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chipButton(title: l10n.allCategories, symbol: "tray.full.fill", selected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(MediaCategory.allCases) { cat in
                    chipButton(title: cat.title(for: settings.language), symbol: cat.symbolName, selected: selectedCategory == cat) {
                        selectedCategory = cat
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func chipButton(title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption)
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                selected
                    ? AnyShapeStyle(settings.accentPalette.gradient)
                    : AnyShapeStyle(Color(.secondarySystemBackground))
            )
            .foregroundStyle(selected ? Color.white : Color.primary)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 46))
                .foregroundStyle(.secondary.opacity(0.6))
            Text(l10n.noDownloadsTitle)
                .font(.headline)
            Text(l10n.noDownloadsSubtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }

    private func saveToPhotos(url: URL, isVideo: Bool) {
        Task {
            do {
                try await FileStorageManager.shared.saveToPhotos(url: url, isVideo: isVideo)
                alertMessage = l10n.savedToPhotosOK
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }
}

private struct DownloadRowView: View {
    let task: DownloadTaskItem
    let onPreview: (URL) -> Void
    let onSavePhotos: (URL, Bool) -> Void

    private var engine: DownloadEngine { DownloadEngine.shared }
    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }

    private var localFileURL: URL? {
        guard let rel = task.localRelativePath, !rel.isEmpty else { return nil }
        let url = FileStorageManager.shared.fileURL(for: rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(task.category.badgeColor.opacity(0.15))
                        .frame(width: 42, height: 42)
                    Image(systemName: task.category.symbolName)
                        .foregroundStyle(task.category.badgeColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(task.filename)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(task.status.label(for: settings.language))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(statusColor)

                        if task.isHLS && task.status == .downloading {
                            Text("\(task.downloadedBytes)/\(max(1, task.totalBytes)) seg")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(task.formattedSize)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !task.formattedSpeed.isEmpty {
                            Text("• \(task.formattedSpeed)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(settings.accentPalette.secondaryColor)
                        }

                        if !task.etaText.isEmpty {
                            Text("• \(task.etaText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let err = task.errorMessage, task.status == .failed {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                actionControl
            }

            if task.status == .downloading || task.status == .paused || task.status == .queued {
                ProgressView(value: task.progress)
                    .progressViewStyle(.linear)
                    .tint(task.status == .paused ? .orange : settings.accentPalette.primaryColor)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if task.status == .completed, let fileURL = localFileURL {
                onPreview(fileURL)
            }
        }
    }

    @ViewBuilder
    private var actionControl: some View {
        switch task.status {
        case .downloading, .queued:
            Button {
                engine.pause(taskID: task.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
                    .foregroundStyle(settings.accentPalette.primaryColor)
            }
            .buttonStyle(.plain)

        case .paused, .failed:
            Button {
                if task.status == .failed {
                    engine.retry(taskID: task.id)
                } else {
                    engine.resume(taskID: task.id)
                }
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(settings.accentPalette.primaryColor)
            }
            .buttonStyle(.plain)

        case .completed:
            if let fileURL = localFileURL {
                Menu {
                    Button {
                        onPreview(fileURL)
                    } label: {
                        Label(l10n.preview, systemImage: "eye")
                    }

                    ShareLink(item: fileURL) {
                        Label(l10n.share, systemImage: "square.and.arrow.up")
                    }

                    if task.category == .video || task.category == .image {
                        Button {
                            onSavePhotos(fileURL, task.category == .video)
                        } label: {
                            Label(l10n.saveToPhotos, systemImage: "photo.on.rectangle.angled")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        engine.delete(taskID: task.id, deleteFile: true)
                    } label: {
                        Label(l10n.delete, systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title2)
                        .foregroundStyle(settings.accentPalette.primaryColor)
                }
            }

        case .cancelled:
            EmptyView()
        }
    }

    private var statusColor: Color {
        switch task.status {
        case .downloading: return settings.accentPalette.primaryColor
        case .completed: return Color(hex: 0x10B981)
        case .paused: return .orange
        case .failed: return .red
        case .queued, .cancelled: return .secondary
        }
    }
}

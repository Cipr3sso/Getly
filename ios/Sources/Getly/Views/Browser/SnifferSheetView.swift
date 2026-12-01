import SwiftUI

public struct SnifferSheetView: View {
    public let controller: BrowserController
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategory: MediaCategory = .video
    @State private var selectedImageIDs: Set<String> = []
    @State private var resolvedVariants: [String: [HLSVariant]] = [:]
    @State private var loadingVariantIDs: Set<String> = []

    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }
    private var tab: BrowserTab { controller.activeTab }

    public init(controller: BrowserController) {
        self.controller = controller
    }

    private var filteredItems: [DetectedMedia] {
        tab.detectedItems.filter { $0.category == selectedCategory }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryBar
                    .padding(.vertical, 10)

                Divider()

                if selectedCategory == .page {
                    pageExportView
                } else if filteredItems.isEmpty {
                    emptyCategoryView
                } else if selectedCategory == .image {
                    imageGridView
                } else {
                    mediaListView
                }
            }
            .navigationTitle(l10n.snifferTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        controller.rescanActivePage()
                    } label: {
                        Label(l10n.rescanPage, systemImage: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l10n.done) {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let firstPopulated = MediaCategory.allCases.first(where: { $0 != .page && tab.count(for: $0) > 0 }) {
                    selectedCategory = firstPopulated
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .tint(settings.accentPalette.primaryColor)
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MediaCategory.allCases) { category in
                    let count = tab.count(for: category)
                    let isSelected = selectedCategory == category
                    Button {
                        selectedCategory = category
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: category.symbolName)
                                .font(.caption.weight(.semibold))
                            Text(category.title(for: settings.language))
                                .font(.subheadline.weight(.medium))
                            if category != .page && count > 0 {
                                Text("\(count)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(isSelected ? Color.white.opacity(0.25) : category.badgeColor.opacity(0.18))
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            isSelected
                                ? AnyShapeStyle(settings.accentPalette.gradient)
                                : AnyShapeStyle(Color(.secondarySystemBackground))
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var mediaListView: some View {
        List {
            ForEach(filteredItems) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(item.category.badgeColor.opacity(0.15))
                                .frame(width: 40, height: 40)
                            Image(systemName: item.category.symbolName)
                                .foregroundStyle(item.category.badgeColor)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)

                            HStack(spacing: 6) {
                                Text(item.isHLS ? "HLS .m3u8" : (item.url.pathExtension.uppercased().isEmpty ? item.sourceKind.uppercased() : item.url.pathExtension.uppercased()))
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(item.category.badgeColor.opacity(0.15))
                                    .foregroundStyle(item.category.badgeColor)
                                    .clipShape(Capsule())

                                if let size = item.formattedSize {
                                    Text(size)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                if let host = item.url.host {
                                    Text(host)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }

                        Spacer(minLength: 8)

                        Button {
                            startDownload(media: item)
                        } label: {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title2)
                                .foregroundStyle(settings.accentPalette.primaryColor)
                        }
                        .buttonStyle(.plain)
                    }

                    if item.isHLS {
                        hlsVariantsSection(for: item)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func hlsVariantsSection(for item: DetectedMedia) -> some View {
        let variants = resolvedVariants[item.id] ?? item.hlsVariants
        if loadingVariantIDs.contains(item.id) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(l10n.loadingQualities)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 52)
        } else if !variants.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(variants) { variant in
                        Button {
                            startDownload(media: item, variantURL: variant.url)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down")
                                    .font(.caption2.weight(.bold))
                                Text(variant.label)
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(settings.accentPalette.primaryColor.opacity(0.12))
                            .foregroundStyle(settings.accentPalette.primaryColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 52)
            }
        } else {
            Button {
                loadVariants(for: item)
            } label: {
                Label(l10n.selectQuality, systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(settings.accentPalette.primaryColor)
            }
            .buttonStyle(.plain)
            .padding(.leading, 52)
        }
    }

    private var imageGridView: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 10)], spacing: 10) {
                    ForEach(filteredItems) { img in
                        let isSelected = selectedImageIDs.contains(img.id)
                        ZStack(alignment: .topTrailing) {
                            AsyncImage(url: img.url) { phase in
                                switch phase {
                                case let .success(image):
                                    image
                                        .resizable()
                                        .scaledToFill()
                                case .failure:
                                    Color(.secondarySystemBackground)
                                        .overlay {
                                            Image(systemName: "photo")
                                                .foregroundStyle(.secondary)
                                        }
                                default:
                                    Color(.secondarySystemBackground)
                                        .overlay { ProgressView() }
                                }
                            }
                            .frame(height: 105)
                            .frame(maxWidth: .infinity)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(
                                        isSelected ? settings.accentPalette.primaryColor : Color.clear,
                                        lineWidth: 3
                                    )
                            )

                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? settings.accentPalette.primaryColor : Color.white)
                                .shadow(radius: 2)
                                .padding(6)
                        }
                        .onTapGesture {
                            if isSelected {
                                selectedImageIDs.remove(img.id)
                            } else {
                                selectedImageIDs.insert(img.id)
                            }
                        }
                    }
                }
                .padding(16)
            }

            Divider()

            HStack(spacing: 12) {
                if !selectedImageIDs.isEmpty {
                    Button {
                        let picked = filteredItems.filter { selectedImageIDs.contains($0.id) }
                        startBatchDownload(picked)
                    } label: {
                        Text("\(l10n.downloadSelectedImages) (\(selectedImageIDs.count))")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(settings.accentPalette.gradient)
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    startBatchDownload(filteredItems)
                } label: {
                    Text("\(l10n.downloadAllImages) (\(filteredItems.count))")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            selectedImageIDs.isEmpty
                                ? AnyShapeStyle(settings.accentPalette.gradient)
                                : AnyShapeStyle(Color(.secondarySystemBackground))
                        )
                        .foregroundStyle(selectedImageIDs.isEmpty ? Color.white : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    private var pageExportView: some View {
        List {
            Section(l10n.pageExportTitle) {
                Button {
                    Task {
                        _ = await controller.exportCurrentPageAsPDF()
                        dismiss()
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "doc.richtext.fill")
                            .font(.title2)
                            .foregroundStyle(settings.accentPalette.primaryColor)
                            .frame(width: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n.exportPDF)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(l10n.pageExportPDFDesc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Button {
                    Task {
                        _ = await controller.saveCurrentPageArticleText()
                        dismiss()
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "doc.plaintext.fill")
                            .font(.title2)
                            .foregroundStyle(settings.accentPalette.secondaryColor)
                            .frame(width: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n.saveArticle)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(l10n.pageExportTextDesc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var emptyCategoryView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: selectedCategory.symbolName)
                .font(.system(size: 44))
                .foregroundStyle(.secondary.opacity(0.6))
            Text(l10n.snifferEmptyTitle)
                .font(.headline)
            Text(l10n.snifferEmptySubtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button {
                selectedCategory = .page
            } label: {
                Label(l10n.exportPDF, systemImage: "doc.richtext")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(settings.accentPalette.primaryColor.opacity(0.14))
                    .foregroundStyle(settings.accentPalette.primaryColor)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            Spacer()
        }
    }

    private func loadVariants(for item: DetectedMedia) {
        loadingVariantIDs.insert(item.id)
        Task {
            let enriched = await controller.refreshCookies(for: item)
            let variants = await HLSManifestParser.fetchVariants(
                for: enriched.url,
                referer: enriched.referer,
                userAgent: enriched.userAgent,
                cookieHeader: enriched.cookieHeader
            )
            resolvedVariants[item.id] = variants
            loadingVariantIDs.remove(item.id)
        }
    }

    private func startDownload(media: DetectedMedia, variantURL: URL? = nil) {
        Task {
            let enriched = await controller.refreshCookies(for: media)
            DownloadEngine.shared.enqueue(media: enriched, variantURL: variantURL)
            controller.showToast(l10n.isEnglish ? "Queued: \(enriched.filename)" : "Avviato: \(enriched.filename)")
        }
    }

    private func startBatchDownload(_ items: [DetectedMedia]) {
        Task {
            for item in items {
                let enriched = await controller.refreshCookies(for: item)
                DownloadEngine.shared.enqueue(media: enriched)
            }
            controller.showToast(
                l10n.isEnglish
                    ? "Queued \(items.count) images"
                    : "Avviati \(items.count) download"
            )
            dismiss()
        }
    }
}

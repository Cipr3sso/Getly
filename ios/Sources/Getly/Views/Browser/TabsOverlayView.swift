import SwiftUI

public struct TabsOverlayView: View {
    public let controller: BrowserController
    @Environment(\.dismiss) private var dismiss

    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }

    public init(controller: BrowserController) {
        self.controller = controller
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 14)], spacing: 14) {
                    ForEach(controller.tabs) { tab in
                        let isActive = tab.id == controller.activeTabID
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: tab.currentURL == nil ? "sparkles" : "globe")
                                    .foregroundStyle(isActive ? settings.accentPalette.primaryColor : .secondary)
                                Spacer()
                                Button {
                                    controller.closeTab(id: tab.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }

                            Spacer(minLength: 4)

                            Text(tab.title.isEmpty ? l10n.newTab : tab.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)

                            Text(tab.currentURL?.host ?? l10n.startPageTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if !tab.detectedItems.isEmpty {
                                Label("\(tab.detectedItems.count)", systemImage: "arrow.down.circle.fill")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(settings.accentPalette.primaryColor.opacity(0.16))
                                    .foregroundStyle(settings.accentPalette.primaryColor)
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(14)
                        .frame(height: 150)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(
                                    isActive ? settings.accentPalette.primaryColor : Color.secondary.opacity(0.18),
                                    lineWidth: isActive ? 2.5 : 1
                                )
                        )
                        .onTapGesture {
                            controller.activeTabID = tab.id
                            dismiss()
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("\(l10n.openTabs) (\(controller.tabs.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        controller.openNewTab()
                        dismiss()
                    } label: {
                        Label(l10n.newTab, systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l10n.done) {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(settings.accentPalette.primaryColor)
    }
}

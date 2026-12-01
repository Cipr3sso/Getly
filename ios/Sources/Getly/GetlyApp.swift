import SwiftUI
import UIKit

private final class BackgroundCompletionBox: @unchecked Sendable {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
}

public final class GetlyAppDelegate: NSObject, UIApplicationDelegate {
    public func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let box = BackgroundCompletionBox(completionHandler)
        Task { @MainActor in
            DownloadEngine.shared.handleBackgroundSessionEvents(identifier: identifier) {
                DispatchQueue.main.async {
                    box.handler()
                }
            }
        }
    }
}

@main
public struct GetlyApp: App {
    @UIApplicationDelegateAdaptor(GetlyAppDelegate.self) private var appDelegate

    public init() {
        _ = DownloadEngine.shared
    }

    public var body: some Scene {
        WindowGroup {
            RootTabView()
        }
    }
}

import AVFoundation
import SwiftUI
import UIKit

public enum AudioSessionManager {
    public static func configurePlayback() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }
}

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
        AudioSessionManager.configurePlayback()
        _ = DownloadEngine.shared
    }

    public var body: some Scene {
        WindowGroup {
            RootTabView()
        }
    }
}

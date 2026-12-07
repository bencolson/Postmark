import AppKit
import Combine
import Foundation
import Sparkle

/// Thin ObservableObject wrapper around Sparkle 2's `SPUStandardUpdaterController`.
/// Safe inside Xcode Previews (skips starting Sparkle when `XCODE_RUNNING_FOR_PREVIEWS == "1"`).
@MainActor
final class UpdateChecker: ObservableObject {
    private let updaterController: SPUStandardUpdaterController?
    private var canCheckCancellable: AnyCancellable?
    private var previewAutoCheck = true

    @Published private(set) var canCheckForUpdates = false

    init() {
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        if isPreview {
            self.updaterController = nil
            self.canCheckForUpdates = true
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.updaterController = controller
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.canCheckCancellable = controller.updater
            .publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
    }

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    var versionSummary: String {
        "\(currentVersion) (\(buildNumber))"
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            updaterController?.updater.automaticallyChecksForUpdates ?? previewAutoCheck
        }
        set {
            objectWillChange.send()
            if let updater = updaterController?.updater {
                updater.automaticallyChecksForUpdates = newValue
            } else {
                previewAutoCheck = newValue
            }
        }
    }

    func checkForUpdates() {
        // Postmark is an LSUIElement menu-bar app, so activate it before
        // showing Sparkle's update sheet/window.
        NSApp.activate(ignoringOtherApps: true)
        updaterController?.checkForUpdates(nil)
    }
}

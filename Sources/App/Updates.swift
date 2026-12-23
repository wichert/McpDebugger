import Combine
import Observation
import Sparkle
import SwiftUI

/// Checks for new versions of the app and installs them.
@MainActor
@Observable
final class Updates {
    private(set) var canCheck = false
    private(set) var checksAutomatically = false
    private(set) var installsAutomatically = false

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []

    /// Returns nil for builds without an update feed, which is every build that was not made by `tools/build_dmg.sh`.
    init?(bundle: Bundle = .main) {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty else { return nil }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

        // Sparkle also changes the settings itself, when it asks whether to check for updates.
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheck = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.checksAutomatically = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .sink { [weak self] in self?.installsAutomatically = $0 }
            .store(in: &subscriptions)
    }

    func check() {
        controller.updater.checkForUpdates()
    }

    func setChecksAutomatically(_ value: Bool) {
        controller.updater.automaticallyChecksForUpdates = value
    }

    func setInstallsAutomatically(_ value: Bool) {
        controller.updater.automaticallyDownloadsUpdates = value
    }
}

struct CheckForUpdatesButton: View {
    let updates: Updates

    var body: some View {
        Button("Check for Updates…") { updates.check() }
            .disabled(!updates.canCheck)
    }
}

struct UpdateSettings: View {
    let updates: Updates?

    var body: some View {
        Form {
            if let updates {
                Toggle("Check for updates automatically", isOn: Binding(
                    get: { updates.checksAutomatically },
                    set: { updates.setChecksAutomatically($0) }
                ))
                Toggle("Install updates automatically", isOn: Binding(
                    get: { updates.installsAutomatically },
                    set: { updates.setInstallsAutomatically($0) }
                ))
                .disabled(!updates.checksAutomatically)
            } else {
                Text("This is not a released version, so it does not update itself.")
            }
        }
        .padding(20)
        .fixedSize()
    }
}

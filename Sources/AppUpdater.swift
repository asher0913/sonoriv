#if ACOUPLET_SPARKLE
import AppKit
import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var allowsAutomaticUpdates = false
    @Published private(set) var hasPendingUpdate = false

    let hasSignedFeed = {
        let info = Bundle.main.infoDictionary
        guard let feed = info?["SUFeedURL"] as? String, let url = URL(string: feed),
              url.scheme == "https", url.host() != nil,
              let key = info?["SUPublicEDKey"] as? String, let bytes = Data(base64Encoded: key),
              bytes.count == 32, bytes.contains(where: { $0 != 0 }) else { return false }
        return true
    }()

    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)

    override init() {
        super.init()
        guard hasSignedFeed else {
            canCheckForUpdates = true
            return
        }
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticallyChecksForUpdates)
        controller.updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticallyDownloadsUpdates)
        controller.updater.publisher(for: \.allowsAutomaticUpdates).assign(to: &$allowsAutomaticUpdates)
    }

    func start() {
        if hasSignedFeed { controller.startUpdater() }
    }

    func checkForUpdates() {
        if hasSignedFeed {
            controller.checkForUpdates(nil)
        } else {
            NSWorkspace.shared.open(URL(string: "https://github.com/asher0913/sonoriv/releases")!)
        }
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        controller.updater.automaticallyDownloadsUpdates = enabled
    }

    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        hasPendingUpdate = !state.userInitiated
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        hasPendingUpdate = false
    }

    func standardUserDriverWillFinishUpdateSession() {
        hasPendingUpdate = false
    }
}
#endif

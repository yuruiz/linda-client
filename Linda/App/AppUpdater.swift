#if os(macOS)
import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdater: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private let controller: SPUStandardUpdaterController?
    private var observation: AnyCancellable?
    let version: String
    let status: String?

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        version = Self.version(in: info)
        guard Self.hasConfiguration(info) else {
            controller = nil
            status = "Updates are unavailable. Set LINDA_SUFEED_URL and LINDA_SUPUBLIC_ED_KEY in Config/Local.xcconfig and rebuild."
            return
        }
        let process = ProcessInfo.processInfo
        guard !Self.isTesting(environment: process.environment, arguments: process.arguments) else {
            controller = nil
            status = "Updates are disabled during tests and automation."
            return
        }

        // Starting SPUUpdater directly lets us report configuration errors here without a launch alert.
        let candidate = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        let updater = candidate.updater
        do {
            try updater.start()
        } catch {
            controller = nil
            status = error.localizedDescription
            return
        }
        controller = candidate
        status = nil
        // Sparkle's permission dialog can change these preferences outside Settings.
        observation = updater.publisher(for: \.canCheckForUpdates, options: [.new])
            .merge(with: updater.publisher(for: \.automaticallyChecksForUpdates, options: [.new]),
                   updater.publisher(for: \.automaticallyDownloadsUpdates, options: [.new]))
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var isConfigured: Bool { controller != nil }
    var canCheckForUpdates: Bool { controller?.updater.canCheckForUpdates ?? false }
    var automaticallyChecksForUpdates: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticallyDownloadsUpdates: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        controller?.checkForUpdates(nil)
    }

    static func hasConfiguration(_ info: [String: Any]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String, !feed.contains("$("),
              let url = URL(string: feed, encodingInvalidCharacters: false),
              ["https", "http"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false,
              let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32
        else { return false }
        return true
    }

    static func isTesting(environment: [String: String], arguments: [String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || environment["LINDA_AUTOMATION"] != nil || arguments.contains("-LindaAutomation")
    }

    static func version(in info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        if version.isEmpty { return build.isEmpty ? "Unknown version" : "Build \(build)" }
        return build.isEmpty ? version : "\(version) (\(build))"
    }
}
#endif

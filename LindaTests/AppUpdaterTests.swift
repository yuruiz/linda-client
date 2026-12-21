#if os(macOS)
import Foundation
import Testing
@testable import Linda

@MainActor struct AppUpdaterTests {
    private let key = Data(repeating: 1, count: 32).base64EncodedString()
    private let feed = "https://example.com/appcast.xml"

    @Test func acceptsConfiguredFeeds() {
        for url in [feed, "http://localhost:8080/appcast.xml"] {
            #expect(AppUpdater.hasConfiguration(["SUFeedURL": url, "SUPublicEDKey": key]))
        }
    }

    @Test func rejectsMissingOrMalformedSettings() {
        #expect(!AppUpdater.hasConfiguration(["SUPublicEDKey": key]))
        #expect(!AppUpdater.hasConfiguration(["SUFeedURL": feed]))
        for url in ["", " ", "appcast.xml", "https://", "https:///feed", "ftp://example.com", "https://bad host/",
                    "$(LINDA_SUFEED_URL)", "https://example.com/$(FEED)"] {
            #expect(!AppUpdater.hasConfiguration(["SUFeedURL": url, "SUPublicEDKey": key]))
        }
        for invalid in ["", " ", "$(LINDA_SUPUBLIC_ED_KEY)", "YWJj", "bad-key"] {
            #expect(!AppUpdater.hasConfiguration(["SUFeedURL": feed, "SUPublicEDKey": invalid]))
        }
    }

    @Test func suppressesTestAndAutomationLaunches() {
        #expect(!AppUpdater.isTesting(environment: [:], arguments: ["Linda"]))
        for name in ["XCTestConfigurationFilePath", "XCTestBundlePath", "LINDA_AUTOMATION"] {
            #expect(AppUpdater.isTesting(environment: [name: "123"], arguments: []))
        }
        #expect(AppUpdater.isTesting(environment: [:], arguments: ["Linda", "-LindaAutomation", "123"]))
        let updater = AppUpdater()
        #expect(!updater.isConfigured)
        #expect(!updater.canCheckForUpdates)
        updater.checkForUpdates()
    }

    @Test func displaysVersionAndBuild() {
        #expect(AppUpdater.version(in: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "3"]) == "1.2 (3)")
        #expect(AppUpdater.version(in: ["CFBundleShortVersionString": "1.2"]) == "1.2")
        #expect(AppUpdater.version(in: ["CFBundleVersion": "3"]) == "Build 3")
        #expect(AppUpdater.version(in: [:]) == "Unknown version")
    }

    @Test func updatesAreSearchableInGeneral() {
        #expect(SettingsPane.general.keywords.contains("check for updates"))
    }
}
#endif

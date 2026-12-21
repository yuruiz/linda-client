import Foundation
import Testing
@testable import Linda

/// Open WebUI's per-person settings as Linda reads and writes them (the `ui` object the web app shares).
/// Serialized: the stub-server tests share SettingsStubServer's recorded posts.
@MainActor @Suite(.serialized)
struct UserSettingsTests {
    @Test func defaultsMatchTheWebApp() {
        let s = UserSettings()
        #expect(s.titleAuto && s.autoTags && s.autoFollowUps)
        #expect(!s.insertFollowUpPrompt && !s.keepFollowUpPrompts)
        // Admin defaults count, as for every interface setting.
        s.defaults = ["insertFollowUpPrompt": true, "keepFollowUpPrompts": true]
        #expect(s.insertFollowUpPrompt && s.keepFollowUpPrompts)
        s.defaults = [:]
        #expect(s.webSearchByDefault == nil && !s.responseAutoCopy && !s.speechAutoSend)
        #expect(s.playbackRate == 1 && s.voice.isEmpty && s.systemPrompt.isEmpty)
        #expect(s.memory(serverDefault: true) && !s.memory(serverDefault: false))
    }

    @Test func keysUseTheWebAppsShapes() {
        let s = UserSettings()
        s.titleAuto = false
        s.playbackRate = 1.5
        s.speechLanguage = "de"
        s.setVoice("nova", serverDefault: "alloy")
        #expect(s.ui["title"]?["auto"]?.bool == false)
        #expect(s.ui["audio"]?["tts"]?["playbackRate"]?.double == 1.5)
        #expect(s.ui["audio"]?["tts"]?["voice"]?.string == "nova")
        #expect(s.ui["audio"]?["tts"]?["defaultVoice"]?.string == "alloy")
        #expect(s.ui["audio"]?["stt"]?["language"]?.string == "de")
    }

    @Test func legacyWebSearchPreference() {
        let s = UserSettings()
        s.defaults = ["webSearch": "always"]
        #expect(s.webSearchByDefault == true)
        s.set("webSearch", "never")
        #expect(s.webSearchByDefault == false)
        s.set("webSearch", false)
        #expect(s.webSearchByDefault == false)
    }

    @Test func requestParamsLeaveLindasOwnControlsAlone() {
        let s = UserSettings()
        s.setParam("temperature", .number(0.3))
        s.setParam("stream_response", .bool(false))
        s.setParam("tool_approval_mode", .string("ask"))
        s.setParam("custom_params", ["repetition_penalty": .number(1.1)])
        s.setParam("model_controls", ["gpt": ["thinking": "high"]])
        let p = s.requestParams
        #expect(p["temperature"]?.double == 0.3)
        // Custom parameters and model control picks go as the web app sends them: Open WebUI parses the custom
        // ones (a string holding JSON too), lets them win over the model's, and expands the picks.
        #expect(p["custom_params"]?["repetition_penalty"]?.double == 1.1 && p["repetition_penalty"] == nil)
        #expect(p["model_controls"]?["gpt"]?["thinking"]?.string == "high")
        #expect(p["stream_response"] == nil && p["tool_approval_mode"] == nil)
        s.setParam("temperature", nil)
        #expect(s.requestParams["temperature"] == nil)
    }

    @Test func payloadIsTheChangedKeysWithRemovedOnesAsNull() {
        let ui: [String: JSONValue] = ["autoTags": false, "system": "Be brief", "params": ["temperature": .number(0.2)],
                                       ThemeLibrary.key: ["slides": []]]
        let body = UserSettings.payload(ui: ui, changed: ["webSearch", "system", "autoTags"])
        #expect(body["autoTags"]?.bool == false)
        #expect(body["system"]?.string == "Be brief")
        #expect(body["webSearch"]?.isNull == true)
        #expect(body.count == 3)
        #expect(body["params"] == nil && body[ThemeLibrary.key] == nil)
        #expect(UserSettings.payload(ui: ui, changed: []).isEmpty)
    }

    /// Open WebUI 0.14.1 merges `ui` key by key, so a save sends only what Linda changed: the themes the model's
    /// save_theme wrote on the server meanwhile are never sent back in their old state.
    @Test func aSettingsSaveNeverSendsThemesItDidntChange() {
        let s = UserSettings()
        s.autoTags = false
        s.playbackRate = 1.5
        #expect(s.unsavedKeys == ["autoTags", "audio"])
        #expect(!s.unsavedKeys.contains(ThemeLibrary.key))
        s.updateThemes { $0.setDefaultDocTheme("report") }
        #expect(s.unsavedKeys.contains(ThemeLibrary.key))
    }

    @Test func theServersAnswerIsTakenForKeysNotBeingChanged() {
        let local: [String: JSONValue] = ["system": "mine", "autoTags": false]
        let server: [String: JSONValue] = ["system": "theirs", "autoTags": true, ThemeLibrary.key: ["docs": []]]
        let merged = UserSettings.merged(local: local, server: server, keeping: ["system"])
        #expect(merged["system"]?.string == "mine")
        #expect(merged["autoTags"]?.bool == true)
        #expect(merged[ThemeLibrary.key] != nil)
        #expect(UserSettings.merged(local: [:], server: server, keeping: ["system"])["system"] == nil)
        // A server that replaced `ui` with what was sent lacks the keys that weren't.
        #expect(UserSettings.replacedWhole(local: local, server: ["system": "mine"], sent: ["system"]))
        #expect(!UserSettings.replacedWhole(local: local, server: server, sent: ["system"]))
    }

    @Test func nestedSettersKeepSiblingKeys() {
        let s = UserSettings()
        s.titleAuto = false
        s.playbackRate = 1.5
        s.speechLanguage = "de"
        s.setVoice("nova", serverDefault: nil)
        s.setParam("temperature", .number(0.3))
        s.setParam("top_p", .number(0.9))
        s.autoTags = false
        #expect(s.ui["audio"]?["tts"]?["playbackRate"]?.double == 1.5)
        #expect(s.ui["audio"]?["tts"]?["voice"]?.string == "nova")
        #expect(s.ui["audio"]?["stt"]?["language"]?.string == "de")
        #expect(s.params["temperature"]?.double == 0.3 && s.params["top_p"]?.double == 0.9)
        #expect(s.ui["title"]?["auto"]?.bool == false)
        let body = UserSettings.payload(ui: s.ui, changed: s.unsavedKeys)
        #expect(body.keys.sorted() == ["audio", "autoTags", "params", "title"])
    }

    /// A save against a stub of Open WebUI 0.14.1: only the changed key goes, and the server's merged answer
    /// (with a document theme the model saved meanwhile) is taken.
    @Test func aSaveSendsOnlyTheChangeAndTakesTheMergedAnswer() async throws {
        URLProtocol.registerClass(SettingsStubServer.self)
        defer { URLProtocol.unregisterClass(SettingsStubServer.self) }
        SettingsStubServer.posted = []
        SettingsStubServer.settings = #"{"ui":{"system":"Be brief","linda_themes":{"docs":[]}}}"#
        SettingsStubServer.answer = #"{"ui":{"system":"Be brief","autoTags":false,"linda_themes":{"docs":[{"id":"acme","name":"Acme","tokens":{"base":"report"}}]}}}"#
        let api = APIClient(baseURL: URL(string: "https://settings.linda.test")!, token: "t")
        let s = UserSettings()
        await s.load(api: api)
        s.autoTags = false
        for _ in 0..<300 where s.themes.docs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let sent = try #require(SettingsStubServer.posted.first)
        #expect(sent["ui"]?.object?.keys.sorted() == ["autoTags"])
        #expect(s.themes.docs.map(\.id) == ["acme"])
        #expect(s.ui["system"]?.string == "Be brief" && s.autoTags == false)
        s.reset()
    }

    /// An admin's Default Interface Settings show in Linda but aren't saved as the person's own: a save sends only
    /// the changed key, even though the server's answer (the person's own settings) lacks the defaults.
    @Test func adminDefaultsAreShownButNotSavedAsYourOwn() async throws {
        URLProtocol.registerClass(SettingsStubServer.self)
        defer { URLProtocol.unregisterClass(SettingsStubServer.self); SettingsStubServer.defaults = "{}" }
        SettingsStubServer.posted = []
        SettingsStubServer.defaults = #"{"autoFollowUps":false,"responseAutoCopy":true}"#
        SettingsStubServer.settings = #"{"ui":{"system":"Be brief"}}"#
        SettingsStubServer.answer = #"{"ui":{"system":"Be brief","autoTags":false}}"#
        let api = APIClient(baseURL: URL(string: "https://settings.linda.test")!, token: "t")
        let s = UserSettings()
        s.defaults = ["autoFollowUps": false, "responseAutoCopy": true]
        await s.load(api: api)
        #expect(s.autoFollowUps == false && s.responseAutoCopy == true)
        s.autoTags = false
        for _ in 0..<300 where SettingsStubServer.posted.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(SettingsStubServer.posted.count == 1)
        #expect(SettingsStubServer.posted.first?["ui"]?.object?.keys.sorted() == ["autoTags"])
        #expect(s.autoFollowUps == false && s.autoTags == false && s.ui["system"]?.string == "Be brief")
        s.reset()
    }

    @Test func nothingChangesOrSavesBeforeTheSettingsLoad() async {
        let s = UserSettings()
        // Nothing listens on port 9, so the load fails and the settings stay unloaded.
        await s.load(api: APIClient(baseURL: URL(string: "http://127.0.0.1:9")!, token: nil))
        #expect(!s.isLoaded)
        s.titleAuto = false
        #expect(s.lastError == UserSettings.notLoadedMessage)
        #expect(s.ui.isEmpty)
        s.reset()
    }
}

/// Open WebUI's settings on settings.linda.test: GET answers `settings`, a POST to update is recorded and
/// answered with `answer`.
final class SettingsStubServer: URLProtocol {
    nonisolated(unsafe) static var settings = "{}"
    nonisolated(unsafe) static var answer = "{}"
    nonisolated(unsafe) static var posted: [JSONValue] = []
    /// The admin's Default Interface Settings: merged into a plain GET of the settings, left out of `?raw=true`
    /// and of a save's answer, as Open WebUI 0.14.1 does (routers/users.py).
    nonisolated(unsafe) static var defaults = "{}"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "settings.linda.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = "{}"
        var status = 404
        if request.url?.path == "/api/v1/users/user/settings" {
            status = 200
            body = Self.settings
            let raw = request.url?.query?.contains("raw=true") == true
            if !raw, let defaults = try? JSONDecoder().decode(JSONValue.self, from: Data(Self.defaults.utf8)).object, !defaults.isEmpty,
               var user = try? JSONDecoder().decode(JSONValue.self, from: Data(Self.settings.utf8)).object {
                var ui = defaults
                for (k, v) in user["ui"]?.object ?? [:] { ui[k] = v }
                user["ui"] = .object(ui)
                body = String(decoding: try! JSONEncoder().encode(JSONValue.object(user)), as: UTF8.self)
            }
        }

        if request.url?.path == "/api/v1/users/user/settings/update" {
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    data.append(buffer, count: n)
                }
                stream.close()
            }
            if let json = try? JSONDecoder().decode(JSONValue.self, from: data) { Self.posted.append(json) }
            body = Self.answer
            status = 200
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

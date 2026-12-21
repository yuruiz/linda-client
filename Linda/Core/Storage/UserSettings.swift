import Foundation
import Observation

/// The person's Open WebUI settings (`/api/v1/users/user/settings`, its `ui` object), shared with the
/// web app: a change here shows up there and the other way round. A save posts only the keys Linda changed
/// (a removed one as null): Open WebUI merges `ui` key by key (models/users.py update_user_settings_by_id:
/// "omission keeps a value; null resets it"), so a key someone else changed meanwhile, such as the themes the
/// model's save_theme writes into `linda_themes`, is never overwritten with Linda's older copy. The server
/// answers with the merged settings, which Linda takes for every key it isn't changing. A server that
/// replaces `ui` instead (its answer lacks keys Linda didn't send) gets the whole object again.
/// An admin's Default Interface Settings (/api/config's `ui.default_interface_settings`, set in `defaults`) are read under the
/// person's own, as the web app does (SettingsModal.svelte loads `?raw=true` and merges on the client): they
/// show here, but only the person's own keys are compared and saved, so the defaults never become theirs.
@Observable
final class UserSettings {
    /// What Linda shows: the admin's defaults with the person's own settings over them.
    private(set) var ui: [String: JSONValue] = [:] {
        didSet { if syncsThemes { SlideThemeStore.shared.update(themes) } }
    }
    /// The person's own settings, as saved on the server.
    @ObservationIgnored private var personal: [String: JSONValue] = [:] { didSet { ui = Self.withDefaults(defaults, personal) } }
    /// The admin's Default Interface Settings, from the server's config (AppModel.refreshAll).
    @ObservationIgnored var defaults: [String: JSONValue] = [:] {
        didSet { if defaults != oldValue { ui = Self.withDefaults(defaults, personal) } }
    }
    /// Whether these are the signed-in person's settings, whose saved themes every slide is drawn with.
    /// Settings not loaded yet have no themes to tell: the store keeps what it has until they load.
    @ObservationIgnored var syncsThemes = false {
        didSet { if syncsThemes, isLoaded { SlideThemeStore.shared.update(themes) } }
    }
    private(set) var isLoaded = false
    var lastError: String?
    @ObservationIgnored private var api: APIClient?
    /// Keys changed (or removed) and not yet sent.
    @ObservationIgnored private var changed: Set<String> = []
    /// Keys in the save on its way.
    @ObservationIgnored private var sending: Set<String> = []
    /// Counts changes made here, and the count at each key's last change, so a copy read before a change
    /// (already saved by the time it arrives) doesn't put that key's old value back.
    @ObservationIgnored private var changeCount = 0
    @ObservationIgnored private var lastChange: [String: Int] = [:]
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var saveAgain = false
    @ObservationIgnored private var reloading = false
    /// Bumped by `reset`, so a save loop from before it never clears the state of a later one.
    @ObservationIgnored private var generation = 0

    static let notLoadedMessage = "Settings haven't loaded from the server yet."

    func load(api: APIClient) async {
        self.api = api
        do {
            let countBefore = changeCount
            let settings: JSONValue = try await api.get("/api/v1/users/user/settings", query: ["raw": "true"])
            guard self.api === api else { return }
            // A change still waiting to be saved, or being saved, or made (and saved) since this copy was read,
            // is newer than what the server sent: keep those keys as they are here, and take the rest from it.
            let since = Set(lastChange.filter { $0.value > countBefore }.keys)
            personal = Self.merged(local: personal, server: settings["ui"]?.object ?? [:], keeping: changed.union(sending).union(since))
            isLoaded = true
            if lastError == Self.notLoadedMessage { lastError = nil }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func reset() {
        generation += 1
        debounce?.cancel()
        saving?.cancel()
        debounce = nil
        saving = nil
        saveAgain = false
        reloading = false
        changed = []
        sending = []
        lastChange = [:]
        personal = [:]
        defaults = [:]
        isLoaded = false
        api = nil
    }

    /// What a save posts as `ui`: the changed keys only, an explicit null for each removed one.
    static func payload(ui: [String: JSONValue], changed: Set<String>) -> [String: JSONValue] {
        var body: [String: JSONValue] = [:]
        for key in changed { body[key] = ui[key] ?? .null }
        return body
    }

    /// The server's `ui` with the keys in `keeping` as they are locally (gone when they're gone here).
    static func merged(local: [String: JSONValue], server: [String: JSONValue], keeping: Set<String>) -> [String: JSONValue] {
        var result = server
        for key in keeping { result[key] = local[key] }
        return result
    }

    /// The admin's defaults with the person's settings over them, objects merged key by key (mergeUiSettings).
    static func withDefaults(_ defaults: [String: JSONValue], _ own: [String: JSONValue]) -> [String: JSONValue] {
        var result = defaults
        for (key, value) in own {
            if case .null = value { continue }
            if let base = result[key]?.object, let mine = value.object {
                result[key] = .object(withDefaults(base, mine))
            } else {
                result[key] = value
            }
        }
        return result
    }

    /// Whether a save's answer shows a server that replaced `ui` with what was sent rather than merging it:
    /// keys Linda had and didn't send are missing from it.
    static func replacedWhole(local: [String: JSONValue], server: [String: JSONValue], sent: Set<String>) -> Bool {
        local.keys.contains { !sent.contains($0) && server[$0] == nil }
    }

    /// Changes one top-level key (nil removes it) and saves. `delay` batches typing into one save.
    /// Until the settings have loaded nothing changes, so a partial local copy never reaches the server.
    func set(_ key: String, _ value: JSONValue?, delay: Duration = .zero) {
        if let api, !isLoaded {
            lastError = Self.notLoadedMessage
            if !reloading {
                reloading = true
                let generation = generation
                Task { [weak self] in
                    await self?.load(api: api)
                    if self?.generation == generation { self?.reloading = false }
                }
            }
            return
        }
        if let value { personal[key] = value } else { personal.removeValue(forKey: key) }
        changed.insert(key)
        changeCount += 1
        lastChange[key] = changeCount
        guard api != nil else { return }
        debounce?.cancel()
        debounce = nil
        guard delay > .zero else { save(); return }
        debounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.debounce = nil
            self?.save()
        }
    }

    /// Keeps at most one save in flight; a change made meanwhile sends the latest object once more when it returns.
    private func save() {
        guard saving == nil else { saveAgain = true; return }
        let generation = generation
        saving = Task { [weak self] in
            await self?.runSaves(generation: generation)
        }
    }

    private func runSaves(generation: Int) async {
        repeat {
            saveAgain = false
            guard let api, generation == self.generation, !Task.isCancelled else { break }
            let keys = changed
            guard !keys.isEmpty else { break }
            changed = []
            sending = keys
            let before = personal
            do {
                let answer: JSONValue = try await api.post("/api/v1/users/user/settings/update",
                                                           body: ["ui": .object(Self.payload(ui: personal, changed: keys))])
                guard generation == self.generation else { break }
                sending = []
                if let server = answer["ui"]?.object {
                    if Self.replacedWhole(local: before, server: server, sent: keys) {
                        // An older server kept only what was sent: send it everything.
                        changed.formUnion(before.keys)
                        saveAgain = true
                    } else {
                        personal = Self.merged(local: personal, server: server, keeping: changed)
                    }
                }
            } catch is CancellationError {
                if generation == self.generation { changed.formUnion(keys); sending = [] }
            } catch let error as URLError where error.code == .cancelled {
                if generation == self.generation { changed.formUnion(keys); sending = [] }
            } catch {
                if generation == self.generation {
                    // Sent again with the next change.
                    changed.formUnion(keys)
                    sending = []
                    lastError = "Couldn't save the setting: \(error.localizedDescription)"
                }
            }
        } while saveAgain && generation == self.generation
        if generation == self.generation { saving = nil }
    }

    private func bool(_ key: String, _ fallback: Bool) -> Bool { ui[key]?.bool ?? fallback }

    // MARK: Chats

    /// Name new chats from their first messages.
    var titleAuto: Bool {
        get { ui["title"]?["auto"]?.bool ?? true }
        set {
            var title = ui["title"]?.object ?? [:]
            title["auto"] = .bool(newValue)
            set("title", .object(title))
        }
    }
    var autoTags: Bool {
        get { bool("autoTags", true) }
        set { set("autoTags", .bool(newValue)) }
    }
    var autoFollowUps: Bool {
        get { bool("autoFollowUps", true) }
        set { set("autoFollowUps", .bool(newValue)) }
    }
    /// A follow-up's click puts it in the message field instead of sending it (the web's Insert Follow-Up Prompt).
    var insertFollowUpPrompt: Bool {
        get { bool("insertFollowUpPrompt", false) }
        set { set("insertFollowUpPrompt", .bool(newValue)) }
    }
    /// Follow-ups stay under earlier replies too, and one sent there starts a branch from that reply
    /// (the web's Keep Follow-Up Prompts in Chat).
    var keepFollowUpPrompts: Bool {
        get { bool("keepFollowUpPrompts", false) }
        set { set("keepFollowUpPrompts", .bool(newValue)) }
    }
    /// Older Linda versions removed the key for Off, indistinguishable from never set.
    var webSearchByDefault: Bool? {
        if let mode = ui["webSearch"]?.string { return mode == "always" }
        return ui["webSearch"]?.bool
    }
    var responseAutoCopy: Bool {
        get { bool("responseAutoCopy", false) }
        set { set("responseAutoCopy", .bool(newValue)) }
    }

    // MARK: Personalization

    /// The person's own system prompt, sent ahead of every chat.
    var systemPrompt: String {
        get { ui["system"]?.string ?? "" }
        set { set("system", newValue.isEmpty ? nil : .string(newValue), delay: .milliseconds(700)) }
    }
    /// Memory on or off; unset follows the server's default.
    func memory(serverDefault: Bool) -> Bool { ui["memory"]?.bool ?? serverDefault }
    func setMemory(_ on: Bool) { set("memory", .bool(on)) }

    // MARK: Model parameters

    /// Generation parameters for every model (`params`), as the web app's Advanced Parameters keep them.
    var params: [String: JSONValue] { ui["params"]?.object ?? [:] }

    func setParam(_ key: String, _ value: JSONValue?) {
        var params = params
        if let value { params[key] = value } else { params.removeValue(forKey: key) }
        set("params", params.isEmpty ? nil : .object(params), delay: .milliseconds(500))
    }

    /// What a completion request carries: the saved parameters, less the ones Linda needs left alone
    /// (it always streams, and the chat bar picks the tool approval mode and thinking level). Custom
    /// parameters and model control picks go nested, as the web app sends them: Open WebUI parses the custom
    /// ones, lets them win over the model's preset, and expands the picks.
    var requestParams: [String: JSONValue] {
        var p = params
        for key in ["stream_response", "stream_delta_chunk_size", "tool_approval_mode"] {
            p.removeValue(forKey: key)
        }
        return p.filter { !$0.value.isNull }
    }

    // MARK: Audio

    private var audio: [String: JSONValue] { ui["audio"]?.object ?? [:] }

    private func setAudio(_ section: String, _ key: String, _ value: JSONValue?, delay: Duration = .zero) {
        var audio = audio
        var part = audio[section]?.object ?? [:]
        if let value { part[key] = value } else { part.removeValue(forKey: key) }
        audio[section] = .object(part)
        set("audio", .object(audio), delay: delay)
    }

    /// The server voice; empty means the server's default.
    var voice: String { audio["tts"]?["voice"]?.string ?? "" }
    func setVoice(_ voice: String, serverDefault: String?) {
        var audio = audio
        var tts = audio["tts"]?.object ?? [:]
        tts["voice"] = voice.isEmpty ? nil : .string(voice)
        // The web app keeps the voice only while the server's default is still the one it was picked against.
        tts["defaultVoice"] = serverDefault.map { .string($0) }
        audio["tts"] = .object(tts)
        set("audio", .object(audio))
    }
    var playbackRate: Double {
        get { audio["tts"]?["playbackRate"]?.double ?? 1 }
        set { setAudio("tts", "playbackRate", newValue == 1 ? nil : .number(newValue)) }
    }
    /// The speech-to-text language (an ISO code such as "en"); empty detects it.
    var speechLanguage: String {
        get { audio["stt"]?["language"]?.string ?? "" }
        set { setAudio("stt", "language", newValue.isEmpty ? nil : .string(newValue), delay: .milliseconds(700)) }
    }
    var speechAutoSend: Bool {
        get { bool("speechAutoSend", false) }
        set { set("speechAutoSend", .bool(newValue)) }
    }
    var responseAutoPlayback: Bool {
        get { bool("responseAutoPlayback", false) }
        set { set("responseAutoPlayback", .bool(newValue)) }
    }

    // MARK: Themes

    /// The saved slide and document themes and the default ones (`linda_themes`).
    var themes: ThemeLibrary { ThemeLibrary(json: ui[ThemeLibrary.key]) }

    /// Keys changed here and not yet saved, for tests.
    var unsavedKeys: Set<String> { changed }

    /// Saves the theme library, keeping keys of it this version doesn't know.
    func setThemes(_ library: ThemeLibrary) { set(ThemeLibrary.key, library.json) }

    /// Changes the theme library as it stands now and saves it.
    func updateThemes(_ change: (inout ThemeLibrary) -> Void) {
        var library = themes
        change(&library)
        setThemes(library)
    }

    // MARK: Notifications

    var notificationEnabled: Bool {
        get { bool("notificationEnabled", false) }
        set { set("notificationEnabled", .bool(newValue)) }
    }
    var notificationSound: Bool {
        get { bool("notificationSound", true) }
        set { set("notificationSound", .bool(newValue)) }
    }
}
